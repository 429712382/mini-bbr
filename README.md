# mini-bbr

面向小内存 VPS 与受限容器环境的纯 POSIX `/bin/sh` 交互式调优面板，零额外依赖，原生兼容 **Alpine Linux (BusyBox / OpenRC)**、**Debian / Ubuntu (systemd)** 以及 **KVM / Incus / LXC**。

## 一键安装并启动

通用环境（已安装 `curl`，强制 IPv4 拉取）：

```sh
curl -4 -fsSL "[https://raw.githubusercontent.com/429712382/mini-bbr/main/bbr.sh](https://raw.githubusercontent.com/429712382/mini-bbr/main/bbr.sh)" -o /usr/local/bin/bbr && chmod +x /usr/local/bin/bbr && bbr
```

精简 Alpine 环境（未安装 `curl`，使用内置 BusyBox `wget`）：

```sh
wget -qO /usr/local/bin/bbr "[https://raw.githubusercontent.com/429712382/mini-bbr/main/bbr.sh](https://raw.githubusercontent.com/429712382/mini-bbr/main/bbr.sh)" && chmod +x /usr/local/bin/bbr && bbr
```

安装完成后，后续随时在终端输入 `bbr` 即可唤醒交互面板。

## 命令行用法

| 命令 | 作用 |
| :--- | :--- |
| `bbr` | 启动交互式控制面板 |
| `bbr check` | 非交互全面自检（适合重启后一键验收持久化，全部通过返回退出码 `0`） |
| `bbr install` | 将当前本地脚本安装为全局命令 `bbr`（同步兼容 `mini-tune`） |
| `bbr -v` | 查看当前脚本版本 |
| `bbr -h` | 查看命令行帮助 |

## 面板功能一览

1. **内存 / 延迟 / 带宽综合测算**：自动读取物理内存与可用内存，支持指定中转机 IP 测算真实 RTT，支持 IPv4 下载测速（25 MB 写 `/dev/null` 不占磁盘）或手动输入带宽，自动计算安全的 `2 × BDP` 缓冲值。
2. **容器自适应 BBR / TCP 调优**：写入 `/etc/sysctl.d/99-mini-tune.conf` 前逐项检测 `/proc/sys` 可写权限，自动跳过 LXC/Incus 容器不支持的键（如 `net.core.default_qdisc`），不修改机房原生 NAT 路由配置，并自动注册 OpenRC / systemd 开机自启。
3. **ZRAM 内存压缩（优先 `lz4`）**：无 `zramctl` 依赖，直接通过 `sysfs` 驱动按 `lz4 → zstd → lzo-rle → lzo` 优先启用，配套设置 `vm.swappiness=80`、`vm.page-cluster=0` 及开机自启服务。
4. **一键全自动优化**：按序执行「无 Swap 自动尝试开启 ZRAM → 带宽与延迟测算 → 容器自适应应用 BBR → 全项自检」。
5. **全面自我检测（`bbr check`）**：输出 `[PASS]` / `[WARN]` / `[FAIL]` 报告，逐条核对配置文件与内核实时生效值一致性、`/etc/sysctl.d/` 冲突覆盖、ZRAM 实时压缩比、根分区余量、句柄上限及 `dmesg` OOM 记录。
6. **并发文件句柄放宽**：一键将 OpenRC（`/etc/rc.conf`）、systemd 及 PAM 文件描述符上限调整至 `65535`。
7. **一键清理还原**：移除脚本生成的 `99-mini-tune.conf` 与 ZRAM 服务，不影响系统及机房原有配置。

## 小内存防 OOM 缓冲封顶策略

脚本按 `min(2 × BDP, 内存安全封顶)` 计算单连接 TCP 读写缓冲区上限（下限 `1 MB`），防止小内存机器在高并发下 OOM：

| 物理内存范围 | 单连接 TCP 缓冲硬上限 | 适用场景 |
| :--- | :--- | :--- |
| `≤ 256 MB` | `4 MB` (`4194304`) | 184–256 MB 极小内存容器/落地机（高并发可手动切 `2 MB` 保守档） |
| `257 – 512 MB` | `8 MB` (`8388608`) | 512 MB 常规小内存 VPS |
| `513 MB – 1 GB` | `16 MB` (`16777216`) | 1 GB 内存主机 |
| `> 1 GB` | `32 MB` (`33554432`) | 大内存高带宽跨区线路 |

## 重启持久化验收

调优完成后重启机器，重新登录执行：

```sh
bbr check
```

核对末尾统计为 `FAIL=0`，且 BBR、TCP 缓冲区及 ZRAM（若环境支持）均为 `[PASS]` 即表示持久化生效。

## 注意事项

- **请勿使用 `curl ... | sh` 直接启动交互面板**：脚本会检测非交互终端并主动退出，防止管道读取 EOF 触发死循环，请使用上方下载命令保存后再运行。
- **测延迟建议填写中转机 IP**：默认 `1.1.1.1` 在机房内常返回 1–5 ms 极低延迟，跨区转发场景填入真实中转机 IP 才能算出合理缓冲。
- **受限容器 ZRAM 权限**：若 Incus / LXC 宿主机未透传 `/dev/zram0`，脚本会提示原因并安全跳过，此类环境保持 TCP 缓冲在 `2–4 MB` 即可防 OOM。
