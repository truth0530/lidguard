#!/bin/bash
# Keep only the newest lidguard: remove old app copies next to the project
# and report any other copy that could be launched by mistake.
# Fixed paths only. Usage: bash scripts/cleanup-old-versions.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
INSTALLED="/Applications/잠자기방지.app"
version_of() { /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$1/Contents/Info.plist" 2>/dev/null; }

echo "== 실행 중인 다른 버전 확인"
KEEP="$INSTALLED/Contents/MacOS/lidguard"
STRAY=0
while read -r pid cmd; do
  [ -z "$pid" ] && continue
  case "$cmd" in "$KEEP"*) ;; *) echo "다른 경로에서 실행 중: pid=$pid $cmd"; STRAY=1 ;; esac
done < <(ps -axo pid=,command= | grep -E "/(잠자기방지|lidguard)[^ ]*\.app/Contents/MacOS/lidguard" | grep -v grep)
[ "$STRAY" = 0 ] && echo "없음 (설치본 v$(version_of "$INSTALLED")만 실행)"

echo "== 옛 설치 보관본 삭제"
rm -rf "dist/old-installs" && echo "dist/old-installs 정리"
for OLD in "$HOME"/Projects/lidguard-*.app.bak-*; do
  [ -d "$OLD" ] && rm -rf "$OLD" && echo "삭제: $OLD"
done

echo "== 빌드 결과물(dist 앱) 보관 여부"
if [ -d "dist/잠자기방지.app" ] && [ "$(version_of dist/잠자기방지.app)" != "$(version_of "$INSTALLED")" ]; then
  rm -rf "dist/잠자기방지.app" && echo "설치본과 버전이 달라 dist 앱 삭제"
fi
echo "== 완료: 설치본 v$(version_of "$INSTALLED") 만 남김"
