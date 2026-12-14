# 后期新增插件的方式（v2）

> 配合 `fork-upstream-notes-v1.md` 使用：那份管「跟上游升级别丢二开」，这份管「往这个 fork 里加新插件」。
> v2 取代 v1（v1 见 git 历史）。下次大改新建 `adding-plugins-v3.md`。

- 文档版本：v2
- 创建：2026-11-30（v2：新增 `type` 字段与「只有官网/仓库」的处理）
- 适用：`hf805864818/Dsh`
- 适用：`hf805864818/Dsh`

---

## 0. 先选形态

| 形态 | 跑在哪 | 能做什么 | 安装方式 | 适合 |
|---|---|---|---|---|
| **A. DSH 插件（npm bundle）** | 主机引擎（Node） | 工具、命令、设置项、`ui.json` 界面、网页岛 | 清单里 `type: "dsh"` → 安装（installBundle） | 纯软件能力，不需要 root |
| **B. 系统组件（.deb）** | 系统（root daemon / 驱动 / 二进制） | 读写容器外、驱动、后台服务、越狱能力 | 清单里 `type: "deb"`（默认）→ 下载 → Sileo | 需要 root、需要常驻 |
| **C. 内置能力（编译进 App）** | App 进程 / 引擎 | 新的 `host_*` 工具、Swift 通道、原生页面 | 随 IPA 发版 | 只给自己用、不打算让用户单独装 |
| **D. 只有官网 / 仓库** | — | 没有可安装产物，只是介绍页 | 清单里 `type: "link"` → 打开浏览器 | 还没发 npm，也没 deb |

### 清单条目的 `type`

```json
{ "type": "deb" }   // 默认；下载 .deb 交给 Sileo
{ "type": "dsh" }   // 下载 npm 包并装进主机引擎（installBundle）
{ "type": "link" }  // 打开 url（官网 / 仓库 / 文档），App 不负责安装
```

`type: "dsh"` 的字段：

| 字段 | 含义 |
|---|---|
| `package` | **npm 包名**（不是 dpkg 名），例如 `dsh-redteam-mode` |
| `version` | 要装的精确版本；应与 npm `latest` 一致 |
| `url` | 项目主页/仓库，点卡片打开；不参与安装 |
| `guide` | 安装后怎么启用 |

状态判定：读 `installedPluginsProvider`，装了显示版本，版本低显示「更新」，不读 dpkg、不探端口。

> 实例：`dsh-redteam-mode`（npm `0.15.1`，仓库 `Jueze-2019/dsh-redteam-mode`）已经按这个格式进了清单。

### 只有官网、没有 npm / deb 怎么办

```text
type: "link"，url 填官网
卡片显示「打开」，点开浏览器
装不了，也不能显示版本/更新
```

要变成可安装，只有两条路：作者发 npm 包（转 `type: "dsh"`），或发 deb（转 `type: "deb"`）。

判断顺序：

```text
需要 root 或常驻？        → B
只是给模型加工具/命令/界面？ → A
必须改 App 本身才能做？     → C
```

下面 B 写得最细，因为「破小鸭」分组就是靠它。

---

## 1. 形态 B：系统组件 .deb

### 1.1 目录约定

以现有 helper 为模板：

```text
tooling/ios/<你的包>/
  build-deb.py            构建：control + data + ar 打包
  check-package.py        校验：版本、路径、权限、清单一致
  <daemon>.c / .m         源码
  <daemon>.entitlements   （可选）
  postinst.sh             安装：放二进制、写 plist、launchctl bootstrap
  prerm.sh                卸载前：bootout + killall（RootHide 上必须）
  postrm.sh               清理：plist、二进制、socket
  README.md               给未来自己看的说明
```

### 1.2 deb 里必须有的东西

```text
DEBIAN/control          Package / Version / Architecture: iphoneos-arm64
DEBIAN/postinst         启动 daemon，路径要过 ${JB#/rootfs}
DEBIAN/prerm            停 daemon（launchctl 失败时 killall 兜底）
var/jb/Library/DSHGoHostHelper/<binary>        二进制，0755
var/jb/Library/LaunchDaemons/<id>.plist        开机自启
```

