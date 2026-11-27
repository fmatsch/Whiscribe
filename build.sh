#!/bin/zsh
# Baut Whiscribe.app inkl. whisper.cpp-Bibliotheken (aus Homebrew) in dist/.
# Voraussetzung: brew install whisper-cpp
set -euo pipefail
cd "$(dirname "$0")"

BREW=/opt/homebrew/opt
SCRATCH="$HOME/Library/Caches/Whiscribe/build"   # Build-Artefakte außerhalb des Projektordners
APP=dist/Whiscribe.app

swift build -c release --scratch-path "$SCRATCH"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$SCRATCH/release/Whiscribe" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# Bibliotheken einbetten
for lib in "$BREW/whisper.cpp/lib/libwhisper.1.dylib" \
           "$BREW/ggml/lib/libggml.0.dylib" \
           "$BREW/ggml/lib/libggml-base.0.dylib" \
           "$BREW/libomp/lib/libomp.dylib"; do
    cp -L "$lib" "$APP/Contents/Frameworks/"
done
# ggml lädt seine Backends (Metal, CPU, BLAS) zur Laufzeit aus dem Verzeichnis der ausführbaren Datei.
cp -L "$BREW"/ggml/libexec/*.so "$APP/Contents/MacOS/"
chmod -R u+w "$APP"

# Installationspfade auf @rpath umbiegen
fix() {
    local f=$1
    otool -L "$f" | tail -n +2 | awk '{print $1}' | while read -r dep; do
        case "$dep" in
            /opt/homebrew/*|@rpath/libggml*|@rpath/libwhisper*)
                install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f" 2>/dev/null ;;
        esac
    done
}
for f in "$APP"/Contents/Frameworks/*.dylib; do
    install_name_tool -id "@rpath/$(basename "$f")" "$f"
    fix "$f"
    install_name_tool -add_rpath "@loader_path" "$f" 2>/dev/null || true
done
for f in "$APP"/Contents/MacOS/*.so; do
    fix "$f"
    install_name_tool -add_rpath "@loader_path/../Frameworks" "$f" 2>/dev/null || true
done
fix "$APP/Contents/MacOS/Whiscribe"

# Ad-hoc signieren (innen nach außen)
for f in "$APP"/Contents/Frameworks/*.dylib "$APP"/Contents/MacOS/*.so; do
    codesign --force --sign - "$f"
done
codesign --force --sign - "$APP"

echo "Fertig: $PWD/$APP"
