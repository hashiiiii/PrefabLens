import {
  type ComponentDiff,
  type DiffV2,
  type FieldValue,
  isRefValue,
  type NodeDiff,
  type OverrideDiff,
  type Status,
} from "../../domain/diff/types";
import { builtinName } from "./builtin-refs";
import { ALERT, CHECK, CHEVRON, CUBE, GEAR } from "./icons";
import { STYLES } from "./styles";

// Unchanged rows carry no chip: the absence of a badge is the "unchanged" signal.
const BADGE: Record<Exclude<Status, "unchanged">, string> = { added: "+", removed: "−", modified: "~" };

export function detectTheme(doc: Document): "light" | "dark" {
  const mode = doc.documentElement.getAttribute("data-color-mode");
  if (mode === "dark") return "dark";
  if (mode === "light") return "light";
  return doc.defaultView?.matchMedia?.("(prefers-color-scheme: dark)").matches ? "dark" : "light";
}

// data-prefablens-view marks semantic hosts. detect.ts skips them when it hides
// raw children. The content script and the demo must agree on the attribute.
export function createViewHost() {
  const host = document.createElement("div");
  host.setAttribute("data-prefablens-view", "");
  return { host, root: host.attachShadow({ mode: "open" }) };
}

export function render(
  root: ShadowRoot,
  diff: DiffV2,
  opts?: { resolving?: number; incomplete?: boolean },
): Promise<void> {
  const container = mount(root);
  let retry: Promise<void> | undefined;
  // Reference names arrive after the diff body, so unresolved names need a progress indicator.
  if (opts?.resolving) {
    const busy = note("pl-resolving", `Resolving ${opts.resolving} reference(s)…`);
    const spin = document.createElement("span");
    spin.className = "pl-spinner";
    busy.prepend(spin);
    container.append(busy);
  } else if (opts?.incomplete) {
    // Rate limits and errors leave unresolved references that the user may need to retry.
    const bar = note("pl-resolving", "Some references were not resolved (GitHub rate limit or error).", ALERT);
    retry = clickPromise(bar, "Retry");
    container.append(bar);
  }
  for (const node of diff.roots) container.append(renderNode(node, diff));
  const loose = diff.loose.map((c) => renderComponent(c, diff));
  if (loose.length) container.append(componentsSection(loose));
  if (!diff.roots.length && !diff.loose.length) {
    container.append(note("pl-empty", "No semantic changes", CHECK));
  }
  return retry ?? Promise.resolve();
}

export function renderError(root: ShadowRoot, message: string): void {
  mount(root).append(note("pl-error", message, ALERT));
}

// Deterministic tree-shaped placeholder: [indent level, name-bar width %]
const SKELETON_ROWS: Array<[number, number]> = [
  [0, 40],
  [1, 55],
  [2, 35],
  [1, 60],
  [0, 30],
];

export function renderLoading(root: ShadowRoot): void {
  const box = document.createElement("div");
  box.className = "pl-skeleton";
  box.setAttribute("role", "status");
  box.setAttribute("aria-label", "Computing semantic diff…");
  box.setAttribute("aria-busy", "true");
  for (const [indent, width] of SKELETON_ROWS) {
    const row = document.createElement("div");
    row.className = "pl-skel-row";
    row.style.setProperty("--pl-indent", String(indent));
    const icon = document.createElement("span");
    icon.className = "pl-skel-icon";
    const bar = document.createElement("span");
    bar.className = "pl-skel-bar";
    bar.style.setProperty("--pl-w", `${width}%`);
    row.append(icon, bar);
    box.append(row);
  }
  mount(root).append(box);
}

// Files over 25 MB require confirmation before rendering. This promise resolves when the user clicks "Render anyway".
export function renderTooLarge(root: ShadowRoot, bytes: number): Promise<void> {
  const container = mount(root);
  container.append(note("pl-empty", `Large file (${Math.round(bytes / (1024 * 1024))} MB).`, ALERT));
  return clickPromise(container, "Render anyway");
}

// The promise resolves when the user chooses to start GitHub Device Flow.
export function renderSignIn(root: ShadowRoot, message: string): Promise<void> {
  const container = mount(root);
  container.append(note("pl-error", message, ALERT));
  return clickPromise(container, "Sign in with GitHub");
}

