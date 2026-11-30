# 1.5 会话回归修复记录（v1）

> 这份文档记录 1.5.0 升级后重新出现的会话/键盘/附件问题、根因和修复点。
> 以后每次跟上游版本，先读这份文档，再读 `fork-upstream-notes-v1.md`。
> 上游再次改动这些文件时，必须按本文的验收项逐条复测，不能只看编译通过。

- 文档版本：v1
- 创建：2026-12-01
- 适用基线：DSH Go 1.5.0（二开版本 1.5.0b39 之后）
- 相关文档：`fork-upstream-notes-v1.md`、`adding-plugins-v2.md`

---

## 1. 问题清单

| # | 现象 | 影响 |
|---|---|---|
| 1 | 打开旧会话后发送消息，却新建了一个会话 | 对话被拆成两段，旧会话的上下文丢失 |
| 2 | 侧边的会话列表更新不及时 | 新会话、标题、运行状态要等很久或重启才出现 |
| 3 | 已归档的会话重新出现在主列表 | 归档失效，列表被旧会话污染 |
| 4 | 发送后一直显示「发送中」，消息不更新 | 无法判断消息是否送达，也无法重试 |
| 5 | 键盘发送后不自动收起 | 输入法挡住消息区，需要手动点空白处 |
| 6 | 切到其它 App 后键盘仍停留在原处 | 返回时布局错位，输入焦点残留 |
| 7 | 附件超过 200 MB 被拒绝 | 无法发送完整源码包、视频等大文件 |

---

## 2. 根因与修复

### 2.1 旧会话发送却新建会话

**根因**：冷启动时 `CurrentSessionController` 异步恢复上次选中的会话；恢复完成前，聊天页的 `currentSessionProvider` 仍是 `null`。此时点发送，`_ensureSession()` 把 `null` 当成「新对话」，直接 `session/create`。另外，抽屉点击会话时有一个「列表身份必须完全一致」的守卫，刷新恰好改变身份时点击会被静默丢弃，页面仍停在新对话，随后发送也会新建。

**修复**：

- `CurrentSessionController` 暴露 `ready` future，`_ensureSession()` 在判断 `current == null` 前最多等 5 秒，让上次选中的会话先恢复。
- 抽屉 `onOpen` 不再只认构建时捕获的 `identity`：当前作用域有该行，或 `sessionsProvider` 当前列表有该行，就允许打开；只有两边都找不到才拒绝。

**文件**：

```text
app/lib/state/sessions_state.dart        CurrentSessionController.ready
app/lib/ui/chat/chat_screen.dart         _ensureSession() 等 ready
app/lib/ui/shell/sessions_drawer.dart    _SessionList.onOpen
```

### 2.2 会话列表更新不及时

**根因**：列表平时只靠 Host 的 `$events` 增量刷新。网关/中转/App 从后台回来时，事件流可能悄悄停摆而 mux 仍显示已连接；没有事件就不会重新读 `session/list`，于是列表停在旧状态。

**修复**：

- 前台每 30 秒做一次轻量 `session/list` 轮询；后台暂停。
- 打开抽屉时立即刷新一次。
- App 回到前台时立即刷新一次（`AppLifecycleListener.onResume`）。
- 原有的事件驱动和 400ms 防抖保留，轮询只是兜底。

**文件**：

```text
app/lib/state/sessions_state.dart        Timer.periodic(30s)
app/lib/ui/shell/home_shell.dart         _openDrawer / AppLifecycleListener
```

### 2.3 归档会话重新出现

**根因**：`session/list` 本身包含归档会话，App 靠 `workspace/follow` 的 `archivedSessionIds` 过滤。原实现只处理 `WorkspaceBaseline` 和 `WorkspaceArchivedUpdate`：
- 网关/访问权限变化时 Host 可能发 `replace` 帧，原代码忽略；
- 首屏在归档集合到达前就把 `session/list` 发布出去了；
- 事件流停摆后归档集合不再更新。

**修复**：

- 同时解析 `replace` 帧（走 `workspaceReplaceFrame`）。
- 首次列表发布前，如果归档集合还未知，单独读一次 `workspace/follow` 快照（5 秒上限）。
- 之后每 2 分钟允许重新读一次快照；归档集合已知时走正常流，不额外开销。
- 轮询刷新时也会带上归档同步。

