# typora-helper (macOS)

English | [简体中文](./README.zh-CN.md)

A tiny local HTTP server that performs filesystem operations for
`typora-community-plugin` on macOS.

This repository is standalone: the plugin ships no copy of the binary and looks
it up under Homebrew's prefixes (`/opt/homebrew/bin`, `/usr/local/bin`, or
`HELPER_PATH` from the vault's `.typora/env.json`).

## Why

On macOS, `core` cannot run shell commands directly: Typora shows an "Allow
Typora to run this shell command?" dialog for **every** `controller.runCommand`
call, with no "remember my choice" option. Startup, saving settings and
installing plugins each triggered several of them.

The helper is started **once** per Typora launch (or zero times when it runs as
a Homebrew service). After that, every filesystem operation is a plain HTTP
request over loopback, and Typora asks nothing.

## Requirements

- macOS 13 Ventura or later.
  Zig 0.16's standard library targets macOS 13.0; macOS 15+ would be needed for
  Zig 0.17. Older systems keep using the shell path, without acceleration.
- No Homebrew? The plugin still works; it just keeps showing the dialogs.

## Install

```bash
brew install typora-community-plugin/tap/typora-helper
```

Optional zero-prompt mode:

```bash
brew services start typora-helper
```

The service runs as a user agent, so the plugin never spawns anything and
Typora never asks. The trade-off is a process that stays resident, and on a
first run the system may ask once for access to the folder holding the vault
(see [TCC](#tcc)).

## Protocol

Loopback only, `127.0.0.1`, ephemeral port, token authentication.

```
GET  /v1/health            -> {"ok":true,"data":{"version","protocol","port","pid","uptimeMs"}}
POST /v1/op                -> {"ok":true,"data":{...}} | {"ok":false,"error":{"code","message"}}
POST /v1/op  {"op":"shutdown"}
```

A request body:

```json
{ "token": "<64 hex chars>", "op": "writeText", "args": { "path": "/abs/path", "text": "..." } }
```

Discovery: on startup the helper writes `<data-dir>/runtime.json` (mode `0600`)
atomically:

```json
{ "protocol": 1, "version": "0.1.0", "port": 53421, "pid": 4242, "token": "…", "startedMs": 1795752411826 }
```

`core` reads it with the `path.readText` bridge (no shell command, no dialog),
then checks `/v1/health` before using it.

### Ops

| Op | Args | Returns | Notes |
| --- | --- | --- | --- |
| `ping` | — | `{ts}` | Used as a heartbeat. |
| `stat` | `path` | `{exists, isDir, isFile, size, mtimeMs}` | Also on a missing path, with `exists: false`. |
| `list` | `path` | `{names: string[]}` | Sorted names, no `.`/`..`. |
| `listDirs` | `path` | `{names: string[]}` | Directories only. |
| `mkdir` | `path` | — | `mkdir -p`. |
| `copy` | `src`, `dest` | — | Files and directory trees (`cp -r`). |
| `move` | `src`, `dest` | — | `rename`, falls back to copy + delete across filesystems. |
| `remove` | `path` | — | `rm -rf`. |
| `writeText` | `path`, `text` | — | Truncates. |
| `appendText` | `path`, `text` | — | Appends. |
| `shutdown` | — | — | Replies, then exits. |

`Returns` is the `data` payload; `—` means `{}`. Every response is wrapped in
the envelope above, so a failure carries no `data` at all.

Reading files stays on Typora's `path.readText` bridge: it is already fast,
synchronous and dialog-free, so there is no reason to copy file contents through
the helper.

There is deliberately **no `exec` op**. The helper replaces shell commands; it
must not become a shell.

## Security

- Binds `127.0.0.1` only, on an ephemeral port.
- Every op except `/v1/health` requires a 32-byte random token, stored in a
  `0600` file.
- `Host` must be exactly `127.0.0.1[:port]` (DNS rebinding), and `Origin` must
  be absent or `null` (a `file://` webview).
- Request head ≤ 8 KiB, body ≤ 16 MiB, response ≤ 4 MiB, one connection at a
  time, 10 s socket timeout.
- Any local process running as the same user could read the token and connect.
  That grants no privileges the user does not already have — it is the same
  access the plugin had through shell commands.

## Lifecycle

- **On demand** (default): core starts the helper with `serve --daemon`. The
  parent spawns a detached child — stdio on `/dev/null`, its own process group —
  and exits once `runtime.json` is published. Detaching stdio matters:
  `controller.runCommand` resolves only when the child closes its pipes.
- **Idle exit**: after `--idle-timeout` seconds (default 120) without requests,
  the helper removes `runtime.json` and exits. Core sends `ping` every 20 s.
- **Service mode**: `brew services start typora-helper` runs it with
  `--idle-timeout 0`.

Only one helper serves a data dir; a second instance exits immediately.

## CLI

```
typora-helper serve --data-dir <dir> [--port 0] [--idle-timeout 120] [--daemon]
typora-helper --version
```

## Development

```bash
# cross-compile both architectures (works on Windows/Linux too)
zig build -Dtarget=aarch64-macos -Drelease=true
zig build -Dtarget=x86_64-macos -Drelease=true

# unit tests (portable subset outside macOS)
zig build test

# release archives + rendered formula
node scripts/release.mjs --version 0.1.0

# end-to-end smoke test (macOS)
node scripts/smoke.mjs ./zig-out/bin/typora-helper
```

Release: push a `v*` tag. CI builds both architectures, attaches the archives to
the GitHub release, and pushes the rendered formula to
`typora-community-plugin/homebrew-tap`.

## Layout

| Path | Purpose |
| --- | --- |
| `src/server.zig` | HTTP over `std.c` sockets, auth, routing |
| `src/ops.zig` | Filesystem operations |
| `src/sys.zig` | The only place that touches `std.Io` filesystem APIs |
| `src/daemon.zig` | Detached spawn and readiness wait |
| `src/runtime.zig` | `runtime.json` and the single-instance lock |
| `src/http.zig`, `src/jsonw.zig` | Request parsing, JSON writing |
| `homebrew/typora-helper.rb` | Formula template, rendered by CI |
| `scripts/release.mjs`, `scripts/smoke.mjs` | Archives and end-to-end check |

## TCC

Files under `~/Documents`, `~/Desktop` and `~/Downloads` are protected by macOS
TCC. A process started from Typora inherits Typora's grant; a background agent
does not, and the prompt cannot always be shown for a background process. If
the vault lives in a protected folder and the plugin reports `EPERM`, open
**System Settings → Privacy & Security → Files and Folders** and allow
`typora-helper`. Vaults outside protected folders are unaffected.

## License

MIT, same as `typora-community-plugin`. See [LICENSE.md](./LICENSE.md).
