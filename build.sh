#!/bin/zsh
# Kullanım: ./build.sh          -> dist/Resim.app
#           ./build.sh install  -> ayrıca /Applications içine kopyalar
set -e
cd "$(dirname "$0")"
APP="dist/Resim.app"
rm -rf dist build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/Resim.iconset
cp Resim.swift IconGenerator.swift build/
swiftc -O build/Resim.swift -o "$APP/Contents/MacOS/Resim" -framework Cocoa
swiftc build/IconGenerator.swift -o build/IconGenerator -framework Cocoa
build/IconGenerator build/icon-1024.png
for size in 16 32 128 256 512; do
	sips -z "$size" "$size" build/icon-1024.png --out "build/Resim.iconset/icon_${size}x${size}.png" >/dev/null
	double=$((size * 2))
	sips -z "$double" "$double" build/icon-1024.png --out "build/Resim.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns build/Resim.iconset -o "$APP/Contents/Resources/Resim.icns"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null
if [[ "$1" == "install" ]]; then
	rm -rf /Applications/Resim.app
	cp -R "$APP" /Applications/
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Resim.app
	echo "Yüklendi: /Applications/Resim.app"
fi
echo "Hazır: $APP"
