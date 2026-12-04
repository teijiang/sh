#!/bin/bash
set -uo pipefail

if [ "$EUID" -ne 0 ]; then
  echo "请用 root 运行"
  exit 1
fi

if [ -f /etc/os-release ]; then
  . /etc/os-release
  OS_TYPE="${ID:-unknown}"
else
  echo "无法识别系统"
  exit 1
fi

case "$(uname -m)" in
  amd64|x86_64) arch=amd64 ;;
  armv8|aarch64) arch=arm64 ;;
  *) echo "只支持 amd64 和 arm64"; exit 1 ;;
esac

BASE="/root/hy3"
BIN="$BASE/hysteria-linux-$arch"
CFG="$BASE/config.yaml"
META="$BASE/meta.env"
SNI_DEFAULT="www.bing.com"
MIERU_BASE="/root/mieru"

need_pkgs() {
  case "$OS_TYPE" in
    debian|ubuntu)
      apt-get update || return 1
      apt-get install -y wget curl openssl ca-certificates python3 qrencode iptables iproute2 || return 1
      ;;
    centos|rhel|rocky|almalinux|fedora)
      if command -v dnf >/dev/null 2>&1; then
        dnf install -y wget curl openssl ca-certificates python3 qrencode iptables iproute || return 1
      else
        yum install -y epel-release || true
        yum install -y wget curl openssl ca-certificates python3 qrencode iptables iproute || return 1
      fi
      ;;
    *)
      echo "不支持的系统: $OS_TYPE"
      exit 1
      ;;
  esac
  command -v systemctl >/dev/null 2>&1 || { echo "需要 systemd"; exit 1; }
}

urlencode() {
  python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

randpw() {
  openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 20
}

detect_ip() {
  local v4 v6
  v4="$(curl -4 -fsSL --max-time 8 https://api.ipify.org || true)"
  v6="$(curl -6 -fsSL --max-time 8 https://api64.ipify.org || true)"
  if [ -n "$v4" ]; then
    IP="$v4"
  elif [ -n "$v6" ]; then
    IP="[$v6]"
  else
    echo "没有取到公网 IP"
    exit 1
  fi
}

load_meta() {
  [ -f "$META" ] || { echo "还没有安装"; exit 1; }
  # 缺少 HOP_MODE 的旧安装仍使用原先的 DNAT，避免静默中断现有连接。
  unset HOP_MODE
  # shellcheck disable=SC1090
  . "$META"
  case "${HOP_MODE:-}" in
    native|legacy) ;;
    '') [ "${HOP:-0}" = 1 ] && HOP_MODE=legacy || HOP_MODE=native ;;
    *) echo "未知端口跳跃模式: $HOP_MODE"; return 1 ;;
  esac
  # 兼容旧版本：以前只要有 OBFS 密码就表示开启 Gecko 混淆。
  case "${OBFS_ENABLED:-}" in
    0|1) ;;
    *) [ -n "${OBFS:-}" ] && OBFS_ENABLED=1 || OBFS_ENABLED=0 ;;
  esac
  OBFS_TYPE="${OBFS_TYPE:-gecko}"
  case "$OBFS_TYPE" in
    gecko|salamander) ;;
    *) echo "未知混淆类型: $OBFS_TYPE"; return 1 ;;
  esac
}

save_meta() {
  mkdir -p "$BASE"
  local key
  : > "$META"
  for key in PORT AUTH OBFS_ENABLED OBFS_TYPE OBFS UP DOWN IP SNI CERT_MODE DOMAIN EMAIL HOP HOP_MODE HOP_START HOP_END HOP_IFACE; do
    printf '%s=%q\n' "$key" "${!key-}" >> "$META"
  done
  chmod 600 "$META"
}

download_bin() {
  mkdir -p "$BASE" /etc/hysteria
  wget -O "$BIN" "https://download.hysteria.network/app/latest/hysteria-linux-$arch" || {
    rm -f "$BIN"
    echo "内核下载失败"
    exit 1
  }
  chmod +x "$BIN"
}

write_unit() {
  cat > /etc/systemd/system/hysteria.service <<EOF
[Unit]
Description=Hysteria2 Gecko
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$BASE
ExecStart=$BIN server -c $CFG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

write_config() {
  local tls_block obfs_block quoted_auth quoted_obfs quoted_domain quoted_email quoted_acme_dir listen_port
  quoted_auth="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$AUTH")" || return 1
  quoted_obfs="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "${OBFS:-}")" || return 1
  if [ "$CERT_MODE" = "acme" ]; then
    [ -n "${DOMAIN:-}" ] && [ -n "${EMAIL:-}" ] || { echo "ACME 域名和邮箱不能为空"; return 1; }
    quoted_domain="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$DOMAIN")" || return 1
    quoted_email="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$EMAIL")" || return 1
    quoted_acme_dir="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$BASE/acme")" || return 1
    tls_block="acme:
  domains:
    - ${quoted_domain}
  email: ${quoted_email}
  dir: ${quoted_acme_dir}"
  else
    tls_block="tls:
  cert: /etc/hysteria/cert.crt
  key: /etc/hysteria/private.key"
  fi
  if [ "${OBFS_ENABLED:-0}" = "1" ]; then
    case "${OBFS_TYPE:-gecko}" in gecko|salamander) ;; *) echo "未知混淆类型"; return 1 ;; esac
    obfs_block="obfs:
  type: ${OBFS_TYPE:-gecko}
  ${OBFS_TYPE:-gecko}:
    password: ${quoted_obfs}"
  else
    obfs_block=""
  fi
  listen_port="$PORT"
  if [ "${HOP:-0}" = 1 ] && [ "${HOP_MODE:-legacy}" = native ]; then
    [[ "${HOP_START:-}" =~ ^[0-9]+$ && "${HOP_END:-}" =~ ^[0-9]+$ ]] || { echo "跳跃端口范围无效"; return 1; }
    listen_port="${HOP_START}-${HOP_END}"
  fi
  cat > "$CFG" <<EOF
listen: :${listen_port}

${tls_block}

${obfs_block}

auth:
  type: password
  password: ${quoted_auth}

ignoreClientBandwidth: false
bandwidth:
  up: ${UP} mbps
  down: ${DOWN} mbps
EOF
}

write_clients() {
  local enc_auth enc_obfs extra link bare query node_name
  umask 077
  enc_auth="$(urlencode "$AUTH")" || return 1
  extra=""
  query="sni=$(urlencode "$SNI")" || return 1
  node_name="HY2"
  if [ "${OBFS_ENABLED:-0}" = "1" ]; then
    enc_obfs="$(urlencode "$OBFS")" || return 1
    case "${OBFS_TYPE:-gecko}" in gecko|salamander) ;; *) echo "未知混淆类型"; return 1 ;; esac
    query="obfs=${OBFS_TYPE:-gecko}&obfs-password=${enc_obfs}&${query}"
    if [ "${OBFS_TYPE:-gecko}" = salamander ]; then node_name="HY2-Salamander"; else node_name="HY2-Gecko"; fi
  fi
  [ "$CERT_MODE" = "self" ] && extra="&insecure=1"
  if [ "${HOP:-0}" = "1" ]; then
    if [ "${HOP_MODE:-legacy}" = native ]; then
      extra="${extra}&mport=${HOP_START}-${HOP_END}"
    else
      extra="${extra}&mport=${PORT},${HOP_START}-${HOP_END}"
    fi
  fi
  link="hysteria2://${enc_auth}@${IP}:${PORT}/?${query}${extra}#${node_name}"
  echo "$link" > "$BASE/neko.txt"
  qrencode -o "$BASE/hy2.png" "$link" || return 1
  bare="${IP//[\[\]]/}"
  # JSON flow mappings are also valid YAML; quoting protects custom passwords and IPv6.
  python3 - "$bare" "$PORT" "$AUTH" "$SNI" "$CERT_MODE" "${OBFS_ENABLED:-0}" "${OBFS_TYPE:-gecko}" "${OBFS:-}" "${HOP:-0}" "${HOP_START:-}" "${HOP_END:-}" > "$BASE/clash-mate.yaml" <<'PY'
import json, sys
ip, port, password, sni, cert, obfs_on, obfs_type, obfs, hop, start, end = sys.argv[1:]
node = {'name': 'h-delux', 'type': 'hysteria2', 'server': ip, 'port': int(port),
        'password': password, 'alpn': ['h3'], 'sni': sni,
        'skip-cert-verify': cert == 'self'}
if obfs_on == '1':
    node.update({'obfs': obfs_type, 'obfs-password': obfs})
node['fast-open'] = True
if hop == '1':
    node['ports'] = f'{port},{start}-{end}'
print('proxies:\n  - ' + json.dumps(node, ensure_ascii=False))
PY
  [ $? -eq 0 ] || return 1
  chmod 600 "$BASE/neko.txt" "$BASE/clash-mate.yaml" "$BASE/hy2.png"
}

restart_svc() {
  write_unit || return 1
  systemctl enable hysteria.service || return 1
  systemctl restart hysteria.service
}

show_info() {
  load_meta || return 1
  write_clients || return 1
  echo "地址: $IP"
  echo "端口: $PORT"
  echo "认证密码: $AUTH"
  if [ "${OBFS_ENABLED:-0}" = "1" ]; then
    echo "混淆: $OBFS_TYPE，密码: $OBFS"
  else
    echo "混淆: 关闭"
  fi
  echo "证书: $CERT_MODE  SNI: $SNI"
  if [ "${HOP:-0}" = 1 ]; then
    echo "端口跳跃: ${HOP_START}-${HOP_END}（${HOP_MODE}）"
    [ "$HOP_MODE" != legacy ] || echo "旧版 DNAT 跳跃仍在使用；菜单 10 可迁移到内核范围监听。"
  fi
  echo
  echo "节点链接:"
  cat "$BASE/neko.txt"
  echo
  qrencode -t ANSIUTF8 < "$BASE/neko.txt" || true
  echo
  echo "Clash 配置:"
  cat "$BASE/clash-mate.yaml"
  echo "二维码图片: $BASE/hy2.png"
  echo "Clash Party: $BASE/clash-mate.yaml"
  echo "配置: $CFG"
}

