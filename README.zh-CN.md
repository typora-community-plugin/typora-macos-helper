# typora-helper（macOS）

[English](./README.md) | 简体中文

一个极小的本地 HTTP 服务，为 `typora-community-plugin` 在 macOS 上执行文件系统操作。

本仓库独立发布：插件本身不附带这份二进制，只会在 Homebrew 的安装前缀下查找它
（`/opt/homebrew/bin`、`/usr/local/bin`，或 vault 的 `.typora/env.json` 中的
`HELPER_PATH`）。

## 为什么需要它

在 macOS 上，`core` 无法直接执行 shell 命令：Typora 会对**每一次**
`controller.runCommand` 调用弹出「是否允许 Typora 运行此 shell 命令？」的对话框，
而且没有「记住我的选择」选项。启动、保存设置、安装插件，每一步都会触发好几次。

helper 在每次 Typora 启动时只启动**一次**（以 Homebrew 服务方式运行时则是零次）。
此后所有文件系统操作都是走 loopback 的普通 HTTP 请求，Typora 不再询问任何东西。

## 环境要求

- macOS 13 Ventura 或更高。
  Zig 0.16 的标准库以 macOS 13.0 为目标；Zig 0.17 则需要 macOS 15+。
  更老的系统继续走 shell 路径，只是没有加速。
- 没有 Homebrew？插件仍可正常使用，只是会继续弹对话框。

## 安装

```bash
brew install typora-community-plugin/tap/typora-helper
```

可选的零弹窗模式：

```bash
brew services start typora-helper
```

该服务以用户代理（user agent）方式运行，因此插件永远不会 spawn 任何进程，
Typora 也永远不会询问。代价是一个常驻进程，并且首次运行时系统可能会询问一次
对 vault 所在目录的访问权限（见 [TCC](#tcc)）。

## 协议

仅限 loopback，`127.0.0.1`，临时端口，token 认证。

```
GET  /v1/health            -> {"ok":true,"data":{"version","protocol","port","pid","uptimeMs"}}
POST /v1/op                -> {"ok":true,"data":{...}} | {"ok":false,"error":{"code","message"}}
POST /v1/op  {"op":"shutdown"}
```

一个请求体长这样：

```json
{ "token": "<64 hex chars>", "op": "writeText", "args": { "path": "/abs/path", "text": "..." } }
```

发现机制：启动时，helper 以原子方式写入 `<data-dir>/runtime.json`（权限 `0600`）：

```json
{ "protocol": 1, "version": "0.1.0", "port": 53421, "pid": 4242, "token": "…", "startedMs": 1795752411826 }
```

`core` 通过 `path.readText` 桥读取它（不执行 shell 命令、不弹对话框），
然后在使用前检查 `/v1/health`。

### Ops

| Op | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `ping` | — | `{ts}` | 用作心跳。 |
| `stat` | `path` | `{exists, isDir, isFile, size, mtimeMs}` | 路径不存在时也会成功返回，`exists: false`。 |
| `list` | `path` | `{names: string[]}` | 已排序的名称，不含 `.`/`..`。 |
| `listDirs` | `path` | `{names: string[]}` | 仅目录。 |
| `mkdir` | `path` | — | 等价 `mkdir -p`。 |
| `copy` | `src`, `dest` | — | 文件与目录树（`cp -r`）。 |
| `move` | `src`, `dest` | — | `rename`，跨文件系统时退化为复制 + 删除。 |
| `remove` | `path` | — | 等价 `rm -rf`。 |
| `writeText` | `path`, `text` | — | 截断写入。 |
| `appendText` | `path`, `text` | — | 追加写入。 |
| `shutdown` | — | — | 先回复，随后退出。 |

「返回」一列是 `data` 载荷；`—` 表示 `{}`。每个响应都包裹在上面的信封中，
所以失败时根本不含 `data`。

读取文件仍然走 Typora 的 `path.readText` 桥：它已经足够快、同步且无弹窗，
没有理由再把文件内容经 helper 中转。

这里**刻意不提供 `exec` op**。helper 是用来替代 shell 命令的，不能让它变成一个 shell。

## 安全

- 只绑定 `127.0.0.1`，使用临时端口。
- 除 `/v1/health` 外，每个 op 都需要一个 32 字节的随机 token，保存在 `0600` 文件中。
- `Host` 必须严格等于 `127.0.0.1[:port]`（防 DNS rebinding），
  `Origin` 必须缺省或为 `null`（`file://` webview）。
- 请求头 ≤ 8 KiB，请求体 ≤ 16 MiB，响应 ≤ 4 MiB，一次一个连接，
  socket 超时 10 秒。
- 同一用户下的任意本地进程都能读到 token 并连接。这不会带来用户本身没有的权限
  ——它与插件此前通过 shell 命令获得的访问能力完全相同。

## 生命周期

- **按需启动**（默认）：core 以 `serve --daemon` 启动 helper。父进程 spawn
  一个分离的子进程——stdio 指向 `/dev/null`，拥有独立进程组——并在
  `runtime.json` 发布后退出。分离 stdio 很关键：`controller.runCommand`
  只有在子进程关闭其管道后才会 resolve。
- **空闲退出**：在 `--idle-timeout` 秒（默认 120）内没有请求时，helper 删除
  `runtime.json` 并退出。core 每 20 秒发一次 `ping`。
- **服务模式**：`brew services start typora-helper` 以 `--idle-timeout 0` 运行它。

一个 data dir 只会有一个 helper 在服务；第二个实例会立即退出。

## CLI

```
typora-helper serve --data-dir <dir> [--port 0] [--idle-timeout 120] [--daemon]
typora-helper --version
```

## 开发

```bash
# 交叉编译两个架构（在 Windows/Linux 上同样可用）
zig build -Dtarget=aarch64-macos -Drelease=true
zig build -Dtarget=x86_64-macos -Drelease=true

# 单元测试（macOS 之外的可移植子集）
zig build test

# 发布包 + 渲染后的 formula
node scripts/release.mjs --version 0.1.0

# 端到端冒烟测试（macOS）
node scripts/smoke.mjs ./zig-out/bin/typora-helper
```

发布：推送 `v*` tag。CI 会构建两个架构，把压缩包附加到 GitHub release，
并把渲染后的 formula 推送到 `typora-community-plugin/homebrew-tap`。

## 目录结构

| 路径 | 用途 |
| --- | --- |
| `src/server.zig` | 基于 `std.c` socket 的 HTTP、认证与路由 |
| `src/ops.zig` | 文件系统操作 |
| `src/sys.zig` | 唯一接触 `std.Io` 文件系统 API 的地方 |
| `src/daemon.zig` | 分离式 spawn 与就绪等待 |
| `src/runtime.zig` | `runtime.json` 与单实例锁 |
| `src/http.zig`、`src/jsonw.zig` | 请求解析、JSON 写出 |
| `homebrew/typora-helper.rb` | Formula 模板，由 CI 渲染 |
| `scripts/release.mjs`、`scripts/smoke.mjs` | 打包与端到端检查 |

## TCC

`~/Documents`、`~/Desktop` 和 `~/Downloads` 下的文件受 macOS TCC 保护。
从 Typora 启动的进程会继承 Typora 的授权；后台 agent 不会，而且对后台进程
不一定能弹出提示。如果 vault 位于受保护目录，而插件报告 `EPERM`，请打开
**系统设置 → 隐私与安全性 → 文件与文件夹**，允许 `typora-helper`。
不在受保护目录中的 vault 不受影响。

## 许可证

MIT，与 `typora-community-plugin` 相同。见 [LICENSE.md](./LICENSE.md)。
