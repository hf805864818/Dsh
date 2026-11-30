# 二开仓库与上游版本更新注意事项（v1）

> 本文是该 fork 的长期维护手册。每次跟上游版本、或新增一个二开板块，都要更新本文；
> 改动较大时新建 `fork-upstream-notes-v2.md`，文件头注明「取代 v1」。

- 文档版本：v1
- 创建：2026-11-30
- 适用仓库：`hf805864818/Dsh`（二开） / `ccch1mneyyy/dsh-go`（上游）
- 当前基线：上游 **v1.5.0**（tag `f1e8321`，`1.5.0+1`）

---

## 1. 两个仓库是什么关系

| 项 | 事实 |
|---|---|
| 上游 | `github.com/ccch1mneyyy/dsh-go`，AGPL-3.0 |
| 我们的仓库 | `github.com/hf805864818/Dsh` |
| GitHub fork 关系 | **否**（API `fork: false`），没有共同父提交 |
| 本地历史 | 从二开快照重新 `git init`，35 个提交起 |
| 能否 `git merge upstream` | **不能**，历史无关，合并只会全表冲突 |

**结论：升级上游只能「重放补丁」（replay），不能 merge。**

---

## 2. 我们和上游的差异总览

以 `up-v1.5.0` 为基准，我们的树有 **88 个文件**不同，全部是二开内容（已逐个核对，不存在「误把上游改动回退」的文件）。

| 板块 | 文件数 | 说明 |
|---|---:|---|
| 全权限（iOS helper） | 30+ | 本 fork 的核心 |
| 远程网关 | 25+ | 自建 gateway 传输 |
| iOS 构建与发布链 | 15+ | CI、签名、出包、版本号 |
| 插件市场 / 系统组件 | 6 | deb 下载与判定 |
| 文档与测试 | 若干 | 与上面配套 |

---

## 3. 二开清单（按文件）

> 新增二开内容时，往对应板块追加；新板块单开一行表格。

### 3.1 全权限（root helper + 宿主访问）

```text
app/ios/Runner/PrivilegeBridge.swift
app/ios/Runner/EngineChannel.swift            （privilegeProbe / hostTools / appVersion）
app/ios/Runner/Runner.entitlements            （no-sandbox、platform-application、storage.*）
app/ios/Runner.xcodeproj/project.pbxproj      （PrivilegeBridge.swift 入工程）
app/lib/state/privilege_state.dart
app/lib/state/privilege_probe.dart
app/lib/ui/privilege/privilege_failure_sheet.dart
app/lib/ui/privilege/privilege_guide_page.dart
app/lib/ui/chat/widgets/plus_panel.dart       （完全权限入口）
app/lib/ui/settings/diagnostics_page.dart     （全权限诊断卡片）
app/lib/state/app_info.dart / app/pubspec.yaml（版本，见 §6.4）

runtime/ios/hostfs/plugin.mjs                 （host_* 工具，经 helper 走 127.0.0.1:47921）
runtime/ios/hostfs/catalog.json
runtime/ios/host/host_fs_binding.cc / .h      （native 兜底绑定）
runtime/ios/host/node_runner.cc
runtime/ios/guest/native/bound_ish_fs.c/.h
runtime/ios/guest/native/guest_backend.c/.h

tooling/ios/host-helper/*                     （deb 源码、构建、postinst/prerm、check-package）
tooling/ios/expand-entitlements.py
tooling/ios/build-engine-native.sh
tooling/ios/embed-engine.sh
tooling/ios/check-archive.sh
```

### 3.2 插件市场 / 系统组件（helper 的下载与判定）

```text
market/host-packages.json                     （清单，仓库侧唯一事实来源）
app/assets/helper/host-packages.json          （同一份，离线兜底）
app/lib/state/host_packages.dart              （清单模型、直链+4 代理、状态机）
app/lib/ui/plugins/market_tab.dart            （「破小鸭」分组 + 卡片）
app/lib/ui/plugins/installed_tab.dart         （已安装 → 系统组件）
app/lib/ui/plugins/plugins_screen.dart        （清单刷新时机）
.github/workflows/publish-helper-deb.yml      （deb 上传 + 清单同步）
tooling/ios/host-helper/sync-manifest.py
tooling/ios/host-helper/check-package.py
```

新增一个「破小鸭」插件（系统组件 / 市场插件 / 内置能力）的完整步骤见
[`docs/adding-plugins-v1.md`](adding-plugins-v2.md)。

### 3.3 远程网关

```text
app/lib/remote/gateway/gateway_host_link.dart
app/lib/state/gateway_hosts.dart
app/lib/ui/remote/gateway_pair_page.dart
app/lib/ui/remote/host_switcher.dart
app/lib/ui/remote/remote_screen.dart
app/lib/ui/remote/host_status.dart
app/lib/ui/web/dsh_web_launcher.dart
app/lib/ui/plugins/islands/island_gate.dart
app/lib/state/hosts_state.dart / connection_state.dart / notify_state.dart / read_list_identity.dart
packages/dsh_remote/lib/gateway.dart
packages/dsh_remote/lib/src/gateway/*         （carrier / client / frames / mapping / pairing / snapshot cache）
packages/dsh_remote/test/gateway_*.dart
docs/dsh-go-gateway.md
app/test/remote/remote_golden_test.dart + goldens/remote_*
app/test/shell/goldens/remote_*
```

