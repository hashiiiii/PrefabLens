# DotNetTests~

This project compiles the Unity Editor package and runs its Editor tests with the .NET SDK, without installing Unity.  
The `~` in the folder name keeps Unity from importing it when the package is installed through UPM.

The package project targets `netstandard2.1` with C# 9, matching Unity 2022.3.  
It compiles `../Editor/*.cs` against hand-written Unity API stubs.  
The test project links `../Tests/Editor/*.cs` and runs them with NUnit; tests that exercise CLI discovery and installation use real native CLI binaries.

From the repository root, build both CLI test binaries and run the tests:

```sh
zig build test-installation-binaries -Doptimize=ReleaseSafe
PREFABLENS_TEST_BIN_DIR="$PWD/zig-out/bin" \
PREFABLENS_TEST_ALT_BIN_DIR="$PWD/zig-out/test-alternate-bin" \
  dotnet test editor/DotNetTests~/Tests
```

The .NET run checks compilation against the declared Unity API signatures and exercises the Editor code and CLI integration.  
It does not verify behavior inside Unity.  

## Run EditMode tests in Unity

`editor/` is a package, not a Unity project. To test this checkout in Unity 2022.3 or later:

1. Open a test project with the Unity Test Framework installed. In **Window > Package Manager**, choose **+ > Add package from disk** and select `editor/package.json` from this repository.
2. In the project's `Packages/manifest.json`, add `com.hashiiiii.prefablens` to the top-level [`testables`](https://docs.unity3d.com/2022.3/Documentation/Manual/cus-tests.html) array. If the array is missing, add `"testables": ["com.hashiiiii.prefablens"]` alongside `dependencies`.
3. Close the project. The environment variables in the `dotnet test` command apply only to that process. Launch Unity with both variables so the EditMode tests can find the two native CLI binaries.

   From the repository root, after building the binaries above, run:

   ```sh
   PREFABLENS_TEST_BIN_DIR="$PWD/zig-out/bin" \
   PREFABLENS_TEST_ALT_BIN_DIR="$PWD/zig-out/test-alternate-bin" \
     "/path/to/Unity" -projectPath "/path/to/test-project"
   ```

   Replace the two paths with the Unity Editor executable and your test project directory.

4. Open **Window > General > Test Runner**, select **EditMode**, and run `PrefabLens.Editor.Tests`. Open **Window > PrefabLens** to check the window.
