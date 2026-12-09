# Frozen Mac controller build

Run `scripts/build-controller.sh` on Apple Silicon macOS with the python.org
CPython 3.14.6 framework distribution and Xcode Command Line Tools installed.
`SIMS4_BUILD_PYTHON` can select that interpreter at a different location.

The build pins every dependency version and wheel SHA-256 in
`requirements-build.lock`. `upstream-wheels.json` records their original URLs.
The resulting `ResourceAssets/MacModes/controller` includes its Python runtime,
dependency notices and source provenance. The end user's Mac does not need
Python or the developer tools.

For an offline build, point `SIMS4_BUILD_WHEELS` at an existing directory holding
the pinned wheels and set `SIMS4_BUILD_OFFLINE=1`. The supplied cache is only read.
Without offline mode, missing dependencies are downloaded into the ignored
`.build/controller-build/wheels` directory. Wheels are not source-release files.

Before replacing the bundled controller, the script verifies every native
runtime's architecture, macOS minimum version, signatures and dependencies. It
then relocates the controller to a temporary path containing spaces and runs
read-only commands against synthetic fixtures with Python and developer tools
absent from `PATH`. This checks that bundled runtime and sibling resources are
used and that status creates no state. No installed game is read or changed by
these checks.

A restricted build host may deny `/bin/ps` process enumeration. The default
build treats this as a failed verification. `SIMS4_BUILD_ALLOW_PS_SANDBOX=1`
allows only that exact structured permission error to skip the successful-status
assertions. Help, relocated profile lookup, error protocol and unchanged fixture
checks still run. The report records `relocation_status: SKIP`, and successful
status must then be verified through the native app before release. This flag
does not change the controller's process checks or permit mode operations.

Reports and the previous controller are retained in `.build/controller-build`.
Runtime execution is verified on the build OS; the minimum deployment target
alone does not establish testing on earlier macOS versions. Signed binary
hashes can vary with the host and signing toolchain.
