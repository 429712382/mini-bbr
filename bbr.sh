#!/bin/sh
# bbr.sh - 小内存通用交互式 BBR/TCP + ZRAM(lz4) + 自动体检工具
# 兼容: Alpine (BusyBox/OpenRC) | Debian/Ubuntu (systemd) | KVM & LXC/Incus
# 用法: bbr | bbr check | bbr install | bbr -v

VERSION="1.0.0"
CONF_SYSCTL="/etc/sysctl.d/99-mini-tune.conf"
ZRAM_INIT="/usr/local/bin/mini-zram-init.sh"
TEST_URL_DEFAULT="https://speed.cloudflare.com/__down?bytes=25000000"

LAST_BW_MBPS=""
LAST_RTT_MS=""
LAST_REC_BUF=""

PASS_CNT=0
WARN_CNT=0
FAIL_CNT=0

# ---------- 帮助与版本（无需 root） ----------
show_help() {
  cat <<EOF
bbr.sh v${VERSION} - 小内存通用 BBR/TCP + ZRAM(lz4) 控制台

用法:
  bbr             启动交互式控制面板
  bbr check       非交互全面自检（适用重启后一键验收）
  bbr install     安装本脚本为全局命令 bbr（并兼容 mini-tune）
  bbr -v          显示版本号
  bbr -h          显示此帮助
EOF
}

case "${1:-}" in
  -v|--version) echo "bbr.sh v${VERSION}"; exit 0 ;;
  -h|--help) show_help; exit 0 ;;
esac

[ "$(id -u)" -eq 0 ] || { echo "错误: 请使用 root 权限运行"; exit 1; }

# ---------- 校验与环境检测 ----------
is_uint() {
  case "$1" in
    ""|*[!0-9]*) return 1 ;;
    *) [ "$1" -gt 0 ] 2>/dev/null ;;
  esac
}

is_pos_num() {
  awk -v v="$1" 'BEGIN{exit !(v ~ /^[0-9]+(\.[0-9]+)?$/ && (v + 0) > 0)}'
}

detect_init() {
  if [ -x /sbin/openrc-run ] || command -v rc-service >/dev/null 2>&1; then
    echo "openrc"
  elif command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    echo "systemd"
  else
    echo "unknown"
  fi
}

detect_os() {
  if [ -r /etc/os-release ]; then
    awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release
  else
    uname -sr
  fi
}

detect_virt() {
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    v=$(systemd-detect-virt 2>/dev/null || echo "")
    [ -n "$v" ] && { echo "$v"; return; }
  fi
  if [ -e /dev/incus/sock ] || [ -e /dev/lxd/sock ]; then
    echo "incus/lxc"
  elif [ -f /.dockerenv ]; then
    echo "docker"
  elif [ -r /proc/1/environ ] && tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -qi '^container='; then
    echo "container"
  elif [ ! -w /proc/sys/net/core/default_qdisc ]; then
    echo "container(restricted)"
  else
    echo "kvm/baremetal"
  fi
}

get_mem_kb() { awk '/^MemTotal:/{print $2}' /proc/meminfo; }
get_mem_avail_kb() { awk '/^MemAvailable:/{print $2}' /proc/meminfo; }
get_swap_kb() { awk '/^SwapTotal:/{print $2}' /proc/meminfo; }

zram_is_active() {
  grep -q "/dev/zram0" /proc/swaps 2>/dev/null
}

get_zram_algo_active() {
  if [ -r /sys/block/zram0/comp_algorithm ]; then
    awk '{for(i=1;i<=NF;i++) if($i ~ /^\[.*\]$/){gsub(/[\[\]]/,"",$i); print $i; exit}}' /sys/block/zram0/comp_algorithm
  fi
}

choose_best_zram_algo() {
  [ -r /sys/block/zram0/comp_algorithm ] || { echo ""; return; }
  avail=$(tr ' ' '\n' < /sys/block/zram0/comp_algorithm | tr -d '[]')
  for cand in lz4 zstd lzo-rle lzo; do
    if printf '%s\n' "$avail" | grep -qx "$cand"; then
      echo "$cand"
      return
    fi
  done
  printf '%s\n' "$avail" | head -n 1
}

get_mem_buf_cap() {
  mem_kb="$1"
  if [ "$mem_kb" -le 262144 ]; then
    echo 4194304      # <= 256MB: 4MB
  elif [ "$mem_kb" -le 524288 ]; then
    echo 8388608      # <= 512MB: 8MB
  elif [ "$mem_kb" -le 1048576 ]; then
    echo 16777216     # <= 1GB: 16MB
  else
    echo 33554432     # > 1GB: 32MB
  fi
}

calc_safe_buffer() {
  cap=$(get_mem_buf_cap "$1")
  awk -v cap="$cap" -v mbps="$2" -v rtt="$3" 'BEGIN{
    if (mbps <= 0) mbps = 100;
    if (rtt <= 0) rtt = 80;
    bps = mbps * 125000.0;
    bdp2 = 2.0 * bps * (rtt / 1000.0);
    val = bdp2;
    if (val > cap) val = cap;
    if (val < 1048576) val = 1048576;
    printf "%d", int(val / 4096) * 4096;
  }'
}

