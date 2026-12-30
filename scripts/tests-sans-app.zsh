#!/bin/zsh
# Compile et lance tous les tests sans ouvrir FineTune ni toucher aux vrais réglages.
# Les tests lancés depuis Xcode ouvrent l'app avec les réglages réels : ce script les exécute
# dans une copie jetable, avec un autre identifiant et un dossier utilisateur vide.
# Usage : ./scripts/tests-sans-app.zsh
set -u
cd "${0:A:h}/.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
X=$DEVELOPER_DIR
B=$PWD/build/DerivedData/Build/Products/Debug
T=$(mktemp -d)
mkdir "$T/home"

echo "Compilation des tests…"
if ! xcodebuild build-for-testing -project FineTune.xcodeproj -scheme FineTune \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO > "$T/build.log" 2>&1; then
  grep 'swift:.*error:' "$T/build.log" | sort -u
  echo "Échec de la compilation. Journal : $T/build.log" >&2
  exit 1
fi

# L'app hôte crée d'habitude NSApplication : certains tests en ont besoin.
print '#import <AppKit/AppKit.h>\n__attribute__((constructor)) static void i(void){[NSApplication sharedApplication];}' > "$T/nsapp.m"
xcrun clang -arch arm64 -arch arm64e -dynamiclib -framework AppKit "$T/nsapp.m" -o "$T/nsapp.dylib" || exit 1

ditto "$B/FineTune.app" "$T/Host.app"
A=$T/Host.app/Contents
cp "$X/usr/bin/xctest" "$A/MacOS/FineTune"
plutil -replace CFBundleIdentifier -string local.finetune.testhost "$A/Info.plist"
codesign -f -s - "$T/Host.app" 2>/dev/null || exit 1

echo "Tests en cours…"
CFFIXED_USER_HOME=$T/home DYLD_INSERT_LIBRARIES=$T/nsapp.dylib \
DYLD_FRAMEWORK_PATH=$A/Frameworks:$B:$B/PackageFrameworks:$X/Platforms/MacOSX.platform/Developer/Library/Frameworks:$X/../SharedFrameworks \
DYLD_LIBRARY_PATH=$A/MacOS:$X/Platforms/MacOSX.platform/Developer/usr/lib \
"$A/MacOS/FineTune" "$A/PlugIns/FineTuneTests.xctest" > "$T/tests.log" 2>&1
CODE=$?

grep -E 'recorded an issue|Fatal error|✔ Test run|✘ Test run' "$T/tests.log"
if (( CODE != 0 )) || ! grep -q '✔ Test run' "$T/tests.log"; then
  echo "Des tests ont échoué. Journal : $T/tests.log" >&2
  exit 1
fi
rm -rf "$T"
