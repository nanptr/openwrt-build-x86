# OpenWrt X86_64

GitHub Actions full source build for **x86_64 软路由（N100 双 2.5G 网口）**，骨架与 `nanptr/openwrt-build`（NanoPi R6C）完全一致：官方 OpenWrt 源码树、同一套包集、同一套 OTA 发布结构。

## Build Target

- Source: 官方 `github.com/openwrt/openwrt`，分支 `openwrt-25.12`；构建按 `openwrt-revision.txt` 里的 SHA 检出（文件为空或取不到该提交时才回落到分支 HEAD），每日检查任务负责推进该 SHA
- Target: `x86/64`，Profile `Generic`
- Rootfs partsize: `1024 MB`
- 产物：`squashfs` + `ext4`（`.img.gz`，`combined` / `combined-efi`；不再构建/发布 `*.iso`）
  - **OTA 与实机刷写镜像为 `*-squashfs-combined-efi.img.gz`**（UEFI 启动；legacy BIOS 机器可用 `*-squashfs-combined.img.gz`）；`ext4` 镜像仍会构建但不作为 OTA 发布镜像

## Build Config

- 主配置：`configs/openwrt-x86-64.config`
- 自定义文件：`files/`
- 工作流：`.github/workflows/build-openwrt.yml`

## Included Features

- LuCI on `nginx`（`luci-nginx`，443 自签证书 + 80 跳转）
- `docker` / `dockerd` / `docker-compose`，cgroup 选项已开
- `luci-app-nikki` + `nikki`（mihomo，feed: OpenWrt-nikki）—— 与 R6C 同一套六出口方案
- `zerotier` + `luci-app-zerotier`
- `luci-app-diskman` / `luci-app-dockerman` / `luci-app-ttyd`（nginx `/ttyd/` 同源反代）/ `luci-app-ota`
- `ddns-scripts` 及 aliyun/cloudflare/dnspod/freedns/godaddy 提供商
- 透明代理内核模块：`kmod-tun`、`kmod-nf-socket`、`kmod-nft-socket`、`kmod-nft-tproxy`
- **网卡驱动：`kmod-igc`（Intel i225/i226 2.5G）+ `kmod-r8169` + `r8169-firmware`（Realtek 2.5G）** —— 两种主流双 2.5G 方案都能起网
- 存储工具：`nvme-cli`、`smartmontools`、`parted`、`e2fsprogs`、`fdisk`、`kmod-usb-storage`/`uas`

## 默认网络（仅首次初始化时写入，见 `files/etc/uci-defaults/99-x86-64-defaults`；已存在 `br-lan` 命名段时不再覆写）

| 项目 | 值 |
|---|---|
| WAN | `eth0`，`dhcp` + `dhcpv6` |
| LAN | `br-lan`（桥 `eth1`），`192.168.10.1/24` |
| ttyd | `127.0.0.1:7681`，nginx 反代 `/ttyd/` |
| ZeroTier | 防火墙 zone `zerotier`，设备名 `ztyous6nse` |

**网口顺序**：x86 的 `eth0`/`eth1` 由 PCI 枚举顺序决定，不同主板可能相反。插上后如果 WAN/LAN 反了，任选其一：

1. 物理调换两根网线
2. 通过 UCI 命名段对调（修改后跨 OTA 升级保留，`99-x86-64-defaults` 检测到已存在 `br-lan` 时不会重置网络配置）：
   ```sh
   uci -q delete network.br_lan_dev.ports
   uci add_list network.br_lan_dev.ports='eth0'
   uci set network.wan.device='eth1'
   uci set network.wan6.device='eth1'
   uci commit network
   reboot
   ```

序号对应关系（`eth0`/`eth1` ↔ 面板上的哪个口）请用 `ip -br link` 的 MAC 与机身丝印/`ethtool -p`（镜像已内置 `ethtool`）对一次，确认后写回本文件。

## OTA

