# Overlay 契约（overlay-contract）

> 对应源码注释中的 `local://overlay-contract.md`。
> 定义 FX Steam Launcher 主机（macOS）与客户机（SteamOS）之间通过 **virtio-console 多端口**交换的全部消息。主机端实现见 `host/launcher/Sources/steamac-vm/`，客户机端实现见 `guest/progress-agent/`。

## 1. 传输与编码总则

- 所有端口都是 virtio-console 字符设备，挂载在客户机 `/dev/virtio-ports/<name>`，主机在 `VM.swift` 中通过 `krun_add_virtio_console_multiport` 注册。
- 消息是**面向行的文本协议**：一条消息一行，以换行符结束；字段以单个空格分隔。
- 二进制数据（光标位图、日志包、profiles JSON）使用 **Base64** 承载，不允许裸字节进入行协议。
- 整数为十进制；百分比为 `0...100`，`-1` 表示不确定（indeterminate）。
- 两端都必须**前向兼容**：遇到无法识别的动词或多余字段时静默忽略，不得报错或断开（主机端 `default: break // forward compatible`）。
- 端口以非阻塞方式打开；客户机代理主循环每 200 ms 一个 tick，不允许阻塞会话。

## 2. 端口清单

| 端口 | 客户机服务/模式 | 用途 |
|---|---|---|
| `fx.progress` | `fx-progress-agent.service`（默认模式） | 引导进度、焦点、游戏生命周期、光标、心跳、日志、profiles 等（本文件主体） |
| `fx.clock` | `clock-sync`（`fx-clock-sync.service`） | 主机在挂起恢复后向客户机同步墙钟 |
| `fx.sleep` | `sleep`（替换 systemd-sleep） | 客户机睡眠请求 → 主机暂停整个 VM |
| `fx.pad`、`fx.pad2…` | `pad`（`fx-pad@.service`） | 主机手柄 → uinput/uhid，震动回传 |
| `fx.clipboard` | `clipboard`（`fx-clipboard-agent.service`） | 双向剪贴板（文本/图像） |
| hvc0 | 内核控制台 | 内核与 initramfs 控制台输出，主机以 pty 读取 |

## 3. 客户机 → 主机（fx.progress）

### 3.1 引导与就绪

| 消息 | 语义 |
|---|---|
| `stage <id> <percent> <text>` | 阶段进度。id 取值：`session`、`steam-check`、`steam-download`、`steam-install`、`steam-start`；`percent=-1` 表示不确定。text 为固定阶段文案，主机按 UI 语言本地化。 |
| `log <text>` | 明细行，例：`583 / 662 MB · 12.4 MB/s`。 |
| `ready` | Steam UI（桌面模式下为桌面）已上屏。**每次引导最多发一次**（以 `/tmp` 内 boot_id 标记），重启的会话/代理直接进入运行态。 |
| `shutdown <poweroff\|reboot>` | 系统关机导致会话结束。 |

### 3.2 焦点与游戏生命周期

| 消息 | 语义 |
|---|---|
| `focus steam [<w>x<h>]` | 焦点在 Steam UI（gamescope 应用号 0 或 769）。 |
| `focus game <appid> [<w>x<h>]` | 焦点在某游戏；末尾的 `<w>x<h>` 是光标所在表面的尺寸。 |
| `focus desktop [<w>x<h>]` | 带尺寸：桌面模式 Plasma 窗口；裸 `focus desktop`：会话在无系统关机情况下结束。 |
| `game <appid> <name>` | 游戏显示名（来自 appmanifest），每个 appid 每次引导一次，在首次 `game-start` 或 `focus game` 之后。 |
| `game-start <appid>` | 首个 Steam scope 出现（含代理启动时已在运行的情况）。 |
| `game-exit <appid>` | 最后一个 Steam scope 消失。appid 0、769 不参与统计。 |
| `game-mem <appid> <anon_kib> <guest_used_kib>` | 每 5 秒：scope 匿名内存合计、客户机 `MemTotal - MemAvailable`，单位 KiB。 |
| `game-proton <appid> <version>` | 可读 compatdata 版本时每轮一次：首行首个 token，可打印 ASCII，长度 ≤ 64。 |
| `game-gfx <appid> dxmt\|vulkan` | 紧跟 game-proton，来自该 Proton 的 DXMT 标记。 |
| `game-frozen <appid>` / `game-thawed <appid>` | 冻结生效 / 游戏被解冻。 |
| `profiles-ok <sha256> applied\|pending` | 回显收到的 JSON 摘要；`pending` 需要重启 Steam。 |

