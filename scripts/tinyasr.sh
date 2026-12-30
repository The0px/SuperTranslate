#!/bin/zsh
# Compile la bibliothèque TinyASR (Rust) en statique dans build/tinyasr. Lancé par Xcode avant chaque
# compilation ; ne refait rien tant que la révision ne change pas.
# En changeant de révision, recopier aussi include/*.h dans Sources/TinyASR.
set -euo pipefail
revision=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
# Tout changement de ce script refait la bibliothèque, pas seulement celui de la révision.
stamp="$revision $(shasum "$0" | cut -c1-12)"
cd "$(dirname "$0")/.."
out=$PWD/build/tinyasr
[[ -f $out/libtinyasr.a && "$(cat "$out/revision" 2>/dev/null)" == "$stamp" ]] && exit 0

# Xcode ne lit pas le profil du shell.
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v cargo > /dev/null || { echo "error: Rust est nécessaire pour compiler TinyASR (https://rustup.rs)"; exit 1; }

# Un dossier par lancement : l'app et stbench peuvent se compiler en même temps.
mkdir -p "$out"
work=$(mktemp -d "$out/source.XXXXXX")
trap 'rm -rf "$work"' EXIT
git -C "$work" init -q
git -C "$work" remote add origin https://github.com/dkaraush/tinyasr
# Le dépôt pèse plus de 2 Go avec ses modèles : on ne prend que le code.
git -C "$work" sparse-checkout set --no-cone /src/ /include/ /Cargo.toml
git -C "$work" fetch -q --depth 1 --filter=blob:none origin "$revision"
git -C "$work" checkout -q FETCH_HEAD
# Relecture de la phrase en cours toutes les 0,16 s au lieu de 0,32 : le bon mot s'affiche deux fois plus tôt.
sed -i '' 's/^const REFRESH: i64 = 5120;/const REFRESH: i64 = 2560;/' "$work/src/session.rs"
grep -q '^const REFRESH: i64 = 2560;' "$work/src/session.rs"
env -u SDKROOT MACOSX_DEPLOYMENT_TARGET=26.4 \
  cargo build --quiet --release --features c-api --target aarch64-apple-darwin --manifest-path "$work/Cargo.toml"
# FluidAudio embarque aussi une bibliothèque Rust : la bibliothèque standard, présente deux fois, ferait échouer
# l'édition de liens. Seules les fonctions de TinyASR restent visibles.
xcrun ld -r -arch arm64 -platform_version macos 26.4 26.4 -exported_symbol '_tiny*' \
  -force_load "$work/target/aarch64-apple-darwin/release/libtinyasr.a" -o "$work/tinyasr.o"
xcrun libtool -static -o "$work/libtinyasr.a" "$work/tinyasr.o"
mv -f "$work/libtinyasr.a" "$out/libtinyasr.a"
echo "$stamp" > "$out/revision"