- `files/lib/upgrade/ota.sh` 里 `export_ota_url()` 按 `/etc/openwrt_release` 的 `DISTRIB_TARGET=x86/*` 判定（不再枚举 `board_name`），指向本仓库 Releases
- `/bin/ota` 与 `luci-app-ota` 读取 `version.latest` / `version.index` / `changelog.log` / `ota.footer.html`；请求时按需从 UCI 读取 `nikki` 代理配置（失败自动 `--noproxy '*'` 回落直连），不再使用 `/etc/ota-proxy.conf`
- 工作流仍生成 `fw.json`，仅保留供外部工具参考（`/bin/ota` 与 `luci-app-ota` 不读取 `fw.json`）

## Yamabiko 自动更新

- 工作流：`.github/workflows/check-yamabiko-release.yml`（`Check Yamabiko Release Updates`），每 20 分钟自动运行 `scripts/check-yamabiko-release.sh` 检查上游 `AFK-in-RL/tsubasa` 最新正式版（忽略 draft/prerelease）
- 配套客户端同步：检测到新版本后，确认 `AFK-in-RL/yamabiko` 同版本正式 release 及 `yamabiko-<ver>-linux-amd64.tar.gz` / `SHA256SUMS-<ver>` 资产齐全，校验 SHA256 与 `-version` 后写入内置二进制 `files/usr/share/yamabiko/yamabiko.gz` 并更新 `yamabiko-version.txt`（若客户端资产尚未就绪则安全跳过，等待下次定时检查）
- 自动触发编译：工作流推送 `yamabiko.gz` / `yamabiko-version.txt` 更新提交后，显式通过 `workflow_dispatch`（`gh workflow run build-openwrt.yml --ref main`）触发固件构建；因为 `GITHUB_TOKEN` 的 `git push` 不会触发 `on: push` 工作流
- 手动强制刷新：在 GitHub Actions → `Check Yamabiko Release Updates` → `Run workflow` 中勾选 `force` 即可强制重新下载并校验打包当前版本
- 路由器端平滑升级：OTA 升级固件后，`files/etc/init.d/yamabiko` 的 `ensure_binary` 会对比 ROM 内置二进制与 `/opt/yamabiko/yamabiko` 的 `-version` 输出，版本不一致时自动原子替换并触发 procd 拉起新进程

## 使用

1. 新建仓库（例如 `nanptr/openwrt-build-x86`），把本目录内容推上去
2. Actions → `Build OpenWrt X86_64` → Run workflow
3. 产物：`firmware-x86-64` artifact，以及自动生成的 `openwrt-v<版本>` Release
4. 首次烧写：`*-squashfs-combined-efi.img.gz` 解压后用 `dd`/Rufus/balenaEtcher 写盘（目标盘会被整盘覆盖）
5. 起来后从 R6C 备份恢复 nikki 配置（含 `/etc/config/nikki`）：
   ```sh
   tar -xzf r6c-etc.tar.gz -C / etc/config/nikki etc/nikki etc/nikki-cache
   uci set nikki.mixin.mixin_file_content=1
   uci commit nikki && /etc/init.d/nikki restart
   ```
   - 注意把 `mixin.yaml` 里 6 个 listener 的 `listen: 192.168.10.1` 改成 `0.0.0.0`（x86 上监听 br-lan 地址也可以，但 0.0.0.0 更稳）
   - `/etc/ota-proxy.conf` 已不再存在：OTA 执行时会直接从 `nikki` 的 UCI 配置读取代理端口与凭据，恢复完配置后无需额外生成代理文件

## 与 R6C 仓库的差异

| 项目 | R6C 仓库 | 本仓库 |
|---|---|---|
| Target | `rockchip/armv8` + `friendlyarm_nanopi-r6c` | `x86/64` + `Generic` |
| RTC | `kmod-rtc-pcf8563` | 不需要（x86 有 CMOS） |
| 网卡驱动 | 板载 GMAC | `kmod-igc` + `kmod-r8169` |
| OTA 机型判定 | `friendlyarm,nanopi-r6c`（`board_name`） | `DISTRIB_TARGET=x86/*` |
| 发布镜像 | `*-squashfs-sysupgrade.img.gz` | `*-squashfs-combined-efi.img.gz` |

其余（nikki、docker、zerotier、diskman、ttyd、ota、ddns、uci-defaults 主体逻辑）保持一致，方便两台机器共用一套运维习惯。