install_self() {
  if [ ! -f "$0" ]; then
    echo "错误: 无法定位脚本文件，请先下载到本地后再执行 install。"
    exit 1
  fi
  mkdir -p /usr/local/bin
  target="/usr/local/bin/bbr"
  if [ "$(readlink -f "$0" 2>/dev/null || echo "$0")" != "$target" ]; then
    cp -f "$0" "$target"
  fi
  chmod +x "$target"
  ln -sf "$target" /usr/local/bin/mini-tune
  case ":$PATH:" in
    *:/usr/local/bin:*) ;;
    *) ln -sf "$target" /usr/bin/bbr 2>/dev/null || true ;;
  esac
  echo "安装完成: 随时输入 'bbr' 唤醒面板，或运行 'bbr check' 一键体检。"
}

pause_key() {
  printf "\n按回车键返回主菜单..."
  read -r _dummy || exit 0
}

chk_pass() { PASS_CNT=$((PASS_CNT + 1)); printf "  [PASS] %s\n" "$1"; }
chk_warn() { WARN_CNT=$((WARN_CNT + 1)); printf "  [WARN] %s\n" "$1"; }
chk_fail() { FAIL_CNT=$((FAIL_CNT + 1)); printf "  [FAIL] %s\n" "$1"; }
chk_info() { printf "  [INFO] %s\n" "$1"; }

# ---------- 功能 1: 测内存 / 延迟 / 带宽 ----------
run_benchmark() {
  printf "\n=== 内存 / 延迟 / 带宽综合检测 ===\n"
  mem_kb=$(get_mem_kb)
  mem_mb=$((mem_kb / 1024))
  avail_mb=$(($(get_mem_avail_kb) / 1024))
  swap_mb=$(($(get_swap_kb) / 1024))
  cap_mb=$(($(get_mem_buf_cap "$mem_kb") / 1048576))

  echo "物理内存: ${mem_mb} MB (可用约 ${avail_mb} MB) | Swap: ${swap_mb} MB | 安全缓冲封顶: ${cap_mb} MB"

  printf "\n输入测延迟目标 IP/域名 [默认 1.1.1.1，建议填中转机 IP]: "
  read -r ping_host || return
  [ -z "$ping_host" ] && ping_host="1.1.1.1"

  echo "正在向 ${ping_host} 发送 4 个 ICMP 包..."
  rtt_ms=$(ping -c 4 -W 2 "$ping_host" 2>/dev/null | awk -F'=' '/round-trip|rtt/{split($2,a,"/"); printf "%.1f", a[2]}')
  if ! is_pos_num "$rtt_ms"; then
    printf "目标禁 ping 或超时，请手动输入估算延迟 (ms) [默认 80]: "
    read -r rtt_ms || return
    is_pos_num "$rtt_ms" || rtt_ms="80"
  else
    echo "实测平均延迟 (RTT): ${rtt_ms} ms"
    if awk -v r="$rtt_ms" 'BEGIN{exit !(r < 10)}'; then
      echo "提示: 延迟低于 10ms（可能是就近节点），若跨区代理建议手动改填中转真实延迟。"
    fi
  fi

  printf "\n带宽检测方式: [1] 自动下载测速(25MB)  [2] 手动输入已知带宽(Mbps) [默认 1]: "
  read -r bw_mode || return
  [ -z "$bw_mode" ] && bw_mode="1"

  bw_mbps=""
  if [ "$bw_mode" = "2" ]; then
    printf "请输入实测带宽 (Mbps) [例如 180]: "
    read -r bw_mbps || return
  else
    printf "测速链接 [直接回车用 Cloudflare 25MB]: "
    read -r test_url || return
    [ -z "$test_url" ] && test_url="$TEST_URL_DEFAULT"

    if command -v curl >/dev/null 2>&1; then
      echo "正在通过 IPv4 测速 (最长 12 秒)..."
      bps=$(curl -4 -s -o /dev/null --max-time 12 -w '%{speed_download}' "$test_url" 2>/dev/null)
      bw_mbps=$(awk -v s="${bps:-0}" 'BEGIN{printf "%.1f", (s*8)/1000000}')
    else
      echo "提示: 未检测到 curl，无法自动测速（可先安装 curl 或改用手动输入）。"
    fi
  fi

  if ! is_pos_num "$bw_mbps"; then
    echo "未获取到有效带宽数值，回退默认估算值 100 Mbps。"
    bw_mbps="100"
  else
    echo "实测/设定带宽: ${bw_mbps} Mbps"
  fi

  rec_buf=$(calc_safe_buffer "$mem_kb" "$bw_mbps" "$rtt_ms")
  LAST_BW_MBPS="$bw_mbps"
  LAST_RTT_MS="$rtt_ms"
  LAST_REC_BUF="$rec_buf"

  printf "\n--------------------------------------------------\n"
  echo "  测算汇总: 内存 ${mem_mb}MB | 带宽 ${bw_mbps}Mbps | 延迟 ${rtt_ms}ms"
  echo "  推荐安全缓冲上限: $((rec_buf / 1024)) KB (${rec_buf} Bytes)"
  printf "--------------------------------------------------\n"
}