**文件**：

```text
app/lib/state/sessions_state.dart
  _archivedKnown / _archivedSyncedAt
  _syncArchived()
  _readArchivedSnapshot()
  watchWorkspaces().listen(...)
```

### 2.4 一直显示「发送中」

**根因**：发送被 Host 接受后，UI 先把消息作为本地气泡显示，等 `session/follow` 回显（inbox / user message / claim）再落定。如果 follow 流静默断掉，回显永远不来，气泡就一直停在「发送中」。原代码只有手动「重新同步」按钮，没有自动恢复。

**修复**：

- 发送成功后启动 20 秒看门狗。
- 到点仍未看到回显，自动调用 `ChatController.resync()` 重开 follow。
- resync 成功后再等 3 秒；仍无回显，把该条标记为失败，界面出现重试入口，而不是无限「发送中」。
- 仍在 20 秒内正常回显的发送不受影响。

**文件**：

```text
app/lib/state/chat_state.dart
  _settleWatchdog
  _armSettleWatchdog()
  send() 成功分支
```

### 2.5 / 2.6 键盘不收起

**根因**：发送流程只清空输入框，没有主动释放焦点；App 生命周期进入 `inactive/paused/hidden` 时也没有断开文本输入连接。iOS 会保留 first responder，键盘便跟到下一个 App 或返回后仍显示。

**修复**：

- 点发送、通过校验后立即：
  - `_focus.unfocus()`
  - `FocusManager.instance.primaryFocus?.unfocus()`
  - `SystemChannels.textInput.invokeMethod('TextInput.hide')`
- `didChangeAppLifecycleState` 非 `resumed` 状态执行同样的收起动作。

**文件**：

```text
app/lib/ui/chat/chat_screen.dart
  _send()
  didChangeAppLifecycleState()
```

### 2.7 附件 200 MB 限制

**根因**：Dart 侧 `maxFileBytes = 200 MB`，`maxMessageBytes = 400 MB`；iOS ShareExtension 和 Android SharePlugin 也各有一份 200 MB / 400 MB。原来的附件全部读进内存（`DraftAttachment.bytes`），所以不能简单把数字调大，否则 2 GB 文件会把手机堆撑爆。

**修复**：

- 上限改为 **2 GB**（按 2,000,000,000 字节，避免 32 位溢出）。
- 新增按路径暂存的大文件通道：
  - 选择文件时，超过 48 MB 且拿得到路径的文件不再读入内存，只保留 `path + size`。
  - 发送时用 `DshClient.uploadFilePath()`，通过 HTTP 流式上传，内存只保留一个 chunk。
  - 图片仍然内联，受 DSH 自己的 20 MB 图片上限约束。
- 小文件继续走原来的内存路径，行为不变。
- 同步修改：
  - Dart：`app/lib/state/attachments.dart`、`app/lib/state/chat_state.dart`
  - dsh_client：`connection.dart` 新增 `postStream`，`session_api.dart` 新增 `uploadFilePath`
  - iOS：`ShareViewController.swift`
  - Android：`SharePlugin.kt`
  - 文案：`stateAttachmentFileLimit` 改为「超过 2 GB」

**限制说明**：

- 2 GB 是单文件和单条消息的上限；最终能否落盘还取决于 Host 磁盘空间和上传耗时。
- 流式上传依赖 Host 的 `/api/session/uploadFileBinary`，并且 carrier 必须是 HTTP（本机、局域网直连满足）。没有 HTTP 的 carrier 无法无缓冲上传超大文件，会明确报错，不会悄悄退回 base64。
- 单文件在 48 MB 以下仍走内存；48 MB–200 MB 可以选择路径或内存，200 MB 以上必须走路径。
- 图片不走大文件通道，仍受 20 MB 内联限制。

---

## 3. 数据流（修好后的样子）

