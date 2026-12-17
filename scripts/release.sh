#!/bin/zsh
# Construit l'app, la signe avec un certificat Developer ID, l'emballe dans un .dmg signé et écrit le
# flux de mises à jour (appcast.xml) que l'app installée consulte.
#
#   SIGN_IDENTITY="Developer ID Application: Nom (ÉQUIPE)" VERSION=1.2.0 scripts/release.sh
#
# Facultatif :
#   XCODE_TEAM           identifiant d'équipe : Xcode signe et notarise avec son compte connecté
#   NOTARY_PROFILE       profil créé par `xcrun notarytool store-credentials` (poste de travail)
#   APPLE_ID, APPLE_APP_PASSWORD, APPLE_TEAM_ID   notarisation sans trousseau (GitHub Actions)
#   SPARKLE_PRIVATE_KEY  clé de signature des mises à jour ; sinon lue dans le trousseau
#   BUILD_ONLY           s'arrête après la compilation, sans signer ni emballer (SIGN_IDENTITY=- suffit)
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
rm -rf dist && mkdir -p dist/dmg
signed=dist/dmg/SuperTranslate.app
flags=(-project SuperTranslate.xcodeproj -scheme SuperTranslate -configuration Release -derivedDataPath build
  -skipMacroValidation -skipPackagePluginValidation MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build")

if [[ -n "${XCODE_TEAM:-}" ]]; then
  # Poste de travail : Xcode signe et notarise avec le compte développeur qui y est connecté,
  # sans mot de passe à fournir.
  archive=build/SuperTranslate.xcarchive
  xcodebuild $flags ENABLE_HARDENED_RUNTIME=YES CODE_SIGN_ENTITLEMENTS=scripts/SuperTranslate.entitlements \
    -archivePath "$archive" archive > build-release.log 2>&1 || { grep -E "error" build-release.log | head -20; exit 1; }
  cat > build/export.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>developer-id</string>
<key>destination</key><string>upload</string>
<key>teamID</key><string>$XCODE_TEAM</string>
</dict></plist>
PLIST
  xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist build/export.plist \
    -exportPath build/export -allowProvisioningUpdates > build-release.log 2>&1 \
    || { grep -iE "error" build-release.log | head -20; exit 1; }
  # Apple répond en quelques minutes ; l'app revient avec son ticket agrafé.
  until xcodebuild -exportNotarizedApp -archivePath "$archive" -exportPath dist/dmg > build-release.log 2>&1; do
    grep -qiE "in progress|not yet|processing" build-release.log || { cat build-release.log; exit 1; }
    sleep 20
  done
else
  xcodebuild $flags build > build-release.log 2>&1 || { grep -E "error" build-release.log | head -20; exit 1; }
  # Simple vérification de la construction (et remplissage du cache sur GitHub) : rien à signer ni à emballer.
  if [[ -n "${BUILD_ONLY:-}" ]]; then
    rm -f build-release.log
    echo "Compilé (version $version, build $build)"
    exit 0
  fi
  cp -R "$app" dist/dmg/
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
fi
rm -f build-release.log
codesign --verify --strict --deep "$signed"

# dmgbuild écrit la disposition de la fenêtre sans passer par le Finder : pareil sur un poste et sur GitHub.
dmgbuild=(dmgbuild)
(( $+commands[dmgbuild] )) || dmgbuild=(uvx dmgbuild)
$dmgbuild -s scripts/dmg/settings.py -D app="$signed" SuperTranslate "$dmg"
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
elif [[ -z "${XCODE_TEAM:-}" ]]; then
  echo "Non notarié : au premier lancement, macOS demandera de confirmer l'ouverture." >&2
fi

prefix="https://github.com/$repo/releases/download/v$version/"
if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
  print -r -- "$SPARKLE_PRIVATE_KEY" | "$tools/generate_appcast" --ed-key-file - --download-url-prefix "$prefix" dist
else
  "$tools/generate_appcast" --download-url-prefix "$prefix" dist
fi
echo "$dmg (version $version, build $build)"