# ---------- 功能 2: BBR 与容器自适应 TCP 调优 ----------
write_sysctl_bbr() {
  buf_max="$1"
  init_sys=$(detect_init)

  modprobe tcp_bbr 2>/dev/null || true
  avail_cc=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo "")

  mkdir -p /etc/sysctl.d
  : > "$CONF_SYSCTL"
  echo "# Generated by bbr.sh v${VERSION} ($(date '+%Y-%m-%d %H:%M:%S'))" >> "$CONF_SYSCTL"

  skipped=""
  add_kv() {
    key="$1"
    val="$2"
    path="/proc/sys/$(printf '%s' "$key" | tr '.' '/')"
    if [ -w "$path" ]; then
      echo "$key = $val" >> "$CONF_SYSCTL"
    else
      skipped="${skipped} ${key}"
    fi
  }

  add_kv net.core.default_qdisc fq
  if printf '%s' "$avail_cc" | grep -qw bbr; then
    add_kv net.ipv4.tcp_congestion_control bbr
  else
    echo "警告: 内核可用拥塞控制为 [${avail_cc}]，不含 bbr，已跳过 bbr 切换。"
  fi

  add_kv net.core.rmem_max "$buf_max"
  add_kv net.core.wmem_max "$buf_max"
  add_kv net.ipv4.tcp_rmem "4096 65536 $buf_max"
  add_kv net.ipv4.tcp_wmem "4096 65536 $buf_max"
  add_kv net.ipv4.tcp_moderate_rcvbuf 1
  add_kv net.ipv4.tcp_slow_start_after_idle 0
  add_kv net.ipv4.tcp_mtu_probing 1
  add_kv net.ipv4.tcp_notsent_lowat 16384
  add_kv net.core.somaxconn 2048
  add_kv net.ipv4.tcp_max_syn_backlog 2048
  add_kv net.ipv4.tcp_tw_reuse 1
  add_kv net.ipv4.tcp_fin_timeout 15

  if [ -f /etc/sysctl.d/99-alpine-bbr-auto.conf ]; then
    rm -f /etc/sysctl.d/99-alpine-bbr-auto.conf
    echo "已清理旧配置文件: /etc/sysctl.d/99-alpine-bbr-auto.conf"
  fi

  echo "正在写入并激活内核参数..."
  sysctl -p "$CONF_SYSCTL"

  [ -n "$skipped" ] && echo "提示: 容器/内核不可写键已自动跳过:${skipped}"

  if [ "$init_sys" = "openrc" ]; then
    if printf '%s' "$avail_cc" | grep -qw bbr; then
      grep -qxF "tcp_bbr" /etc/modules 2>/dev/null || echo "tcp_bbr" >> /etc/modules
      rc-update add modules boot >/dev/null 2>&1 || true
    fi
    rc-update add sysctl boot >/dev/null 2>&1 || true
    echo "持久化: 已将 sysctl 加入 OpenRC boot 启动组。"
  elif [ "$init_sys" = "systemd" ]; then
    mkdir -p /etc/modules-load.d
    if printf '%s' "$avail_cc" | grep -qw bbr; then
      echo "tcp_bbr" > /etc/modules-load.d/99-mini-bbr.conf
    fi
    echo "持久化: systemd 开机将自动加载 ${CONF_SYSCTL}。"
  fi
}

menu_bbr_tune() {
  printf "\n=== BBR 与 TCP 缓冲区调优 ===\n"
  mem_mb=$(($(get_mem_kb) / 1024))
  echo "当前物理内存: ${mem_mb} MB"
  if [ -n "$LAST_REC_BUF" ]; then
    echo "  [1] 应用本次测算推荐值: $((LAST_REC_BUF / 1024)) KB (带宽 ${LAST_BW_MBPS}Mbps / RTT ${LAST_RTT_MS}ms)"
  else
    echo "  [1] 先自动测速并按推荐值应用"
  fi
  echo "  [2] 极简保守档: 2 MB (2097152) - 184~256MB 高并发最稳"
  echo "  [3] 小内存均衡档: 4 MB (4194304) - 184~256MB 吞吐与防OOM均衡"
  echo "  [4] 常规档: 8 MB (8388608) - 512MB 内存适用"
  echo "  [5] 高配档: 16 MB (16777216) - 1GB 及以上内存适用"
  echo "  [0] 返回主菜单"
  printf "\n请选择档位 [0-5]: "
  read -r choice || return

  case "$choice" in
    1)
      [ -z "$LAST_REC_BUF" ] && run_benchmark
      [ -n "$LAST_REC_BUF" ] && write_sysctl_bbr "$LAST_REC_BUF"
      ;;
    2) write_sysctl_bbr 2097152 ;;
    3) write_sysctl_bbr 4194304 ;;
    4) write_sysctl_bbr 8388608 ;;
    5) write_sysctl_bbr 16777216 ;;
    0|"") return ;;
    *) echo "无效选项" ;;
  esac
}

