#!/usr/bin/env python3
"""Opt-in benchmark for two-file diffs with an explicit Unity project root.

    python3 e2e/project_scan_benchmark.py prepare /tmp/my-new-project-bench
    python3 e2e/project_scan_benchmark.py measure /tmp/my-new-project-bench baseline /path/to/old/prefablens
    python3 e2e/project_scan_benchmark.py measure /tmp/my-new-project-bench candidate /path/to/new/prefablens
    python3 e2e/project_scan_benchmark.py compare /tmp/my-new-project-bench baseline candidate

Preparation requires a new directory. The default creates one million .meta
files and their assets; check free space and inodes before running it. Keep
this benchmark out of routine CI.

To compare HTML with a uGUI Button attached, set UGUI to the Unity UI 2.0.0
package directory from a Unity 6 installation. On macOS, it is under the
Unity app at Contents/Resources/PackageManager/BuiltInPackages/com.unity.ugui.
Set BENCH to a directory path that does not yet exist. Set OLD and NEW to the
paths of the two executables:

    python3 e2e/project_scan_benchmark.py prepare "$BENCH" --ugui-package "$UGUI"
    python3 e2e/project_scan_benchmark.py measure "$BENCH" previous "$OLD" --against candidate "$NEW" --cases button-position button-interactable
    python3 e2e/project_scan_benchmark.py compare "$BENCH" previous candidate

The fixture copies the original Button script and its .meta file; the prefab
pairs, filler assets, and package resolution record are generated. Both cases
use --html to render the full report without launching a browser. The compare
command checks every visible row and requires byte-for-byte HTML equality.

Use --total 1000 for a smoke test. For a worst-case comparison without stale
metadata, prepare another directory with --layout all-eligible --total 500000
and pass --cases missing-only to both measure commands. The original cases use
JSON. No case clears the filesystem caches between samples.
Remove only the directory you created once you no longer need its data.
"""

import argparse
import hashlib
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import platform
import re
import statistics
import subprocess
import sys
import time


EMBEDDED = "com.example.embedded"
ACTIVE = "com.example.active"
PACKAGE_CACHE = Path("Library/PackageCache")
ROOTS = {
    "assets": Path("Assets"),
    "packages": Path("Packages") / EMBEDDED,
    "active": PACKAGE_CACHE / (ACTIVE + "@1.2.3"),
    "stale": PACKAGE_CACHE / (ACTIVE + "@1.0.0"),
    "artifacts": Path("Library/Artifacts"),
}
TARGETS = {
    "assets": ("a" * 32, ROOTS["assets"] / "BenchmarkAsset.cs"),
    "packages": ("b" * 32, ROOTS["packages"] / "Runtime/BenchmarkEmbedded.cs"),
    "active": ("c" * 32, ROOTS["active"] / "Runtime/BenchmarkCache.cs"),
}
MISSING = "d" * 32
CASES = {
    "no-ref": (),
    "asset-hit": ("assets",),
    "cache-hit": ("active",),
    # Successful lookups in all three tiers also distinguish a full miss from
    # a fast but incorrect run that skips a root or does not request any GUIDs.
    "full-miss": ("assets", "packages", "active", "missing"),
    "missing-only": ("missing",),
}
DEFAULT_CASES = ["no-ref", "asset-hit", "cache-hit", "full-miss"]
BUTTON_CASES = ("button-position", "button-interactable")
UGUI = "com.unity.ugui"
UGUI_ROOT = PACKAGE_CACHE / UGUI
BUTTON_SOURCE = Path("Runtime/UGUI/UI/Core/Button.cs")
BUTTON_GUID = "4e29b1a8efbd4b44bb3f3716e73f07ff"


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


def make_prefab(targets, value):
    docs = [
        "%YAML 1.1", "%TAG !u! tag:unity3d.com,2011:", "--- !u!1 &1",
        "GameObject:", "  m_Name: Benchmark", "  m_Component:",
        "  - component: {fileID: 4}",
    ]
    for i in range(len(targets)):
        docs.append("  - component: {fileID: %d}" % (100 + i))
    docs.extend([
        "--- !u!4 &4", "Transform:", "  m_GameObject: {fileID: 1}",
        "  m_Father: {fileID: 0}", "  m_Children: []",
        "  m_LocalPosition: {x: %d, y: 0, z: 0}" % value,
    ])
    for i, target in enumerate(targets):
        guid = MISSING if target == "missing" else TARGETS[target][0]
        docs.extend([
            "--- !u!114 &%d" % (100 + i), "MonoBehaviour:",
            "  m_GameObject: {fileID: 1}",
            "  m_Script: {fileID: 11500000, guid: %s, type: 3}" % guid,
            "  value: %d" % value,
        ])
    return "\n".join(docs) + "\n"


