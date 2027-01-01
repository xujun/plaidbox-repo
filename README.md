# PlaidBox 私有源 · GitHub Pages 版

把 AllPlay（`allplay.carplay`）和车机 WiFi 热点（`kaiser.wifihotspot`）做成一个可订阅的 `TeslaRepoIndex v2` 软件源，全程静态托管在 GitHub Pages，
不需要任何服务器、数据库或后端接口。每次 `git push` 后由 GitHub Actions 自动打包、用你的私钥离线签名、
构建 `index.json` 并上线。

---

## 仓库结构

```
.
├── .github/workflows/publish-repo.yml   # 自动打包 + 签名 + 建源 + 部署 Pages
├── apps/
│   ├── allplay.carplay/                 # 应用源码（tpkg.json / webapp.json / http / backend / service / payload）
│   └── kaiser.wifihotspot/              # 车机 WiFi 热点（1.0.5 本地修正版，含 DHCP 修复）
├── prebuilt/                            # 无 Secret 时直接部署的已签名产物（index.json + sig + icons + pkgs）
├── .gitignore                           # 私钥、pkgs、public-repo 不入库
└── README.md
```

Actions 跑完后线上会有：

```
index.json          源的元数据与包清单（含 sha256、签名公钥 PEM、下载 URL）
index.json.sig      index.json 的 ECDSA P-256 签名
icons/*.png         商店卡片图标
pkgs/*.tpkg.tar.gz  已签名的安装包
```

---

## 一次性配置（四步）

### 1. 建一个公开仓库

GitHub 新建仓库，名字随意，例如 `plaidbox-repo`。**必须 Public**（免费账号的 Pages 只对公开仓库开放）。

### 2. 把本目录内容推上去

本地有 Git 的话：

```bash
cd plaidbox-repo
git init
git add -A
git commit -m "init: allplay.carplay signed repo"
git branch -M main
git remote add origin https://github.com/<你的用户名>/plaidbox-repo.git
git push -u origin main
```

本地没装 Git：用 GitHub 网页版 **Add file → Upload files**，把 `apps/`、`.github/`、`.gitignore`、`README.md`
拖进去提交即可（GitHub 网页支持拖整个文件夹）。

### 3. 添加签名私钥 Secret

仓库 **Settings → Secrets and variables → Actions → New repository secret**

- Name：`REPO_SIGNING_KEY`
- Value：`myrepo.key` 文件的**完整内容**（含 `-----BEGIN EC PRIVATE KEY-----` 和结尾行，一字不改）

> 这把私钥随交付包单独给了你（`signing-key-勿上传.zip`）。**它只进 Secret，永远不要提交进仓库**，
> 也不要贴到聊天、Issue、Gist 里。`.gitignore` 已经把 `*.key` 排除掉了，但请自己再确认一遍。

### 4. 打开 Pages

仓库 **Settings → Pages → Build and deployment → Source 选 `GitHub Actions`**。

然后到 **Actions** 标签页，手动跑一次 `Build & Publish PlaidBox Signed Repo`（或随便改个文件 push 触发）。
首次跑失败最常见原因就是第 2/3 步没做完。

跑成功后，Actions 日志末尾会打印：

```
==> 车机订阅地址： https://<用户名>.github.io/plaidbox-repo/index.json
```

---

## 车机上订阅

1. 车机打开 **PlaidBox → 源库**
2. 点 **「开启 120 秒手机扫码配对」**（手机和车机同一热点/局域网），手机扫码后选择「添加软件源」，
   粘贴上面的 `index.json` 地址；或者直接在车屏 **「添加并同步」** 里输入
3. 车机屏幕核对 **6 位 SAS 验证码** → 确认
4. 商店完成首次拉取、ECDSA 验签，并把你的公钥指纹钉扎下来（TOFU）

之后每次你 push 新版本，车机会在同步时看到更新。

> **重要：先卸掉之前离线侧载的那份 `allplay.carplay`。**
> 同一个 `app_id` 已经以「本地离线包」身份装过一次，再从源里装会被 Source-Pinning 当成跨源覆盖而拦掉。
> 顺序是：先卸载旧包（会触发 `service/stop`，配对状态已镜像回持久目录）→ 再订阅源安装。

---

## 日常更新流程

1. 改 `apps/allplay.carplay/tpkg.json` 里的 `version`（例如 `1.0.0` → `1.0.1`）和 `changelog`
2. 改 `apps/allplay.carplay/payload/allplay-tesla/` 里的固件载荷（如果是升 AllPlay 本体，
   同时更新 `payload/VERSION`，否则车的伴生服务不会重铺 /tmp）
3. `git commit && git push`
4. Actions 自动打包签名上线，车机同步即见新版

**不要**手动改 `index.json`，它是构建产物。

---

## 已知坑

| 现象 | 原因 | 处理 |
|---|---|---|
| 车机报「ECDSA 签名校验失败」 | GitHub Pages 的 CDN 把 `index.json` 与 `index.json.sig` 缓存成了不同版本 | GitHub Pages **不能**自定义 `Cache-Control`；等几分钟重试，或在车机删源重新订阅（会重新拉一份一致的） |
| 「TOFU 公钥指纹不一致」 | 换了签名私钥 | 私钥只能用这一把；确实要换就通知自己删源重订 |
| 「Source-Pinning 防劫持拦截」 | 同名 `app_id` 已绑定别的来源（典型：之前离线侧载过） | 卸载旧的再装，或用独立命名空间（如 `aj.allplay`） |
| 图标/包 404 | `--base-url` 与实际 Pages 路径不一致 | workflow 里已按 `https://<owner>.github.io/<repo>` 自动计算；如果你绑了自定义域名，要把那行 `BASE_URL` 改成新域名 |
| 应用装完还是没 root 权限 | 包没签名（未签名源默认降 L1） | 检查 Actions 日志有没有 `signed_fp` 一行；有 Secret 就一定有 |
| 国内网络下订阅超时 | `github.io` 在国内运营商下不稳定 | 换成 Cloudflare Pages 或你自己的公网服务器（Nginx 方案另行提供） |

---

## 本地预演（可选）

想先在本机确认能打包成功，再推 GitHub（需要 `python3` + `openssl`）：

```bash
curl -fsSL https://raw.githubusercontent.com/jiahao2333/PlaidBox/main/sdk/tesla_app_sdk.py -o /tmp/sdk.py
python3 /tmp/sdk.py pack ./apps/allplay.carplay -o ./pkgs --sign-key ./keys/myrepo.key
python3 /tmp/sdk.py repo-build ./pkgs -o ./public-repo \
  --repo-id aj-plaidbox --repo-name "AJ 车机应用源" --maintainer AJ \
  --base-url "https://<用户名>.github.io/plaidbox-repo" \
  --sign-key ./keys/myrepo.key
python3 -m http.server 8088 --directory ./public-repo --bind 0.0.0.0
```

车机连同一热点后订阅 `http://<笔记本IP>:8088/index.json`，能装通就说明整条链路没问题。
注意本地预演用的 `--base-url` 会给 `pkgs` 生成错误的下载地址，所以这种方式只适合验证「能验签、能安装」，
正式环境仍以 Actions 构建出的为准。

---

## 密钥备忘

- 私钥：`myrepo.key`（交付包内，请离线保存，建议加密存一份）
- 公钥指纹：`8c52fced74ca54773c9433cbc4bdd1dc7307a5d6df84cf754b00770b8f38a0ad`
- 这把指纹可以公布在仓库 README 里，车主订阅后可比对，防止别人冒充你的源
- 丢失私钥 = 以后无法给这个源签新版本，只能重建源并让车主重订，所以务必留备份