make_self_cert() {
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout /etc/hysteria/private.key \
    -out /etc/hysteria/cert.crt \
    -subj "/CN=${SNI}" -days 3650
  chmod 600 /etc/hysteria/private.key
}

apply_hop() {
  local iface
  # 仅维护旧版配置；新范围监听由 Hysteria 自行管理转发规则。
  [ "${HOP_MODE:-legacy}" != native ] || return 0
  if [ "${HOP:-0}" != "1" ]; then
    systemctl disable --now ipppp.service 2>/dev/null || true
    rm -f /etc/systemd/system/ipppp.service "$BASE/ipppp.sh"
    systemctl daemon-reload
    return
  fi
  iface="$HOP_IFACE"
  cat > "$BASE/ipppp.sh" <<EOF
#!/bin/bash
iptables -t nat -C PREROUTING -i ${iface} -p udp --dport ${HOP_START}:${HOP_END} -j DNAT --to-destination :${PORT} 2>/dev/null \
  || iptables -t nat -A PREROUTING -i ${iface} -p udp --dport ${HOP_START}:${HOP_END} -j DNAT --to-destination :${PORT}
EOF
  chmod +x "$BASE/ipppp.sh"
  cat > /etc/systemd/system/ipppp.service <<EOF
[Unit]
Description=Hysteria UDP port hop
After=network-online.target

[Service]
Type=oneshot
ExecStart=$BASE/ipppp.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now ipppp.service
}
install_hysteria() {
  if [ -f "$META" ]; then
    echo "已经安装。要重装请先选 2。"
    exit 1
  fi
  need_pkgs || return 1
  detect_ip
  download_bin

  local in_port in_auth in_obfs in_obfs_type in_up in_down in_sni in_ip in_cert in_hop

    while :; do
    rand_port=$((RANDOM % 55536 + 10000))
    if ! ss -lntu 2>/dev/null | awk '{print $5}' | grep -Eq "[:.]${rand_port}$"; then
      break
    fi
  done
  read -r -p "端口 [回车随机: ${rand_port}]: " in_port
  PORT="${in_port:-$rand_port}"
  [[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || { echo "端口必须是 1-65535 的数字"; exit 1; }

  read -r -p "认证密码 [回车随机]: " in_auth
  AUTH="${in_auth:-$(randpw)}"

  read -r -p "混淆方式 1=Gecko 2=Salamander 3=关闭 [1]: " in_obfs_type || return 1
  case "${in_obfs_type:-1}" in
    1) OBFS_ENABLED=1; OBFS_TYPE=gecko ;;
    2) OBFS_ENABLED=1; OBFS_TYPE=salamander ;;
    3|0) OBFS_ENABLED=0; OBFS_TYPE=gecko ;;
    *) echo "请选择 1、2 或 3"; return 1 ;;
  esac
  OBFS=""
  if [ "$OBFS_ENABLED" = 1 ]; then
    read -r -p "$OBFS_TYPE 混淆密码 [回车随机]: " in_obfs || return 1
    OBFS="${in_obfs:-$(randpw)}"
    [ -n "$OBFS" ] || { echo "随机密码生成失败"; return 1; }
  fi

  read -r -p "上行 Mbps [100]: " in_up
  UP="${in_up:-100}"
  read -r -p "下行 Mbps [200]: " in_down
  DOWN="${in_down:-200}"

  read -r -p "服务器地址 [自动检测: $IP]: " in_ip
  [ -n "$in_ip" ] && IP="$in_ip"

  read -r -p "证书类型 1=自签 2=ACME域名 0=返回上级菜单 [1]: " in_cert || return 1
  in_cert="${in_cert:-1}"
  [[ "$in_cert" != 0 ]] || { echo "已取消安装；已下载的内核和依赖保留。"; return 125; }
  [[ "$in_cert" = 1 || "$in_cert" = 2 ]] || { echo "请选择 1、2 或 0"; return 1; }
  DOMAIN=""
  EMAIL=""

  if [ "$in_cert" = "2" ]; then
    CERT_MODE="acme"
    echo "ACME 自动签发与续期要求：域名解析到本机，且公网 TCP 80 或 TCP 443 可达。"
    read -r -p "已解析到本机的域名: " DOMAIN
    DOMAIN="$(hy2_normalize_acme_domain "$DOMAIN")" || return 1
    read -r -p "ACME 邮箱 [admin@${DOMAIN}]: " EMAIL
    EMAIL="${EMAIL:-admin@${DOMAIN}}"
    SNI="$DOMAIN"
    IP="$DOMAIN"
  else
    CERT_MODE="self"
    read -r -p "自签证书 SNI [${SNI_DEFAULT}]: " in_sni
    SNI="${in_sni:-$SNI_DEFAULT}"
    make_self_cert
  fi

  HOP=0
  HOP_MODE=native
  HOP_START=""
  HOP_END=""
  HOP_IFACE=""
  read -r -p "开启端口跳跃? 1=开启 [回车不开启]: " in_hop || return 1
  if [ "$in_hop" = "1" ]; then
    read -r -p "起始端口 [20000]: " HOP_START || return 1
    HOP_START="${HOP_START:-20000}"
    read -r -p "结束端口 [30000]: " HOP_END || return 1
    HOP_END="${HOP_END:-30000}"
    hy2_validate_hop_range "$HOP_START" "$HOP_END" || return 1
    HOP_START=$((10#$HOP_START)); HOP_END=$((10#$HOP_END))
    hy2_require_native_hop || return 1
    hy2_check_hop_ports "$HOP_START" "$HOP_END" || return 1
    HOP=1
    PORT="$HOP_START"
    echo "范围监听的主端口为 $PORT；请放行 UDP ${HOP_START}-${HOP_END}。"
  fi

  if ! save_meta || ! write_config || ! write_clients || ! apply_hop || ! restart_svc; then
    echo "安装或服务启动失败，配置已保留，请检查菜单 7 的日志。"
    return 1
  fi
  sleep 1
  if ! systemctl is-active --quiet hysteria.service; then
    echo "服务未能正常运行，请检查菜单 7 的日志。"
    if [ "$CERT_MODE" = acme ]; then
      echo "ACME 签发失败时，请确认域名 DNS 指向本机且公网 TCP 80/443 可达。"
    fi
    return 1
  fi
  systemctl --no-pager --full status hysteria.service || true
  echo
  show_info
}

uninstall_hysteria() {
  systemctl disable --now hysteria.service 2>/dev/null || true
  systemctl disable --now ipppp.service 2>/dev/null || true
  rm -f /etc/systemd/system/hysteria.service /etc/systemd/system/ipppp.service
  systemctl daemon-reload
  rm -rf "$BASE" /etc/hysteria/cert.crt /etc/hysteria/private.key
  echo "已卸载服务、配置、链接和二维码。软件包和当前 iptables 规则还在。"
}

get_local_ver() {
  if [ -x "$BIN" ]; then
    "$BIN" version 2>/dev/null | grep -i '^Version' | grep -o 'v[0-9][0-9.]*' | head -1
  fi
}

# Hysteria 2.8.0 起支持服务端 listen 端口范围，并由内核管理防火墙重定向。
hy2_require_native_hop() {
  local version major minor
  version="$(get_local_ver)"
  if [[ "$version" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    major=$((10#${BASH_REMATCH[1]})); minor=$((10#${BASH_REMATCH[2]}))
    if (( major > 2 || (major == 2 && minor >= 8) )); then return 0; fi
  fi
  echo "范围监听需要 Hysteria v2.8.0 或更新版本，当前: ${version:-未知}；请先通过菜单 5 更新内核。"
  return 1
}

hy2_validate_hop_range() {
  local start="$1" end="$2"
  [[ "$start" =~ ^[0-9]{1,5}$ && "$end" =~ ^[0-9]{1,5}$ ]] || { echo "端口必须是 1-65535 的数字"; return 1; }
  start=$((10#$start)); end=$((10#$end))
  (( start >= 1 && end <= 65535 && start < end )) || { echo "端口范围须为 1-65535 且结束端口大于起始端口"; return 1; }
}

hy2_check_hop_ports() {
  local start="$1" end="$2" allow_self="${3:-0}" main_pid=0 sockets conflict
  if [ "$allow_self" = 1 ]; then
    main_pid="$(systemctl show -p MainPID --value hysteria.service 2>/dev/null || true)"
    [[ "$main_pid" =~ ^[0-9]+$ ]] || main_pid=0
  fi
  sockets="$(ss -lunp)" || { echo "无法检查已占用 UDP 端口"; return 1; }
  # 只忽略完全属于当前 hysteria.service 主进程的套接字；未知或共享的占用仍视为冲突。
  conflict="$(printf '%s\n' "$sockets" | awk -v a="$start" -v b="$end" -v self="$main_pid" '
    NR>1 {
      n=split($4,p,":"); v=p[n]
      if (v !~ /^[0-9]+$/ || v<a || v>b) next
      line=$0; owners=0; ours=1
      while (match(line, /pid=[0-9]+/)) {
        pid=substr(line,RSTART+4,RLENGTH-4)
        if (self == 0 || pid != self) ours=0
        owners++
        line=substr(line,RSTART+RLENGTH)
      }
      if (owners == 0 || !ours) {print; exit}
    }')"
  if [ -n "$conflict" ]; then
    echo "UDP 端口范围存在占用，进程和 PID 如下（来自 ss）："
    printf '%s\n' "$conflict"
    if [ "$allow_self" = 1 ]; then
      if [ "$main_pid" != 0 ]; then
        echo "当前 hysteria.service 主进程 PID: $main_pid"
      else
        echo "无法获取 hysteria.service 的主进程 PID。"
      fi
    fi
    echo "如未显示进程信息，请检查系统权限或使用 ss -lunp 查看。"
    return 1
  fi
}

get_latest_ver() {
  local v
  v="$(curl -fsSL --max-time 10 "https://api.hy2.io/v1/update?cver=installscript&plat=linux&arch=${arch}&chan=release&side=server" 2>/dev/null \
      | grep -oE '"lver":[[:space:]]*"v[0-9][0-9.]*"' | grep -oE 'v[0-9][0-9.]*' | head -1 || true)"
  if [ -z "$v" ]; then
    v="$(curl -fsSL --max-time 10 https://api.github.com/repos/apernet/hysteria/releases/latest 2>/dev/null \
        | grep -oE '"tag_name":[[:space:]]*"app/v[0-9][0-9.]*"' | grep -oE 'v[0-9][0-9.]*' | head -1 || true)"
  fi
  echo "$v"
}

update_bin() {
  load_meta
  local cur latest ans
  cur="$(get_local_ver)"
  latest="$(get_latest_ver)"
  echo "当前版本: ${cur:-未知}"
  echo "最新版本: ${latest:-获取失败}"

  if [ -z "$latest" ]; then
    read -r -p "没有取到最新版本，仍然下载最新内核? [y/N]: " ans
    [ "$ans" = "y" ] || [ "$ans" = "Y" ] || { echo "已取消"; return; }
  elif [ "$cur" = "$latest" ]; then
    read -r -p "已经是最新版本，是否重新下载覆盖? [y/N]: " ans
    [ "$ans" = "y" ] || [ "$ans" = "Y" ] || { echo "已取消"; return; }
  else
    read -r -p "发现新版本 ${cur:-未知} -> ${latest}，是否更新? [Y/n]: " ans
    if [ "$ans" = "n" ] || [ "$ans" = "N" ]; then
      echo "已取消"
      return
    fi
  fi

  local tmp="${BIN}.new"
  wget -O "$tmp" "https://download.hysteria.network/app/latest/hysteria-linux-$arch" || {
    rm -f "$tmp"
    echo "下载失败，保持原版本"
    return 1
  }
  chmod +x "$tmp"
  if ! "$tmp" version >/dev/null 2>&1; then
    rm -f "$tmp"
    echo "新内核无法运行，保持原版本"
    return 1
  fi

  cp -f "$BIN" "${BIN}.bak" 2>/dev/null || true
  systemctl stop hysteria.service || true
  mv -f "$tmp" "$BIN"
  restart_svc
  sleep 1

  if systemctl is-active --quiet hysteria.service; then
    echo "更新完成，当前版本: $(get_local_ver)"
  else
    echo "新内核启动失败，正在回滚"
    mv -f "${BIN}.bak" "$BIN"
    restart_svc
    return 1
  fi
}

service_op() {
  load_meta
  echo "1 启动  2 关闭  3 重启  0 返回上级菜单"
  read -r -p "选择: " op || return
  case "$op" in
    0|q|Q) return 125 ;;
    1) systemctl start hysteria.service ;;
    2) systemctl stop hysteria.service ;;
    3) systemctl restart hysteria.service ;;
    *) echo "无效选项"; exit 1 ;;
  esac
  systemctl --no-pager --full status hysteria.service || true
}

show_status() {
  systemctl --no-pager --full status hysteria.service || true
  echo
  journalctl -u hysteria.service -n 40 --no-pager || true
}

change_port() {
  load_meta || return 1
  if [ "${HOP:-0}" = 1 ] && [ "$HOP_MODE" = native ]; then
    echo "范围监听的主端口为范围起始端口，请使用菜单 10 修改端口范围。"
    return 1
  fi
  read -r -p "新端口: " PORT
  [[ "$PORT" =~ ^[0-9]+$ ]] || { echo "端口必须是数字"; exit 1; }
  save_meta
  write_config
  write_clients
  apply_hop
  restart_svc
  show_info
}

change_bw() {
  load_meta
  read -r -p "上行 Mbps [$UP]: " up
  read -r -p "下行 Mbps [$DOWN]: " down
  UP="${up:-$UP}"
  DOWN="${down:-$DOWN}"
  save_meta
  write_config
  restart_svc
  echo "带宽已改为 上 ${UP} / 下 ${DOWN} Mbps"
}
# 仅移除本脚本旧版生成的精确 DNAT 规则，不清空其他防火墙配置。
hy2_remove_legacy_hop() {
  local iface="$1" start="$2" end="$3" port="$4"
  [ -n "$iface" ] && [ -n "$start" ] && [ -n "$end" ] || { echo "旧跳跃规则参数不完整，无法安全迁移"; return 1; }
  iptables -t nat -S PREROUTING >/dev/null || { echo "无法检查旧版 iptables 规则"; return 1; }
  if iptables -t nat -C PREROUTING -i "$iface" -p udp --dport "${start}:${end}" -j DNAT --to-destination ":${port}" 2>/dev/null; then
    iptables -t nat -D PREROUTING -i "$iface" -p udp --dport "${start}:${end}" -j DNAT --to-destination ":${port}" || return 1
  fi
  if [ -f /etc/systemd/system/ipppp.service ]; then
    systemctl disable --now ipppp.service || return 1
  fi
}

change_hop() {
  local HOP HOP_MODE HOP_START HOP_END HOP_IFACE PORT
  local old_hop old_mode old_start old_end old_iface old_port default_start default_end op temp stage backup file running=0 ok legacy_touched=0
  local -a files=(meta.env config.yaml neko.txt hy2.png clash-mate.yaml)
  load_meta || return 1
  old_hop="${HOP:-0}"; old_mode="$HOP_MODE"; old_start="${HOP_START:-}"; old_end="${HOP_END:-}"; old_iface="${HOP_IFACE:-}"; old_port="$PORT"
  if [ "$old_hop" = 1 ]; then
    echo "当前端口跳跃: ${old_start}-${old_end}（${old_mode}）"
  else
    echo "当前端口跳跃: 未开启"
  fi
  echo "1 开启或修改（范围监听）  2 关闭  0 返回上级菜单"
  read -r -p "选择 [回车返回]: " op || return 1
  case "$op" in
    0|q|Q|'') return 125 ;;
    1)
      default_start="${old_start:-20000}"; default_end="${old_end:-30000}"
      read -r -p "起始端口 [$default_start]: " HOP_START || return 1
      HOP_START="${HOP_START:-$default_start}"
      read -r -p "结束端口 [$default_end]: " HOP_END || return 1
      HOP_END="${HOP_END:-$default_end}"
      hy2_validate_hop_range "$HOP_START" "$HOP_END" || return 1
      HOP_START=$((10#$HOP_START)); HOP_END=$((10#$HOP_END))
      hy2_require_native_hop || return 1
      hy2_check_hop_ports "$HOP_START" "$HOP_END" 1 || return 1
      HOP=1; HOP_MODE=native; HOP_IFACE=""; PORT="$HOP_START"
      echo "新主端口为 $PORT，服务端将使用 listen: :${HOP_START}-${HOP_END}。"
      ;;
    2) HOP=0; HOP_MODE=native; HOP_START=""; HOP_END=""; HOP_IFACE="" ;;
    *) echo "无效选项"; return 1 ;;
  esac
  umask 077
  temp="$(mktemp -d "$BASE/.hop.XXXXXXXX")" || return 1
  stage="$temp/stage"; backup="$temp/backup"
  mkdir "$stage" "$backup" || { rm -rf "$temp"; return 1; }
  for file in "${files[@]}"; do
    if [ -f "$BASE/$file" ]; then
      cp -p "$BASE/$file" "$backup/$file" || { echo "备份失败"; rm -rf "$temp"; return 1; }
    fi
  done
  if ! ( BASE="$stage"; META="$stage/meta.env"; CFG="$stage/config.yaml"; save_meta && write_config && write_clients ); then
    echo "生成配置失败，原配置未改变。"; rm -rf "$temp"; return 1
  fi
  systemctl is-active --quiet hysteria.service && running=1
  ok=1
  if [ "$old_hop" = 1 ] && [ "$old_mode" = legacy ]; then
    legacy_touched=1
    hy2_remove_legacy_hop "$old_iface" "$old_start" "$old_end" "$old_port" || ok=0
  fi
  if [ "$ok" = 1 ]; then
    for file in "${files[@]}"; do
      if ! cp -p "$stage/$file" "$BASE/$file"; then ok=0; break; fi
    done
  fi
  if [ "$ok" = 1 ] && [ "$running" = 1 ]; then
    if systemctl restart hysteria.service; then
      sleep 1
      systemctl is-active --quiet hysteria.service || ok=0
    else
      ok=0
    fi
  fi
  if [ "$ok" != 1 ]; then
    echo "应用失败，正在恢复旧配置。"
    [ "$running" = 0 ] || systemctl stop hysteria.service || true
    ok=1
    for file in "${files[@]}"; do
      if [ -f "$backup/$file" ]; then cp -p "$backup/$file" "$BASE/$file" || ok=0; else rm -f "$BASE/$file" || ok=0; fi
    done
    if [ "$legacy_touched" = 1 ]; then
      ( HOP=1; HOP_MODE=legacy; HOP_IFACE="$old_iface"; HOP_START="$old_start"; HOP_END="$old_end"; PORT="$old_port"; apply_hop ) || ok=0
    fi
    if [ "$running" = 1 ]; then
      systemctl restart hysteria.service && systemctl is-active --quiet hysteria.service || ok=0
    fi
    if [ "$ok" = 1 ]; then rm -rf "$temp"; echo "已恢复旧配置。"; else echo "恢复未完全成功，备份保留在 $backup。"; fi
    return 1
  fi
  if [ "$legacy_touched" = 1 ]; then
    rm -f /etc/systemd/system/ipppp.service "$BASE/ipppp.sh" || echo "警告：旧启动文件清理失败，请手动检查。"
    systemctl daemon-reload || echo "警告：systemd 配置刷新失败。"
  fi
  rm -rf "$temp"
  if [ "$running" = 1 ]; then echo "配置已更新，服务已重启。"; else echo "配置已更新；服务原本未运行，请按需启动。"; fi
  if [ "$HOP" = 1 ]; then echo "请在防火墙和云安全组放行 UDP ${HOP_START}-${HOP_END}。"; fi
  echo "旧客户端需更新端口和链接。"
  show_info
}