### 3.4 iOS 构建 / 发布 / 版本号

```text
.github/workflows/ios-compile.yml            （新增 helper 包校验步骤）
.github/workflows/publish-ipa.yml            （新增：iOS 编译完成自动发 release）
.github/workflows/publish-helper-deb.yml     （新增）
.github/workflows/version-bump.yml           （新增：每次 push 自动 +1）
.github/workflows/update-goldens.yml         （新增）
.github/workflows/update-l10n.yml            （新增）
tooling/version/bump.py
```

### 3.5 测试

```text
app/test/state/privilege_probe_test.dart
app/test/state/privilege_state_test.dart
app/test/plugins/market_official_test.dart   （视口调高，容纳「破小鸭」分组）
packages/dsh_remote/test/gateway_*.dart
```

---

## 4. 跟上游版本的流程（replay）

### 4.1 准备

```bash
cd "/var/mobile/Documents/DSH GO/dsh"

# 上游走代理（直连不稳）
git remote add upstream https://gh-proxy.com/https://github.com/ccch1mneyyy/dsh-go.git
git fetch --no-tags --filter=blob:none upstream \
  refs/tags/v1.6.0:refs/tags/up-v1.6.0 refs/heads/main:refs/remotes/upstream/main

# 记下当前版本，留退路
git branch backup/before-v1.6.0 HEAD
```

### 4.2 生成二开补丁（相对上一次的上游基线）

```bash
# 以 v1.5.0 为旧基线（本文 §1 的上游版本），到我们 HEAD 的全部差异
git diff --binary up-v1.5.0 HEAD > /tmp/fork.patch
```

### 4.3 以新上游为基线重放

```bash
git checkout -b upgrade/v1.6.0 up-v1.6.0
git apply -3 --whitespace=nowarn /tmp/fork.patch
# 冲突文件会带 <<<<<<< 标记，按 §5 解
```

> 如果 `git apply` 报 `repository lacks the necessary blob`，说明是 partial clone 缺对象；
> 用 `git fetch` 把该 tag 的历史补上再试，或改用 `git commit-tree` 直接把旧树挂到新父提交上。

### 4.4 回到 main 并固化

```bash
git checkout main
git read-tree -u --reset upgrade/v1.6.0   # 工作树/索引整体换成合并结果
git commit -m "feat(upstream): import DSH Go v1.6.0 on top of the 二开 tree"
```

### 4.5 推送（本机网络需要代理）

```bash
git push "https://x-access-token:<TOKEN>@gh-proxy.com/https://github.com/hf805864818/Dsh.git" main
```

---

## 5. 冲突预判（以 1.4.0 → 1.5.0 实测为准）

上游改、我们也改的文件只有 15 个：

| 文件 | 我们的改动 | 上游的改动 | 处理 |
|---|---|---|---|
| `app/lib/state/app_info.dart` | 版本号 | 版本号 | 取新版本 + 我们的 build 号 |
| `app/pubspec.yaml` | 版本 + `assets/helper/` | 版本 | 同上，保留 assets 段 |
| `app/lib/state/connection_state.dart` | `HostKind.gateway` 分支 | 重写 `hostLinkStatusProvider` | 两段不相邻，机械合并 |
| `app/lib/ui/remote/host_status.dart` | gateway 图标/tint | `watchHostStatus` 加参数 | 保留两边 |
| `app/lib/ui/chat/widgets/message_selection.dart` | 曾加 `onEdit` | 1.5 自己实现 `onEdit` + 玻璃工具栏 | **取上游**，我们不需要再补 |
| `app/lib/ui/chat/widgets/plus_panel.dart` | 完全权限流程 | 权限面板重构 | 保留我们的 `_fullAccess` 分支，贴上游结构 |
| `docs/changelog.md` | 二开条目 | 新版本条目 | 两边都留，按版本倒序 |
| `docs/guide/*/01-chat.md` ×4、`app/assets/skills/**/01-chat.md` ×4 | 编辑后重发措辞 | 同一句新说法 | 取上游 |

经验：**上游 1.5 完全没动 `app/ios/`、`tooling/ios/`、`runtime/ios/`**，全权限模块零冲突。
以后每次升级先跑一遍这个判断，再决定要不要动 iOS 侧。

---

## 6. 红线（碰了就会把二开弄丢）

