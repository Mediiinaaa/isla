#!/bin/zsh
# Compila Isla, crea build/Isla.app y la instala en /Applications
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
rm -rf build/Isla.app
mkdir -p build/Isla.app/Contents/MacOS build/Isla.app/Contents/Resources
cp AppIcon.icns build/Isla.app/Contents/Resources/AppIcon.icns
cp .build/release/Isla build/Isla.app/Contents/MacOS/Isla
cp Info.plist build/Isla.app/Contents/Info.plist

# Con firma «ad hoc» cada compilación es otra app para macOS, que olvida los permisos
# (Accesibilidad, controlar Spotify y Música…) y los vuelve a pedir o los deja colgados.
# Con un certificado propio se conservan. Se puede elegir otro con ISLA_SIGN_IDENTITY.
identity=${ISLA_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Apple Development|Developer ID Application/ { print $2; exit }')}
if [[ -n "$identity" ]]; then
    echo "Firmando con: $identity"
    codesign --force --sign "$identity" build/Isla.app
else
    echo "Sin certificado: firma ad hoc (macOS volverá a pedir los permisos)"
    codesign --force --sign - build/Isla.app
fi

pkill -x Isla || true
rm -rf /Applications/Isla.app
cp -R build/Isla.app /Applications/Isla.app
echo "Listo: /Applications/Isla.app"
