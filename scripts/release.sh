#!/bin/zsh
# Construit l'app, la signe avec un certificat Developer ID, l'emballe dans un .dmg signé et écrit le
# flux de mises à jour (appcast.xml) que l'app installée consulte.
#
#   SIGN_IDENTITY="Developer ID Application: Nom (ÉQUIPE)" VERSION=1.2.0 scripts/release.sh
#
# Facultatif :
#   NOTARY_PROFILE       profil créé par `xcrun notarytool store-credentials` (poste de travail)
#   APPLE_ID, APPLE_APP_PASSWORD, APPLE_TEAM_ID   notarisation sans trousseau (GitHub Actions)
#   SPARKLE_PRIVATE_KEY  clé de signature des mises à jour ; sinon lue dans le trousseau
set -euo pipefail
cd "$(dirname "$0")/.."
: "${SIGN_IDENTITY:?Indiquez le certificat Developer ID dans SIGN_IDENTITY}"
repo=The0px/SuperTranslate
version=${VERSION:-$(sed -n 's/.*MARKETING_VERSION: "\(.*\)"/\1/p' project.yml)}
# Sparkle compare ce numéro : il doit grandir à chaque publication.
build=${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}
app=build/Build/Products/Release/SuperTranslate.app
dmg=dist/SuperTranslate-$version.dmg
tools=build/SourcePackages/artifacts/sparkle/Sparkle/bin

xcodegen generate
xcodebuild -project SuperTranslate.xcodeproj -scheme SuperTranslate -configuration Release \
  -derivedDataPath build -skipMacroValidation -skipPackagePluginValidation \
  MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" build > build-release.log 2>&1 \
  || { grep -E "error" build-release.log | head -20; exit 1; }
rm -f build-release.log

rm -rf dist && mkdir -p dist/dmg
cp -R "$app" dist/dmg/
signed=dist/dmg/SuperTranslate.app
# Le runtime renforcé et l'horodatage sont exigés par la notarisation d'Apple.
sign() { codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$@"; }
# Sparkle embarque ses propres exécutables : chacun est signé avant ce qui le contient.
sparkle=$signed/Contents/Frameworks/Sparkle.framework/Versions/B
sign "$sparkle/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$sparkle/XPCServices/Downloader.xpc"
sign "$sparkle/Autoupdate"
sign "$sparkle/Updater.app"
sign "$signed/Contents/Frameworks/Sparkle.framework"
sign --entitlements scripts/SuperTranslate.entitlements "$signed"
codesign --verify --strict --deep "$signed"

ln -s /Applications dist/dmg/Applications
hdiutil create -quiet -volname SuperTranslate -srcfolder dist/dmg -ov -format UDZO "$dmg"
rm -rf dist/dmg
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$dmg"

# Avant le flux : l'agrafage modifie le .dmg, donc sa signature de mise à jour.
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$dmg"
elif [[ -n "${APPLE_APP_PASSWORD:-}" ]]; then
  xcrun notarytool submit "$dmg" --apple-id "$APPLE_ID" --password "$APPLE_APP_PASSWORD" \
    --team-id "$APPLE_TEAM_ID" --wait
  xcrun stapler staple "$dmg"
else
  echo "Non notarié : au premier lancement, macOS demandera de confirmer l'ouverture." >&2
fi

prefix="https://github.com/$repo/releases/download/v$version/"
if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
  print -r -- "$SPARKLE_PRIVATE_KEY" | "$tools/generate_appcast" --ed-key-file - --download-url-prefix "$prefix" dist
else
  "$tools/generate_appcast" --download-url-prefix "$prefix" dist
fi
echo "$dmg (version $version, build $build)"