reset_pass() {
  load_meta
  AUTH="$(randpw)"
  if [ "${OBFS_ENABLED:-0}" = "1" ]; then
    OBFS="$(randpw)"
  fi
  save_meta
  write_config
  write_clients
  restart_svc
  show_info
}

switch_obfs() {
  local op in_obfs OBFS_ENABLED OBFS_TYPE OBFS old_enabled old_type old_obfs
  local temp stage backup file running=0 ok
  local -a files=(meta.env config.yaml neko.txt hy2.png clash-mate.yaml)
  load_meta || return 1
  old_enabled="$OBFS_ENABLED"; old_type="$OBFS_TYPE"; old_obfs="${OBFS:-}"
  if [ "$OBFS_ENABLED" = 1 ]; then
    echo "当前混淆: $OBFS_TYPE"
  else
    echo "当前混淆: 关闭"
  fi
  echo "1 Gecko  2 Salamander  3 关闭混淆  0 返回上级菜单"
  read -r -p "选择 [回车返回]: " op || return 1
  case "$op" in
    0|q|Q|'') return 125 ;;
    1) OBFS_ENABLED=1; OBFS_TYPE=gecko ;;
    2) OBFS_ENABLED=1; OBFS_TYPE=salamander ;;
    3) OBFS_ENABLED=0 ;;
    *) echo "无效选项"; return 1 ;;
  esac
  if [ "$OBFS_ENABLED" = 1 ]; then
    read -r -p "$OBFS_TYPE 混淆密码 [回车保留当前/随机]: " in_obfs || return 1
    if [ -n "$in_obfs" ]; then OBFS="$in_obfs"; elif [ -z "${OBFS:-}" ]; then OBFS="$(randpw)"; fi
    [ -n "$OBFS" ] || { echo "随机密码生成失败"; return 1; }
  fi
  if [ "$old_enabled" = "$OBFS_ENABLED" ] && [ "$old_type" = "$OBFS_TYPE" ] && [ "$old_obfs" = "${OBFS:-}" ]; then
    echo "没有修改"; return 0
  fi
  umask 077
  temp="$(mktemp -d "$BASE/.obfs.XXXXXXXX")" || return 1
  stage="$temp/stage"; backup="$temp/backup"
  mkdir "$stage" "$backup" || { rm -rf "$temp"; return 1; }
  for file in "${files[@]}"; do
    if [ -f "$BASE/$file" ]; then
      cp -p "$BASE/$file" "$backup/$file" || { echo "备份失败"; rm -rf "$temp"; return 1; }
    fi
  done
  if ! ( BASE="$stage"; META="$stage/meta.env"; CFG="$stage/config.yaml"; save_meta && write_config && write_clients ); then
    echo "生成配置或二维码失败，原配置未改变。"; rm -rf "$temp"; return 1
  fi
  systemctl is-active --quiet hysteria.service && running=1
  ok=1
  for file in "${files[@]}"; do
    if ! cp -p "$stage/$file" "$BASE/$file"; then ok=0; break; fi
  done
  if [ "$ok" = 1 ] && [ "$running" = 1 ]; then
    if systemctl restart hysteria.service; then
      sleep 1
      systemctl is-active --quiet hysteria.service || ok=0
    else
      ok=0
    fi
  fi
  if [ "$ok" != 1 ]; then
    echo "应用失败，正在恢复旧配置。"
    ok=1
    for file in "${files[@]}"; do
      if [ -f "$backup/$file" ]; then
        cp -p "$backup/$file" "$BASE/$file" || ok=0
      else
        rm -f "$BASE/$file" || ok=0
      fi
    done
    if [ "$running" = 1 ]; then
      systemctl restart hysteria.service && systemctl is-active --quiet hysteria.service || ok=0
    fi
    if [ "$ok" = 1 ]; then rm -rf "$temp"; echo "已恢复旧配置。"; else echo "恢复未完全成功，备份保留在 $backup。"; fi
    return 1
  fi
  rm -rf "$temp"
  if [ "$running" = 1 ]; then echo "混淆已更新，服务已重启。"; else echo "混淆已更新；服务原本未运行，请按需启动。"; fi
  echo "客户端必须使用相同混淆类型和密码；旧客户端需更新。"
  show_info
}
refresh_ip() {
  load_meta
  detect_ip
  save_meta
  write_clients
  show_info
}

