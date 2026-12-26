# arch-install

在官方 Arch Linux ISO 里联网后，下载并运行 [install.sh](install.sh) 即可安装 x86_64 UEFI 服务器。无需克隆仓库、编辑配置或另装工具。英文向导在清盘前收集配置和密码。确认后脚本自动分区、安装、配置引导、验证并卸载，最后询问是否重启。

> [!CAUTION]
> **这是整盘安装。确认后，目标磁盘上的所有分区、原有 EFI 引导文件和数据都会丢失。** 先备份并核对型号、容量、序列号。脚本不保留双系统，不提供磁盘加密、数据恢复或断点续装。不要在需要保留数据的磁盘上试运行正式安装。

## 快速开始

1. 从 [Arch Linux 官网](https://archlinux.org/download/) 下载并验证近期的 x86_64 ISO。关闭 Secure Boot，选择 64 位 UEFI 启动。在 ISO 自动登录的 root 终端操作，无需先分区或挂载磁盘。
2. 连接网络。有线 DHCP 通常自动连接。无线可运行 `iwctl`，用 `device list` 查看设备，再用 `station wlan0 connect "SSID"` 连接，最后输入 `exit`。将 `wlan0` 和 `SSID` 换成实际值。
3. 在安装环境的 `/root` 下载脚本并启动向导。只需要这个文件。

```bash
cd /root &&
curl -fL --proto '=https' --retry 3 --remove-on-error \
  -o install.sh https://raw.githubusercontent.com/akioruri/arch-install/main/install.sh &&
bash install.sh
```

链接指向 [GitHub 上的 main 分支](https://github.com/akioruri/arch-install/blob/main/install.sh)。下载失败时 `&&` 会阻止后续执行。不要使用 `curl | bash`，向导需要从终端读取输入。ISO 默认的 Zsh 也请显式执行 `bash install.sh`。

如需在运行前审阅代码或固定版本，可单独下载，将 URL 中的 `main` 换成已核对的完整提交 SHA。

```bash
curl -fL --proto '=https' --retry 3 --remove-on-error \
  -o /root/install.sh https://raw.githubusercontent.com/akioruri/arch-install/main/install.sh
less /root/install.sh
bash /root/install.sh --check
```

## 三种运行方式

| 命令 | 行为 |
|---|---|
| `bash install.sh` | 正式安装。必须先填写设置、选盘并输入清盘确认短语。`--install` 与无参数相同 |
| `bash install.sh --plan` | 只填写和预览配置，不选盘、不查仓库、不询问密码 |
| `bash install.sh --check` | 在 ISO 中选择磁盘、检查设备、时间、仓库和软件包，不询问密码、不分区、不格式化。可用 `--check --disk /dev/vda` 指定待检查的整盘 |

预检会在 ISO 的 `/run` 中准备临时 pacman 数据库和缓存，等待安装介质的签名密钥环就绪，下载仓库数据库和社区密钥环包。它不会事先下载所有系统包。正式安装会利用本次运行的缓存，下载失败最多自动重试两次，请保持联网和供电。

预检和正式安装都会在 ISO 的 `/run/systemd/timesyncd.conf.d/` 写入临时配置并重启 `systemd-timesyncd`，使用 `cn.pool.ntp.org` 对时。临时配置随重启消失。若对时失败，脚本会显示 UTC 时间。输入 `r` 重启对时服务并立即重试，回车或 `q` 退出。只有核对时间准确后才可输入 `c` 继续，这会解除 ISO 中可能阻塞密钥环初始化的时间等待。

新系统会启用 `systemd-timesyncd`，并在 [时间同步配置](https://man.archlinux.org/man/timesyncd.conf.5.en) `/etc/systemd/timesyncd.conf.d/90-arch-install.conf` 中写入同一地址。时区仍由你在向导中选择。

## 安装向导

设置中仅官方镜像源可按回车采用默认值。主机名、用户名和时区都必须自行输入。脚本运行时使用 `C.UTF-8`，新系统使用 `en_US.UTF-8`。新系统沿用 [Arch 默认的美式控制台键位](https://wiki.archlinux.org/title/Linux_console/Keyboard_configuration)。在 ISO 中临时运行过 `loadkeys` 的用户请注意密码中符号的键位。

| 提示 | 输入 |
|---|---|
| Hostname | 1–63 位小写字母、数字或连字符，首尾不能是连字符 |
| Username | 普通用户，使用小写字母或下划线开头，最多 31 位。不能使用 root 或与已有用户、组重名 |
| Time zone | 例如 `Asia/Shanghai` 或 `UTC`。可事先用 `timedatectl list-timezones` 查询 |
| Swap size | 1–999 的整数，单位 GiB。建议至少 4 GiB |
| Official mirror | 回车或 `cernet` 使用 CERNET，`live` 使用 ISO 中启用的 HTTPS 镜像，`tuna` 使用清华镜像 |
| Enable SSH | `y` 安装并启用 OpenSSH，禁止 root 远程登录，允许普通用户密码登录。公网主机建议先选 `n`，配置密钥后再开放 SSH |
| Build fallback initramfs | `y` 增加一个包含更多驱动的备用启动项，与正常启动项共用同一内核 |
| Enable multilib | `y` 启用官方 32 位软件仓库。纯 64 位服务器通常选 `n` |
| Network after reboot | `dhcp` 有线自动获取地址，`static` 有线固定 IPv4，`wifi` 为 WPA2 个人网络 |
| Disk number | 按编号选择整盘，无默认项。`q` 退出 |

**网络配置**只应用到新系统。固定 IPv4 需要选择网卡并填写 CIDR 地址、同子网网关和 DNS，连接绑定网卡 MAC。Wi-Fi 需要填写 SSID，稍后输入两次 WPA2 口令（8–63 字节）或 64 位十六进制预共享密钥。脚本不读取 ISO 中保存的无线凭据。NetworkManager 的连接文件保存在 `/etc/NetworkManager/system-connections/`，权限为 `0600`。其中的 Wi-Fi PSK 等同于可用的网络凭据，请保护好它。企业无线、PPPoE、VLAN 和桥接不在向导支持范围内。

**复核计划**时，`e` 重新填写配置，`d` 只换磁盘，回车或 `q` 取消，`c` 继续设置密码。

**账户密码**分别输入两次，不回显。脚本不限制长度、字符或复杂度，允许 root 和普通用户使用相同密码，也接受纯空格或空输入。连续两次回车会设置空密码。建议使用不同的强密码，尤其是启用 SSH 时。系统登录策略仍然生效，空密码可能无法登录。

安装器通过 ISO 自带的 Python 和 libxcrypt 为两个账户分别生成带随机盐的 yescrypt 哈希，通过标准输入交给目标系统的 `chpasswd -e`。明文密码不写入配置文件、命令参数或进度日志。如果输入超出 [libxcrypt 能处理的范围](https://man.archlinux.org/man/crypt.3.en)，向导会在清盘前要求重新输入。

**最终确认**时，只有输入屏幕要求的完整短语（例如 `ERASE /dev/vda`）并通过设备复核才开始写盘。确认后无需值守，不要热插拔磁盘或并行挂载。安装失败时不要直接重新运行，重新确认会再次清盘。

计划会显示包的预计下载量，以及采用以下哪一种下载方式。

- **内存充足**：确认后先将全部包下载到 ISO 的临时文件系统中并验签，再复核目标盘、分区和格式化。下载或验签失败时不会触碰目标盘。
- **内存不足**：计划会明确显示 `AFTER formatting`。确认后先分区，再用新系统的缓存目录下载并验签，失败时磁盘已被修改。不能接受这一风险时，请在确认前退出并增加内存。

两种方式都用同一份仓库索引和已验签的包执行 `pacstrap -K`。下载重试不会重复执行分区。请以实际计划为准，内存大小、ISO 的临时文件系统剩余空间和当时的软件包大小都会影响选择。

## 磁盘和引导

使用可完全清空的非 USB、非移动、可写独立磁盘。目标容量最低为 Swap 加 25 GiB，建议给根文件系统留出至少 32 GiB。例如 4 GiB Swap 可配 40 GiB 以上磁盘。要求 `/mnt` 为空且没有子挂载。

- 支持常见的 SATA/SCSI、VirtIO、Xen、NVMe 和 MMC 整盘。已挂载、用作 Swap、被映射设备或 loop 占用的磁盘会被拒绝。
- 检查磁盘签名，拒绝 LUKS、LVM、RAID、多设备 Btrfs 和未知存储类型。**未挂载的普通文件系统仍可能包含重要数据**，请自行核对备份。
- 清盘前再次检查设备号、容量、型号、序列号、WWN 和内核磁盘序号，防止误操作。重建分区表和文件系统不等于安全擦除数据。

| GPT 分区 | 格式 | 用途 |
|---|---|---|
| 1 | FAT32，1 GiB | EFI 系统分区，挂载至 `/boot` |
| 2 | Linux Swap | 安装期间启用，结束时停用，首次启动后通过 fstab 启用 |
| 3 | Btrfs，剩余空间 | zstd:3 压缩。按文件系统 UUID 和子卷路径挂载 |

`@`、`@home`、`@log`、`@pkg` 和 `@snapshots` 分别挂载到 `/`、`/home`、`/var/log`、`/var/cache/pacman/pkg` 和 `/.snapshots`。只准备快照子卷，不会自动创建或清理快照。

安装 systemd-boot，尝试在固件中注册 Linux Boot Manager，并保留标准 `EFI/BOOT/BOOTX64.EFI` 路径。固件拒绝写入或无法确认启动项时会提示手动选盘。引导菜单等待 4 秒，默认启动 Arch Linux。启用 systemd-boot 更新服务，设备支持 discard 时启用定期 TRIM。

## 仓库与软件

默认官方镜像写入 `/etc/pacman.d/mirrorlist`。

```ini
Server = https://mirrors.cernet.edu.cn/archlinux/$repo/os/$arch
```

基础软件包取自官方仓库。无论选择哪个官方镜像，预检都会检查以下第三方仓库，并将它加入 `/etc/pacman.conf`，安装时一并引入 `archlinuxcn-keyring`。

```ini
[archlinuxcn]
Server = https://mirrors.cernet.edu.cn/archlinuxcn/$arch
```

保留包签名校验，不额外信任个人密钥。安装后复核两个密钥环的信任和撤销名单，[撤销记录优先](https://man.archlinux.org/man/pacman-key.8.en)。发现不一致时，自动执行一次 `pacman-key --populate archlinux archlinuxcn` 并复核，仍不通过就停止。

安装 Linux 内核、固件、对应 CPU 微码、Btrfs 与 EFI 工具、NetworkManager、sudo、Nushell、Starship、Helix、Git 和手册等。普通用户使用 Nushell 并加入 wheel，sudo 要求密码。没有桌面环境或 AUR 助手。

安装器不依赖 QEMU。在虚拟机内检测到 `org.qemu.guest_agent.0` 端口时，才会在目标系统安装 `qemu-guest-agent`。

## 验收与故障排查

出现 `Reboot now? [y/N]` 表示安装检查和卸载都已完成。输入 `y` 重启，移除 ISO 或在固件中选择目标盘。回车或输入 `n` 留在安装环境。失败时脚本尝试卸载本次挂载并关闭本次启用的 Swap，不会自动重启，也不会回滚分区。

| 现象 | 处理方式 |
|---|---|
| curl 返回 404 | 检查仓库、分支和文件名，确认对应版本已推送且可公开读取 |
| NTP 无法同步 | 用 `timedatectl timesync-status` 查看服务器和收包数。用 `getent ahostsv4 cn.pool.ntp.org` 检查 DNS，确认代理或防火墙允许 NTP 流量（UDP 123）。修复后按 `r` 重试 |
| 仓库预检失败 | 检查网络、时间与 ISO 版本。`r` 重试，`m` 更换官方镜像。更换官方镜像不会改变 archlinuxcn 的地址 |
| 密钥环或签名错误 | 使用近期官方 ISO，核对时间及镜像同步状态。不要关闭签名检查 |
| `Reconciling trust and revocations` | 两个密钥环的导入结果需要复核。请等待脚本重新应用信任和撤销名单，检查失败时不要强行重启 |
| 安装时提示 `directory permissions differ on /mnt/boot/` | 脚本用 `umask=0077` 挂载 EFI 分区以限制访问。如果只提示预期的 0700 与 0755 差异，可继续 |
| `findmnt` 提示 systemd 仍使用旧的 fstab | 安装阶段若只有这条警告且解析和校验错误均为 0，新系统首次启动会读取新表。无需重载 ISO 的服务 |
| mkinitcpio 提示找不到 `/etc/vconsole.conf` | 使用系统默认控制台键位，未单独写入键盘布局 |
| `Possibly missing firmware` | 若仅备用镜像报告且机器不使用该硬件，可继续。若默认镜像也报告，请按 [mkinitcpio 指南](https://wiki.archlinux.org/title/Mkinitcpio#Possibly_missing_firmware_for_module_XXXX) 核对所需固件 |
| 安装期间失败 | 记录终端的第一条错误和屏幕提示的 `/run/arch-install.*/stages.log` 路径。用 `lsblk -f`、`findmnt`、`swapon --show` 确认现场。ISO 内的日志重启后消失 |
| 固件没有启动项 | 选择目标盘或 `EFI/BOOT/BOOTX64.EFI`，也可以手动添加 `EFI/systemd/systemd-bootx64.efi` |
| 默认启动项无法启动 | 已启用 fallback 时在菜单中选择备用项。仍失败则重新进入 ISO 检查文件系统及引导配置 |

首次进入新系统，用普通用户登录后检查以下命令。进度记录位于 `/root/arch-install.log`，只包含阶段和时间，不包含完整终端输出。

```bash
sudo -v
sudo bootctl status
findmnt -t btrfs,vfat
swapon --show
systemctl --failed
systemctl is-active NetworkManager systemd-timesyncd
timedatectl timesync-status
nmcli device status
```

若启用 SSH，再检查 `systemctl is-active sshd` 和 `sudo sshd -T`，并从另一台设备测试普通用户登录。安装阶段的离线检查不能替代真实重启和远程连通性测试。

## 开发与参考

```bash
bash -n install.sh
bash install.sh --self-test
shellcheck install.sh
```

内置测试使用模拟数据，不格式化磁盘或重启机器。修改安装逻辑后，请用一次性 UEFI 虚拟机测试完整安装、移除 ISO 后启动、普通用户登录和 sudo。

[官方安装指南](https://wiki.archlinux.org/title/Installation_guide) · [Btrfs](https://wiki.archlinux.org/title/Btrfs) · [systemd-boot](https://wiki.archlinux.org/title/Systemd-boot) · [mkinitcpio](https://wiki.archlinux.org/title/Mkinitcpio) · [pacman](https://man.archlinux.org/man/pacman.8.en) · [CERNET Arch Linux CN](https://help.mirrors.cernet.edu.cn/archlinuxcn/)

[MIT License](LICENSE)