# ---------- 功能 3: ZRAM 内存压缩 (优先 lz4) ----------
apply_zram() {
  size_mb="$1"
  req_algo="$2"
  init_sys=$(detect_init)

  if ! is_uint "$size_mb"; then
    echo "[失败] ZRAM 容量必须为正整数（单位 MB）。"
    return 1
  fi

  modprobe zram num_devices=1 2>/dev/null || true
  if [ ! -d /sys/block/zram0 ] && [ -r /sys/class/zram-control/hot_add ]; then
    cat /sys/class/zram-control/hot_add >/dev/null 2>&1 || true
  fi

  if [ ! -d /sys/block/zram0 ] || [ ! -w /sys/block/zram0/disksize ]; then
    printf "\n[跳过] 当前环境无法创建或写入 /sys/block/zram0。\n"
    echo "原因: 受限容器（Incus/LXC/OpenVZ）未加载或未透传 zram 设备。"
    echo "建议: KVM 独享内核可直接开启；当前容器请保持 TCP 缓冲在 2~4MB 防 OOM。"
    return 1
  fi

  [ -z "$req_algo" ] && req_algo=$(choose_best_zram_algo)
  size_bytes=$((size_mb * 1024 * 1024))

  swapoff /dev/zram0 2>/dev/null || true
  echo 1 > /sys/block/zram0/reset 2>/dev/null || true

  if [ -n "$req_algo" ] && [ -w /sys/block/zram0/comp_algorithm ]; then
    echo "$req_algo" > /sys/block/zram0/comp_algorithm 2>/dev/null || \
      echo "警告: 无法设定算法 ${req_algo}，使用内核默认算法。"
  fi

  if ! echo "$size_bytes" > /sys/block/zram0/disksize; then
    echo "[失败] 写入 zram0 容量失败。"
    return 1
  fi

  mkswap /dev/zram0 >/dev/null 2>&1 || { echo "[失败] mkswap /dev/zram0 失败"; return 1; }
  if ! swapon -p 100 /dev/zram0 2>/dev/null; then
    swapon /dev/zram0 || { echo "[失败] swapon /dev/zram0 失败（容器可能禁用 swapon 权限）"; return 1; }
  fi

  [ -w /proc/sys/vm/swappiness ] && echo 80 > /proc/sys/vm/swappiness 2>/dev/null || true
  [ -w /proc/sys/vm/page-cluster ] && echo 0 > /proc/sys/vm/page-cluster 2>/dev/null || true

  active_algo=$(get_zram_algo_active)
  echo "[成功] ZRAM 已启用: 容量 ${size_mb} MB | 压缩算法: ${active_algo:-default}"

  cat <<ZEOF > "$ZRAM_INIT"
#!/bin/sh
modprobe zram num_devices=1 2>/dev/null || true
[ -d /sys/block/zram0 ] || cat /sys/class/zram-control/hot_add >/dev/null 2>&1 || true
[ -w /sys/block/zram0/disksize ] || exit 1
swapoff /dev/zram0 2>/dev/null || true
echo 1 > /sys/block/zram0/reset 2>/dev/null || true
echo "${active_algo:-lz4}" > /sys/block/zram0/comp_algorithm 2>/dev/null || true
echo "${size_bytes}" > /sys/block/zram0/disksize
mkswap /dev/zram0 >/dev/null 2>&1
swapon -p 100 /dev/zram0 2>/dev/null || swapon /dev/zram0
[ -w /proc/sys/vm/swappiness ] && echo 80 > /proc/sys/vm/swappiness 2>/dev/null || true
[ -w /proc/sys/vm/page-cluster ] && echo 0 > /proc/sys/vm/page-cluster 2>/dev/null || true
ZEOF
  chmod +x "$ZRAM_INIT"

  if [ "$init_sys" = "openrc" ]; then
    cat <<'ORCEOF' > /etc/init.d/mini-zram
#!/sbin/openrc-run
description="Mini-Tune ZRAM Compressed Swap"
start() {
    ebegin "Starting mini-zram"
    /usr/local/bin/mini-zram-init.sh
    eend $?
}
stop() {
    ebegin "Stopping mini-zram"
    swapoff /dev/zram0 2>/dev/null || true
    [ -w /sys/block/zram0/reset ] && echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    eend 0
}
ORCEOF
    chmod +x /etc/init.d/mini-zram
    rc-update add mini-zram boot >/dev/null 2>&1 || true
    echo "持久化: 已注册 OpenRC 服务 mini-zram (boot)。"
  elif [ "$init_sys" = "systemd" ]; then
    cat <<'SYSEOF' > /etc/systemd/system/mini-zram.service
[Unit]
Description=Mini-Tune ZRAM Compressed Swap
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/mini-zram-init.sh
ExecStop=/bin/sh -c 'swapoff /dev/zram0 2>/dev/null || true; [ -w /sys/block/zram0/reset ] && echo 1 > /sys/block/zram0/reset 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
SYSEOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable mini-zram.service >/dev/null 2>&1 || true
    echo "持久化: 已启用 systemd 服务 mini-zram.service。"
  fi
}

disable_zram() {
  init_sys=$(detect_init)
  swapoff /dev/zram0 2>/dev/null || true
  [ -w /sys/block/zram0/reset ] && echo 1 > /sys/block/zram0/reset 2>/dev/null || true

  if [ "$init_sys" = "openrc" ] && [ -f /etc/init.d/mini-zram ]; then
    rc-update del mini-zram boot >/dev/null 2>&1 || true
    rm -f /etc/init.d/mini-zram
  elif [ "$init_sys" = "systemd" ] && [ -f /etc/systemd/system/mini-zram.service ]; then
    systemctl disable mini-zram.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/mini-zram.service
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  rm -f "$ZRAM_INIT"
  echo "已关闭 ZRAM 并移除开机自启配置。"
}