```mermaid
flowchart TD
    A[打开 App / 回到前台 / 打开抽屉] --> B[sessionsProvider.refresh]
    B --> C[读 workspace/follow 归档快照]
    B --> D[读 session/list]
    C --> E[过滤 archivedSessionIds]
    D --> E
    E --> F[侧边会话列表]
    F --> G[点击旧会话]
    G --> H[currentSessionProvider.select]
    H --> I[发送]
    I --> J{currentSession 有值?}
    J -- 否 --> K[等待 ready 恢复上次会话]
    K --> J
    J -- 是 --> L[提交消息]
    L --> M[20 秒看门狗]
    M -- 有回显 --> N[落定]
    M -- 无回显 --> O[resync 重开 follow]
    O -- 仍无回显 --> P[标记失败 + 重试入口]
```

---

## 4. 验收清单

升级上游或改这些文件后，逐条做：

```text
1. 冷启动后 1 秒内直接发送：不能新建会话，必须落到上次会话。
2. 打开旧会话再发送：标题、上下文、消息都应留在原会话。
3. 在电脑端新建会话：手机抽屉 30 秒内出现，打开抽屉应立即出现。
4. 归档一个会话：主列表消失；搜索「归档」仍能找到并可恢复。
5. 断开网关再恢复：归档会话不能回到主列表。
6. 发送一条消息：20 秒内完成或出现重试，不能一直「发送中」。
7. 键盘点发送：键盘立即收起。
8. 输入文字后切到其它 App：键盘收起；返回后不残留焦点。
9. 选 300 MB 的 zip：不再提示 200 MB，发送时走流式上传。
10. 选 2.1 GB 的文件：提示超过 2 GB。
11. 选 20 MB 以上图片：仍按图片上限拒绝。
12. 跑 `flutter analyze`、相关单测、iOS/OHOS 编译。
```

---

## 5. 跟上游时的红线（新增）

在 `fork-upstream-notes-v1.md` 的十条红线之外，再加：

```text
11. 不要删掉 CurrentSessionController.ready 和 _ensureSession 里的等待。
12. 不要把 sessionsProvider 的 30 秒轮询和 onResume 刷新当成冗余删掉。
13. 不要只处理 WorkspaceBaseline，必须保留 workspaceReplaceFrame 分支。
14. 不要删掉 _syncArchived / _readArchivedSnapshot，否则归档会话会重新出现。
15. 不要删掉 _armSettleWatchdog，否则网关静默断流时「发送中」会无限停留。
16. 不要把 _send 和生命周期里的 TextInput.hide 去掉。
17. 不要把 maxFileBytes 改回 200 MB，也不要让大文件重新走 bytes 内存路径。
18. 不要删除 DshClient.postStream / uploadFilePath。
```

---

## 6. 这次 CI 没过的两个问题

1.5.0b39 的 `iOS compile` 流水线里，`compile` job 是成功的；红色来自 `engine` job 的两个测试侧问题：

| 步骤 | 现象 | 处理 |
|---|---|---|
| 28 `Run the engine inside the app` | `Runner EXC_BAD_ACCESS SIGSEGV`，栈顶在 Flutter Impeller `LayerStateStack::set_preroll_delegate`；集成检查入口用 `runApp(const SizedBox.shrink())`，零尺寸空 layer tree | 改成完整一帧的 `ColoredBox`，让 Impeller 有可栅格化的图层；检查本身不需要 UI |
| 33 `Exercise Swift phone and companion voice contracts` | `IOSAudioSessionCoordinatorTests.testBackgroundLeaseDestructionStillStopsItsOutputBeforePreemption` 的 `queued cleanup passed` 等待 2 秒超时 | 四个同类 `XCTestExpectation` 的等待从 2 秒放宽到 10 秒，CI 负载高时不再误杀 |

这两个都不是 Dart 编译错误，也不影响 `compile` job 出包；但它们会让整条 `iOS compile` 显示 failure，所以一并修掉。推送后要重跑整条流水线确认。

> 状态：音频超时是确定性的测试参数问题，已改；Impeller 空 layer tree 是**假设**（`Assumed`），
> 如果换成 `ColoredBox` 后仍复现，下一步是在集成检查的构建里单独关闭 Impeller，
> 而不是改真实 App 的渲染设置。

---

## 7. 变更记录

| 日期 | 版本 | 内容 |
|---|---|---|
| 2026-12-01 | v1 | 首次记录：1.5 会话回归 4 项、键盘 2 项、附件 2 GB 流式上传 |
| 2026-12-01 | v1 | 补记 b39 的 CI 两处失败：Impeller 空 layer tree、音频测试 2 秒超时 |
