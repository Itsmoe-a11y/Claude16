#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

REYNARD_IPA_URL="${REYNARD_IPA_URL:-https://github.com/minh-ton/reynard-browser/releases/download/0.23.3/Reynard-Jailbroken.ipa}"
REYNARD_IPA_CACHE="${REYNARD_IPA_CACHE:-build/cache/Reynard-0.23.3-Jailbroken.ipa}"

case "$REYNARD_IPA_CACHE" in
    /*) IPA_CACHE="$REYNARD_IPA_CACHE" ;;
    *) IPA_CACHE="$ROOT_DIR/$REYNARD_IPA_CACHE" ;;
esac

DIST_DIR="$ROOT_DIR/build/GeckoDist"
TMP_DIR="$(mktemp -d /tmp/claude16-gecko.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$(dirname "$IPA_CACHE")"

if [ ! -f "$IPA_CACHE" ] || ! unzip -tqq "$IPA_CACHE" >/dev/null 2>&1; then
    echo "==> Downloading Reynard 0.23.3 (FIREFOX_161_0_RELEASE --disable-jemalloc)..."
    rm -f "${IPA_CACHE}.tmp"
    curl -fL --retry 3 --retry-delay 2 -o "${IPA_CACHE}.tmp" "$REYNARD_IPA_URL"
    if ! unzip -tqq "${IPA_CACHE}.tmp" >/dev/null 2>&1; then
        rm -f "${IPA_CACHE}.tmp"
        echo "FATAL: Downloaded archive failed zip integrity check: $REYNARD_IPA_URL" >&2
        exit 1
    fi
    mv "${IPA_CACHE}.tmp" "$IPA_CACHE"
else
    echo "==> Using cached Reynard IPA: $IPA_CACHE"
fi

echo "==> Extracting Gecko engine binaries and runtime assets..."
unzip -q "$IPA_CACHE" -d "$TMP_DIR"

REYNARD_APP="$TMP_DIR/Payload/Reynard.app"
if [ ! -d "$REYNARD_APP" ]; then
    REYNARD_APP="$(find "$TMP_DIR/Payload" -maxdepth 1 -name "*.app" -type d | head -n 1 || true)"
fi
if [ -z "$REYNARD_APP" ] || [ ! -d "$REYNARD_APP/Frameworks" ]; then
    echo "FATAL: Frameworks directory not found inside $IPA_CACHE" >&2
    exit 1
fi

FRAMEWORKS_DIR="$REYNARD_APP/Frameworks"
RUNTIME_SRC="$FRAMEWORKS_DIR/GeckoView.framework/Frameworks"

if [ ! -s "$FRAMEWORKS_DIR/XUL" ]; then
    echo "FATAL: $FRAMEWORKS_DIR/XUL missing or empty inside $IPA_CACHE" >&2
    exit 1
fi
if [ ! -d "$RUNTIME_SRC" ]; then
    echo "FATAL: Gecko runtime directory missing: $RUNTIME_SRC" >&2
    exit 1
fi

rm -rf "$DIST_DIR/bin" "$DIST_DIR/runtime"
mkdir -p "$DIST_DIR/bin" "$DIST_DIR/runtime"

python3 - "$FRAMEWORKS_DIR" "$RUNTIME_SRC" "$DIST_DIR" <<'PYEOF'
import os
import shutil
import sys

frameworks_dir, runtime_src, dist_dir = sys.argv[1:4]
bin_dir = os.path.join(dist_dir, "bin")
runtime_dir = os.path.join(dist_dir, "runtime")

def should_skip_name(name: str) -> bool:
    if name.startswith("libswift") and name.endswith(".dylib"):
        return True
    if name in {
        "_CodeSignature",
        "CodeResources",
        ".lldbinit",
        ".mkdir.done",
        ".purgecaches",
        "certutil",
        "pk12util",
        "pingsender",
        "plugin-container",
        "xpcshell",
        "dependentlibs.list.gtest",
    }:
        return True
    if name.endswith(".dSYM") or name.startswith("Test"):
        return True
    return False

shutil.copy2(os.path.join(frameworks_dir, "XUL"), os.path.join(bin_dir, "XUL"))
os.chmod(os.path.join(bin_dir, "XUL"), 0o755)

for entry in sorted(os.listdir(frameworks_dir)):
    if not entry.endswith(".dylib") or should_skip_name(entry):
        continue
    src = os.path.join(frameworks_dir, entry)
    if os.path.isfile(src):
        dst = os.path.join(bin_dir, entry)
        shutil.copy2(src, dst)
        os.chmod(dst, 0o755)

for root, dirs, files in os.walk(runtime_src):
    dirs[:] = [d for d in sorted(dirs) if not should_skip_name(d)]
    rel_root = os.path.relpath(root, runtime_src)
    dst_root = runtime_dir if rel_root == "." else os.path.join(runtime_dir, rel_root)
    os.makedirs(dst_root, exist_ok=True)
    for fname in sorted(files):
        if should_skip_name(fname):
            continue
        src = os.path.join(root, fname)
        dst = os.path.join(dst_root, fname)
        if os.path.islink(src):
            os.symlink(os.readlink(src), dst)
        else:
            shutil.copy2(src, dst)
PYEOF

if command -v otool >/dev/null 2>&1; then
    XUL_ID="$(otool -D "$DIST_DIR/bin/XUL" | awk 'NR==2 {print $1}')"
    echo "==> XUL install_name: ${XUL_ID:-<none>}"
    if [ "$XUL_ID" != "@rpath/XUL" ] && command -v install_name_tool >/dev/null 2>&1; then
        echo "==> Setting XUL install_name to @rpath/XUL..."
        install_name_tool -id "@rpath/XUL" "$DIST_DIR/bin/XUL"
    fi
fi

if [ ! -s "$DIST_DIR/bin/XUL" ]; then
    echo "FATAL: $DIST_DIR/bin/XUL missing or empty after extraction" >&2
    exit 1
fi
if [ ! -s "$DIST_DIR/runtime/dependentlibs.list" ]; then
    echo "FATAL: $DIST_DIR/runtime/dependentlibs.list missing or empty after extraction" >&2
    exit 1
fi
if [ ! -s "$DIST_DIR/runtime/omni.ja" ] && [ ! -s "$DIST_DIR/runtime/greprefs.js" ]; then
    echo "FATAL: Neither omni.ja nor greprefs.js found in $DIST_DIR/runtime!" >&2
    exit 1
fi

echo "==> Prepared GeckoDist binaries:"
ls -lh "$DIST_DIR/bin"
echo "==> Prepared GeckoDist runtime assets:"
ls -lh "$DIST_DIR/runtime"
du -sh "$DIST_DIR/bin" "$DIST_DIR/runtime"
