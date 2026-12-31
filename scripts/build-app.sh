#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SAYLESS_HOME="${SAYLESS_HOME:-$HOME/local-models/sayless-local}"
VENV_PY="$SAYLESS_HOME/Mac-Trial/.venv/bin/python"
DEST_DIR="$HOME/Applications"
DEST="$DEST_DIR/Sayless.app"
BUNDLE_ID="com.sayless.app"
OPEN=1
FORCE=0

for arg in "$@"; do
  case "$arg" in
    --no-open) OPEN=0 ;;
    --force) FORCE=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [[ ! -x "$VENV_PY" ]]; then
  echo "Missing Python virtualenv: $VENV_PY" >&2
  exit 1
fi

PY_INCLUDE="$("$VENV_PY" -c "import sysconfig; print(sysconfig.get_path('include'))")"
PY_LIBDIR="$("$VENV_PY" -c "import sysconfig; print(sysconfig.get_config_var('LIBDIR'))")"
PY_VER="$("$VENV_PY" -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')")"

STAMP="$(cat "$REPO_ROOT/macos/launcher.c" "$REPO_ROOT/macos/Info.plist" | shasum -a 256 | cut -c1-16)-$REPO_ROOT-$PY_LIBDIR"
if [[ $FORCE -eq 0 && -f "$DEST/Contents/Resources/build-stamp" && "$(cat "$DEST/Contents/Resources/build-stamp")" == "$STAMP" ]]; then
  echo "Sayless.app is up to date: $DEST"
else
  mkdir -p "$DEST_DIR"
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  APP="$TMP/Sayless.app"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  clang -O2 -Wall -mmacosx-version-min=14.0 \
    -DSAYLESS_DEFAULT_SRC="\"$REPO_ROOT/src\"" \
    -I"$PY_INCLUDE" -L"$PY_LIBDIR" -lpython"$PY_VER" -Wl,-rpath,"$PY_LIBDIR" \
    -o "$APP/Contents/MacOS/Sayless" "$REPO_ROOT/macos/launcher.c"
  cp "$REPO_ROOT/macos/Info.plist" "$APP/Contents/Info.plist"
  printf '%s\n' "$STAMP" > "$APP/Contents/Resources/build-stamp"
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  echo "Installed $DEST"
fi

if [[ $OPEN -eq 1 ]]; then
  open "$DEST"
fi
