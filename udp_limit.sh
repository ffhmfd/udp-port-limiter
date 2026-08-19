#!/usr/bin/env bash
#
# udp_limit.sh — UDP 每客户端（按目标 IP）出站限速工具
#
# 原理：用 tc (HTB) + u32 过滤器，匹配「UDP 源端口」的出站流量，
#       再按「目标 IP（即客户端）」哈希分桶，每个桶独立限速，
#       从而实现每客户端各自享有一个速率上限、互不影响。
#
# 依赖：iproute2（tc / ip），Debian 系自带。需要 root 运行。
#
# 用法：
#   udp_limit.sh                    交互式菜单
#   udp_limit.sh add <端口> <速率>   添加/修改规则，例: add 8882 125mbps
#   udp_limit.sh del <端口>          删除规则
#   udp_limit.sh list               列出已配置规则
#   udp_limit.sh status             查看实时限速统计
#   udp_limit.sh clear              清空所有规则（恢复默认队列）
#   udp_limit.sh apply              从配置文件重建（供 systemd 开机调用）
#
# 速率支持：125mbps / 125mbit / 125M / 1024kbit / 1gbit / 125（裸数字=mbps）

set -u

# ---------- 可调参数 ----------
DIVISOR=1024        # 分桶数量（须为 2 的幂），决定每客户端哈希碰撞概率
QUANTUM=1514        # 字节，越小限速越平滑（约等于 MTU）
BASE_MINOR=0x100    # 第一个端口的 classid minor 起点
CONFIG=/etc/udp_limit/rules.conf
IFACE=""
LINK_SPEED="10000mbit"
DEFAULT_QDISC=""

# ---------- 基础 ----------
die() { echo "[错误] $*" >&2; exit 1; }
info() { echo "[信息] $*"; }

require_root() { [ "$(id -u)" -eq 0 ] || die "请用 root 运行：sudo $0 $*"; }
require_tc() { command -v tc >/dev/null 2>&1 || die "未找到 tc，请先安装 iproute2"; }

detect_iface() {
  IFACE=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -z "$IFACE" ] && IFACE=eth0
}

detect_speed() {
  local s
  s=$(cat "/sys/class/net/$IFACE/speed" 2>/dev/null)
  if [ -n "$s" ] && [ "$s" != "-1" ] && [ "$s" -gt 0 ] 2>/dev/null; then
    LINK_SPEED="${s}mbit"; return
  fi
  if command -v ethtool >/dev/null 2>&1; then
    s=$(ethtool "$IFACE" 2>/dev/null | awk -F': ' '/Speed/{print $2}')
    if [ -n "$s" ] && [ "$s" != "Unknown!" ]; then
      local n; n=$(echo "$s" | grep -oE '[0-9]+' | head -1)
      case "$s" in *G*) LINK_SPEED="${n}gbit"; return;; *M*) LINK_SPEED="${n}mbit"; return;; *K*) LINK_SPEED="${n}kbit"; return;; esac
    fi
  fi
  LINK_SPEED="10000mbit"
}

detect_qdisc() {
  DEFAULT_QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  [ -z "$DEFAULT_QDISC" ] && DEFAULT_QDISC=fq_codel
}

# ---------- 参数校验 ----------
# 归一化速率 -> tc 速率（mbit/kbit/gbit）
parse_rate() {
  local raw="$1" num unit
  raw=$(echo "$raw" | tr 'A-Z' 'a-z' | tr -d ' ')
  if echo "$raw" | grep -qE '^[0-9]+(\.[0-9]+)?(mbps|mbit|mb|m)$'; then
    num=$(echo "$raw" | grep -oE '^[0-9]+(\.[0-9]+)?'); unit=mbit
  elif echo "$raw" | grep -qE '^[0-9]+(\.[0-9]+)?(kbps|kbit|kb|k)$'; then
    num=$(echo "$raw" | grep -oE '^[0-9]+(\.[0-9]+)?'); unit=kbit
  elif echo "$raw" | grep -qE '^[0-9]+(\.[0-9]+)?(gbps|gbit|gb|g)$'; then
    num=$(echo "$raw" | grep -oE '^[0-9]+(\.[0-9]+)?'); unit=gbit
  elif echo "$raw" | grep -qE '^[0-9]+(\.[0-9]+)?$'; then
    num="$raw"; unit=mbit
  else
    return 1
  fi
  awk -v n="$num" 'BEGIN{exit !(n>0)}' || return 1
  echo "${num}${unit}"
}

