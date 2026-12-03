#!/usr/bin/env zsh
set -e

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

export JAVA_HOME="${JAVA_HOME:-$HOME/jdk17/Contents/Home}"
export PATH="$JAVA_HOME/bin:$PATH"
JAVAC="$JAVA_HOME/bin/javac"
SDK="$HOME/Library/Android/sdk"
BUILD_TOOLS="$SDK/build-tools/36.0.0"
PLATFORM="$SDK/platforms/android-36/android.jar"
KEYSTORE="$HOME/.android/debug.keystore"

if [ ! -x "$JAVAC" ]; then
    echo "❌ javac not found at $JAVAC"
    exit 1
fi

if [ ! -f "$KEYSTORE" ]; then
    "$JAVA_HOME/bin/keytool" -genkey -v -keystore "$KEYSTORE" \
        -storepass android -alias androiddebugkey -keypass android \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=Android Debug,O=Android,C=US"
fi

OUT="/tmp/playbacklink-apk-build"
rm -rf "$OUT"
mkdir -p "$OUT/res_compiled" "$OUT/gen" "$OUT/classes" "$OUT/dex"

echo "🔧 Compiling Android resources..."
"$BUILD_TOOLS/aapt2" compile --dir "$DIR/res" -o "$OUT/res_compiled.zip"

echo "🔗 Linking base APK..."
"$BUILD_TOOLS/aapt2" link \
    -o "$OUT/unaligned.apk" \
    -I "$PLATFORM" \
    --manifest "$DIR/AndroidManifest.xml" \
    --java "$OUT/gen" \
    "$OUT/res_compiled.zip"

echo "☕ Compiling Java sources..."
JAVA_FILES=("${(@f)$(find "$OUT/gen" "$DIR/src" -name "*.java")}")
"$JAVAC" --release 11 \
    -classpath "$PLATFORM" \
    -d "$OUT/classes" \
    "${JAVA_FILES[@]}"

echo "📦 Converting bytecode to DEX..."
CLASS_FILES=("${(@f)$(find "$OUT/classes" -name "*.class")}")
"$BUILD_TOOLS/d8" \
    --lib "$PLATFORM" \
    --min-api 29 \
    --output "$OUT/dex" \
    "${CLASS_FILES[@]}"

cp "$OUT/dex/classes.dex" "$OUT/classes.dex"
(cd "$OUT" && zip -q -j "$OUT/unaligned.apk" "$OUT/classes.dex")

echo "📐 Aligning & signing APK..."
"$BUILD_TOOLS/zipalign" -f -p 4 "$OUT/unaligned.apk" "$OUT/aligned.apk"
"$BUILD_TOOLS/apksigner" sign \
    --ks "$KEYSTORE" \
    --ks-key-alias androiddebugkey \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$DIR/../PlaybackLink.apk" \
    "$OUT/aligned.apk"

"$BUILD_TOOLS/apksigner" verify --verbose "$DIR/../PlaybackLink.apk" | grep -E "Verifies|Verified"
echo "✨ Built PlaybackLink.apk ($(du -sh "$DIR/../PlaybackLink.apk" | awk '{print $1}'))"