menu_zram() {
  printf "\n=== ZRAM 内存压缩管理 (优先 lz4) ===\n"
  mem_mb=$(($(get_mem_kb) / 1024))
  if zram_is_active; then
    cur_algo=$(get_zram_algo_active)
    cur_sz=$(awk '{printf "%.0f", $1/1024/1024}' /sys/block/zram0/disksize 2>/dev/null)
    echo "当前状态: 已启用 (${cur_sz} MB | 算法: ${cur_algo})"
  else
    echo "当前状态: 未启用 ZRAM"
  fi

  echo ""
  echo "  [1] 开启/重配 ZRAM - 推荐容量 (100% 物理内存 = ${mem_mb} MB，优先 lz4)"
  echo "  [2] 开启/重配 ZRAM - 激进容量 (150% 物理内存 = $((mem_mb * 3 / 2)) MB，优先 lz4)"
  echo "  [3] 开启/重配 ZRAM - 自定义容量与压缩算法"
  echo "  [4] 关闭并卸载 ZRAM"
  echo "  [0] 返回主菜单"
  printf "\n请选择 [0-4]: "
  read -r zc || return

  case "$zc" in
    1) apply_zram "$mem_mb" "" ;;
    2) apply_zram "$((mem_mb * 3 / 2))" "" ;;
    3)
      printf "输入 ZRAM 容量 (MB) [默认 %s]: " "$mem_mb"
      read -r custom_mb || return
      [ -z "$custom_mb" ] && custom_mb="$mem_mb"
      modprobe zram num_devices=1 2>/dev/null || true
      [ -r /sys/block/zram0/comp_algorithm ] && echo "内核支持算法: $(cat /sys/block/zram0/comp_algorithm)"
      printf "输入压缩算法 [直接回车优先 lz4]: "
      read -r custom_algo || return
      apply_zram "$custom_mb" "$custom_algo"
      ;;
    4) disable_zram ;;
    0|"") return ;;
    *) echo "无效选项" ;;
  esac
}

