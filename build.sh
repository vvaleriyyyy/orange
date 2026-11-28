#!/bin/zsh
# Собирает Orange.app в папку build/
set -e
cd "$(dirname "$0")"

swift build -c release

APP=build/Orange.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Orange "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"

if [ ! -f Resources/AppIcon.icns ]; then
  swift Tools/make_icon.swift Resources
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

codesign --force -s - "$APP"
echo "Готово: $APP"

# ./build.sh install — заменить копию в «Программах» и перезапустить
if [ "$1" = "install" ]; then
  pkill -f "Orange.app/Contents/MacOS/Orange" || true
  sleep 1
  rm -rf /Applications/Orange.app
  ditto "$APP" /Applications/Orange.app
  # Убираем заготовку, чтобы в Spotlight и Launchpad не было двух Orange
  rm -rf "$APP"
  open /Applications/Orange.app
  echo "Установлено в /Applications"
fi