def button_prefab(position, interactable):
    # A blank class identifier makes the readable Button heading depend on the
    # actual script lookup. The two pairs differ in exactly one scalar each.
    return f"""%YAML 1.1
%TAG !u! tag:unity3d.com,2011:
--- !u!1 &1
GameObject:
  serializedVersion: 6
  m_Component:
  - component: {{fileID: 224}}
  - component: {{fileID: 114}}
  m_Layer: 5
  m_Name: Benchmark
  m_IsActive: 1
--- !u!224 &224
RectTransform:
  m_GameObject: {{fileID: 1}}
  m_Father: {{fileID: 0}}
  m_Children: []
  m_LocalPosition: {{x: {position}, y: 0, z: 0}}
--- !u!114 &114
MonoBehaviour:
  m_GameObject: {{fileID: 1}}
  m_Enabled: 1
  m_Script: {{fileID: 11500000, guid: {BUTTON_GUID}, type: 3}}
  m_EditorClassIdentifier:
  m_Interactable: {interactable}
  m_TargetGraphic: {{fileID: 0}}
  m_OnClick:
    m_PersistentCalls:
      m_Calls: []
"""


def prepare_button(root, package):
    project = root / "project"
    manifest = (package / "package.json").read_bytes()
    info = json.loads(manifest)
    if (info.get("name"), info.get("version")) != (UGUI, "2.0.0"):
        raise ValueError("--ugui-package must point to the com.unity.ugui 2.0.0 package")
    script = (package / BUTTON_SOURCE).read_bytes()
    meta = (package / BUTTON_SOURCE.with_suffix(".cs.meta")).read_bytes()
    if re.findall(rb"^guid: ([0-9a-f]{32})\r?$", meta, re.MULTILINE) != [BUTTON_GUID.encode("ascii")]:
        raise ValueError("the uGUI Button does not have its expected script GUID")
    target = project / UGUI_ROOT / BUTTON_SOURCE
    target.parent.mkdir(parents=True)
    target.write_bytes(script)
    target.with_suffix(".cs.meta").write_bytes(meta)
    (project / UGUI_ROOT / "package.json").write_bytes(manifest)

    # The local resolution record selects the project cache, not the editor
    # installation. Put uGUI after the other active package so a lucky hit in
    # the first cache directory cannot make the visible lookup appear cheaper.
    for filename, entry in (("manifest.json", "2.0.0"), ("packages-lock.json", {
            "version": "2.0.0", "depth": 0, "source": "builtin", "dependencies": info["dependencies"]})):
        path = project / "Packages" / filename
        document = json.loads(path.read_bytes())
        document["dependencies"][UGUI] = entry
        write_json(path, document)
    outputs = {}
    for name, version, source, cache in ((ACTIVE, "1.2.3", "registry", ROOTS["active"]),
                                         (UGUI, "2.0.0", "builtin", UGUI_ROOT)):
        outputs[f"{name}@{version}"] = {"name": name, "version": version, "source": source,
                                       "resolvedPath": str((project / cache).resolve())}
    manager = project / "Library/PackageManager"
    manager.mkdir()
    write_json(manager / "projectResolution.json", {"outputs": outputs})
    for case in BUTTON_CASES:
        inputs = root / "inputs" / case
        inputs.mkdir(parents=True)
        (inputs / "before.prefab").write_text(button_prefab(0, 1), encoding="ascii")
        (inputs / "after.prefab").write_text(button_prefab(1, 1) if case == "button-position" else button_prefab(0, 0),
                                             encoding="ascii")
    return {"package": UGUI, "version": "2.0.0", "source_package": str(package.resolve()),
            "script_path": (UGUI_ROOT / BUTTON_SOURCE).as_posix(), "guid": BUTTON_GUID,
            "script_sha256": hashlib.sha256(script).hexdigest(), "meta_sha256": hashlib.sha256(meta).hexdigest()}