valid_port() {
  echo "$1" | grep -qE '^[0-9]+$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# ---------- 配置读写 ----------
config_set() {  # port rate
  local port="$1" rate="$2" tmp found=0
  tmp=$(mktemp)
  if [ -f "$CONFIG" ]; then
    while read -r p r rest; do
      [ -z "$p" ] && continue
      case "$p" in \#*) printf '%s %s %s\n' "$p" "$r" "$rest" >> "$tmp"; continue;; esac
      if [ "$p" = "$port" ]; then
        printf '%s %s\n' "$port" "$rate" >> "$tmp"; found=1
      else
        printf '%s %s\n' "$p" "$r" >> "$tmp"
      fi
    done < "$CONFIG"
  fi
  [ "$found" -eq 0 ] && printf '%s %s\n' "$port" "$rate" >> "$tmp"
  mkdir -p "$(dirname "$CONFIG")"
  mv "$tmp" "$CONFIG"
}

config_del() {  # port
  local port="$1" tmp
  [ -f "$CONFIG" ] || return 0
  tmp=$(mktemp)
  while read -r p r rest; do
    [ -z "$p" ] && continue
    case "$p" in \#*) printf '%s %s %s\n' "$p" "$r" "$rest" >> "$tmp"; continue;; esac
    [ "$p" = "$port" ] || printf '%s %s\n' "$p" "$r" >> "$tmp"
  done < "$CONFIG"
  mv "$tmp" "$CONFIG"
}

# ---------- 核心：重建 tc ----------
restore_default() {
  tc qdisc del dev "$IFACE" root 2>/dev/null || true
  tc qdisc add dev "$IFACE" root "$DEFAULT_QDISC" 2>/dev/null || true
}

rebuild() {
  tc qdisc del dev "$IFACE" root 2>/dev/null || true
  if [ ! -s "$CONFIG" ]; then
    restore_default
    info "已清空限速规则，恢复默认队列 $DEFAULT_QDISC"
    return 0
  fi

  local mask=$((DIVISOR - 1)) maskhex batch idx=0 count=0
  maskhex=$(printf "0x%x" "$mask")
  batch=$(mktemp)

  {
    echo "qdisc add dev $IFACE root handle 1: htb default 2"
    echo "class add dev $IFACE parent 1: classid 1:1 htb rate $LINK_SPEED ceil $LINK_SPEED quantum $QUANTUM"
    echo "class add dev $IFACE parent 1:1 classid 1:2 htb rate $LINK_SPEED ceil $LINK_SPEED quantum $QUANTUM"

    while read -r port rate rest; do
      [ -z "$port" ] && continue
      case "$port" in \#*) continue;; esac
      valid_port "$port" || { echo "[跳过] 无效端口: $port" >&2; continue; }
      local r; r=$(parse_rate "$rate") || { echo "[跳过] 无效速率 '$rate' (端口 $port)" >&2; continue; }

      local base=$((BASE_MINOR + idx * DIVISOR)) basehex i minor
      basehex=$(printf "%x" "$base")

      for i in $(seq 0 $((DIVISOR - 1))); do
        minor=$(printf "%x" $((base + i)))
        echo "class add dev $IFACE parent 1:1 classid 1:$minor htb rate $r ceil $r quantum $QUANTUM"
      done

      echo "filter add dev $IFACE parent 1: protocol ip prio $((10 + idx)) u32 match ip protocol 17 0xff match ip sport $port 0xffff hashkey mask $maskhex at 16 classid 1:$basehex"

      echo "[信息] 限速 端口 $port (UDP 出站) -> 每客户端 $r" >&2
      idx=$((idx + 1)); count=$((count + 1))
    done < "$CONFIG"
  } > "$batch"

  tc -batch "$batch"
  rm -f "$batch"
  info "已应用 $count 条限速规则"
}

# ---------- 子命令 ----------
cmd_add() {
  local port="$1" rate="$2"
  valid_port "$port" || die "无效端口号：$port（应为 1-65535）"
  parse_rate "$rate" >/dev/null || die "无效速率：$rate（例：125mbps / 10mbit / 1024kbit）"
  config_set "$port" "$(parse_rate "$rate")"
  rebuild
}

cmd_del() {
  local port="$1"
  valid_port "$port" || die "无效端口号：$port"
  config_del "$port"
  rebuild
}

cmd_list() {
  if [ -s "$CONFIG" ]; then
    echo "当前限速规则（端口  速率/每客户端）："
    grep -vE '^\s*(#|$)' "$CONFIG" | awk '{printf "  %-8s %s\n", $1, $2}'
  else
    echo "暂无任何限速规则"
  fi
}

cmd_status() {
  echo "===== 限速规则 ====="
  cmd_list
  echo
  echo "===== 根队列 ($IFACE) ====="
  tc -s qdisc show dev "$IFACE" 2>/dev/null | head -12
  echo
  echo "===== 有流量的分桶（每客户端，classid=端口对应区间）====="
  tc -s class show dev "$IFACE" 2>/dev/null | awk '/class htb/{c=$3} /Sent/{if($2!="0" && c!="") print "  "c"  " $2" bytes"}'
}

cmd_clear() {
  : > "$CONFIG" 2>/dev/null || { mkdir -p "$(dirname "$CONFIG")"; : > "$CONFIG"; }
  rebuild
}

cmd_apply() { rebuild; }

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

# ---------- 交互式菜单 ----------
interactive() {
  while true; do
    echo
    echo "===== UDP 每客户端限速管理 ====="
    echo "  1) 添加/修改端口限速"
    echo "  2) 删除端口限速"
    echo "  3) 查看当前规则"
    echo "  4) 查看实时统计"
    echo "  5) 清空所有规则"
    echo "  0) 退出"
    read -rp "请选择 [0-5]: " ch
    case "$ch" in
      1) read -rp "  端口号 (1-65535): " p
         read -rp "  速率 (如 125mbps): " r
         cmd_add "$p" "$r" ;;
      2) read -rp "  端口号: " p
         cmd_del "$p" ;;
      3) cmd_list ;;
      4) cmd_status ;;
      5) cmd_clear ;;
      0) exit 0 ;;
      *) echo "无效选择" ;;
    esac
  done
}

# ---------- 入口 ----------
require_tc
detect_iface
detect_speed
detect_qdisc

case "${1:-}" in
  add)  require_root "$@"; cmd_add "${2:-}" "${3:-}" ;;
  del)  require_root "$@"; cmd_del "${2:-}" ;;
  list) cmd_list ;;
  status) cmd_status ;;
  clear) require_root "$@"; cmd_clear ;;
  apply) require_root "$@"; cmd_apply ;;
  -h|--help|help) usage ;;
  "") usage; echo; interactive ;;
  *) usage; die "未知命令：$1" ;;
esac
