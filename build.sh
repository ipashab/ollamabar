#!/bin/bash
# Сборка OllamaBar (нужен Xcode Command Line Tools) и установка в /Applications
set -e
cd "$(dirname "$0")"
swiftc -parse-as-library -O -o OllamaBar main.swift
# живую копию корректно завершаем перед заменой бинарника
/usr/bin/osascript -e 'quit app "OllamaBar"' 2>/dev/null || true
sleep 1
if [ -w /Applications ]; then
  APP=/Applications/OllamaBar.app
else
  APP=~/Applications/OllamaBar.app   # нет прав на /Applications
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp OllamaBar "$APP/Contents/MacOS/OllamaBar"
cp Info.plist "$APP/Contents/Info.plist"
# иконка: генерация 1024px → iconset → icns (только если изменился исходник иконки)
if [ ! -f "$APP/Contents/Resources/AppIcon.icns" ] || [ icon.swift -nt "$APP/Contents/Resources/AppIcon.icns" ]; then
  echo "Рисую иконку…"
  swift icon.swift icon_1024.png
  rm -rf AppIcon.iconset
  mkdir AppIcon.iconset
  for s in 16 32 128 256 512; do
    sips -z $s $s icon_1024.png --out AppIcon.iconset/icon_${s}x${s}.png >/dev/null
    sips -z $((s * 2)) $((s * 2)) icon_1024.png --out AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil -c icns AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
fi
codesign --force --sign - "$APP"
echo "Готово: $APP"