refresh_ipv6() {
  load_meta
  local v6
  v6="$(curl -6 -fsSL --max-time 8 https://api64.ipify.org || true)"
  if [ -z "$v6" ]; then
    echo "没有取到 IPv6 地址"
    return 1
  fi
  IP="[$v6]"
  save_meta
  write_clients
  show_info
}

# SNI 是客户端 TLS 参数；自签模式跳过证书校验，不必重签证书或重启服务。
change_sni() {
  local SNI new_sni old_sni domain temp stage backup file answer restore_ok
  local -a files=(meta.env neko.txt hy2.png clash-mate.yaml)
  load_meta
  old_sni="$SNI"
  echo "当前 SNI: $old_sni（证书: $CERT_MODE）"
  read -r -p "新 SNI 域名 [回车或 0 返回]: " new_sni || return 1
  [[ -n "$new_sni" && "$new_sni" != 0 ]] || { echo "已取消"; return 125; }
  new_sni="$(mieru_normalize_address "$new_sni")" || return 1
  if ! python3 - "$new_sni" <<'PY'
import ipaddress, sys
try:
    ipaddress.ip_address(sys.argv[1])
except ValueError:
    sys.exit(0)
print('SNI 必须是域名，不能是 IP 地址', file=sys.stderr)
sys.exit(1)
PY
  then return 1; fi
  if [ "$CERT_MODE" = acme ]; then
    domain="$(mieru_normalize_address "${DOMAIN:-}")" || return 1
    if [ "${new_sni,,}" != "${domain,,}" ]; then
      echo "ACME 证书模式下，SNI 必须与证书域名 $domain 一致；如需更换域名请使用证书菜单。"
      return 1
    fi
  fi
  if [ "$new_sni" = "$old_sni" ]; then echo "SNI 没有变化"; return 0; fi
  echo "新 SNI: $new_sni"
  if [ "$CERT_MODE" = self ]; then
    echo "只更新客户端 SNI；保留现有自签证书，其证书名不会改变，客户端仍需跳过证书验证。"
  fi
  read -r -p "确认更新链接、配置和二维码? [y/N]: " answer || return 1
  [[ "$answer" = [yY] ]] || { echo "已取消"; return 0; }
  umask 077
  temp="$(mktemp -d "$BASE/.sni.XXXXXXXX")" || return 1
  stage="$temp/stage"; backup="$temp/backup"
  mkdir "$stage" "$backup" || { rm -rf "$temp"; return 1; }
  for file in "${files[@]}"; do
    if [ -f "$BASE/$file" ]; then
      cp -p "$BASE/$file" "$backup/$file" || { echo "备份失败"; rm -rf "$temp"; return 1; }
    fi
  done
  SNI="$new_sni"
  if ! ( BASE="$stage"; META="$stage/meta.env"; save_meta && write_clients ); then
    echo "生成配置或二维码失败，原配置未改变。"; rm -rf "$temp"; return 1
  fi
  for file in "${files[@]}"; do
    if ! cp -p "$stage/$file" "$BASE/$file"; then
      echo "保存失败，正在恢复旧配置。"
      restore_ok=1
      for file in "${files[@]}"; do
        if [ -f "$backup/$file" ]; then
          cp -p "$backup/$file" "$BASE/$file" || restore_ok=0
        else
          rm -f "$BASE/$file" || restore_ok=0
        fi
      done
      if [ "$restore_ok" = 1 ]; then rm -rf "$temp"; else echo "恢复未完全成功，备份保留在 $backup。"; fi
      return 1
    fi
  done
  rm -rf "$temp"
  echo "SNI 已更新；服务端配置和证书未改变，无需重启。旧客户端需更新配置。"
  show_info
}