> 路径必须是 rootless（`./var/jb/...`），不能带 `./rootfs`。`check-package.py` 会拦。

### 1.3 清单条目：加进 `market/host-packages.json`

`packages` 数组里追加一项，卡片就会出现在「破小鸭」分组（搜索框下）。

```json
{
  "id": "your-daemon",
  "package": "com.yourorg.yourdaemon",
  "label": "你的插件名",
  "title": "字",
  "subtitle": "一句话说明 · 用途",
  "version": "1.0.0",
  "url": "https://github.com/hf805864818/Dsh/releases/download/your-daemon-v1/your-daemon_1.0.0_iphoneos-arm64.deb",
  "host": "127.0.0.1",
  "port": 47922,
  "badges": [
    { "label": "越狱", "tone": "danger" },
    { "label": "高风险", "tone": "warning" }
  ],
  "guide": [
    "点「获取」，App 先直连 GitHub，失败再走加速代理。",
    "在分享面板选 Sileo 或 Filza 安装。",
    "装好后卡片显示「已安装」和实际版本。"
  ]
}
```

字段含义（以 `app/lib/state/host_packages.dart` 的 `HostPackage.fromJson` 为准）：

| 字段 | 必填 | 说明 |
|---|---|---|
| `id` | ✓ | 卡片 key、下载文件名前缀；小写连字符 |
| `package` | ✓ | dpkg 包名，用来读已装版本 |
| `label` | ✓ | 卡片标题 |
| `title` |  | 头像里的字，默认「包」 |
| `subtitle` |  | 一行说明 |
| `version` | ✓ | 清单里的最新版本，和 deb control 必须一致 |
| `url` | ✓ | 直链；GitHub 域名会自动拼 4 个代理 |
| `mirrors` |  | 额外完整镜像（非 GitHub 源才需要） |
| `proxies` |  | 覆盖默认代理前缀（一般别填） |
| `badges` |  | `tone`: `neutral` / `danger` / `warning` / `official` / `featured` |
| `guide` |  | 点卡片弹出的步骤 |
| `host` / `port` |  | 卡片探活用，默认 `127.0.0.1:47921`；**新插件用自己的端口** |

同一份内容要同步写到 `app/assets/helper/host-packages.json`（断网兜底）。

### 1.4 构建

```bash
cd tooling/ios/<你的包>
python3 build-deb.py            # 产出 <name>_<version>_iphoneos-arm64.deb
python3 check-package.py        # 结构 + 版本 + 清单一致性
```

### 1.5 发布（重要：当前 CI 只认 helper）

现在 `.github/workflows/publish-helper-deb.yml` 与 `sync-manifest.py` 是**按 helper 写死的**：

```text
sync-manifest.py   只改第一个 version/url，URL 模板固定 dshgo-helper_{v}_iphoneos-arm64.deb
check-package.py   只校验 com.dshgo.hosthelper
workflow 触发路径   tooling/ios/host-helper/**
```

所以新增第二个 deb 时，必须同时做：

```text
1. 新建 release tag，例如 your-daemon-v1（不要和 dshgo-helper-v1 混）
2. sync-manifest.py 改成按 package 名定位条目、每条有自己的 URL 模板
3. check-package.py（或新的 per-package 脚本）扩展校验
4. workflow 的 paths 加上 tooling/ios/<你的包>/**
5. 首次手动上传一次 deb 到新 tag，之后 CI 接管
```

没做这五步的话，卡片会出现，但点「获取」永远是 404。

### 1.6 更新与回滚

```text
升级：改版本号 → 重新 build-deb → 推 main → CI 传 deb + 改清单
      → App 下拉刷新（6 小时 TTL）→ 标题亮「有更新」→ 点更新
回滚：把清单 version 改回旧版、url 指回旧资产；用户点更新降级
      （dpkg 允许同版本重装，降级需要 --force-downgrade，Sileo 会处理）
```

