# 自编固件：从纯上游构建 G7615AV5

这台光猫自己用的固件。上游 `fxfall/ZWRT` 的一个固定提交，加上本工具包的 ZTE-BootWeb 支持、honk、AdGuard Home 和 Vantage 主题。

构建逻辑全部在 [`scripts/build_g7615av5_selfmaint.sh`](../scripts/build_g7615av5_selfmaint.sh)。GitHub Actions 和本地跑的是同一个脚本，所以本地跑通一遍，就等于 GitHub 上的每个步骤都走过了。

## 在 GitHub 上构建

仓库页面 Actions → **Build ZWRT G7615AV5 (self-maintained)** → Run workflow。公开仓库不扣 Actions 额度。

产物是一个 artifact：`zwrt-g7615av5-selfmaint-<上游短提交号>`。

| 文件 | 内容 |
| --- | --- |
| `…-squashfs-sysupgrade-<短提交号>.bin` | 刷机镜像 |
| `…-<短提交号>.manifest` | 镜像里每个包的版本 |
| `SHA256SUMS` | 校验值 |
| `build-summary.txt` | 上游提交、各项固定版本、内核和系统分区大小、可写空间估算 |
| `build-config.txt` | 最终生效的完整配置 |
| `packages-selected.txt`、`forbidden-packages.txt`、`compile-units.txt` | 选中的包、不许出现的包、实际编译的包 |

构建失败时另有一个 `…-diagnostics` artifact，带编译日志。源码包、编译器缓存和工具链在失败时也会保存，第二次运行从断点接着编。

## 在本地构建（WSL 或 Linux）

```sh
git clone -b dev https://github.com/heaven-1314/ZWRT-G7615AV5.git toolkit
git clone https://github.com/fxfall/ZWRT.git zwrt
git -C zwrt checkout "$(bash toolkit/scripts/build_g7615av5_selfmaint.sh --show-pins | sed -n 's/^UPSTREAM_SHA=//p')"
bash toolkit/scripts/build_g7615av5_selfmaint.sh zwrt
```

- 只走不编译的步骤：在最后一行前面加 `STOP_AFTER=5`。
- 构建中断了：再跑一遍同样的命令，已编好的部分不会重来。
- 结果在 `release_assets/`，日志在 `diagnostics/`。

依赖和 workflow 里装的是同一批（Ubuntu 22.04 / 24.04 的包名）：autoconf automake autopoint binutils bison build-essential bzip2 ccache cmake cpio curl device-tree-compiler flex gawk gettext git gperf help2man intltool libelf-dev libglib2.0-dev libgnutls28-dev libgmp-dev libltdl-dev libmpc-dev libmpfr-dev libncurses-dev libpython3-dev libreadline-dev libssl-dev libtool libyaml-dev ninja-build p7zip p7zip-full patch pkgconf python3 python3-docutils python3-ply python3-pyelftools re2c rsync squashfs-tools swig texinfo unzip wget xxd zlib1g-dev zstd file gcc-multilib g++-multilib lib32gcc-s1 libc6-dev-i386

## 换一个上游提交

1. 改 `scripts/build_g7615av5_selfmaint.sh` 顶部的 `UPSTREAM_SHA`。必须写完整的 40 位提交号，短号 `git fetch` 取不到。
2. 先在本地跑一遍 `STOP_AFTER=5`，看包清单是否全部解析、`compile-units.txt` 里有没有多出不相干的东西。
3. 再到 GitHub 上跑一次完整的。
4. 镜像出来后，先拿光猫现有的系统检查一遍新镜像，再考虑刷。

脚本自己会拦住的情况：

| 情况 | 脚本的处理 |
| --- | --- |
| 上游的 mac80211 版本变了 | 停下。`patches/mac80211/` 是按 `MAC80211_VERSION` 验证的，要重新验证补丁 |
| 工具包的 BootWeb 补丁对不上上游文件 | `apply_bootweb_support.sh` 直接报错 |
| 要的包被构建系统丢掉，或说好不要的包又出现 | 停下，列出包名 |
| 会连带编出 Python、msmtp、nail 这类不相干的包 | 停下，列出包名 |
| honk 官方二进制的校验值和固定的不一致 | 停下 |
| 内核条目超过板级定义的 16 MiB | 停下 |
| 镜像里的文件和清单不符（缺文件、权限不对、honk 程序被改动） | 停下 |

## 镜像里有什么

**基线**

- 上游 `fxfall/ZWRT`，提交写在脚本顶部
- ZTE-BootWeb 支持：在线 `sysupgrade`、`zte-boot` 切换启动模式、恢复台
- 工具包的首次开机调优（ZRAM 算法、国内 NTP 服务器、局域网 NTP 重定向、FTP 默认不监听）

**界面**

- Vantage 主题、仪表盘、中文包，默认主题
- Bootstrap 主题留作后备
- LuCI 走 HTTPS，中文语言

**代理和 DNS**

- honk（内核带 BTF；程序是官方 ARM64 静态版，版本和校验值固定在脚本里）和它的管理页，默认不启动
- AdGuard Home 和它的管理页，默认不启动
- Prism、FlowProxy，默认不启动

**存储和共享**

- USB 存储驱动，ext4、exFAT、NTFS、FAT32，自动挂载
- Diskman、Samba4（插上的盘自动共享）、vsftpd

**网络工具**

- DDNS、UPnP、WOL、IPTV、Lumen、NPU 行为审计

**诊断和命令行**

- ZRAM、BBR、连接查看工具、bash、curl、htop、iperf3、nano、unzip、timeout、sftp、lsblk、blkid

**不带**

FileTransfer、CIFS 挂载、Argon、WinBox、Design、CPU 调频页、TTYD、ramfree、vlmcsd、OpenVPN、fwupdate、usteer、Btrfs、默认开启 FTTR 主光猫和 Mesh 的脚本。

MaoFan 主题没有源码包，刷完后用离线包装。

## 几处刻意的安排

- **不用作者的 ZWRT-Mod**：它多出来的主要是 FTTR 从机和 Mesh，单机用不上。上游的 Wi-Fi 断流修复在纯上游里。
- **两个用不到的子包从软件源里删掉**：`i2c-tools` 里的 `python3-smbus` 和 `smartmontools` 里的 `smartd-mail`。它们不进镜像，但留着就会让构建连带编出整套 Python 和邮件工具。
- **honk 用官方二进制，不从 Rust 源码编**：省掉 Rust 工具链和半个多小时。校验值写死，官方换包就会停下。
- **内核开 BTF**：honk 的 eBPF 程序需要。代价是内核变大，所以脚本会检查内核条目不超上限。
- **仓库里不放任何个人信息**：PON 认证、拨号账号、Wi-Fi 密码、订阅都不进这个仓库，也不进构建日志。