switch_cert() {
  local in_domain in_email
  load_meta || return 1
  echo "1 自签 www.bing.com"
  echo "2 ACME 域名证书"
  echo "0 返回上级菜单"
  read -r -p "选择: " op || return 1
  if [[ "$op" = 0 || "$op" = q || "$op" = Q || -z "$op" ]]; then
    return 125
  elif [ "$op" = "1" ]; then
    CERT_MODE="self"
    SNI="$SNI_DEFAULT"
    DOMAIN=""
    EMAIL=""
    make_self_cert || return 1
  elif [ "$op" = "2" ]; then
    echo "ACME 自动签发与续期要求：域名解析到本机，且公网 TCP 80 或 TCP 443 可达。"
    read -r -p "已解析到本机的域名: " in_domain || return 1
    DOMAIN="$(hy2_normalize_acme_domain "$in_domain")" || return 1
    read -r -p "ACME 邮箱 [admin@${DOMAIN}]: " in_email || return 1
    EMAIL="${in_email:-admin@${DOMAIN}}"
    CERT_MODE="acme"
    SNI="$DOMAIN"
    IP="$DOMAIN"
  else
    echo "无效选项"
    return 1
  fi
  if ! save_meta || ! write_config || ! write_clients || ! restart_svc; then
    echo "证书配置应用失败，请检查菜单 7 的日志。"
    return 1
  fi
  sleep 1
  if ! systemctl is-active --quiet hysteria.service; then
    echo "证书切换后服务未能正常运行，请检查菜单 7 的日志。"
    if [ "$CERT_MODE" = acme ]; then
      echo "请确认域名 DNS 指向本机且公网 TCP 80/443 可达。"
    fi
    return 1
  fi
  show_info
}
hy2_menu() {
local menu_action result
while true; do
  echo
  echo "========== Hysteria2 Gecko =========="
  echo "系统: $OS_TYPE  架构: $arch"
  echo "内核版本: $(get_local_ver 2>/dev/null || true)"
  echo "1  安装"
  echo "2  卸载"
  echo "3  查看链接和二维码"
  echo "4  返回协议菜单（也可输入 0）"
  echo "5  更新 Hysteria 内核"
  echo "6  启动 / 关闭 / 重启"
  echo "7  查看状态和日志"
  echo "8  修改端口"
  echo "9  修改带宽"
  echo "10 端口跳跃"
  echo "11 重置认证密码和混淆密码"
  echo "12 重新检测公网 IP"
  echo "13 切换自签 / ACME 证书"
  echo "14 IPV6"
  echo "15 切换混淆（Gecko / Salamander / 关闭）"
  echo "16 修改 SNI"
  read -r -p "选择: " choice || return

  result=0
  case "$choice" in
    1)  ( install_hysteria ) ;;
    2)  ( uninstall_hysteria ) ;;
    3)  ( show_info ) ;;
    4|0|q|Q) return ;;
    5)  ( update_bin ) ;;
    6)  ( service_op ) ;;
    7)  ( show_status ) ;;
    8)  ( change_port ) ;;
    9)  ( change_bw ) ;;
    10) ( change_hop ) ;;
    11) ( reset_pass ) ;;
    12) ( refresh_ip ) ;;
    13) ( switch_cert ) ;;
    14) ( refresh_ipv6 ) ;;
    15) ( switch_obfs ) ;;
    16) ( change_sni ) ;;
    *)  echo "无效选项" ;;
  esac || result=$?
  [ "$result" -ne 125 ] || continue

  echo
  read -r -p "回车返回 HY2 菜单，输入 0 返回协议菜单: " menu_action || return 0
  [[ "$menu_action" = 0 || "$menu_action" = q || "$menu_action" = Q ]] && return 0
done
}

# mieru 使用官方 mita 软件包和独立配置，不覆盖已有的 mita 安装。
mieru_normalize_address() {
  python3 - "$1" <<'PY'
import ipaddress, re, sys
value = sys.argv[1].strip()
try:
    if not value or '%' in value:
        raise ValueError('地址为空或包含 IPv6 区域标识')
    if value.startswith('[') or value.endswith(']'):
        if not (value.startswith('[') and value.endswith(']')):
            raise ValueError('IPv6 方括号不匹配')
        address = ipaddress.IPv6Address(value[1:-1])
    else:
        try:
            address = ipaddress.ip_address(value)
        except ValueError:
            if ':' in value or re.fullmatch(r'[0-9.]+', value):
                raise ValueError('无效的 IP 地址')
            name = value.encode('idna').decode('ascii').rstrip('.')
            labels = name.split('.')
            if len(name) > 253 or any(not re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', label) for label in labels):
                raise ValueError('无效的域名')
            address = name
    print(address)
except (ValueError, UnicodeError) as e:
    print('服务器地址无效：%s' % e, file=sys.stderr)
    sys.exit(1)
PY
}

hy2_normalize_acme_domain() {
  local domain
  domain="$(mieru_normalize_address "$1")" || return 1
  if python3 -c 'import ipaddress,sys; ipaddress.ip_address(sys.argv[1])' "$domain" >/dev/null 2>&1; then
    echo "ACME 证书必须使用域名，不能使用 IP 地址" >&2
    return 1
  fi
  printf '%s\n' "${domain,,}"
}

mieru_detect_address() {
  local version="$1" address normalized
  if [ "$version" = 6 ]; then
    address="$(curl -6 -fsSL --max-time 8 https://api64.ipify.org)" || { echo "无法检测公网 IPv6" >&2; return 1; }
  else
    address="$(curl -4 -fsSL --max-time 8 https://api.ipify.org)" || { echo "无法检测公网 IPv4" >&2; return 1; }
  fi
  normalized="$(mieru_normalize_address "$address")" || return 1
  if ! python3 -c 'import ipaddress,sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]).version == int(sys.argv[2]) else 1)' "$normalized" "$version"; then
    echo "检测结果不是有效的 IPv${version} 地址" >&2
    return 1
  fi
  echo "$normalized"
}

mieru_package() {
  local tmp url asset sha_url pkg sum
  tmp="$(mktemp -d)" || return 1
  if ! curl -fsSL --max-time 30 https://api.github.com/repos/enfein/mieru/releases/latest -o "$tmp/release.json"; then
    echo "无法获取 mieru 最新版本"
    rm -rf "$tmp"; return 1
  fi
  asset="$(python3 - "$tmp/release.json" "$OS_TYPE" "$arch" <<'PY'
import json, re, sys
with open(sys.argv[1], encoding='utf-8') as f:
    release = json.load(f)
tag = release.get('tag_name', '')
if not re.fullmatch(r'v[0-9]+(?:\.[0-9]+)+', tag):
    sys.exit(1)
v = tag[1:]
if sys.argv[2] in ('debian', 'ubuntu'):
    name = f'mita_{v}_{sys.argv[3]}.deb'
else:
    arch = {'amd64': 'x86_64', 'arm64': 'aarch64'}[sys.argv[3]]
    name = f'mita-{v}-1.{arch}.rpm'
assets = {a['name']: a['browser_download_url'] for a in release['assets']}
if name not in assets or name + '.sha256.txt' not in assets:
    sys.exit(1)
print(name)
PY
  )" || { echo "没有适合本系统的软件包"; rm -rf "$tmp"; return 1; }
  url="$(python3 -c 'import json,sys; print(next(a["browser_download_url"] for a in json.load(open(sys.argv[1]))["assets"] if a["name"]==sys.argv[2]))' "$tmp/release.json" "$asset")"
  sha_url="${url}.sha256.txt"
  pkg="$tmp/$asset"
  if ! curl -fL --retry 2 "$url" -o "$pkg" || ! curl -fsSL "$sha_url" -o "$tmp/checksum"; then
    echo "下载 mita 或校验文件失败"; rm -rf "$tmp"; return 1
  fi
  sum="$(awk '{print $1}' "$tmp/checksum" | head -1)"
  if ! [[ "$sum" =~ ^[a-fA-F0-9]{64}$ ]] || ! (cd "$tmp" && echo "$sum  $asset" | sha256sum -c -); then
    echo "mita 校验失败"; rm -rf "$tmp"; return 1
  fi
  case "$OS_TYPE" in
    debian|ubuntu) dpkg -i "$pkg" ;;
    *) rpm -Uvh "$pkg" ;;
  esac
  local result=$?
  rm -rf "$tmp"
  return "$result"
}

mieru_random_range() {
  local protocol="$1" start range i
  for ((i=0; i<100; i++)); do
    start=$((RANDOM % 50000 + 10000))
    range="${start}-$((start + 9))"
    if mieru_check_port "$range" "" "$protocol" >/dev/null; then
      echo "$range"; return
    fi
  done
  echo "无法找到空闲的 $protocol 端口范围" >&2
  return 1
}

mieru_write_clients() {
  python3 - "$MIERU_BASE" "$IP" "$TCP_PORT" "$UDP_PORT" "$TCP_USER" "$TCP_PASS" "$UDP_USER" "$UDP_PASS" <<'PY'
import json, os, sys, urllib.parse
base, address, tcp_port, udp_port, tcp_user, tcp_pass, udp_user, udp_pass = sys.argv[1:]
server = address.strip('[]')
authority = '[' + server + ']' if ':' in server else server
nodes = []
for name, protocol, port, user, password in (
        ('mt-hc', 'TCP', tcp_port, tcp_user, tcp_pass),
        ('mu-hc', 'UDP', udp_port, udp_user, udp_pass)):
    if not port:
        continue
    node = {'name': name, 'type': 'mieru', 'transport': protocol,
            'server': server, 'username': user, 'password': password}
    node['port-range' if '-' in port else 'port'] = port if '-' in port else int(port)
    nodes.append(node)
    query = urllib.parse.urlencode({'profile': name, 'port': port, 'protocol': protocol})
    link = 'mierus://{}:{}@{}?{}'.format(urllib.parse.quote(user, safe=''),
        urllib.parse.quote(password, safe=''), authority, query)
    with open(os.path.join(base, protocol.lower() + '.txt'), 'w', encoding='utf-8') as f:
        f.write(link + '\n')
with open(os.path.join(base, 'clash-mate.yaml'), 'w', encoding='utf-8') as f:
    f.write('proxies:\n' + ''.join('  - ' + json.dumps(node, ensure_ascii=False) + '\n' for node in nodes))
PY
  [ $? -eq 0 ] || return 1
  if [ -n "$TCP_PORT" ]; then qrencode -o "$MIERU_BASE/tcp.png" < "$MIERU_BASE/tcp.txt" || return 1; fi
  if [ -n "$UDP_PORT" ]; then qrencode -o "$MIERU_BASE/udp.png" < "$MIERU_BASE/udp.txt" || return 1; fi
}

