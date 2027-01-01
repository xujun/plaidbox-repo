#!/bin/bash
# 把作者新包换进 apps/allplay.carplay/payload/，写上游版本凭据，自增 tpkg 版本号。
# 用法：stage-upstream.sh <解包后的目录> <上游 commit sha>
set -euo pipefail

src="${1:-}"; sha="${2:-}"
app="apps/allplay.carplay"
payload="$app/payload/allplay-tesla"

[ -n "$src" ] && [ -n "$sha" ] || { echo "用法: $0 <解包目录> <upstream-sha>" >&2; exit 2; }
# 解包目录可能多一层
if [ ! -f "$src/restart_media.sh" ] && [ -f "$src/allplay-tesla/restart_media.sh" ]; then
    src="$src/allplay-tesla"
fi

# 只校验“必要条件”，不写死文件清单：作者版本里文件会变（例如已删掉 carplay-supervisor）
[ -f "$src/restart_media.sh" ] || { echo "不是 AllPlay 发布包：缺 restart_media.sh（$src）" >&2; exit 1; }
if ! ls "$src/bin" >/dev/null 2>&1; then echo "不是 AllPlay 发布包：缺 bin/" >&2; exit 1; fi
[ -f "$src/apps/AllPlayView/libAllPlayView.so" ] || echo "警告：缺 AllPlayView 插件，启动会报 Missing AllPlayView plugin" >&2

rm -rf "$payload"
mkdir -p "$payload"
cp -a "$src/." "$payload/"

# 清掉不该进包的附属文件
rm -f "$payload/SHA256SUMS.txt" "$payload/部署说明.txt" "$payload/一键部署AllPlay.cmd" 2>/dev/null || true

chmod 755 "$payload/restart_media.sh" "$payload/inject/ptrace_call" 2>/dev/null || true
chmod 755 "$payload"/bin/* 2>/dev/null || true

short=$(printf '%s' "$sha" | cut -c1-7)
printf '%s\n' "$short" > "$app/payload/VERSION"

# tpkg 版本号 patch +1，例如 2.0.3 -> 2.0.4
cur=$(jq -r .version "$app/tpkg.json")
IFS=. read -r a b c <<< "$cur"
new="$a.$b.$((c + 1))"
jq --arg v "$new" --arg s "$short" \
   '.version = $v | .summary = ("车机原生 CarPlay（AllPlay）安装器；仅安装与守护，无网页无面板。上游 " + $s)' \
   "$app/tpkg.json" > "$app/tpkg.json.tmp" && mv "$app/tpkg.json.tmp" "$app/tpkg.json"

echo "payload -> $short ; tpkg $cur -> $new"
