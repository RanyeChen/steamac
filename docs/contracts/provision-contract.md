# Provision 契约（provision-contract）

> 对应源码注释中的 `local://provision-contract.md`，版本 **Payload v1**。
> 定义首次开机（first boot）时，主机如何把一个空白磁盘格式化为可用的 SteamOS 磁盘。主机端实现见 `ProvisionPayload.swift`、`Provision.swift`、`DiskCreator.swift`，客户机端实现见 `guest/initramfs/init` 的 "provisioning" 段。

## 1. 整体流程

1. 主机（`DiskCreator`）创建一个 GPT 磁盘：分区表与各分区已就位，但除 `rootfs-A` 外其余分区为空（全部清零）。
2. 主机生成一个**只读 payload 磁盘**，在标准布局中作为 `vdc` 附加在内核参数 `steamac.provision=1` 之后。
3. 客户机 initramfs 检测到 payload，从其中格式化并填充空白分区。
4. 客户机通过 `fx.progress`（或 hvc0）上报 `provision <pct> <text>`，完成后发 `provision done`。
5. 主机收到 `done` 后删除 payload 文件；此后每次引导都不再附加。

payload 路径约定：主磁盘 `/x/steamos.img` → payload `/x/steamos.provision.img`。

## 2. Payload 磁盘镜像格式

- 从字节 0 开始是一个**未压缩的 cpio "newc"（SVR4，无 CRC）归档**。
- 归档结束后**零填充到 1 MiB 的整数倍**。
- 归档成员（按顺序）：

| 成员 | 说明 |
|---|---|
| `provision.env` | 第一个成员；客户机通过 cpio newc magic + 首个文件名识别整个 payload。 |
| `rootfs.caibx` | 根文件系统的 casync index（原子更新索引），provision 后存入 `var-A/lib/steamos-atomupd/rootfs.caibx`。 |
| `TRAILER!!!` | cpio 结束标记。 |

cpio 成员属性：普通文件、模式 0644、uid/gid 0、mtime 0。

## 3. provision.env 字段

shell 可 source 风格的 `KEY='value'` 行（每行一个，单引号包裹）。**客户机只做解析、绝不 source**，以避免注入。

| Key | 内容/校验 |
|---|---|
| `PROVISION_VERSION` | 固定 `1`；其他值拒绝。 |
| `STEAMOS_BUILDID` | 非空；必须与 `rootfs-A` 携带的构建 ID 一致。 |
| `STEAMOS_VERSION` | SteamOS 版本号。 |
| `STEAMOS_BRANCH` | 分支名。 |
| `ROOTFS_SHA256` | 根文件系统摘要。 |
| `HOSTNAME` | 正则 `[a-zA-Z0-9-]{0,63}`。 |
| `PASSWORD_HASH` | 空字符串，或 SHA-512 crypt（`$6$` 前缀）；其他形式拒绝。 |
| `MACHINE_ID` | 32 位小写十六进制（systemd machine-id 格式）。 |
| `DISK_GUID` | 磁盘 GPT GUID，必须与实际磁盘一致。 |
| `PARTUUID_ESP` | esp 分区 UUID。 |
| `PARTUUID_EFI_A` / `PARTUUID_EFI_B` | efi 槽 UUID。 |
| `PARTUUID_ROOTFS_A` / `PARTUUID_ROOTFS_B` | 根文件系统槽 UUID。 |
| `PARTUUID_VAR_A` / `PARTUUID_VAR_B` | var 槽 UUID。 |
| `PARTUUID_HOME` | home 分区 UUID。 |

所有值都不得包含单引号或换行，否则主机生成阶段即报错。

## 4. 客户机校验与安全

- 解析后逐字段校验：`PROVISION_VERSION=1`、`MACHINE_ID` 格式、`PASSWORD_HASH` 前缀、`HOSTNAME` 格式、所有 UUID 合法性。
- **磁盘一致性**：payload 描述的 `DISK_GUID` 与各 `PARTUUID_*` 必须与承载 esp 的实际磁盘完全匹配，任一不符即拒绝，防止把 A 盘的 payload 用到 B 盘。
- 构建匹配：`rootfs-A` 必须是 payload 指定的 `STEAMOS_BUILDID`，否则拒绝。
- provision 结果落盘位置：
  - `var-X/lib/overlays/etc/{upper,work}`：upper 内放 shadow（payload 密码哈希）、sshd 启用、machine-id、hostname（仅当与镜像不同）。
  - `var-A/lib/steamos-atomupd/rootfs.caibx`：存入 payload 的 caibx。
- 当 payload 不带密码哈希（发布磁盘）时不写 upper shadow，保持系统默认。

## 5. 幂等性与失败处理

- 最后一步才写 `esp:/steamac/provisioned` 标记，因此该标记是"完成"的唯一权威。
- 若标记已存在且属于当前 payload：跳过（重复引导安全）；若属于其他 payload：拒绝重新格式化。
- 在 `done` 之前中断（含断电、杀进程）：下次带 payload 引导会重新 provision，不会产生半完成状态。
- 失败时发 `provision failed <reason>`：
  - 未 provision 的磁盘不会被引导，也不会循环；客户机直接关机，下次带 payload 重试。
  - 主机保留 payload 文件，不删除。
- 可选 `steamac.shell=1` 内核参数在失败时进入调试 shell。

## 6. 结果上报行

通过 `fx.progress` 端口（hvc0 上同内容以 `steamac-provision: ` 前缀输出）：

| 行 | 语义 |
|---|---|
| `provision <pct> <text>` | 进度，pct 0...100。 |
| `provision done` | 成功；主机随后删除 payload。 |
| `provision failed <reason>` | 失败，payload 保留。 |

## 7. Config Payload v1（SSH 密码，独立于首次 provision）

启用 SSH 后，主机用同一 cpio newc 格式生成一个独立的 config 磁盘（运行目录内 `config.img`，1 MiB 对齐），以 `steamac.config=1` 只读附加。

- 唯一成员 `config.env`，字段：
  - `CONFIG_VERSION='1'`
  - `DISK_GUID='<磁盘 GUID>'`（同样校验与实际磁盘一致）
  - `PASSWORD_HASH='<SHA-512 crypt 哈希>'`
- 结果行：`config applied` 或 `config failed <reason>`（hvc0 前缀 `steamac-config: `）。
- 失败则下次启动重新应用；成功后主机把该磁盘密码状态标记为 applied。

## 8. 密码与密钥工程要点

- 客户机密码哈希为 **SHA-512 crypt（`$6$`，glibc crypt / `openssl passwd -6`）**，默认 5000 轮；盐为 16 字符。
- 明文密码只存在于主机 **Keychain**（generic password，service 为 `<settings domain>.guest-password`，account 为磁盘 GUID）；客户机永远只收到哈希。
- 密码使用安全随机数生成（`SecRandomCopyBytes`，拒绝采样保证均匀），字母表剔除易混淆字符（0/O、1/l/I）。
- 机器 ID 由随机 UUID 去横线得到，避免多实例 machine-id 冲突。