1. **不要 `git merge` 上游**：历史无关，结果不可用。
2. **不要整目录覆盖** `app/lib`、`app/ios`、`runtime/ios`、`tooling/ios`、`packages/dsh_remote`。
3. **不要删除** `Runner.entitlements` 里的 `platform-application`、`com.apple.private.security.no-sandbox`、`storage.AppDataContainers`、`storage.MobileDocuments`。
4. **不要把 deb 塞回 `app/assets/helper/`**：check-package.py 会直接让 CI 失败；deb 只放 release。
5. **不要手改 l10n 生成文件**：`app/lib/l10n/gen/*` 由 `flutter gen-l10n` 生成，merge 后重跑。
6. **不要手改 goldens**：用仓库的 `update-goldens` 工作流重生成并提交。
7. **不要改 helper 的通道**：`127.0.0.1:47921` + `<App 容器>/Library/Application Support/dshgo-helper.token`；
   改动必须 helper（C）与插件（mjs）两端同时改，并更新 `check-package.py`。
8. **不要改下载顺序**：直链 → `ghfast.top` → `gh-proxy.com` → `gh-proxy.org` → `ghproxy.net`；
   `host_packages.dart` 里的 `githubProxyPrefixes` 是唯一来源，清单不再写 mirrors。
9. **不要动版本号系列**：`pubspec.yaml` 与 `app_info.dart` 必须一致，`+N` 由 `tooling/version/bump.py` 自增。
10. **不要在 iOS 上恢复 `/host` 挂载**：那条路在真机上会挂起，已废弃，宿主访问走 helper。

---

## 7. 每次更新后的验收清单

```text
[ ] git diff up-vX.Y.Z HEAD --stat      → 与 §3 的清单核对，没有少文件
[ ] python3 -B tooling/ios/host-helper/check-package.py   → 版本/清单一致
[ ] flutter analyze --no-pub            → 0 issue（CI 里是 --fatal-infos）
[ ] flutter test（CI 三片）              → 全绿
[ ] flutter gen-l10n 后 git diff 为空    → 生成物与 ARB 同步
[ ] update-goldens 后 git diff 只有 png  → 布局变化符合预期
[ ] 出包后拆包：Info.plist 版本 / 无内置 deb / 清单版本 / 四个代理字符串
[ ] 真机：完全权限 → host_list /var/mobile/Documents
[ ] 真机：插件市场「破小鸭」分组在搜索框下，卡片显示版本与「更新」
[ ] 真机：已安装 → 系统组件 显示 helper（版本 + 运行中）
[ ] 真机：诊断 → Helper 行显示 vX，宿主自检 ✅
```

---

## 8. 已知的坑（踩过的）

| 坑 | 现象 | 处理 |
|---|---|---|
| 测试视口 | 「全部」标题被「破小鸭」卡片挤出首屏，测试找不到 | `market_official_test` 视口调高 |
| golden 变动 | 市场页/已安装页多了卡片，图片对比红 | 先跑 update-goldens |
| `FLUTTER_TEST` | 测试里拉网络，pending timers | `HostPackageCatalog._testMode` 同时认 dart-define 与环境变量 |
| 版本号错位 | IPA 显示 1.5.0 (28)，仓库是 b29 | 正常：构建号落后一次推送 |
| 构建慢 | 单次 60+ 分钟 | 大头是 engine 的模拟器验证（~40 分钟）+ archive（~17 分钟） |
| publish IPA 失败 | 编译被新提交取消，发布把 cancelled 当失败 | 已改为 cancelled/skipped 跳过 |
| 推送被拒 | 没有 GitHub 凭据 | 用 PAT，经 `gh-proxy.com` 推送 |

---

## 9. 新增二开内容怎么记录

1. 往 §3 对应板块加一行文件；
2. 在 §8 加「如果它会和上游冲突」的提示（如涉及 `plus_panel` 等）；
3. 在下面「变更记录」追加一条；
4. 内容多到一页放不下，或基线又跨了一个上游大版本时，新建 `fork-upstream-notes-v2.md`，
   在 v1 顶部标注「已由 v2 取代」。

### 9.1 会话/键盘/附件回归的专项记录

1.5.0 之后重新出现的会话回归、键盘不收起、附件 200 MB 上限，单独记在
[`session-regressions-v1.md`](session-regressions-v1.md)。这份文档包含：

- 7 个问题的根因、修复点和验收项；
- 归档集合、列表轮询、发送看门狗的数据流；
- 8 条新增红线（不要让上游覆盖这些兜底逻辑）；
- 2 GB 附件与流式上传的边界。

插件页的安装/状态判定单独记在
[`plugin-state-logic-v1.md`](plugin-state-logic-v1.md)：dpkg/helper 状态统一、
只读判定、needsRestart、市场与已安装页的一致性。

跟上游前先看这两份文档，再按 §7 的验收清单走。

### 变更记录

| 日期 | 文档版本 | 内容 |
|---|---|---|
| 2026-11-30 | v1 | 建立；记录 1.4.0 → 1.5.0 合并（15 冲突、88 个二开文件），沉淀红线与验收清单 |
| 2026-12-01 | v1 | 增加 §9.1，指向 `session-regressions-v1.md`（1.5 会话/键盘/附件回归修复） |

---

## 10. 一句话

**上游是地基，二开是房间。升级时只搬地基，不重新装修：先 replay、再对清单、最后跑验收。**