def prepare(args):
    root = args.directory.absolute()
    root.mkdir(mode=0o700)  # Never populate or remove an existing directory.
    project = root / "project"
    proportions = (55, 3, 7, 25, 10) if args.layout == "mixed" else (90, 3, 7, 0, 0)
    counts = {name: args.total * p // 100 for name, p in zip(ROOTS, proportions)}
    counts["assets"] += args.total - sum(counts.values())
    for name, rel in ROOTS.items():
        if counts[name]:
            (project / rel).mkdir(parents=True)

    for name, pkg, version in [("packages", EMBEDDED, "1.0.0"),
                               ("active", ACTIVE, "1.2.3"), ("stale", ACTIVE, "1.0.0")]:
        if counts[name]:
            write_json(project / ROOTS[name] / "package.json", {"name": pkg, "version": version})
    write_json(project / "Packages/manifest.json", {"dependencies": {ACTIVE: "1.2.3"}})
    write_json(project / "Packages/packages-lock.json", {"dependencies": {
        ACTIVE: {"version": "1.2.3", "depth": 0, "source": "registry",
                 "dependencies": {}, "url": "https://packages.unity.com"},
        EMBEDDED: {"version": "file:" + EMBEDDED, "depth": 0, "source": "embedded", "dependencies": {}},
    }})
    for guid, rel in TARGETS.values():
        path = project / rel
        path.parent.mkdir(exist_ok=True)
        path.write_text("public class %s : UnityEngine.MonoBehaviour { public int value; }\n" % path.stem,
                        encoding="ascii")
        path.with_suffix(".cs.meta").write_text("fileFormatVersion: 2\nguid: " + guid + "\n", encoding="ascii")

    for case, targets in CASES.items():
        inputs = root / "inputs" / case
        inputs.mkdir(parents=True)
        for side, value in [("before", 0), ("after", 1)]:
            (inputs / (side + ".prefab")).write_text(make_prefab(targets, value), encoding="ascii")

    fixture = {"layout": args.layout, "meta_counts": counts}
    if args.ugui_package:
        fixture["button"] = prepare_button(root, args.ugui_package)
    number = 0
    for name, rel in ROOTS.items():
        # Separate files exercise traversal over both payloads and metadata.
        # Hard links would let distinct paths share cached file contents.
        fillers = counts[name] - (name in TARGETS)
        for i in range(fillers):
            number += 1
            if name == "active" and args.ugui_package and i == fillers - 1:
                # The Button pair occupies this slot. Keep every other GUID
                # identical, including the ones in stale cache and artifacts.
                continue
            if i % 128 == 0:
                directory = project / rel / "Content" / f"Group{i // 4096:03d}" / f"Set{i // 128 % 32:02d}"
                directory.mkdir(parents=True)
            payload = directory / ("Item%03d.txt" % (i % 128))
            payload.write_bytes(b"benchmark text asset\n")
            payload.with_suffix(".txt.meta").write_bytes(b"fileFormatVersion: 2\nguid: %032x\n" % number)
        print(f"{name}: {counts[name]:,} .meta", flush=True)

    # Write the manifest last so measure never accepts a partial fixture.
    write_json(root / "fixture.json", fixture)


def verify(case, report):
    targets = CASES[case]
    expected = {TARGETS[name][0]: TARGETS[name][1].as_posix() for name in targets if name != "missing"}
    # In diff.v2, unresolvedGuids lists requests *before* resolution. A miss
    # must appear there and have no entry in resolved or displayed script path.
    requests = sorted(list(expected) + ([MISSING] if "missing" in targets else []))
    resolved = {guid: path.replace("\\", "/") for guid, path in report.get("resolved", {}).items()}
    if (report["schema"] != "prefablens.diff.v2" or sorted(report["unresolvedGuids"]) != requests
            or resolved != expected):
        raise ValueError(f"{case}: wrong GUID requests or paths: {report}")
    components = report["roots"][0]["components"]
    scripts = {}
    for component in components:
        guid = component["scriptGuid"]
        if guid:
            scripts[guid] = component.get("scriptName", "").replace("\\", "/")
        field = "Value" if guid else "Position.x"
        changed = {"path": field, "status": "modified", "before": "0", "after": "1"}
        if changed not in component["fields"]:
            raise ValueError(f"{case}: missing {field} change: {report}")
    if len(components) != 1 + len(targets) or scripts != {guid: expected.get(guid, "") for guid in requests}:
        raise ValueError(f"{case}: wrong components or displayed script paths: {report}")


class ReportText(HTMLParser):
    """Read the report itself, not its CSS or its page title."""

    def __init__(self):
        super().__init__()
        self.in_main = False
        self.text = []

    def handle_starttag(self, tag, attrs):
        if tag == "main":
            self.in_main = True

    def handle_endtag(self, tag):
        if tag == "main":
            self.in_main = False

    def handle_data(self, data):
        if self.in_main and data.strip():
            self.text.append(data.strip().replace("\\", "/"))


def report_format(case):
    return "html" if case in BUTTON_CASES else "json"


def check_report(case, raw):
    if case not in BUTTON_CASES:
        report = json.loads(raw)
        verify(case, report)
        return report

    parser = ReportText()
    parser.feed(raw.decode("utf-8"))
    parser.close()
    # Comparing all visible text rejects extra rows, a missing script path,
    # and an unresolved MonoBehaviour that happens to have the right field.
    expected = ["Benchmark", "components (1)"]
    if case == "button-position":
        expected += ["RectTransform", "~", "Position.x", "0", "→", "1"]
    else:
        expected += ["Button", f"‹Script: {(UGUI_ROOT / BUTTON_SOURCE).as_posix()}›", "~", "Interactable", "1", "→", "0"]
    if parser.text != expected:
        raise ValueError(f"{case}: expected {expected!r}; got {parser.text!r}")
    return raw  # Cross-build HTML equality includes the markup, not just the visible text.


def timed_run(command, output):
    with output.open("xb") as out, output.with_suffix(".stderr").open("xb") as err:
        started = time.perf_counter()
        with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=out, stderr=err) as child:
            peak = None
            if hasattr(os, "wait4") and sys.platform in ("darwin", "linux"):
                # wait4 reports this process's peak; RUSAGE_CHILDREN would also
                # include previous cases, which can have much higher peaks.
                _, status, usage = os.wait4(child.pid, 0)
                child.returncode = os.waitstatus_to_exitcode(status)
                peak = usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
            else:
                child.wait()
            seconds = time.perf_counter() - started
            if child.returncode:
                raise RuntimeError(f"CLI exited with {child.returncode}; see {output.with_suffix('.stderr')}")
    return {"seconds": seconds, "peak_rss_bytes": peak}


