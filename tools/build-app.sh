#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

OUTPUT_DIR="${1:-$ROOT_DIR/dist}"
case "$OUTPUT_DIR" in
    /*) ;;
    *) OUTPUT_DIR="$ROOT_DIR/$OUTPUT_DIR" ;;
esac

BUILD_DIR="$(mktemp -d /tmp/claude16-build.XXXXXX)"
trap 'rm -rf "$BUILD_DIR"' EXIT

echo "==> Building Claude (iOS 16.0+ Gecko) in $BUILD_DIR..."

cd "$ROOT_DIR"

for tool in xcodegen xcodebuild xcrun zip unzip ldid; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "FATAL: Required build tool '$tool' not found in PATH!" >&2
        exit 1
    fi
done

if [ ! -s "$ROOT_DIR/build/GeckoDist/bin/XUL" ] || [ ! -s "$ROOT_DIR/build/GeckoDist/runtime/dependentlibs.list" ]; then
    echo "==> GeckoDist missing; running tools/prepare-gecko.sh..."
    "$ROOT_DIR/tools/prepare-gecko.sh"
fi

if [ -f "$ROOT_DIR/tools/generate_icons.py" ]; then
    echo "==> Generating AppIcon set..."
    python3 "$ROOT_DIR/tools/generate_icons.py" || true
fi

echo "==> Generating Xcode project with xcodegen..."
xcodegen generate

echo "==> Probing iPhoneOS SDK for private entitlements/persona/ptrace symbols..."
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
STUB_DIR="$BUILD_DIR/sdk-stubs"
mkdir -p "$STUB_DIR"

GECKO_EXTRA_LDFLAGS=""
JIT_EXTRA_LDFLAGS=""

eval "$(python3 - "$SDK_PATH" "$STUB_DIR" <<'PYEOF'
import os
import re
import shlex
import subprocess
import sys

sdk_path, stub_dir = sys.argv[1:3]

def read_tbds(paths):
    chunks = []
    for p in paths:
        if os.path.isfile(p):
            with open(p, "r", encoding="utf-8", errors="ignore") as f:
                chunks.append(f.read())
    return "\n".join(chunks)

sec_tbd = read_tbds([
    os.path.join(sdk_path, "System/Library/Frameworks/Security.framework/Security.tbd"),
])
sys_tbd_paths = [os.path.join(sdk_path, "usr/lib/libSystem.tbd")]
sys_sub = os.path.join(sdk_path, "usr/lib/system")
if os.path.isdir(sys_sub):
    for fn in os.listdir(sys_sub):
        if fn.endswith(".tbd"):
            sys_tbd_paths.append(os.path.join(sys_sub, fn))
sys_tbd = read_tbds(sys_tbd_paths)

def missing_symbols(tbd_blob, symbols):
    missing = []
    for sym in symbols:
        if not re.search(rf"(?<![A-Za-z0-9_])_?{re.escape(sym)}(?![A-Za-z0-9_])", tbd_blob):
            missing.append(sym)
    return missing

sec_needed = missing_symbols(sec_tbd, [
    "SecTaskCreateFromSelf",
    "SecTaskCopyValueForEntitlement",
])
sys_utils_needed = missing_symbols(sys_tbd, [
    "memorystatus_control",
    "posix_spawnattr_set_persona_np",
    "posix_spawnattr_set_persona_uid_np",
    "posix_spawnattr_set_persona_gid_np",
])
sys_jit_needed = missing_symbols(sys_tbd, [
    "csops",
    "ptrace",
])

def write_tbd(path, install_name, syms):
    sym_list = ", ".join(f"_{s}" for s in syms)
    with open(path, "w", encoding="utf-8") as f:
        f.write(
            "--- !tapi-tbd\n"
            "tbd-version:     4\n"
            "targets:         [ arm64-ios ]\n"
            f"install-name:    '{install_name}'\n"
            "exports:\n"
            "  - targets:         [ arm64-ios ]\n"
            f"    symbols:         [ {sym_list} ]\n"
            "...\n"
        )

gecko_flags = []
all_sys_needed = sorted(set(sys_utils_needed + sys_jit_needed))
if all_sys_needed:
    sys_stub_path = os.path.join(stub_dir, "PrivateSystem.tbd")
    write_tbd(sys_stub_path, "/usr/lib/libSystem.B.dylib", all_sys_needed)

if sec_needed or sys_utils_needed:
    probe_c = os.path.join(stub_dir, "probe_gecko.c")
    probe_so = os.path.join(stub_dir, "probe_gecko.dylib")
    decls = []
    calls = []
    for s in sec_needed + sys_utils_needed:
        decls.append(f"extern void *{s}(void);")
        calls.append(f"  (void){s}();")
    with open(probe_c, "w", encoding="utf-8") as f:
        f.write("\n".join(decls) + "\nvoid _probe(void) {\n" + "\n".join(calls) + "\n}\n")

    stub_inputs = []
    if sec_needed:
        sec_stub_path = os.path.join(stub_dir, "PrivateSecurity.tbd")
        write_tbd(sec_stub_path, "/System/Library/Frameworks/Security.framework/Security", sec_needed)
        stub_inputs.append(sec_stub_path)
    if sys_utils_needed:
        stub_inputs.append(os.path.join(stub_dir, "PrivateSystem.tbd"))

    cmd = [
        "xcrun", "--sdk", "iphoneos", "clang",
        "-arch", "arm64", "-miphoneos-version-min=16.0",
        "-shared", probe_c, "-framework", "Security",
        *stub_inputs, "-o", probe_so,
    ]
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if res.returncode == 0:
        gecko_flags.extend(stub_inputs)
    else:
        for s in sec_needed + sys_utils_needed:
            gecko_flags.append(f"-Wl,-U,_{s}")

jit_flags = []
if sys_jit_needed:
    probe_jit_c = os.path.join(stub_dir, "probe_jit.c")
    probe_jit_bin = os.path.join(stub_dir, "probe_jit")
    decls = [f"extern void *{s}(void);" for s in sys_jit_needed]
    calls = [f"  if ((void *)0) (void){s}();" for s in sys_jit_needed]
    with open(probe_jit_c, "w", encoding="utf-8") as f:
        f.write("\n".join(decls) + "\nint main(void) {\n" + "\n".join(calls) + "\n  return 0;\n}\n")
    sys_stub_path = os.path.join(stub_dir, "PrivateSystem.tbd")
    cmd = [
        "xcrun", "--sdk", "iphoneos", "clang",
        "-arch", "arm64", "-miphoneos-version-min=16.0",
        probe_jit_c, sys_stub_path, "-o", probe_jit_bin,
    ]
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if res.returncode == 0:
        jit_flags.append(sys_stub_path)
    else:
        for s in sys_jit_needed:
            jit_flags.append(f"-Wl,-U,_{s}")

print(f"GECKO_EXTRA_LDFLAGS={shlex.quote(' '.join(gecko_flags))}")
print(f"JIT_EXTRA_LDFLAGS={shlex.quote(' '.join(jit_flags))}")
PYEOF
)"

echo "==> GECKO_EXTRA_LDFLAGS: ${GECKO_EXTRA_LDFLAGS:-<none>}"
echo "==> JIT_EXTRA_LDFLAGS: ${JIT_EXTRA_LDFLAGS:-<none>}"

RELEASE_DIR="$ROOT_DIR/build/Release-iphoneos"
rm -rf "$RELEASE_DIR"

echo "==> Compiling Release iphoneos (arm64) with xcodebuild..."
xcodebuild build \
    -project Claude.xcodeproj \
    -scheme Claude \
    -configuration Release \
    -sdk iphoneos \
    ARCHS=arm64 \
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    AD_HOC_CODE_SIGNING_ALLOWED=YES \
    CONFIGURATION_BUILD_DIR="$RELEASE_DIR" \
    GECKO_EXTRA_LDFLAGS="$GECKO_EXTRA_LDFLAGS"

APP_PATH="$RELEASE_DIR/Claude.app"
if [ ! -d "$APP_PATH" ]; then
    APP_PATH="$(find "$RELEASE_DIR" -maxdepth 2 -name "Claude.app" -type d | head -n 1 || true)"
fi
if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
    echo "FATAL: Built Claude.app not found under $RELEASE_DIR!" >&2
    exit 1
fi

echo "==> Staging IPA Payload..."
STAGE_DIR="$BUILD_DIR/Payload"
STAGE_APP="$STAGE_DIR/Claude.app"
mkdir -p "$STAGE_DIR"
cp -R "$APP_PATH" "$STAGE_APP"

if [ ! -f "$STAGE_APP/Frameworks/GeckoView.framework/GeckoView" ]; then
    echo "FATAL: Embedded GeckoView.framework/GeckoView missing from $STAGE_APP!" >&2
    exit 1
fi
if [ ! -f "$STAGE_APP/PlugIns/Reynard Helper.appex/Reynard Helper" ]; then
    echo "FATAL: Embedded PlugIns/Reynard Helper.appex/Reynard Helper missing from $STAGE_APP!" >&2
    exit 1
fi

echo "==> Cleaning stale signatures and stripping Swift backport dylibs..."
find "$STAGE_APP" -name "_CodeSignature" -type d -prune -exec rm -rf {} +
find "$STAGE_APP" -name "CodeResources" -type f -delete
rm -f "$STAGE_APP/embedded.mobileprovision"
rm -f "$STAGE_APP/Frameworks"/libswift*.dylib
rm -f "$STAGE_APP/PlugIns/Reynard Helper.appex/Frameworks"/libswift*.dylib 2>/dev/null || true

echo "==> Embedding Gecko engine binaries and runtime assets..."
mkdir -p "$STAGE_APP/Frameworks"
cp -f "$ROOT_DIR/build/GeckoDist/bin/XUL" "$STAGE_APP/Frameworks/XUL"
for dylib in "$ROOT_DIR/build/GeckoDist/bin/"*.dylib; do
    [ -e "$dylib" ] || continue
    base="$(basename "$dylib")"
    case "$base" in
        libswift*) continue ;;
    esac
    cp -f "$dylib" "$STAGE_APP/Frameworks/$base"
done

RUNTIME_DEST="$STAGE_APP/Frameworks/GeckoView.framework/Frameworks"
mkdir -p "$RUNTIME_DEST"
cp -R "$ROOT_DIR/build/GeckoDist/runtime/." "$RUNTIME_DEST/"
find "$RUNTIME_DEST" -name "libswift*.dylib" -delete
find "$RUNTIME_DEST" -name "_CodeSignature" -type d -prune -exec rm -rf {} +

echo "==> Packaging ClaudeCookieExtension.xpi..."
rm -f "$STAGE_APP/ClaudeCookieExtension.xpi"
(cd "$ROOT_DIR/Resources/ClaudeCookieExtension" && /usr/bin/zip -q -r -X "$STAGE_APP/ClaudeCookieExtension.xpi" .)

echo "==> Compiling jb_ptrace_jit helper..."
# shellcheck disable=SC2086
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=16.0 -Os \
    "$ROOT_DIR/Vendor/GeckoJIT/ptrace_jit.c" \
    $JIT_EXTRA_LDFLAGS \
    -o "$STAGE_APP/jb_ptrace_jit"
chmod 0755 "$STAGE_APP/jb_ptrace_jit"

echo "==> Signing binaries and extensions (Apple codesign on prebuilt XUL/dylibs, ldid on app/helper/JIT)..."
ldid -S"$ROOT_DIR/Resources/ptrace_jit_entitlements.plist" "$STAGE_APP/jb_ptrace_jit"

chmod 0755 "$STAGE_APP/Frameworks/XUL"
/usr/bin/codesign --force --sign - --preserve-metadata=identifier,entitlements "$STAGE_APP/Frameworks/XUL"

for dylib in "$STAGE_APP/Frameworks/"*.dylib; do
    [ -e "$dylib" ] || continue
    chmod 0755 "$dylib"
    /usr/bin/codesign --force --sign - --preserve-metadata=identifier,entitlements "$dylib"
done

while IFS= read -r -d '' rt_dylib; do
    chmod 0755 "$rt_dylib"
    /usr/bin/codesign --force --sign - --preserve-metadata=identifier,entitlements "$rt_dylib"
done < <(find "$RUNTIME_DEST" -type f -name "*.dylib" -print0)

chmod 0755 "$STAGE_APP/Frameworks/GeckoView.framework/GeckoView"
ldid -S "$STAGE_APP/Frameworks/GeckoView.framework/GeckoView"

chmod 0755 "$STAGE_APP/PlugIns/Reynard Helper.appex/Reynard Helper"
ldid -S"$ROOT_DIR/Resources/gecko_helper_entitlements.plist" \
    "$STAGE_APP/PlugIns/Reynard Helper.appex/Reynard Helper"

chmod 0755 "$STAGE_APP/Claude"
ldid -S"$ROOT_DIR/Resources/gecko_app_entitlements.plist" "$STAGE_APP/Claude"

mkdir -p "$OUTPUT_DIR"
rm -f "$OUTPUT_DIR/Claude16.ipa" "$OUTPUT_DIR/Claude16.tipa"

echo "==> Packaging .ipa and .tipa..."
cd "$BUILD_DIR"
zip -q -r9 -y "$OUTPUT_DIR/Claude16.ipa" Payload
cp "$OUTPUT_DIR/Claude16.ipa" "$OUTPUT_DIR/Claude16.tipa"

echo "==> Packaging complete:"
ls -lh "$OUTPUT_DIR/Claude16.ipa" "$OUTPUT_DIR/Claude16.tipa"
echo "==> Build successful!"