### 1.7 验收

```text
[ ] dpkg -l | grep <package>          版本正确
[ ] launchctl print …                  daemon running
[ ] 端口探活                          ping 返回 uid 0 / 版本
[ ] 市场卡片                          显示版本 + 已安装
[ ] 已安装 → 系统组件                 能找到它
[ ] 卸载后                            卡片变未安装/待确认，进程不残留
```

---

## 2. 形态 A：DSH 插件（npm bundle）

### 2.1 是什么

装进主机引擎的一个 Node 包，可以提供：

```text
工具（模型可调）        命令（/xxx）
设置项（schema 表单）   ui.json 界面（输入框胶囊、消息菜单、面板等）
```

### 2.2 本地开发

```text
1. 按 DSH 插件规范写包（入口导出工具/命令）
2. 在主机上用 dsh 的插件目录安装，或直接用工程里的 fake host 测试
3. App 侧无需改代码：插件市场按 bundle 列表展示
```

参考现有文档（上游维护，升级时跟着上游走）：

```text
docs/design/native-plugins.md        原生接缝与 ui.json 能力
docs/design/plugin-seams.md            市场格式、sidecar、提交流程
docs/design/plugin-platform.md       插件平台约定
```

### 2.3 上架

```text
1. 市场页底部「提交插件」打开 dsh-go-market 的提交说明
2. 往该仓库 plugins/<@scope__name>.json 提交条目
3. 市场 CI 生成索引 + sidecar，App 拉取后出现在「全部 / 适配 DSH Go」
4. 发布新版本：改 npm 包版本 + 更新条目版本，App 里显示可更新
```

> 形态 A 的更新提醒走上游机制（`officialMarketProvider` + `installedPluginsProvider`），下拉刷新会重拉；不需要我们改。

---

## 3. 形态 C：内置能力（编译进 App）

### 3.1 加一个 `host_*` 工具

```text
runtime/ios/hostfs/catalog.json      加工具名、说明、inputSchema
runtime/ios/hostfs/plugin.mjs        加 handler（走 helper 或 native）
门槛：只有 danger-full-access 才能访问宿主（isFull(exec)）
自检：加到 selftest 的 helper 检查里（别再用 native 自检）
```

### 3.2 加一个 Swift 通道

```text
app/ios/Runner/<YourBridge>.swift    实现
EngineChannel.swift                  注册 method channel 分支
Dart 侧                              通过 MethodChannel('dsh/runtime') 调用
```

注意：这类改动会进 `app/ios/`，升级上游时**不会**被覆盖（上游 1.5 没动 iOS），但会被 `match` 到 entitlements / pbxproj，改完记得跑一次真机。

---

## 4. 命名与版本规范

```text
插件 id       小写连字符            your-daemon
dpkg 包名     反向域名              com.yourorg.yourdaemon
release tag   <id>-v1               每个插件独立，别共用
deb 文件名    <id>_<version>_iphoneos-arm64.deb
版本号        语义化，清单与 deb 必须一致
端口          每个 daemon 一个，helper 是 47921，新插件从 47922 起
token 文件    Library/Application Support/<id>.token
```

---

## 5. 安全检查清单

```text
[ ] daemon 只 bind 127.0.0.1，不 bind 0.0.0.0
[ ] 每个请求校验 token（token 放 App 容器，0600）
[ ] fs.exec 有白名单，不执行任意命令
[ ] 子进程不继承 DYLD_* 等环境变量
[ ] prerm 能真正停掉进程（RootHide 上 launchctl 会失败）
[ ] postrm 清 socket、plist、二进制
[ ] 下载失败不写空文件（校验 deb 魔数）
```

---

## 6. 变更记录

| 日期 | 文档版本 | 内容 |
|---|---|---|
| 2026-11-30 | v1 | 建立；三种形态、deb 清单字段、发布限制与验收 |
| 2026-11-30 | v2 | 新增 `type`（deb / dsh / link）、npm 插件字段与状态、只有官网时的处理；实例 dsh-redteam-mode |