### 3.3 心跳与光标

| 消息 | 语义 |
|---|---|
| `alive <uptime_ms> <loadavg1>` | 心跳，代理启动后每秒一次。 |
| `cursor-ready` | 端口已打开；主机据此重发光标跟踪策略。 |
| `cursor 0\|1` | 焦点游戏的光标是否可见。 |
| `cursor-image <w> <h> <xhot> <yhot> <base64>` | X 光标位图（BGRA），变化时发送；主机校验 w/h ≤ 256、解码字节数等于 `w*h*4`。 |
| `cursor-pos <x> <y> <win_w> <win_h>` | 光标在焦点游戏 X 窗口内的位置。 |
| `cursor-report <appid> <x> <y> <win_w> <win_h>` | 已知位置（含空白光标）。 |

### 3.4 日志包

响应主机的 `collect-logs`：

- `logs-begin`：开始打包。
- `logs <base64>`：日志数据块，可多条。
- `logs-end`：打包完成。
- `logs-failed`：打包失败。

## 4. 主机 → 客户机（fx.progress）

| 指令 | 语义 |
|---|---|
| `collect-logs <id>` | 请求日志包；工作线程处理，结果从主循环发出，生命周期任意阶段都可响应。 |
| `compact-disk <id>` | 经 `fx-compact-disk.service` 对根文件系统 fstrim，回收稀疏镜像空间。 |
| `reclaim-memory <id>` | 经 `fx-reclaim-memory.service` 执行 drop_caches + compact_memory，通过 free page reporting 归还内存。 |
| `freeze-game <appid>` / `thaw-game` / `still-background` | 启动器进入后台时暂停焦点游戏，回前台时解冻。 |
| `profiles <base64-json>` | 下发每游戏配置。 |
| `launch <appid>` | 启动游戏。 |
| `restart-steam` | 重启 Steam（profiles 串行后台 worker）。 |
| `keyboard-layout <index> <layout[(variant)]>...` | 设置键盘布局（只保留最新任务的 worker）。 |
| `cursor-track 1\|0` | 开关光标 X 跟踪（默认关）；开启时在连接重建后重新同步完整快照。 |

## 5. hvc0 控制台特殊行

initramfs 与 provision 阶段 progress-agent 尚未运行，结果通过 hvc0 报告，主机识别以下前缀：

- `steamac-provision: <...>`：首次开机 provision 结果（见 provision-contract）。
- `steamac-config: <...>`：config payload 结果。
- `steamac-init: switching to rootfs-<slot>`：A/B 槽切换提示。
- 另识别 `Welcome to SteamOS`、`Reached target Graphical Interface`、`[  OK  ]` 等系统行以驱动主机引导进度条。

## 6. 生命周期状态机

1. 端口缺失（更旧的启动器）：代理静默退出（exit 0）。
2. 发出 `stage session 100`，跟踪 Steam bootstrapper 日志（支持任意语言）与 X11 窗口列表，直到某个 Steam UI 窗口全屏并获焦持续 1.5 秒 → 发 `ready`。桌面模式下 Plasma 窗口获焦即 `ready`。
3. `ready` 每引导最多一次。
4. 运行态在 X 连接与心跳 timerfd 上 `ppoll`：上报焦点变化，等待关机。
   - SIGTERM：约 1.5 秒内判定 → `shutdown <kind>`；若仅会话结束则发裸 `focus desktop`，随后关端口、exit 0。

## 7. 调试环境变量（客户机代理）

| 变量 | 作用 |
|---|---|
| `FX_PROGRESS_PORT=<path>` | 写到指定路径而非 virtio 端口（普通文件/FIFO/字符设备）。 |
| `FX_PROGRESS_STEAM_LOG=<path>` | 指定跟踪的 bootstrapper 日志。 |
| `FX_PROGRESS_FORCE=1` | 忽略每引导一次的 ready 标记。 |
| `FX_PROGRESS_STEAM_ROOT=<dir>` | Steam 根目录（默认 `~/.local/share/Steam`）。 |
| `FX_PROGRESS_CGROUP_ROOT=<dir>` | 覆盖用户管理器 cgroup 根。 |
