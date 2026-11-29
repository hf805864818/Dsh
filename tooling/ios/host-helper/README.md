# DSH Go 全权限 Helper

DSH Go 的独立 root helper，作为 LaunchDaemon 运行在 App 沙盒之外，通过
App 数据容器里的 Unix socket 提供宿主文件与进程操作。

## 为什么是二进制

1.0.x 版本是 Python 脚本，但 RootHide 的 `/usr/bin` 里没有 `python3`，daemon
拿不到解释器，安装后永远不会启动。1.1.3 改成自包含 Mach-O（arm64 +
arm64e），只依赖 libSystem。

## 安装

### 方式一：deb（Sileo / Zebra）

在 DSH Go 的「插件 → 插件市场 → DSH Go 全权限 Helper」里点「获取」，选择
Sileo 安装。deb 已经随 App 内置，不需要联网。

或手动下载：

```text
https://github.com/hf805864818/Dsh/releases/download/dshgo-helper-v1/dshgo-helper_1.1.3_iphoneos-arm64.deb
```

### 方式二：zip（Filza / NewTerm）

```sh
sh install.sh
```

必须用 root 运行。安装脚本会把二进制放到
`<jbroot>/Library/DSHGoHostHelper/dshgo-hosthelper`，在
`<jbroot>/Library/LaunchDaemons/com.dshgo.hosthelper.plist` 写 LaunchDaemon，
然后 bootstrap + kickstart。

## 验证

```sh
launchctl print system/com.dshgo.hosthelper | grep 'state = running'
ls -l /var/mobile/Containers/Data/Application/*/dshgo-helper.sock
```

回到 DSH Go，卡片会在 3 秒内变成「已安装」。把对话切到「完全权限」后，
`host_list`、`host_read` 等工具才会走 helper。

## 日志

```text
/tmp/dshgo-helper.log                                  # helper 自身
<jbroot>/var/log/dshgo-hosthelper.log                  # launchd stdout/stderr
/tmp/dshgo-hosthelper-install.log                      # postinst
```

## 卸载

```sh
sh uninstall.sh
```

或在 Sileo 里卸载 `com.dshgo.hosthelper`。两者都会停 daemon、删 plist、删
二进制，并清掉容器里残留的 socket。

## 安全边界

- socket 权限 `0600`，属主 `mobile`，只有 App 自己的容器能连；
- `fs.exec` 有目录白名单，helper 侧和 App 侧各校验一次；
- 子进程不继承 root daemon 的 `DYLD_*` 等环境变量；
- root 安装必须由用户在 Sileo/Filza 确认一次，App 不能静默完成。
