#!/bin/bash
# 仅在上游没有预编译资产时使用：从上游源码构建出 allplay-tesla-<sha>.tar.gz。
# 调用前请把仓库变量 ENABLE_CI_BUILD 设为 true —— 这条路径还没有在 CI 里验证过，
# 首次建议用 workflow_dispatch 手动跑一次确认。
set -euo pipefail

upstream="${1:-upstream}"
out="${2:-/tmp/pkg/allplay.tar.gz}"

# 环境版本需与车机固件匹配，默认用 CN 2026.26.200.11 / 2026.2.11 的 profile
export ALLPLAY_QTCAR_PROFILE="${ALLPLAY_QTCAR_PROFILE:-default}"

cd "$upstream"

# 上游自带的构建脚本优先（作者随时可能改构建方式，别自己写死 cmake 调用）
if [ -x ./scripts/build.sh ]; then
    ./scripts/build.sh
else
    cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
    cmake --build build -j"$(nproc)"
fi

# 找到产物目录：优先 dist/allplay-tesla
stage=""
for d in dist/allplay-tesla build/dist/allplay-tesla dist/*/allplay-tesla; do
    [ -f "$d/restart_media.sh" ] && { stage="$d"; break; }
done
[ -n "$stage" ] || { echo "构建完成但找不到 payload 目录" >&2; exit 1; }

mkdir -p "$(dirname "$out")"
tar czf "$out" -C "$(dirname "$stage")" "$(basename "$stage")"
echo "built $out ($(stat -c %s "$out") bytes)"