# ---------- 功能 4: 全面自我检测 (只读体检 + 持久化校验) ----------
run_self_check() {
  PASS_CNT=0
  WARN_CNT=0
  FAIL_CNT=0

  init_sys=$(detect_init)
  virt=$(detect_virt)
  mem_kb=$(get_mem_kb)
  mem_mb=$((mem_kb / 1024))
  avail_mb=$(($(get_mem_avail_kb) / 1024))
  swap_kb=$(get_swap_kb)
  swap_mb=$((swap_kb / 1024))
  safe_cap=$(get_mem_buf_cap "$mem_kb")

  printf "\n==================================================\n"
  printf "   bbr.sh 自我检测报告 (%s)\n" "$(date '+%Y-%m-%d %H:%M:%S')"
  printf "==================================================\n"
  echo "环境: $(detect_os) | Init: ${init_sys} | 虚拟化: ${virt}"

  printf "\n[1] BBR 与 TCP 缓冲区检测\n"
  cur_cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo "")
  avail_cc=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo "")
  if [ "$cur_cc" = "bbr" ]; then
    chk_pass "拥塞控制已激活 BBR (可用: ${avail_cc})"
  elif printf '%s' "$avail_cc" | grep -qw bbr; then
    chk_fail "内核支持 BBR 但当前为 [${cur_cc:-unknown}]，请运行调优启用"
  else
    chk_warn "当前内核不支持 BBR (可用: ${avail_cc:-unknown})，已回退默认算法"
  fi

  rmax=$(awk '{print $3}' /proc/sys/net/ipv4/tcp_rmem 2>/dev/null || echo "0")
  wmax=$(awk '{print $3}' /proc/sys/net/ipv4/tcp_wmem 2>/dev/null || echo "0")
  rmax_mb=$(awk -v b="${rmax:-0}" 'BEGIN{printf "%.2f", b/1048576}')
  wmax_mb=$(awk -v b="${wmax:-0}" 'BEGIN{printf "%.2f", b/1048576}')
  cap_mb=$((safe_cap / 1048576))

  if [ "$rmax" -gt "$safe_cap" ] || [ "$wmax" -gt "$safe_cap" ]; then
    chk_warn "TCP 缓冲上限偏大 (读 ${rmax_mb}MB / 写 ${wmax_mb}MB)，超出 ${mem_mb}MB 内存建议上限 (${cap_mb}MB)"
  elif [ "$rmax" -lt 1048576 ] || [ "$wmax" -lt 1048576 ]; then
    chk_warn "TCP 缓冲上限偏小 (读 ${rmax_mb}MB / 写 ${wmax_mb}MB)，跨区单线程可能限速"
  else
    chk_pass "TCP 缓冲上限合理 (读 ${rmax_mb}MB / 写 ${wmax_mb}MB，安全封顶 ${cap_mb}MB)"
  fi

  printf "\n[2] Sysctl 持久化与冲突检测\n"
  if [ -f "$CONF_SYSCTL" ]; then
    bad_keys=0
    mismatch_keys=0
    while IFS= read -r line; do
      case "$line" in
        ""|\#*) continue ;;
      esac
      key=$(printf '%s' "$line" | awk -F= '{gsub(/^[ \t]+|[ \t]+$/, "", $1); print $1}')
      val=$(printf '%s' "$line" | awk '{sub(/^[^=]*=/, ""); gsub(/^[ \t]+|[ \t]+$/, "", $0); gsub(/[ \t]+/, " ", $0); print $0}')
      path="/proc/sys/$(printf '%s' "$key" | tr '.' '/')"
      if [ ! -w "$path" ]; then
        chk_fail "配置键在当前内核不可写 (重启加载会报错): ${key}"
        bad_keys=$((bad_keys + 1))
      else
        live=$(tr '\t' ' ' < "$path" 2>/dev/null | awk '{$1=$1; print}')
        if [ "$live" != "$val" ]; then
          chk_warn "参数未与配置文件一致: ${key} (配置='${val}' | 实际='${live}')"
          mismatch_keys=$((mismatch_keys + 1))
        fi
      fi
    done < "$CONF_SYSCTL"

    [ "$bad_keys" -eq 0 ] && chk_pass "配置文件 ${CONF_SYSCTL} 所有键均可写（重启无 unknown key 风险）"
    [ "$mismatch_keys" -eq 0 ] && [ "$bad_keys" -eq 0 ] && chk_pass "所有已配置 TCP 参数与当前内核运行值 100% 一致"
  else
    chk_warn "尚未生成 ${CONF_SYSCTL}，请先运行菜单 [2] 或 [4]"
  fi

  conflict_files=""
  for f in /etc/sysctl.d/*.conf; do
    [ -f "$f" ] || continue
    [ "$f" = "$CONF_SYSCTL" ] && continue
    if grep -Eq '^[[:space:]]*(net\.ipv4\.tcp_congestion_control|net\.ipv4\.tcp_rmem|net\.ipv4\.tcp_wmem|net\.core\.rmem_max|net\.core\.wmem_max)[[:space:]]*=' "$f"; then
      conflict_files="${conflict_files} $(basename "$f")"
    fi
  done
  if [ -n "$conflict_files" ]; then
    chk_warn "检测到其他含 TCP/BBR 调优项的文件 (可能造成重启覆盖):${conflict_files}"
  else
    chk_pass "/etc/sysctl.d/ 无冲突的重复 TCP/BBR 配置文件"
  fi

  if [ "$init_sys" = "openrc" ]; then
    if rc-update show boot 2>/dev/null | grep -qw "sysctl" || rc-update show default 2>/dev/null | grep -qw "sysctl"; then
      chk_pass "OpenRC 已注册 sysctl 开机自启"
    else
      chk_fail "OpenRC 未注册 sysctl 开机自启，请运行: rc-update add sysctl boot"
    fi
  elif [ "$init_sys" = "systemd" ]; then
    chk_pass "systemd 默认通过 systemd-sysctl 自动加载 /etc/sysctl.d/*.conf"
  fi

  printf "\n[3] 内存与 ZRAM 压缩检测\n"
  chk_info "内存使用: 物理 ${mem_mb}MB (当前可用 ${avail_mb}MB) | Swap 总计 ${swap_mb}MB"
  if zram_is_active; then
    z_algo=$(get_zram_algo_active)
    z_sz=$(awk '{printf "%.0f", $1/1024/1024}' /sys/block/zram0/disksize 2>/dev/null)
    if [ "$z_algo" = "lz4" ]; then
      chk_pass "ZRAM 已启用 (${z_sz}MB)，压缩算法为首选 lz4"
    else
      chk_pass "ZRAM 已启用 (${z_sz}MB)，压缩算法为 ${z_algo:-default}"
    fi

    if [ -r /sys/block/zram0/mm_stat ]; then
      mm_info=$(awk '{orig=$1/1048576; compr=$2/1048576; mem=$3/1048576; ratio=(compr>0)? orig/compr : 0; printf "原始 %.2fMB -> 压缩 %.2fMB (占内存 %.2fMB, 压缩比 %.2fx)", orig, compr, mem, ratio}' /sys/block/zram0/mm_stat)
      chk_info "ZRAM 实时统计: ${mm_info}"
    fi

    pc=$(cat /proc/sys/vm/page-cluster 2>/dev/null || echo "")
    [ "$pc" = "0" ] && chk_pass "vm.page-cluster = 0 (已针对 ZRAM 优化)" || chk_info "vm.page-cluster = ${pc:-N/A}"

    if [ "$init_sys" = "openrc" ]; then
      if [ -x "$ZRAM_INIT" ] && rc-update show boot 2>/dev/null | grep -qw "mini-zram"; then
        chk_pass "OpenRC 已注册 mini-zram 开机自启"
      else
        chk_warn "ZRAM 当前已开启，但未检测到 mini-zram OpenRC 自启项"
      fi
    elif [ "$init_sys" = "systemd" ]; then
      if [ -x "$ZRAM_INIT" ] && systemctl is-enabled mini-zram.service >/dev/null 2>&1; then
        chk_pass "systemd 已启用 mini-zram.service 开机自启"
      else
        chk_warn "ZRAM 当前已开启，但未检测到 mini-zram.service 自启项"
      fi
    fi
  else
    if [ "${swap_kb:-0}" -gt 0 ]; then
      chk_pass "未启用 ZRAM，但系统已有 ${swap_mb}MB Swap 兜底"
    else
      modprobe zram num_devices=1 2>/dev/null || true
      if [ -w /sys/block/zram0/disksize ] || [ -r /sys/class/zram-control/hot_add ]; then
        chk_warn "当前无 Swap 且未开 ZRAM，内核支持 ZRAM，建议通过菜单 [3] 开启 lz4 压缩"
      else
        chk_info "当前无 Swap，且容器未开放 zram 设备；请保持 TCP 缓冲在 2~4MB 防 OOM"
      fi
    fi
  fi

  printf "\n[4] 小盘与并发健壮性检测\n"
  disk_avail_mb=$(df -Pk / 2>/dev/null | awk 'NR==2{printf "%.0f", $4/1024}')
  disk_pct=$(df -Pk / 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}')
  if is_uint "$disk_pct" && [ "$disk_pct" -ge 85 ]; then
    chk_warn "根分区空间告急: 已用 ${disk_pct}% (剩余 ${disk_avail_mb}MB)，请清理日志防爆盘"
  elif [ -n "$disk_avail_mb" ]; then
    chk_pass "根分区空间正常: 已用 ${disk_pct}% (剩余 ${disk_avail_mb}MB)"
  fi

  cur_nofile=$(ulimit -n 2>/dev/null || echo "0")
  if is_uint "$cur_nofile" && [ "$cur_nofile" -lt 16384 ]; then
    chk_warn "当前 Shell 文件句柄上限较低 (${cur_nofile})，高并发代理建议放宽至 65535"
  else
    chk_pass "文件句柄上限充足 (${cur_nofile})"
  fi

  if dmesg >/dev/null 2>&1; then
    oom_cnt=$(dmesg 2>/dev/null | grep -icE "out of memory|killed process" || true)
    if [ "${oom_cnt:-0}" -gt 0 ]; then
      chk_warn "内核日志中发现 ${oom_cnt} 条 OOM 强杀记录，建议收紧缓冲或增加 ZRAM"
    else
      chk_pass "内核日志无 OOM 强杀记录"
    fi
  fi

  printf "\n--------------------------------------------------\n"
  printf "  体检结果: PASS=%d | WARN=%d | FAIL=%d\n" "$PASS_CNT" "$WARN_CNT" "$FAIL_CNT"
  if [ "$FAIL_CNT" -eq 0 ] && [ "$WARN_CNT" -eq 0 ]; then
    echo "  结论: 全部通过，系统调优与持久化均可用。"
  elif [ "$FAIL_CNT" -eq 0 ]; then
    echo "  结论: 核心可用，建议按上方 [WARN] 提示酌情优化。"
  else
    echo "  结论: 存在 [FAIL] 阻塞项，请先修复后再重启验证。"
  fi
  echo "  提示: 重启机器后执行 'bbr check' 可一键验收持久化。"
  printf "--------------------------------------------------\n"
}

# ---------- 功能 5: 一键全自动优化 + 自检 ----------
auto_optimize_all() {
  printf "\n=== 一键全自动小内存优化 ===\n"
  mem_mb=$(($(get_mem_kb) / 1024))
  swap_kb=$(get_swap_kb)

  if ! zram_is_active && [ "${swap_kb:-0}" -eq 0 ]; then
    echo "[步骤 1/4] 检测到无 Swap/ZRAM，尝试自动开启 ${mem_mb} MB ZRAM (优先 lz4)..."
    apply_zram "$mem_mb" "" || echo "提示: ZRAM 不可用，继续执行网络调优..."
  else
    echo "[步骤 1/4] 已存在 Swap/ZRAM (${swap_kb} KB)，跳过自动创建。"
  fi

  printf "\n[步骤 2/4] 开始检测内存、链路延迟与出口带宽...\n"
  run_benchmark

  printf "\n[步骤 3/4] 正在应用推荐缓冲 (%s KB) 与 BBR 调优...\n" "$((LAST_REC_BUF / 1024))"
  write_sysctl_bbr "$LAST_REC_BUF"

  printf "\n[步骤 4/4] 执行配置可用性与持久化自检...\n"
  run_self_check
}

# ---------- 功能 6: 放宽并发文件句柄 ----------
tune_nofile() {
  init_sys=$(detect_init)
  printf "\n=== 放宽文件句柄上限至 65535 ===\n"
  if [ "$init_sys" = "openrc" ]; then
    if grep -q '^rc_ulimit=' /etc/rc.conf 2>/dev/null; then
      sed -i 's/^rc_ulimit=.*/rc_ulimit="-n 65535"/' /etc/rc.conf
    else
      echo 'rc_ulimit="-n 65535"' >> /etc/rc.conf
    fi
    echo "[成功] 已写入 /etc/rc.conf (rc_ulimit=\"-n 65535\")，重启对应服务或机器后生效。"
  elif [ "$init_sys" = "systemd" ]; then
    mkdir -p /etc/systemd/system.conf.d
    cat <<'LEOF' > /etc/systemd/system.conf.d/99-mini-nofile.conf
