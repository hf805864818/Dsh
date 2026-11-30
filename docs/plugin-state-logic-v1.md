# 插件页安装状态逻辑修复（v1）

> 记录「已安装页灰色、开关关不掉、市场还显示获取、系统组件时而待确认」这一组问题的根因和修法。
> 以后改插件页、`installedPluginsProvider`、`hostPackagesProvider` 或 `pluginListViewProvider`，先读本文。

- 文档版本：v1
- 创建：2026-12-01
- 适用基线：DSH Go 1.5.0（二开）
- 相关：`session-regressions-v1.md`、`adding-plugins-v2.md`

---

## 1. 现象

| # | 现象 |
|---|---|
| 1 | 已安装页显示「已安装 · 离线 · 上次结果」，所有开关是灰的，点不动 |
| 2 | 破小鸭的 dsh 插件已经装了，开关能点但关不掉（关掉又弹回开） |
| 3 | 市场页有时显示「安装 / 获取」，同一时刻已安装页却显示已安装 |
| 4 | 系统组件 Helper 明明装着，有时显示「已安装」，有时「待确认」，市场又显示「获取」 |
| 5 | 杀掉 App 重开后又正常，过一阵再出现 |

---

## 2. 根因

### 2.1 两个页面各自探活

市场卡片和已安装卡片原来各自持有 `DpkgStatusReader`，各自每 5 秒读 dpkg + `probeHelperVersion`。两次探测不在同一时刻，helper 重启、token 读取失败、dpkg 被沙箱挡住时，两张卡会给出不同结论。

### 2.2 后台刷新把整页变成只读

`pluginListViewProvider` 原来在 `activity.pending == true`（任何一次后台刷新）时就把 `readOnly` 设为 true。刷新一次灰一次，刷新慢或失败时一直灰。

### 2.3 页面打开不重读

`PluginsScreen.initState` 只在 `installedPluginsProvider.hasValue` 时刷新；首次读取失败后，再进页面也不会重试。`didChangeAppLifecycleState` 回前台只刷新清单，不刷新已安装插件。于是只能靠杀 App。

### 2.4 市场用裸 provider 判已装

市场 dsh 卡读 `installedPluginsProvider.value`。刷新中/失败时这个值是 null，`marketInstallStatus` 就把已装插件判成未装，显示「安装」。

### 2.5 needsRestart 后立刻回读

`setEnabled` 成功但 Host 返回 `needsRestart` 时，代码仍然立刻 `refresh()`；Host 在重启前仍返回旧的 `enabled`，开关就弹回去，看起来「关不掉」。

### 2.6 unknown 被画成「获取」

Helper 的 `unknown` 状态在市场上落到了默认分支，按钮显示「获取」，没有「待确认」提示；用户会重复安装。

---

## 3. 修复

### 3.1 统一 deb 状态源

`app/lib/state/host_packages.dart` 新增：

```text
hostPackageStatesProvider   StreamProvider.autoDispose
  每 5 秒一次：dpkg 读一次 + helper 探活一次
  市场卡片、已安装卡片都 watch 同一份 Map
  unknown 时保留最近 5 分钟内确认过的 installed/orphaned，不闪回待确认
```

两个页面不再各自探测。`probeHelperVersion` 同时尝试：

```text
Directory.systemTemp.parent   （App 容器根）
HOME                          （容器搬迁后的兜底）
```

连接超时 500 ms → 1500 ms。

### 3.2 后台刷新不再禁用开关

`pluginListViewProvider`：

```text
readOnly = !current || source.hasError || activity.failed
```

`activity.pending` 只影响状态文字（更新中），不再把开关置灰。

### 3.3 页面打开 / 回前台 / 切回已安装都重读

`PluginsScreen`：

```text
initState     无条件 refresh 已安装列表（不再看 hasValue）
onResume      refresh 已安装 + 清单
切到已安装页  refresh 已安装
15 秒定时    只有 hasError 时重试
```

### 3.4 市场用缓存兜底判已装

市场 dsh 卡优先用 `pluginListViewProvider` 的上次确认快照；没有快照才用 `installedPluginsProvider.value`。刷新中不再把已装插件翻成「安装」。

### 3.5 needsRestart 不立即回读

`InstalledPluginsController.setEnabled`：

```text
成功且 needsRestart  → 保留乐观开关，等 HostReady 事件后的刷新
成功且不需要重启     → 正常 refresh
失败                 → 回滚开关
```

### 3.6 unknown 明确显示「待确认」

市场 deb 卡：

```text
installed  → 已安装（禁用）
outdated   → 更新
unknown    → 待确认（禁用，点卡片看说明）
notInstalled → 获取
```

已安装页首次读取未完成时显示「正在检查」，不再闪「未安装」。

---

## 4. 数据流

```mermaid
flowchart TD
    A[dpkg status] --> C[hostPackageStatesProvider]
    B[helper 127.0.0.1:47921] --> C
    C --> D[市场 deb 卡]
    C --> E[已安装 系统组件卡]
    C --> F[最近确认缓存 5 分钟]
    F --> C
    G[pluginManager/listBundles] --> H[installedPluginsProvider]
    H --> I[pluginListViewProvider]
    I --> J[已安装 dsh 卡]
    I --> K[市场 dsh 卡]
    L[缓存快照] --> I
```

---

## 5. 验收

```text
1. 打开插件页：开关不能因为后台刷新变灰。
2. 安装 dsh-redteam-mode：已安装页和市场同一秒都显示已安装。
3. 关闭 redteam 开关：如果 Host 要求重启，开关保持关闭 + 提示重启；重启后仍关闭。
4. Helper 1.1.8 在跑：市场与已安装页都显示已安装/版本 1.1.8，不出现「获取」。
5. Helper 暂时探不到：显示「待确认」，不显示「获取」，5 分钟内不闪回。
6. 断开重连后进插件页：不需要杀 App 就能恢复可操作状态。
7. 已安装列表首次读取失败：15 秒内自动重试，或点重试恢复。
```

---

## 6. 红线

```text
1. 不要让市场卡和已安装卡各自 new DpkgStatusReader 轮询。
2. 不要把 activity.pending 当成 readOnly。
3. 不要在 needsRestart 成功后立刻 refresh 覆盖乐观状态。
4. 不要让 unknown 落到「获取」按钮。
5. 不要删掉打开页面 / 回前台 / 切 tab 的刷新。
6. 不要删掉 hostPackageStatesProvider 的最近确认缓存。
```

---

## 7. 变更记录

| 日期 | 版本 | 内容 |
|---|---|---|
| 2026-12-01 | v1 | 首次记录：统一 deb 状态源、只读判定、页面刷新、needsRestart、unknown 显示 |