show_mieru() {
  [ -f "$MIERU_BASE/clash-mate.yaml" ] || { echo "还没有安装 mieru"; return 1; }
  echo "Clash 配置:"
  cat "$MIERU_BASE/clash-mate.yaml"
  local protocol
  for protocol in tcp udp; do
    [ -f "$MIERU_BASE/$protocol.txt" ] || continue
    echo
    echo "${protocol^^} 分享链接 (mierus):"
    cat "$MIERU_BASE/$protocol.txt"
    qrencode -t ANSIUTF8 < "$MIERU_BASE/$protocol.txt" || true
    echo "二维码图片: $MIERU_BASE/$protocol.png"
  done
  echo "配置文件: $MIERU_BASE/clash-mate.yaml"
  if [ -f "$MIERU_BASE/tcp.txt" ] && [ -f "$MIERU_BASE/udp.txt" ]; then
    echo "提示: mita 账户不按传输方式隔离，两个账户均可使用 TCP 和 UDP 监听端口。"
  fi
  echo "提示: mierus 链接为官方简单分享格式，客户端需支持该格式。"
}

install_mieru() {
  if [ -e "$MIERU_BASE" ] || [ -e /etc/mita ] || [ -e /var/lib/mita ] || command -v mita >/dev/null 2>&1 || systemctl cat mita.service >/dev/null 2>&1; then
    echo "检测到已有 mita 或脚本配置，为避免覆盖请先自行备份并处理。"
    return 1
  fi
  need_pkgs || return 1
  detect_ip
  local in_ip mode port TCP_PORT="" UDP_PORT="" TCP_USER="" UDP_USER="" TCP_PASS="" UDP_PASS=""
  read -r -p "服务器地址 [自动检测: $IP；输入 6 自动检测 IPv6]: " in_ip || return 1
  if [ "$in_ip" = 6 ]; then
    IP="$(mieru_detect_address 6)" || return 1
  elif [ -n "$in_ip" ]; then
    IP="$in_ip"
  fi
  IP="$(mieru_normalize_address "$IP")" || return 1
  echo "传输方式: 1 仅 TCP  2 仅 UDP  3 TCP + UDP  0 返回上级菜单"
  read -r -p "选择 [3]: " mode || return 1
  mode="${mode:-3}"
  [[ "$mode" = 0 || "$mode" = q || "$mode" = Q ]] && { echo "已取消安装"; return 125; }
  [[ "$mode" = 1 || "$mode" = 2 || "$mode" = 3 ]] || { echo "无效选项"; return 1; }
  echo "默认使用随机的 10 个连续端口；也可输入单个端口或范围，如 30001-31200。"
  if [[ "$mode" = 1 || "$mode" = 3 ]]; then
    TCP_PORT="$(mieru_random_range TCP)" || return 1
    read -r -p "TCP 端口或范围 [$TCP_PORT]: " port || return 1
    TCP_PORT="$(mieru_normalize_port "${port:-$TCP_PORT}")" || return 1
    mieru_check_port "$TCP_PORT" "" TCP || return 1
    TCP_USER="tcp_$(openssl rand -hex 4)"; TCP_PASS="$(randpw)"
    [ -n "$TCP_USER" ] && [ -n "$TCP_PASS" ] || return 1
  fi
  if [[ "$mode" = 2 || "$mode" = 3 ]]; then
    UDP_PORT="$(mieru_random_range UDP)" || return 1
    read -r -p "UDP 端口或范围 [$UDP_PORT]: " port || return 1
    UDP_PORT="$(mieru_normalize_port "${port:-$UDP_PORT}")" || return 1
    mieru_check_port "$UDP_PORT" "" UDP || return 1
    UDP_USER="udp_$(openssl rand -hex 4)"; UDP_PASS="$(randpw)"
    [ -n "$UDP_USER" ] && [ -n "$UDP_PASS" ] || return 1
  fi
  umask 077
  mkdir -p "$MIERU_BASE" || return 1
  python3 - "$MIERU_BASE/server.json" "$TCP_PORT" "$UDP_PORT" "$TCP_USER" "$TCP_PASS" "$UDP_USER" "$UDP_PASS" <<'PY'
import json, sys
path, tcp_port, udp_port, tcp_user, tcp_pass, udp_user, udp_pass = sys.argv[1:]
config = {'portBindings': [], 'users': [], 'loggingLevel': 'INFO'}
for protocol, port, user, password in (('TCP', tcp_port, tcp_user, tcp_pass), ('UDP', udp_port, udp_user, udp_pass)):
    if port:
        binding = {'protocol': protocol}
        binding['portRange' if '-' in port else 'port'] = port if '-' in port else int(port)
        config['portBindings'].append(binding)
        config['users'].append({'name': user, 'password': password})
with open(path, 'w', encoding='utf-8') as f:
    json.dump(config, f, indent=2)
PY
  [ $? -eq 0 ] || { echo "生成服务端配置失败"; return 1; }
  mieru_write_clients || { echo "生成客户端配置失败"; return 1; }
  if ! mieru_package; then
    echo "安装失败，配置保留在 $MIERU_BASE，请检查后通过菜单卸载清理。"
    return 1
  fi
  if ! systemctl enable --now mita.service || ! mita replace config "$MIERU_BASE/server.json" || ! mita start; then
    echo "mita 配置或启动失败，请查看状态日志；配置保留在 $MIERU_BASE。"
    return 1
  fi
  if ! mita status | grep -q 'RUNNING'; then
    echo "mita 未处于 RUNNING 状态，请查看状态日志。"
    return 1
  fi
  show_mieru
  [ -z "$TCP_PORT" ] || echo "请放行 TCP $TCP_PORT。"
  [ -z "$UDP_PORT" ] || echo "请放行 UDP $UDP_PORT。"
  echo "请在防火墙及云安全组放行整个范围，并确保客户端和服务器时间同步。"
  echo "使用 IPv6 时还需确认服务器公网 IPv6 可达且服务支持 IPv6 监听。"
  echo "Mieru 在新建连接时选择端口，不会在连接中周期性跳端口。"
}

uninstall_mieru() {
  [ -f "$MIERU_BASE/server.json" ] || { echo "未发现本脚本安装的 mieru，不会卸载系统中的 mita。"; return 1; }
  local answer
  read -r -p "确认卸载本脚本安装的 mita 并删除其全部配置? [y/N]: " answer || return
  [[ "$answer" = [yY] ]] || { echo "已取消"; return; }
  systemctl disable --now mita.service 2>/dev/null || true
  if command -v mita >/dev/null 2>&1; then
    case "$OS_TYPE" in
      debian|ubuntu) dpkg -P mita || return 1 ;;
      *) rpm -e mita || return 1 ;;
    esac
  fi
  rm -rf "$MIERU_BASE" /etc/mita /var/lib/mita
  echo "mieru 已卸载；防火墙规则未更改。"
}

# 以客户端节点里的用户名对应服务端用户，不依赖用户数组的排列顺序。
mieru_load_edit_data() {
  local data_file="$1"
  python3 - "$MIERU_BASE/server.json" "$MIERU_BASE/clash-mate.yaml" > "$data_file" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding='utf-8') as f:
        config = json.load(f)
    with open(sys.argv[2], encoding='utf-8') as f:
        lines = f.read().splitlines()
    nodes = [json.loads(line.strip()[2:]) for line in lines if line.strip().startswith('- ')]
    selected = {}
    for node in nodes:
        if node.get('type') != 'mieru' or node.get('transport') not in ('TCP', 'UDP') or node['transport'] in selected:
            raise ValueError('节点类型或传输方式不正确')
        selected[node['transport']] = node
    if not selected:
        raise ValueError('没有 mieru 节点')
    if len({node['server'] for node in selected.values()}) != 1 or len({node['username'] for node in selected.values()}) != len(selected):
        raise ValueError('节点地址或用户名不匹配')
    for node in selected.values():
        key = 'portRange' if 'port-range' in node else 'port'
        port = node.get('port-range', node.get('port'))
        bindings = [b for b in config['portBindings'] if b.get('protocol') == node['transport'] and b.get(key) == port]
        users = [u for u in config['users'] if u.get('name') == node['username'] and u.get('password') == node['password']]
        if port is None or len(bindings) != 1 or len(users) != 1:
            raise ValueError('服务端配置与客户端节点不一致')
    tcp, udp = selected.get('TCP', {}), selected.get('UDP', {})
    port = lambda n: n.get('port-range', n.get('port', ''))
    values = [next(iter(selected.values()))['server'], port(tcp), port(udp), tcp.get('username', ''), tcp.get('password', ''), udp.get('username', ''), udp.get('password', '')]
    for value in values:
        text = str(value)
        if '\x00' in text:
            raise ValueError('配置包含非法字符')
        sys.stdout.buffer.write(text.encode('utf-8') + b'\0')
except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError) as e:
    print('读取 mieru 配置失败：%s' % e, file=sys.stderr)
    sys.exit(1)
PY
}