// Device-flow pending: keep the user code visible while authorizing on GitHub.
export function renderSignInPending(root: ShadowRoot, userCode: string, verificationUri: string): void {
  const container = mount(root);
  const row = note("pl-signin", "Enter this code on GitHub:");
  const code = document.createElement("code");
  code.className = "pl-user-code";
  code.textContent = userCode;
  const copy = actionButton("Copy code", () => {
    void navigator.clipboard?.writeText(userCode);
  });
  const link = document.createElement("a");
  link.className = "pl-render";
  link.href = verificationUri;
  link.target = "_blank";
  link.rel = "noopener noreferrer";
  link.textContent = "Open GitHub";
  row.append(code, copy, link);
  const busy = note("pl-signin-wait", "Waiting for GitHub authorization…");
  const spin = document.createElement("span");
  spin.className = "pl-spinner";
  busy.prepend(spin);
  container.append(row, busy);
}

function mount(root: ShadowRoot): HTMLElement {
  root.replaceChildren();
  const style = document.createElement("style");
  style.textContent = STYLES;
  const container = document.createElement("div");
  container.className = `pl-root pl-${detectTheme(document)}`;
  root.append(style, container);
  return container;
}

function note(className: string, text: string, icon?: string): HTMLElement {
  const div = document.createElement("div");
  div.className = `pl-note ${className}`;
  if (icon) div.append(glyph(icon, "pl-note-icon"));
  const span = document.createElement("span");
  span.textContent = text;
  div.append(span);
  return div;
}

function glyph(markup: string, className: string): HTMLElement {
  const span = document.createElement("span");
  span.className = className;
  span.innerHTML = markup; // static constants from icons.ts only
  return span;
}

function actionButton(label: string, onClick: () => void): HTMLButtonElement {
  const button = document.createElement("button");
  button.type = "button";
  button.className = "pl-render";
  button.textContent = label;
  button.addEventListener("click", onClick);
  return button;
}

// Append a button and resolve when the user clicks it once.
function clickPromise(parent: HTMLElement, label: string): Promise<void> {
  return new Promise((resolve) => {
    parent.append(actionButton(label, () => resolve()));
  });
}

function summaryRow(status: Status, icon: string, iconClass: string, name: string, meta?: string): HTMLElement {
  const summary = document.createElement("summary");
  summary.className = "pl-row";
  summary.append(glyph(CHEVRON, "pl-chevron"), glyph(icon, iconClass));
  const label = document.createElement("span");
  label.className = "pl-name";
  label.textContent = name;
  if (meta) {
    const m = document.createElement("span");
    m.className = "pl-script";
    m.textContent = meta;
    label.append(m);
  }
  summary.append(label);
  if (status !== "unchanged") {
    const badge = document.createElement("span");
    badge.className = "pl-badge";
    badge.textContent = BADGE[status];
    summary.append(badge);
  }
  return summary;
}

function finish(details: HTMLDetailsElement, summary: HTMLElement, kids: HTMLElement): HTMLDetailsElement {
  details.append(summary);
  if (kids.childElementCount) details.append(kids);
  else summary.classList.add("pl-leaf");
  return details;
}

function kidsBox(): HTMLElement {
  const div = document.createElement("div");
  div.className = "pl-kids";
  return div;
}

function stem(path: string): string {
  const base = path.split("/").at(-1) ?? path;
  const dot = base.lastIndexOf(".");
  return dot > 0 ? base.slice(0, dot) : base;
}

function nodeName(node: NodeDiff, diff: DiffV2): string {
  if (node.name) return node.name;
  if (node.kind === "prefabInstance") {
    const p = node.sourceGuid ? diff.resolved?.[node.sourceGuid] : undefined;
    return p ? stem(p) : "Prefab Instance";
  }
  return "(GameObject)";
}

function renderNode(node: NodeDiff, diff: DiffV2): HTMLElement {
  const isPrefab = node.kind === "prefabInstance";
  const details = openDetails(isPrefab ? "pl-pi" : "pl-go", node.status);
  let meta: string | undefined;
  if (node.kind === "prefabInstance") {
    const p = node.sourceGuid ? diff.resolved?.[node.sourceGuid] : undefined;
    meta = p ? `‹Prefab: ${p}›` : "‹Prefab›";
  }
  const summary = summaryRow(
    node.status,
    CUBE,
    isPrefab ? "pl-icon pl-icon-prefab" : "pl-icon",
    nodeName(node, diff),
    meta,
  );

  const kids = kidsBox();
  // Display-hierarchy rule: component/override cards live only under the components section.
  const cards: HTMLElement[] = [];
  cards.push(...renderOverrideGroups(node.overrides, diff));
  cards.push(...node.components.map((c) => renderComponent(c, diff)));
  if (cards.length) kids.append(componentsSection(cards));
  for (const child of node.children) kids.append(renderNode(child, diff));
  return finish(details, summary, kids);
}

