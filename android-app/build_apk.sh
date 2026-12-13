#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ANDROID_SDK="${ANDROID_SDK_ROOT:-/opt/android-sdk}"
BUILD_TOOLS="${ANDROID_BUILD_TOOLS:-$ANDROID_SDK/build-tools/35.0.0}"
PLATFORM_JAR="$ANDROID_SDK/platforms/android-35/android.jar"

BUILD_DIR="$SCRIPT_DIR/build"
ASSETS_WWW="$SCRIPT_DIR/assets/www"
KEYSTORE_DIR="${PULSEOBD_KEYSTORE_DIR:-$HOME/.pulseobd-android}"
KEYSTORE_FILE="$KEYSTORE_DIR/pulseobd-release.jks"
KEY_ALIAS="pulseobd"
KEY_PASS="${PULSEOBD_KEYSTORE_PASS:-PulseOBDTelemetry2026!}"
OUT_APK="${1:-$REPO_DIR/PulseOBD.apk}"

echo "=== [1/6] Staging web assets into android-app/assets/www/ ==="
rm -rf "$BUILD_DIR" "$ASSETS_WWW"
mkdir -p "$BUILD_DIR/res_flat" "$BUILD_DIR/gen" "$BUILD_DIR/classes" "$BUILD_DIR/dex" "$ASSETS_WWW"

cp "$REPO_DIR/PulseOBD_Studio.html" "$ASSETS_WWW/index.html"
cp "$REPO_DIR/manifest.json" "$ASSETS_WWW/manifest.json"
if [[ -d "$REPO_DIR/icons" ]]; then
  cp -r "$REPO_DIR/icons" "$ASSETS_WWW/icons"
fi
if [[ -d "$REPO_DIR/vehicle_history" ]]; then
  cp -r "$REPO_DIR/vehicle_history" "$ASSETS_WWW/vehicle_history"
fi

echo "=== [2/6] Compiling Android resources with aapt2 ==="
"$BUILD_TOOLS/aapt2" compile --dir "$SCRIPT_DIR/res" -o "$BUILD_DIR/res_flat/resources.zip"

"$BUILD_TOOLS/aapt2" link \
  -I "$PLATFORM_JAR" \
  --manifest "$SCRIPT_DIR/AndroidManifest.xml" \
  -A "$SCRIPT_DIR/assets" \
  --java "$BUILD_DIR/gen" \
  --auto-add-overlay \
  -o "$BUILD_DIR/unaligned.apk" \
  "$BUILD_DIR/res_flat/resources.zip"

echo "=== [3/6] Compiling Java sources (API 35, target Java 11 bytecode) ==="
JAVA_FILES=()
while IFS= read -r -d '' jf; do
  JAVA_FILES+=("$jf")
done < <(find "$SCRIPT_DIR/src" "$BUILD_DIR/gen" -name '*.java' -print0)

javac \
  --release 11 \
  -classpath "$PLATFORM_JAR" \
  -d "$BUILD_DIR/classes" \
  "${JAVA_FILES[@]}"

echo "=== [4/6] Dexing bytecode with d8 (min-api 26) ==="
CLASS_FILES=()
while IFS= read -r -d '' cf; do
  CLASS_FILES+=("$cf")
done < <(find "$BUILD_DIR/classes" -name '*.class' -print0)

"$BUILD_TOOLS/d8" \
  --release \
  --min-api 26 \
  --lib "$PLATFORM_JAR" \
  --output "$BUILD_DIR/dex" \
  "${CLASS_FILES[@]}"

echo "=== [5/6] Packaging classes.dex & zipalign ==="
python3 - "$BUILD_DIR/unaligned.apk" "$BUILD_DIR/dex/classes.dex" <<'PY'
import sys, zipfile
apk_path, dex_path = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(apk_path, 'a', compression=zipfile.ZIP_DEFLATED) as zf:
    zf.write(dex_path, 'classes.dex')
PY

"$BUILD_TOOLS/zipalign" -f -p 4 "$BUILD_DIR/unaligned.apk" "$BUILD_DIR/aligned.apk"

echo "=== [6/6] Signing & verifying PulseOBD.apk ==="
mkdir -p "$KEYSTORE_DIR"
if [[ ! -f "$KEYSTORE_FILE" ]]; then
  keytool -genkeypair \
    -v \
    -keystore "$KEYSTORE_FILE" \
    -storepass "$KEY_PASS" \
    -keypass "$KEY_PASS" \
    -alias "$KEY_ALIAS" \
    -keyalg RSA \
    -keysize 2048 \
    -validity 9125 \
    -dname "CN=PulseOBD Telemetry Studio, OU=Mobile, O=PulseOBD, L=Johannesburg, C=ZA" >/dev/null 2>&1
  echo "Generated persistent signing keystore at $KEYSTORE_FILE (outside git)"
fi

"$BUILD_TOOLS/apksigner" sign \
  --v1-signing-enabled true \
  --v2-signing-enabled true \
  --v3-signing-enabled true \
  --ks "$KEYSTORE_FILE" \
  --ks-key-alias "$KEY_ALIAS" \
  --ks-pass "pass:$KEY_PASS" \
  --key-pass "pass:$KEY_PASS" \
  --out "$OUT_APK" \
  "$BUILD_DIR/aligned.apk"

"$BUILD_TOOLS/apksigner" verify --verbose "$OUT_APK"
mkdir -p "$REPO_DIR/downloads"
cp "$OUT_APK" "$REPO_DIR/downloads/PulseOBD.apk"
rm -f "${OUT_APK}.idsig"
ls -lh "$OUT_APK" "$REPO_DIR/downloads/PulseOBD.apk"
echo "=== Built & verified native Android APK: $OUT_APK (and downloads/PulseOBD.apk) ==="