mieru_normalize_port() {
  local value="$1" start end
  if [[ "$value" =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]]; then
    start=$((10#${BASH_REMATCH[1]}))
    end=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
    if (( start >= 1025 && end <= 65535 && start <= end )); then
      if (( start == end )); then echo "$start"; else echo "$start-$end"; fi
      return 0
    fi
  fi
  echo "端口或范围必须在 1025-65535 之间，如 20000-20009" >&2
  return 1
}

mieru_check_port() {
  local port="$1" old="$2" protocol="$3" sockets start end old_start=0 old_end=0 conflict
  port="$(mieru_normalize_port "$port")" || return 1
  start="${port%-*}"; end="${port#*-}"
  if [ -n "$old" ]; then
    old="$(mieru_normalize_port "$old")" || return 1
    old_start="${old%-*}"; old_end="${old#*-}"
  fi
  [ "$port" = "$old" ] && return 0
  if [ "$protocol" = TCP ]; then
    sockets="$(ss -lnt)" || { echo "无法检查 TCP 端口"; return 1; }
  else
    sockets="$(ss -lnu)" || { echo "无法检查 UDP 端口"; return 1; }
  fi
  conflict="$(printf '%s\n' "$sockets" | awk -v a="$start" -v b="$end" -v x="$old_start" -v y="$old_end" 'NR>1 {n=split($4,p,":"); v=p[n]; if (v ~ /^[0-9]+$/ && v>=a && v<=b && (v<x || v>y)) {print v; exit}}')"
  if [ -n "$conflict" ]; then
    echo "$protocol 端口 $conflict 已被占用"
    return 1
  fi
}

# 失败时尽量恢复旧配置；备份留在临时目录供人工恢复。
mieru_rollback() {
  local backup="$1" was_running="$2"
  local ok=1 file
  mita stop >/dev/null 2>&1 || true
  mita replace config "$backup/server.json" || ok=0
  if [ "$was_running" = 1 ]; then
    mita start && mita status | grep -q RUNNING || ok=0
  fi
  for file in server.json clash-mate.yaml tcp.txt udp.txt tcp.png udp.png; do
    if [ -f "$backup/$file" ]; then
      cp -p "$backup/$file" "$MIERU_BASE/$file" || ok=0
    else
      rm -f "$MIERU_BASE/$file" || ok=0
    fi
  done
  if [ "$ok" = 1 ]; then
    echo "已恢复旧配置和原服务状态。"
    return 0
  fi
  echo "自动回滚未完全成功，旧配置备份保留在 $backup，请检查 mita 状态和日志。"
  return 1
}

change_mieru() {
  local kind="$1" temp backup stage status was_running=0 file answer in_tcp in_udp mode
  local IP TCP_PORT UDP_PORT TCP_USER TCP_PASS UDP_USER UDP_PASS
  local old_tcp old_udp old_tcp_user old_tcp_pass old_udp_user old_udp_pass
  local -a data
  [ -f "$MIERU_BASE/server.json" ] && [ -f "$MIERU_BASE/clash-mate.yaml" ] || { echo "还没有安装 mieru"; return 1; }
  umask 077
  temp="$(mktemp -d "$MIERU_BASE/.edit.XXXXXXXX")" || return 1
  backup="$temp/backup"; stage="$temp/stage"
  mkdir "$backup" "$stage" || { rm -rf "$temp"; return 1; }
  if ! mieru_load_edit_data "$temp/data"; then rm -rf "$temp"; return 1; fi
  mapfile -d '' -t data < "$temp/data"
  if [ "${#data[@]}" -ne 7 ]; then echo "配置数据不完整"; rm -rf "$temp"; return 1; fi
  IP="${data[0]}"; TCP_PORT="${data[1]}"; UDP_PORT="${data[2]}"
  TCP_USER="${data[3]}"; TCP_PASS="${data[4]}"; UDP_USER="${data[5]}"; UDP_PASS="${data[6]}"
  old_tcp="$TCP_PORT"; old_udp="$UDP_PORT"
  old_tcp_user="$TCP_USER"; old_tcp_pass="$TCP_PASS"; old_udp_user="$UDP_USER"; old_udp_pass="$UDP_PASS"

  if [ "$kind" = mode ]; then
    echo "1 仅 TCP  2 仅 UDP  3 TCP + UDP  0 返回上级菜单"
    read -r -p "选择传输方式 [回车返回]: " mode || { rm -rf "$temp"; return 1; }
    case "$mode" in
      1) UDP_PORT=""; UDP_USER=""; UDP_PASS="" ;;
      2) TCP_PORT=""; TCP_USER=""; TCP_PASS="" ;;
      3) ;;
      0|q|Q|'') echo "已取消"; rm -rf "$temp"; return 125 ;;
      *) echo "无效选项"; rm -rf "$temp"; return 1 ;;
    esac
    if [[ "$mode" = 1 || "$mode" = 3 ]] && [ -z "$TCP_PORT" ]; then
      TCP_PORT="$(mieru_random_range TCP)" || { rm -rf "$temp"; return 1; }
      read -r -p "TCP 端口或范围 [$TCP_PORT]: " in_tcp || { rm -rf "$temp"; return 1; }
      TCP_PORT="$(mieru_normalize_port "${in_tcp:-$TCP_PORT}")" || { rm -rf "$temp"; return 1; }
      mieru_check_port "$TCP_PORT" "" TCP || { rm -rf "$temp"; return 1; }
      TCP_USER="tcp_$(openssl rand -hex 4)"; TCP_PASS="$(randpw)"
      [ -n "$TCP_PASS" ] || { rm -rf "$temp"; return 1; }
    fi
    if [[ "$mode" = 2 || "$mode" = 3 ]] && [ -z "$UDP_PORT" ]; then
      UDP_PORT="$(mieru_random_range UDP)" || { rm -rf "$temp"; return 1; }
      read -r -p "UDP 端口或范围 [$UDP_PORT]: " in_udp || { rm -rf "$temp"; return 1; }
      UDP_PORT="$(mieru_normalize_port "${in_udp:-$UDP_PORT}")" || { rm -rf "$temp"; return 1; }
      mieru_check_port "$UDP_PORT" "" UDP || { rm -rf "$temp"; return 1; }
      UDP_USER="udp_$(openssl rand -hex 4)"; UDP_PASS="$(randpw)"
      [ -n "$UDP_PASS" ] || { rm -rf "$temp"; return 1; }
    fi
  elif [ "$kind" = port ]; then
    if [ -n "$TCP_PORT" ]; then
      read -r -p "TCP 端口或范围 [$TCP_PORT，回车不变]: " in_tcp || { rm -rf "$temp"; return 1; }
      TCP_PORT="$(mieru_normalize_port "${in_tcp:-$TCP_PORT}")" || { rm -rf "$temp"; return 1; }
      mieru_check_port "$TCP_PORT" "$old_tcp" TCP || { rm -rf "$temp"; return 1; }
    fi
    if [ -n "$UDP_PORT" ]; then
      read -r -p "UDP 端口或范围 [$UDP_PORT，回车不变]: " in_udp || { rm -rf "$temp"; return 1; }
      UDP_PORT="$(mieru_normalize_port "${in_udp:-$UDP_PORT}")" || { rm -rf "$temp"; return 1; }
      mieru_check_port "$UDP_PORT" "$old_udp" UDP || { rm -rf "$temp"; return 1; }
    fi
  else
    if [ -n "$TCP_PORT" ]; then
      read -r -p "TCP 用户名 [$TCP_USER，回车不变]: " in_tcp || { rm -rf "$temp"; return 1; }
      TCP_USER="${in_tcp:-$TCP_USER}"
      read -r -p "TCP 密码 [回车不变]: " in_tcp || { rm -rf "$temp"; return 1; }
      TCP_PASS="${in_tcp:-$TCP_PASS}"
    fi
    if [ -n "$UDP_PORT" ]; then
      read -r -p "UDP 用户名 [$UDP_USER，回车不变]: " in_udp || { rm -rf "$temp"; return 1; }
      UDP_USER="${in_udp:-$UDP_USER}"
      read -r -p "UDP 密码 [回车不变]: " in_udp || { rm -rf "$temp"; return 1; }
      UDP_PASS="${in_udp:-$UDP_PASS}"
    fi
    if [ -n "$TCP_USER" ] && [ "$TCP_USER" = "$UDP_USER" ]; then
      echo "TCP 和 UDP 用户名不能相同"; rm -rf "$temp"; return 1
    fi
  fi
  if [ "$TCP_PORT" = "$old_tcp" ] && [ "$UDP_PORT" = "$old_udp" ] && [ "$TCP_USER" = "$old_tcp_user" ] && [ "$UDP_USER" = "$old_udp_user" ] && [ "$TCP_PASS" = "$old_tcp_pass" ] && [ "$UDP_PASS" = "$old_udp_pass" ]; then
    echo "没有修改"; rm -rf "$temp"; return 0
  fi
  echo "将以 $MIERU_BASE/server.json 为准替换 mita 配置；如果曾手动修改 mita，请先备份。"
  read -r -p "确认应用并短暂中断连接? [y/N]: " answer || { rm -rf "$temp"; return 1; }
  if [[ ! "$answer" = [yY] ]]; then echo "已取消"; rm -rf "$temp"; return 0; fi

  for file in server.json clash-mate.yaml; do
    cp -p "$MIERU_BASE/$file" "$backup/$file" || { echo "备份失败"; rm -rf "$temp"; return 1; }
  done
  for file in tcp.txt tcp.png udp.txt udp.png; do
    if [ -f "$MIERU_BASE/$file" ]; then
      cp -p "$MIERU_BASE/$file" "$backup/$file" || { echo "备份失败"; rm -rf "$temp"; return 1; }
    fi
  done
  if ! python3 - "$backup/server.json" "$stage/server.json" "$old_tcp_user" "$old_udp_user" "$TCP_PORT" "$UDP_PORT" "$TCP_USER" "$TCP_PASS" "$UDP_USER" "$UDP_PASS" <<'PY'
import json, sys
src, dst, old_tcp, old_udp, tcp_port, udp_port, tcp_user, tcp_pass, udp_user, udp_pass = sys.argv[1:]
with open(src, encoding='utf-8') as f:
    config = json.load(f)