[Manager]
DefaultLimitNOFILE=65535
LEOF
    systemctl daemon-reexec >/dev/null 2>&1 || true
    echo "[成功] 已写入 /etc/systemd/system.conf.d/99-mini-nofile.conf。"
  fi

  if [ -d /etc/security/limits.d ]; then
    cat <<'SEOF' > /etc/security/limits.d/99-mini-nofile.conf
* soft nofile 65535
* hard nofile 65535
root soft nofile 65535
root hard nofile 65535
SEOF
  fi
  ulimit -n 65535 2>/dev/null || true
}

# ---------- 功能 7: 清理还原 ----------
cleanup_all() {
  printf "\n确认移除 bbr.sh 生成的 BBR 配置与 ZRAM 服务吗? [y/N]: "
  read -r yn || return
  case "$yn" in
    y|Y)
      rm -f "$CONF_SYSCTL" /etc/modules-load.d/99-mini-bbr.conf
      disable_zram
      echo "已清理 ${CONF_SYSCTL} 及 ZRAM 服务（机房原生配置未受影响）。重启后 TCP 参数恢复默认。"
      ;;
    *) echo "已取消。" ;;
  esac
}

# ---------- 命令行子命令入口 ----------
case "${1:-}" in
  check)
    run_self_check
    [ "$FAIL_CNT" -eq 0 ] && exit 0 || exit 1
    ;;
  install)
    install_self
    exit 0
    ;;
