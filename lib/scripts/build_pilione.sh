#!/usr/bin/env bash
# 本地构建（fork 用）：版本名跟随上游 CHANGELOG，构建号用分钟时间戳。
#
#   versionName = CHANGELOG.md 里最新一条正式版本号（如 2.6.2）
#                 —— 只有合并上游（或自己改 CHANGELOG）时才会变，不再每次 +1
#   versionCode = 分钟级 Unix 时间戳（单调递增，保证新包能覆盖安装）
#   关于页显示   = versionName+versionCode，如 2.6.2+29924029
#
# 用法：bash lib/scripts/build_pilione.sh
set -e

# 脚本在 lib/scripts/ 下，项目根是上两级
cd "$(dirname "$0")/../.."

NAME=$(grep -m1 -E '^## [0-9]+\.[0-9]+' CHANGELOG.md \
  | sed -E 's/^## ([0-9]+(\.[0-9]+)+).*/\1/')
if [ -z "$NAME" ]; then
  echo "!! 未能从 CHANGELOG.md 读取版本号（期望形如 '## 2.6.2 -xxx- 2026-11-09'）" >&2
  exit 1
fi

TS=$(date +%s)
CODE=$((TS / 60))
HASH=$(git rev-parse --short HEAD)

echo ">> versionName=$NAME versionCode=$CODE hash=$HASH"

PUB_HOSTED_URL=https://pub.flutter-io.cn \
FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn \
flutter build apk --release --target-platform android-arm64 \
  --build-name="$NAME" \
  --build-number="$CODE" \
  --dart-define=pili.code="$CODE" \
  --dart-define=pili.name="$NAME" \
  --dart-define=pili.hash="$HASH" \
  --dart-define=pili.time="$TS"

OUT="build/app/outputs/flutter-apk/app-release.apk"
DEST="Pilione-$NAME+$CODE.apk"
cp "$OUT" "$DEST"

echo ">> APK: $DEST"
echo "   versionName=$NAME versionCode=$CODE"
sha1sum "$DEST"