# The old ports are taken from the saved client nodes rather than inferred by protocol.
with open(src.replace('server.json', 'clash-mate.yaml'), encoding='utf-8') as f:
    nodes = [json.loads(line.strip()[2:]) for line in f if line.strip().startswith('- ')]
for protocol, new_port, old_user, new_user, new_pass in (
        ('TCP', tcp_port, old_tcp, tcp_user, tcp_pass), ('UDP', udp_port, old_udp, udp_user, udp_pass)):
    matches = [n for n in nodes if n.get('type') == 'mieru' and n.get('transport') == protocol]
    if matches:
        node, = matches
        old_key = 'portRange' if 'port-range' in node else 'port'
        old_port = node.get('port-range', node.get('port'))
        binding, = [b for b in config['portBindings'] if b.get('protocol') == protocol and b.get(old_key) == old_port]
        user, = [u for u in config['users'] if u.get('name') == old_user]
        if not new_port:
            config['portBindings'].remove(binding)
            config['users'].remove(user)
            continue
        binding.pop('port', None)
        binding.pop('portRange', None)
        user['name'], user['password'] = new_user, new_pass
    elif new_port:
        binding = {'protocol': protocol}
        config['portBindings'].append(binding)
        config['users'].append({'name': new_user, 'password': new_pass})
    else:
        continue
    binding['portRange' if '-' in new_port else 'port'] = new_port if '-' in new_port else int(new_port)
names = [user.get('name') for user in config['users']]
if len(names) != len(set(names)):
    raise ValueError('用户名与已有用户重复')
with open(dst, 'w', encoding='utf-8') as f:
    json.dump(config, f, indent=2, ensure_ascii=False)
PY
  then echo "生成服务端配置失败"; rm -rf "$temp"; return 1; fi
  if ! ( MIERU_BASE="$stage"; mieru_write_clients ); then
    echo "生成客户端配置或二维码失败"; rm -rf "$temp"; return 1
  fi
  status="$(mita status)" || { echo "无法读取 mita 状态"; rm -rf "$temp"; return 1; }
  if [[ "$status" == *RUNNING* ]]; then
    was_running=1
  elif [[ "$status" != *IDLE* ]]; then
    echo "无法识别 mita 状态，未修改配置: $status"; rm -rf "$temp"; return 1
  fi
  if { [ "$was_running" = 0 ] || mita stop; } && mita replace config "$stage/server.json" &&
     { [ "$was_running" = 0 ] || { mita start && mita status | grep -q RUNNING; }; }; then
    for file in server.json clash-mate.yaml tcp.txt udp.txt tcp.png udp.png; do
      if [ ! -f "$stage/$file" ]; then
        if rm -f "$MIERU_BASE/$file"; then continue; fi
      elif cp -p "$stage/$file" "$MIERU_BASE/$file"; then
        continue
      fi
      {

        echo "保存新配置失败，正在回滚。"
        mieru_rollback "$backup" "$was_running" && rm -rf "$temp"
        return 1
      }
    done
  else
    echo "应用新配置失败，正在回滚。"
    mieru_rollback "$backup" "$was_running" && rm -rf "$temp"
    return 1
  fi
  rm -rf "$temp"
  show_mieru
  if [ "$kind" = port ] || [ "$kind" = mode ]; then
    [ -z "$TCP_PORT" ] || echo "请放行 TCP $TCP_PORT。"
    [ -z "$UDP_PORT" ] || echo "请放行 UDP $UDP_PORT。"
    echo "请在防火墙和云安全组放行整个范围。"
  fi
  echo "旧客户端需更新配置；Mieru 在新建连接时选择端口。"
}

change_mieru_address() {
  local IP TCP_PORT UDP_PORT TCP_USER TCP_PASS UDP_USER UDP_PASS
  local temp stage backup choice address old_ip file restore_ok
  local -a data files
  [ -f "$MIERU_BASE/server.json" ] && [ -f "$MIERU_BASE/clash-mate.yaml" ] || { echo "还没有安装 mieru"; return 1; }
  umask 077
  temp="$(mktemp -d "$MIERU_BASE/.address.XXXXXXXX")" || return 1
  stage="$temp/stage"; backup="$temp/backup"
  mkdir "$stage" "$backup" || { rm -rf "$temp"; return 1; }
  if ! mieru_load_edit_data "$temp/data"; then rm -rf "$temp"; return 1; fi
  mapfile -d '' -t data < "$temp/data"
  if [ "${#data[@]}" -ne 7 ]; then echo "配置数据不完整"; rm -rf "$temp"; return 1; fi
  old_ip="${data[0]}"; TCP_PORT="${data[1]}"; UDP_PORT="${data[2]}"
  TCP_USER="${data[3]}"; TCP_PASS="${data[4]}"; UDP_USER="${data[5]}"; UDP_PASS="${data[6]}"
  echo "当前节点地址: $old_ip"
  echo "1 自动检测公网 IPv6  2 自动检测公网 IPv4  3 手动输入地址或域名  0 返回上级菜单"
  read -r -p "选择 [回车返回]: " choice || { rm -rf "$temp"; return 1; }
  case "$choice" in
    1) address="$(mieru_detect_address 6)" || { rm -rf "$temp"; return 1; } ;;
    2) address="$(mieru_detect_address 4)" || { rm -rf "$temp"; return 1; } ;;
    3) read -r -p "服务器 IPv4 / IPv6 地址或域名: " address || { rm -rf "$temp"; return 1; } ;;
    0|q|Q|'') echo "已取消"; rm -rf "$temp"; return 125 ;;
    *) echo "无效选项"; rm -rf "$temp"; return 1 ;;
  esac
  IP="$(mieru_normalize_address "$address")" || { rm -rf "$temp"; return 1; }
  if [ "$IP" = "$old_ip" ]; then echo "地址没有变化"; rm -rf "$temp"; return 0; fi
  echo "新节点地址: $IP"
  read -r -p "确认更新客户端配置、链接和二维码? [y/N]: " choice || { rm -rf "$temp"; return 1; }
  if [[ ! "$choice" = [yY] ]]; then echo "已取消"; rm -rf "$temp"; return 0; fi
  files=(clash-mate.yaml)
  [ -z "$TCP_PORT" ] || files+=(tcp.txt tcp.png)
  [ -z "$UDP_PORT" ] || files+=(udp.txt udp.png)
  for file in "${files[@]}"; do
    cp -p "$MIERU_BASE/$file" "$backup/$file" || { echo "备份客户端配置失败"; rm -rf "$temp"; return 1; }
  done
  if ! ( MIERU_BASE="$stage"; mieru_write_clients ); then
    echo "生成客户端配置或二维码失败"; rm -rf "$temp"; return 1
  fi
  for file in "${files[@]}"; do
    if ! cp -p "$stage/$file" "$MIERU_BASE/$file"; then
      echo "保存失败，正在恢复旧客户端配置。"
      restore_ok=1
      for file in "${files[@]}"; do cp -p "$backup/$file" "$MIERU_BASE/$file" || restore_ok=0; done
      if [ "$restore_ok" = 1 ]; then
        rm -rf "$temp"
      else
        echo "恢复未完全成功，备份保留在 $backup。"
      fi
      return 1
    fi
  done
  rm -rf "$temp"
  show_mieru
  echo "仅更新了节点地址，服务端监听配置未改变。IPv6 需确认公网可达、服务监听及防火墙规则。"
}

mieru_menu() {
  local choice op menu_action result
  while :; do
    echo
    echo "========== Mieru =========="
    echo "1 安装 Mieru  2 卸载  3 查看配置和二维码  4 返回协议菜单（也可输入 0）"
    echo "5 更新 mita  6 启动 / 关闭 / 重启  7 状态和日志"
    echo "8 修改 TCP / UDP 端口或范围  9 修改账号 / 密码  10 切换传输方式"
    echo "11 切换节点地址 IPv4 / IPv6 / 域名"
    read -r -p "选择: " choice || return
    result=0
    case "$choice" in
      1) ( install_mieru ) ;;
      2) ( uninstall_mieru ) ;;
      3) ( show_mieru ) ;;
      4|0|q|Q) return ;;
      5) ( [ -f "$MIERU_BASE/server.json" ] || { echo "还没有安装"; exit 1; }; mieru_package && systemctl restart mita.service && mita status ) ;;
      6) ( [ -f "$MIERU_BASE/server.json" ] || { echo "还没有安装"; exit 1; }
           echo "1 启动  2 关闭  3 重启  0 返回上级菜单"
           read -r -p "选择: " op || exit 0
           case "$op" in
             0|q|Q) exit 125 ;;
             1) systemctl start mita.service && mita start ;;
             2) mita stop ;;
             3) mita stop && mita start ;;
             *) echo "无效选项" ;;
           esac ) ;;
      7) ( systemctl --no-pager --full status mita.service || true; mita status || true; journalctl -u mita.service -n 40 --no-pager || true ) ;;
      8) ( change_mieru port ) ;;
      9) ( change_mieru account ) ;;
      10) ( change_mieru mode ) ;;
      11) ( change_mieru_address ) ;;
      *) echo "无效选项" ;;
    esac || result=$?
    [ "$result" -ne 125 ] || continue
    read -r -p "回车返回 Mieru 菜单，输入 0 返回协议菜单: " menu_action || return 0
    [[ "$menu_action" = 0 || "$menu_action" = q || "$menu_action" = Q ]] && return 0
  done
}

while :; do
  echo
  echo "========== 协议菜单 =========="
  echo "1 Hysteria2"
  echo "2 Mieru"
  echo "0 退出"
  read -r -p "选择: " choice || exit 0
  case "$choice" in
    1) hy2_menu ;;
    2) mieru_menu ;;
    0|q|Q) exit 0 ;;
    *) echo "无效选项" ;;
  esac
done

