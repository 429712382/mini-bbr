# mini-bbr

面向小内存 VPS 与受限容器环境的纯 POSIX `/bin/sh` 交互式调优面板，零额外依赖，原生兼容 **Alpine Linux (BusyBox / OpenRC)**、**Debian / Ubuntu (systemd)** 以及 **KVM / Incus / LXC**。

## 一键安装并启动

通用方式（支持 `curl` 的系统，强制 IPv4 拉取）：

```sh
curl -4 -fsSL [https://raw.githubusercontent.com/429712382/mini-bbr/main/bbr.sh](https://raw.githubusercontent.com/429712382/mini-bbr/main/bbr.sh) -o /usr/local/bin/bbr && chmod +x /usr/local/bin/bbr && bbr
```

精简 Alpine 未安装 `curl` 时（使用内置 BusyBox `wget`）：

```sh
wget -qO /usr/local/bin/bbr [https://raw.githubusercontent.com/429712382/mini-bbr/main/bbr.sh](https://raw.githubusercontent.com/429712382/mini-bbr/main/bbr.sh) && chmod +x /usr/local/bin/bbr && bbr
```

## 常用命令

| 命令 | 说明 |
| :--- | :--- |
| `bbr` | 唤醒交互式控制面板 |
| `bbr check` | 非交互全面体检（适合重启后一键验收持久化） |
| `bbr install` | 将当前本地脚本安装为全局命令 `bbr`（并兼容 `mini-tune`） |
| `bbr -v` | 查看当前脚本版本 |

## 核心功能

* **小内存防 OOM 缓冲封顶**：综合实测带宽、链路 RTT 与物理内存自动计算 `2 × BDP` 并按内存强制封顶（`≤256 MB` 封顶 4 MB、`≤512 MB` 封顶 8 MB、`≤1 GB` 封顶 16 MB、`>1 GB` 封顶 32 MB）。
* **容器自适应 BBR / TCP 调优**：写入 `/etc/sysctl.d/99-mini-tune.conf` 前逐项检测 `/proc/sys` 可写性，自动跳过 LXC/Incus 容器不可写的键（如 `default_qdisc`），不触碰机房自带 NAT 路由配置，自动注册 OpenRC / systemd 开机自启。
* **ZRAM 内存压缩（优先 `lz4`）**：纯 `sysfs` 驱动无需 `zramctl`，按 `lz4 → zstd → lzo-rle → lzo` 优先启用，配套写入 `vm.page-cluster=0` 与开机自启服务。
* **全项自检（`bbr check`）**：输出 `[PASS]` / `[WARN]` / `[FAIL]` 报告，逐条核对配置文件与内核运行值一致性、`/etc/sysctl.d/` 冲突覆盖、ZRAM 压缩比、根分区余量、句柄上限及 `dmesg` OOM 记录。
* **并发句柄放宽**：一键将 OpenRC（`/etc/rc.conf`）、systemd 及 PAM 文件描述符上限放宽至 `65535`。

## 注意事项

* **请勿使用 `curl ... | sh` 直接进入交互菜单**，脚本会拦截非交互终端防止死循环，请按上方命令下载为可执行文件后运行。
* **测延迟建议填中转机 IP**：默认 `1.1.1.1` 在机房内常返回 1–5 ms 的极低延迟，跨区代理场景建议填入真实中转 IP 测算 RTT。
* **容器 ZRAM 权限限制**：若 Incus / LXC 宿主机未透传 `/dev/zram0`，脚本会安全跳过 ZRAM；此类环境请保持单连接 TCP 缓冲在 2–4 MB 防 OOM。