esac

if [ ! -t 0 ]; then
  echo "检测到非交互终端（请勿使用 curl | sh 直接进入交互菜单）。"
  echo "请先下载为可执行文件："
  echo "  chmod +x /usr/local/bin/bbr && bbr"
  exit 1
fi

# ---------- 主交互循环 ----------
while true; do
  clear 2>/dev/null || printf "\033[2J\033[H"

  OS_NAME=$(detect_os)
  INIT_SYS=$(detect_init)
  VIRT_ENV=$(detect_virt)
  MEM_MB=$(($(get_mem_kb) / 1024))
  AVAIL_MB=$(($(get_mem_avail_kb) / 1024))
  SWAP_MB=$(($(get_swap_kb) / 1024))
  CUR_CC=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo "N/A")
  CUR_WMAX=$(awk '{print $3}' /proc/sys/net/ipv4/tcp_wmem 2>/dev/null || echo "0")
  CUR_WMAX_MB=$(awk -v b="${CUR_WMAX:-0}" 'BEGIN{printf "%.2f", b/1048576}')

  if zram_is_active; then
    ZRAM_STR="已开启 ($(get_zram_algo_active))"
  else
    ZRAM_STR="未开启"
  fi

  printf "==================================================\n"
  printf "   bbr.sh v%s | 小内存通用 BBR + ZRAM + 自检面板\n" "$VERSION"
  printf "==================================================\n"
  printf " 系统环境 : %s (%s / %s)\n" "$OS_NAME" "$INIT_SYS" "$VIRT_ENV"
  printf " 物理内存 : %s MB (可用 %s MB) | Swap: %s MB\n" "$MEM_MB" "$AVAIL_MB" "$SWAP_MB"
  printf " ZRAM 状态: %s\n" "$ZRAM_STR"
  printf " TCP 状态 : 拥塞控制=%s | 写缓冲上限=%s MB\n" "$CUR_CC" "$CUR_WMAX_MB"
  if [ -n "$LAST_REC_BUF" ]; then
    printf " 最近测算 : %s Mbps / %s ms -> 推荐 %s KB\n" "$LAST_BW_MBPS" "$LAST_RTT_MS" "$((LAST_REC_BUF / 1024))"
  fi
  printf "--------------------------------------------------\n"
  printf "  1) 检测内存 / 链路延迟 / 出口带宽 (计算安全缓冲)\n"
  printf "  2) 调整 BBR 与 TCP 缓冲区 (容器自适应防报错)\n"
  printf "  3) ZRAM 内存压缩管理 (优先 lz4 + 开机自启)\n"
  printf "  4) 一键全自动优化 + 自动自检 (推荐首次使用)\n"
  printf "  5) 全面自我检测 (校验 BBR / ZRAM / 冲突 / 持久化)\n"
  printf "  6) 放宽系统并发文件句柄上限至 65535\n"
  printf "  7) 清理并还原所有调优配置\n"
  printf "  0) 退出面板\n"
  printf "==================================================\n"
  printf "请输入选项 [0-7]: "
  read -r opt || exit 0

  case "$opt" in
    1) run_benchmark; pause_key ;;
    2) menu_bbr_tune; pause_key ;;
    3) menu_zram; pause_key ;;
    4) auto_optimize_all; pause_key ;;
    5) run_self_check; pause_key ;;
    6) tune_nofile; pause_key ;;
    7) cleanup_all; pause_key ;;
    0) echo "已退出。随时运行 'bbr' 唤醒面板，或 'bbr check' 一键体检。"; exit 0 ;;
    *) echo "无效选项，请重新输入。"; sleep 1 ;;
  esac
done
