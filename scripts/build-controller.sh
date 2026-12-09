#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RESOURCE_ROOT="$PROJECT_ROOT/ResourceAssets/MacModes"
SUPPORT="$PROJECT_ROOT/scripts/controller-runtime"
BUILD_PYTHON="${SIMS4_BUILD_PYTHON:-/Library/Frameworks/Python.framework/Versions/3.14/bin/python3.14}"
BUILD_DIR="$PROJECT_ROOT/.build/controller-build"
VENV="$BUILD_DIR/venv"
WHEELS="${SIMS4_BUILD_WHEELS:-$BUILD_DIR/wheels}"
OFFLINE="${SIMS4_BUILD_OFFLINE:-0}"
ALLOW_PS_SANDBOX="${SIMS4_BUILD_ALLOW_PS_SANDBOX:-0}"

# Only the build machine needs Python and Xcode Command Line Tools. The
# resulting controller contains CPython and never discovers a system Python.
"$BUILD_PYTHON" -I -c 'import platform,sys; assert sys.version_info[:3] == (3,14,6), "CPython 3.14.6 required"; assert sys.platform == "darwin" and platform.machine() == "arm64", "Native Apple Silicon macOS build required"'
command -v xcrun >/dev/null
mkdir -p "$BUILD_DIR"
if [[ -n "${SIMS4_BUILD_WHEELS:-}" && ! -d "$WHEELS" ]]; then
  echo "SIMS4_BUILD_WHEELS must name an existing wheel-cache directory." >&2
  exit 1
fi
if [[ "$OFFLINE" != 0 && "$OFFLINE" != 1 ]]; then
  echo "SIMS4_BUILD_OFFLINE must be 0 or 1." >&2
  exit 1
fi
if [[ "$ALLOW_PS_SANDBOX" != 0 && "$ALLOW_PS_SANDBOX" != 1 ]]; then
  echo "SIMS4_BUILD_ALLOW_PS_SANDBOX must be 0 or 1." >&2
  exit 1
fi
mkdir -p "$WHEELS"
"$BUILD_PYTHON" -I -m venv "$VENV"
if ! "$VENV/bin/python" -I -m pip install --no-index --find-links "$WHEELS" --require-hashes -r "$SUPPORT/requirements-build.lock"; then
  # An explicitly supplied cache is read-only. Missing wheels may be fetched
  # into the private build cache unless offline operation was requested.
  if [[ "$OFFLINE" == 1 ]]; then
    echo "Offline build requires every hash-pinned wheel in SIMS4_BUILD_WHEELS." >&2
    exit 1
  fi
  DOWNLOADS="$BUILD_DIR/wheels"
  mkdir -p "$DOWNLOADS"
  "$VENV/bin/python" -I -m pip download --only-binary=:all: --require-hashes --dest "$DOWNLOADS" -r "$SUPPORT/requirements-build.lock"
  "$VENV/bin/python" -I -m pip install --no-index --find-links "$DOWNLOADS" --require-hashes -r "$SUPPORT/requirements-build.lock"
fi

PYINSTALLER_CONFIG_DIR="$BUILD_DIR/pyinstaller-cache" \
  "$VENV/bin/python" -I -m PyInstaller --noconfirm --clean --onedir \
    --console --noupx --target-architecture arm64 --name sims4_modes \
    --distpath "$BUILD_DIR/dist" --workpath "$BUILD_DIR/work" \
    --specpath "$BUILD_DIR" "$RESOURCE_ROOT/scripts/sims4_modes.py"

CONTROLLER="$BUILD_DIR/dist/sims4_modes"
"$VENV/bin/python" -I "$SUPPORT/runtime_tools.py" finalize "$CONTROLLER" "$RESOURCE_ROOT"
"$VENV/bin/python" -I "$SUPPORT/runtime_tools.py" inspect "$CONTROLLER" "$BUILD_DIR/runtime-report.json"
if [[ "$ALLOW_PS_SANDBOX" == 1 ]]; then
  "$VENV/bin/python" -I "$SUPPORT/verify_controller.py" "$CONTROLLER" "$BUILD_DIR/relocation-report.json" --allow-ps-sandbox-denial
else
  "$VENV/bin/python" -I "$SUPPORT/verify_controller.py" "$CONTROLLER" "$BUILD_DIR/relocation-report.json"
fi

# Install only the completely built and verified runtime. Keep the previous
# bundle in ignored build output so a failed replacement can be rolled back.
"$VENV/bin/python" -I - "$CONTROLLER" "$RESOURCE_ROOT/controller" "$BUILD_DIR/previous-controller" <<'PY'
from pathlib import Path
import os
import shutil
import sys

source, destination, previous = map(Path, sys.argv[1:])
staged = destination.with_name('.controller-staged')
for path in (source, destination, previous, staged):
    if path.is_symlink():
        raise SystemExit('Controller build paths must not be symbolic links')
if staged.exists():
    shutil.rmtree(staged)
shutil.copytree(source, staged, symlinks=True)
if previous.exists():
    shutil.rmtree(previous)
if destination.exists():
    os.replace(destination, previous)
try:
    os.replace(staged, destination)
except BaseException:
    if previous.exists() and not destination.exists():
        os.replace(previous, destination)
    raise
PY
echo "$RESOURCE_ROOT/controller/sims4_modes"