def new_run(root, fixture, name, path, args):
    binary = path.resolve(strict=True)
    version = subprocess.check_output([binary, "--version"], text=True).strip()
    dest = root / ("run-" + name)
    dest.mkdir()  # Retain previous measurements; pick a new label to rerun.
    return dest, {
        "label": name, "binary": str(binary), "version": version, "sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
        "platform": platform.platform(), "cpu_count": os.cpu_count(), "python": platform.python_version(),
        "fixture": fixture, "repeats": args.repeats, "cases": args.cases, "samples": [],
    }


def summarize(dest, result):
    result["summary"] = {}
    for case in result["cases"]:
        samples = [s for s in result["samples"] if s["case"] == case]
        first = samples[0]["seconds"]
        median = statistics.median(s["seconds"] for s in samples[1:])
        peaks = [s["peak_rss_bytes"] for s in samples if s["peak_rss_bytes"] is not None]
        result["summary"][case] = {"first_seconds": first, "repeat_median_seconds": median,
                                   "max_peak_rss_bytes": max(peaks, default=None)}
        print(f"{case}: first {first:.4f} s, repeat median {median:.4f} s")
    write_json(dest / "summary.json", result)
    print(dest / "summary.json")


def measure(args):
    root = args.directory.resolve()
    fixture = json.loads((root / "fixture.json").read_bytes())
    if any(case in BUTTON_CASES for case in args.cases) and "button" not in fixture:
        raise ValueError("prepare the fixture with --ugui-package for Button cases")
    builds = [(args.label, args.binary)]
    if args.against:
        builds.append((args.against[0], Path(args.against[1])))
    runs = [new_run(root, fixture, name, path, args) for name, path in builds]
    order = 0
    # Round zero is the first run per case, not a cold-cache measurement. For
    # two builds, alternate which runs first so one does not always follow the
    # other's lookups. Timing excludes fixture creation and report validation.
    for index in range(args.repeats + 1):
        for position, case in enumerate(args.cases):
            inputs = root / "inputs" / case
            fmt = report_format(case)
            for dest, result in (reversed(runs) if (index + position) % 2 else runs):
                order += 1
                command = [result["binary"], "--" + fmt, "--project", str(root / "project"),
                           str(inputs / "before.prefab"), str(inputs / "after.prefab")]
                output = dest / f"{case}-{index}.{fmt}"
                sample = timed_run(command, output)
                raw = output.read_bytes()
                check_report(case, raw)
                sample.update(case=case, index=index, order=order, command=command, report=output.name,
                              report_bytes=len(raw), report_sha256=hashlib.sha256(raw).hexdigest())
                result["samples"].append(sample)
                write_json(dest / "summary.json", result)
                print(f"{order}: {result['label']} {case} [{index}]: {sample['seconds']:.4f} s", flush=True)
    for dest, result in runs:
        summarize(dest, result)


