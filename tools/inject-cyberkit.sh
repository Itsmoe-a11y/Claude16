#!/usr/bin/env bash
set -euo pipefail

# Injects CyberKit (Safari 18 / 7619.1.26.31) frameworks from MobileMiniBrowser16 into Claude.app
# and rewrites Mach-O load commands + merges TrollStore/WebKit entitlements cleanly.

APP_PATH="${1:?Usage: inject-cyberkit.sh <path/to/Claude.app> <path/to/CyberKit.tipa>}"
CYBERKIT_TIPA="${2:?Usage: inject-cyberkit.sh <path/to/Claude.app> <path/to/CyberKit.tipa>}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CYBERKIT_ENTS="$ROOT_DIR/Resources/cyberkit_entitlements.plist"

if [ ! -d "$APP_PATH" ]; then
    echo "FATAL: Target app not found: $APP_PATH" >&2
    exit 1
fi
if [ ! -f "$CYBERKIT_TIPA" ]; then
    echo "FATAL: CyberKit package not found: $CYBERKIT_TIPA" >&2
    exit 1
fi

TMP_DIR=$(mktemp -d /tmp/cyberkit-inject.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Extracting CyberKit frameworks from $CYBERKIT_TIPA..."
unzip -q "$CYBERKIT_TIPA" -d "$TMP_DIR"

SRC_APP=$(find "$TMP_DIR/Payload" -maxdepth 1 -name "*.app" -type d | head -n 1)
if [ -z "$SRC_APP" ] || [ ! -d "$SRC_APP/Frameworks" ]; then
    echo "FATAL: CyberKit Frameworks directory missing in $CYBERKIT_TIPA" >&2
    exit 1
fi

RPATH_DIR="$APP_PATH/Frameworks"
mkdir -p "$RPATH_DIR"

echo "==> Copying CyberKit frameworks into $RPATH_DIR..."
rm -rf "$SRC_APP/Frameworks/MobileMiniBrowser.framework"
cp -R "$SRC_APP/Frameworks/"* "$RPATH_DIR/"

ls -la "$RPATH_DIR"

# Rewrite load commands across Claude and every embedded CyberKit binary/framework/XPC.
python3 - "$APP_PATH" "$CYBERKIT_ENTS" <<'PYEOF'
import os, plistlib, subprocess, sys, tempfile

app_path = os.path.abspath(sys.argv[1])
cyberkit_ents_path = os.path.abspath(sys.argv[2])
rpath_dir = os.path.join(app_path, "Frameworks")
main_exec = os.path.join(app_path, os.path.splitext(os.path.basename(app_path))[0])

with open(cyberkit_ents_path, "rb") as f:
    cyberkit_ents = plistlib.load(f)

mappings = [
    ("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", "@rpath/JavaScriptCore.framework/JavaScriptCore"),
    ("/System/Library/PrivateFrameworks/WebCore.framework/WebCore", "@rpath/WebCore.framework/WebCore"),
    ("/System/Library/PrivateFrameworks/WebKitLegacy.framework/WebKitLegacy", "@rpath/WebKitLegacy.framework/WebKitLegacy"),
    ("/System/Library/Frameworks/WebKit.framework/WebKit", "@rpath/WebKit.framework/WebKit"),
    ("/System/Library/PrivateFrameworks/WebCore.framework/Frameworks/libwebrtc.dylib", "@rpath/WebCore.framework/Frameworks/libwebrtc.dylib"),
    ("/System/Library/PrivateFrameworks/WebCore.framework/Frameworks/libANGLE-shared.dylib", "@rpath/WebCore.framework/Frameworks/libANGLE-shared.dylib"),
    ("/System/Library/PrivateFrameworks/WebGPU.framework/WebGPU", "@rpath/WebGPU.framework/WebGPU"),
    ("/System/Library/Frameworks/WebKit.framework/Frameworks/libWebKitSwift.dylib", "@rpath/WebKit.framework/Frameworks/libWebKitSwift.dylib"),
    ("/usr/lib/swift/libswiftWebKit.dylib", "@rpath/libswiftWebKit.dylib"),
    ("/usr/lib/libicucore.A.dylib", "@rpath/libunicode.dylib"),
]

# Update LC_ID_DYLIB for embedded CyberKit libraries where present
for _, rel_path in mappings:
    real_path = rel_path.replace("@rpath", rpath_dir, 1)
    if os.path.isfile(real_path):
        subprocess.run(["install_name_tool", "-id", rel_path, real_path], check=True)

def resolve_bundle_exec(bundle_path):
    name = os.path.splitext(os.path.basename(bundle_path))[0]
    candidate = os.path.join(bundle_path, name)
    return candidate if os.path.isfile(candidate) else None

# Collect all Mach-O binaries inside the app (deep binaries first, main exec last)
targets = []
for root, dirs, files in os.walk(rpath_dir):
    for fn in files:
        fp = os.path.join(root, fn)
        if os.path.islink(fp) or not os.path.isfile(fp):
            continue
        out = subprocess.run(["file", "-b", fp], capture_output=True, text=True).stdout
        if "Mach-O" in out:
            targets.append(fp)

targets.append(main_exec)
# Deduplicate preserving order
seen = set()
unique_targets = []
for t in targets:
    rt = os.path.realpath(t)
    if rt not in seen:
        seen.add(rt)
        unique_targets.append(t)

print(f"Patching {len(unique_targets)} Mach-O binaries...")

# Ensure main executable has @executable_path/Frameworks rpath
otool_main = subprocess.run(["otool", "-l", main_exec], capture_output=True, text=True, check=True).stdout
if "@executable_path/Frameworks" not in otool_main:
    subprocess.run(["install_name_tool", "-add_rpath", "@executable_path/Frameworks", main_exec], check=True)

for idx, bin_path in enumerate(unique_targets, 1):
    deps = subprocess.run(["otool", "-L", bin_path], capture_output=True, text=True, check=True).stdout
    for sys_path, rel_path in mappings:
        if sys_path in deps:
            print(f"[{idx}/{len(unique_targets)}] {os.path.relpath(bin_path, app_path)}: {sys_path} -> {rel_path}")
            subprocess.run(["install_name_tool", "-change", sys_path, rel_path, bin_path], check=True)

    # Read existing entitlements if any, merge CyberKit entitlements on top while preserving app ID / keychain / XPC keys
    existing = {}
    ent_proc = subprocess.run(["ldid", "-e", bin_path], capture_output=True)
    raw_ent = ent_proc.stdout.strip()
    if raw_ent.startswith(b"<?xml") or raw_ent.startswith(b"<!DOCTYPE") or raw_ent.startswith(b"<plist"):
        try:
            existing = plistlib.loads(raw_ent)
        except Exception:
            existing = {}

    merged = dict(cyberkit_ents)
    for k, v in existing.items():
        if isinstance(v, list) and isinstance(merged.get(k), list):
            combined = list(merged[k])
            for item in v:
                if item not in combined:
                    combined.append(item)
            merged[k] = combined
        else:
            merged[k] = v

    with tempfile.NamedTemporaryFile("wb", suffix=".plist", delete=False) as tf:
        plistlib.dump(merged, tf)
        ent_tmp = tf.name
    try:
        subprocess.run(["ldid", f"-S{ent_tmp}", bin_path], check=True)
    finally:
        os.unlink(ent_tmp)

print("==> Final otool -L on main executable:")
subprocess.run(["otool", "-L", main_exec], check=True)

# Verify no /System/Library/Frameworks/WebKit or JavaScriptCore links remain on main executable
final_deps = subprocess.run(["otool", "-L", main_exec], capture_output=True, text=True, check=True).stdout
for forbidden in [
    "/System/Library/Frameworks/WebKit.framework/WebKit",
    "/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore",
    "/usr/lib/swift/libswiftWebKit.dylib",
]:
    if forbidden in final_deps:
        raise SystemExit(f"FATAL: Leftover system reference {forbidden} in {main_exec}")

assert "@rpath/WebKit.framework/WebKit" in final_deps, "FATAL: @rpath/WebKit.framework/WebKit missing in main binary"
print("==> CyberKit injection & verification succeeded!")
PYEOF