// Components nest under their own group so cube rows alone form the hierarchy spine
// (Unity puts components in the Inspector, not the Hierarchy tree).
function componentsSection(cards: HTMLElement[]): HTMLElement {
  const details = document.createElement("details");
  details.open = true;
  details.className = "pl-components";
  const summary = document.createElement("summary");
  summary.className = "pl-components-label";
  summary.append(glyph(CHEVRON, "pl-chevron"));
  const label = document.createElement("span");
  label.textContent = `components (${cards.length})`;
  summary.append(label);
  const kids = kidsBox();
  kids.append(...cards);
  details.append(summary, kids);
  return details;
}

function renderOverrideGroups(overrides: OverrideDiff[], diff: DiffV2): HTMLElement[] {
  const groups: { name: string; rows: OverrideDiff[] }[] = [];
  for (const ov of overrides) {
    const last = groups.at(-1);
    if (last && last.name === ov.group) last.rows.push(ov);
    else groups.push({ name: ov.group, rows: [ov] });
  }
  return groups.map(({ name, rows }) => {
    const [first] = rows;
    const status = first && rows.every((r) => r.status === first.status) ? first.status : "modified";
    const el = openDetails("pl-comp", status);
    el.open = true; // override cards stay expanded (summary is only a light grouping)
    const kids = kidsBox();
    for (const r of rows) kids.append(fieldRow(r.label, r.status, r.before, r.after, diff));
    return finish(el, summaryRow(status, GEAR, "pl-icon", name), kids);
  });
}

function renderComponent(c: ComponentDiff, diff: DiffV2): HTMLElement {
  const details = openDetails("pl-comp", c.status);
  const resolved = c.scriptGuid ? diff.resolved?.[c.scriptGuid] : undefined;
  const display = resolved ? stem(resolved) : (c.className ?? c.typeName);
  // Mirror the ‹Prefab: …› meta on instances: full source path once the guid resolves.
  const meta = c.scriptGuid ? (resolved ? `‹Script: ${resolved}›` : "‹Script›") : undefined;
  const summary = summaryRow(c.status, GEAR, "pl-icon", display, meta);
  const kids = kidsBox();
  for (const f of c.fields) kids.append(fieldRow(f.path, f.status, f.before, f.after, diff));
  return finish(details, summary, kids);
}

function fieldRow(label: string, status: Status, before: FieldValue, after: FieldValue, diff: DiffV2): HTMLElement {
  const row = document.createElement("div");
  row.className = `pl-field pl-${status}`;
  const path = document.createElement("span");
  path.className = "pl-path";
  path.textContent = label;
  row.append(path);
  // A structure summary row (before=after=null) has the count in its label and no value.
  if (before === null && after === null) return row;
  if (status === "modified") {
    row.append(valueSpan("pl-before", before, diff, after));
    const arrow = document.createElement("span");
    arrow.className = "pl-arrow";
    arrow.textContent = "→";
    row.append(arrow);
    row.append(valueSpan("pl-after", after, diff, before));
  } else if (status === "added") {
    row.append(valueSpan("pl-after", after, diff));
  } else if (status === "removed") {
    row.append(valueSpan("pl-before", before, diff));
  }
  return row;
}

function openDetails(kind: string, status: Status): HTMLDetailsElement {
  const details = document.createElement("details");
  details.open = true;
  details.className = `${kind} pl-${status}`;
  return details;
}

function valueSpan(className: string, value: FieldValue, diff: DiffV2, other: FieldValue = null): HTMLElement {
  const span = document.createElement("span");
  span.className = className;
  let label = formatValue(value, diff);
  // The path identifies the texture, not the sprite within it. Keep IDs as strings.
  if (isRefValue(value) && isRefValue(other) && value.ref.guid === other.ref.guid) {
    const { guid, fileId, type } = value.ref;
    if (
      guid !== null &&
      fileId !== other.ref.fileId &&
      (diff.resolved?.[guid] !== undefined || builtinName(guid, fileId) === null)
    ) {
      label += ` #${fileId}`;
    }
    if (type !== other.ref.type) label += ` (type ${type ?? "—"})`;
  }
  span.textContent = label;
  return span;
}

function formatValue(value: FieldValue, diff: DiffV2): string {
  if (value === null) return "—";
  if (!isRefValue(value)) return value;
  const { fileId, guid } = value.ref;
  if (guid === null) return fileId === "0" ? "None" : `#${fileId}`; // {fileID: 0} is Unity's null reference
  const path = diff.resolved?.[guid];
  if (path !== undefined) return path;
  const builtin = builtinName(guid, fileId);
  if (builtin !== null) return `${builtin} (built-in)`;
  return `guid:${guid}`; // unresolved external reference stays a raw guid
}