def compare(args):
    dirs = [args.directory / ("run-" + name) for name in (args.baseline, args.candidate)]
    runs = [json.loads((d / "summary.json").read_bytes()) for d in dirs]
    if runs[0]["fixture"] != runs[1]["fixture"] or runs[0]["cases"] != runs[1]["cases"]:
        raise ValueError("measure the same fixture and cases in the same order for both binaries")
    print("case                  first seconds (old/new)   repeat median (old/new)   speedup   max RSS MiB (old/new)")
    for case in runs[0]["cases"]:
        fmt = report_format(case)
        reference = check_report(case, (dirs[0] / f"{case}-0.{fmt}").read_bytes())
        for directory, run in zip(dirs, runs):
            for index in range(run["repeats"] + 1):
                path = directory / f"{case}-{index}.{fmt}"
                report = check_report(case, path.read_bytes())
                if report != reference:
                    raise ValueError(f"{path} differs from the first baseline report for {case}")
        old, new = [run["summary"][case] for run in runs]
        before, after = old["repeat_median_seconds"], new["repeat_median_seconds"]
        rss = "/".join("n/a" if s["max_peak_rss_bytes"] is None else f"{s['max_peak_rss_bytes'] / 2**20:.1f}"
                       for s in (old, new))
        print(f"{case:<21} {old['first_seconds']:9.4f}/{new['first_seconds']:<9.4f}   "
              f"{before:9.4f}/{after:<9.4f}    {before / after:.2f}x   {rss}")
    print("All reports match the first baseline report for their case (exact HTML bytes or parsed JSON).")


def label(name):
    if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
        raise argparse.ArgumentTypeError("use only letters, digits, underscores, or hyphens in the label")
    return name


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("prepare", help="create a new project and prefab pairs")
    create.add_argument("directory", type=Path)
    create.add_argument("--total", type=int, default=1_000_000, help="number of real .meta files (default: 1000000)")
    create.add_argument("--layout", choices=("mixed", "all-eligible"), default="mixed",
                        help="Assets, Packages, active cache, stale cache and artifacts: "
                             "55/3/7/25/10 percent (mixed) or 90/3/7/0/0 percent (all-eligible)")
    create.add_argument("--ugui-package", type=Path, help="Unity UI 2.0.0 package to copy Button.cs and its .meta from")
    run = commands.add_parser("measure", help="time fresh CLI processes and verify every report")
    run.add_argument("directory", type=Path)
    run.add_argument("label", type=label, help="new results label, e.g. baseline or candidate")
    run.add_argument("binary", type=Path)
    run.add_argument("--repeats", type=int, default=3, help="runs after the first measurement (default: 3)")
    run.add_argument("--cases", nargs="+", choices=[*CASES, *BUTTON_CASES], default=DEFAULT_CASES)
    run.add_argument("--against", nargs=2, metavar=("LABEL", "BINARY"), help="alternate two builds within each case")
    diff = commands.add_parser("compare", help="check full report equality and show wall times")
    diff.add_argument("directory", type=Path)
    diff.add_argument("baseline", type=label)
    diff.add_argument("candidate", type=label)
    args = parser.parse_args()
    if args.command == "prepare":
        if not 100 <= args.total <= 1_000_000:
            parser.error("--total must be between 100 and 1000000")
        prepare(args)
    elif args.command == "measure":
        if args.repeats < 3 or len(set(args.cases)) != len(args.cases):
            parser.error("choose at least three repeats and do not duplicate cases")
        if args.against:
            try:
                label(args.against[0])
            except argparse.ArgumentTypeError as exc:
                parser.error(str(exc))
            if args.against[0] == args.label:
                parser.error("the two result labels must be different")
        measure(args)
    else:
        compare(args)


if __name__ == "__main__":
    main()
