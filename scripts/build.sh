#!/bin/zsh
# Builds an optimised Straightener.app into ./build. Pass --install to copy it to /Applications.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodebuild -project Straightener.xcodeproj -scheme Straightener -configuration Release \
  -derivedDataPath build/DerivedData -quiet build

rm -rf build/Straightener.app
cp -R build/DerivedData/Build/Products/Release/Straightener.app build/
echo "Built build/Straightener.app"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/Straightener.app
  cp -R build/Straightener.app /Applications/
  echo "Installed /Applications/Straightener.app"
fi
