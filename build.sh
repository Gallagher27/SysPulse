#!/bin/bash
# SysPulse 一键编译
#   bash build.sh        编译 → 安装到 ~/Applications → 启动
#   bash build.sh dmg    编译通用版（Apple 芯片 + Intel）→ 打包成 dist/SysPulse-版本号.dmg，用来发给别人
set -e
cd "$(dirname "$0")"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "▶ 需要先安装 Apple 命令行开发工具（约 1.5 GB）。"
  echo "  在弹出的窗口里点「安装」，装完后再运行一次：bash \"$PWD/build.sh\""
  xcode-select --install 2>/dev/null || true
  exit 1
fi

echo "▶ 编译中…"
rm -rf build
mkdir -p build/SysPulse.app/Contents/MacOS build/SysPulse.app/Contents/Resources build/icon.iconset
if [ "$1" = "dmg" ]; then ARCHS="arm64 x86_64"; else ARCHS="$(uname -m)"; fi
BINARIES=()
for arch in $ARCHS; do
  xcrun swiftc -O -parse-as-library -target "$arch-apple-macos13.0" SysPulse.swift -o "build/SysPulse-$arch"
  BINARIES+=("build/SysPulse-$arch")
done
xcrun lipo -create "${BINARIES[@]}" -output build/SysPulse.app/Contents/MacOS/SysPulse
cp Info.plist build/SysPulse.app/Contents/Info.plist

echo "▶ 生成图标…"
for s in 16 32 128 256 512; do
  sips -z $s $s icon.png --out build/icon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) icon.png --out build/icon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/icon.iconset -o build/SysPulse.app/Contents/Resources/AppIcon.icns

xattr -cr build/SysPulse.app
codesign --force --deep -s - build/SysPulse.app >/dev/null 2>&1   # 本机临时签名，不带任何个人身份信息

if [ "$1" = "dmg" ]; then
  VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
  DMG="dist/SysPulse-$VERSION.dmg"
  echo "▶ 打包 $DMG …"
  mkdir -p build/dmg dist
  cp -R build/SysPulse.app build/dmg/
  cp 安装说明.txt Install-Guide.txt build/dmg/
  xattr -cr build/dmg
  ln -s /Applications build/dmg/Applications
  hdiutil create -volname "SysPulse" -srcfolder build/dmg -fs HFS+ -format UDZO -ov "$DMG" >build/hdiutil.log 2>&1 || { cat build/hdiutil.log; exit 1; }
  echo "✅ 打包完成：$PWD/$DMG"
  exit 0
fi

echo "▶ 安装到 ~/Applications …"
pkill -f '/Applications/SysPulse\.app/Contents/MacOS/SysPulse' 2>/dev/null || true
sleep 0.5
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/SysPulse.app"
cp -R build/SysPulse.app "$HOME/Applications/"
open "$HOME/Applications/SysPulse.app"
echo "✅ 完成：SysPulse 已出现在桌面。拖动可移动，右上角按钮切换简易版/复杂版，双击切换尺寸，右键打开设置。"
