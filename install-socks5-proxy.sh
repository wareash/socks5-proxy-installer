#!/bin/bash
#
# SOCKS5 + HTTP 代理一键部署脚本 (microsocks + tinyproxy)
# 用法: sudo bash install-socks5-proxy.sh
#
# 已验证: Debian 12, Ubuntu 20.04/22.04/24.04（需要 IPv4）
# 优先使用发行版签名包。没有 microsocks 包时从上游源码编译。
# 不解除 apt hold，不使用 dpkg --force-depends，不下载未校验的预编译二进制。
# 防火墙只追加代理自己的规则，不修改 FORWARD、NAT 或已有 OpenVPN 链。
#
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  err "请使用 root 运行: sudo bash $0"
fi

CREDS_FILE="/etc/microsocks/credentials.env"
TINYPROXY_CONFIG="/etc/microsocks/tinyproxy.conf"
EGRESS_SCRIPT="/etc/iptables/add-proxy-egress.sh"
NFT_CONFIG="/etc/microsocks/egress.nft"
TLS_CONFIG="/etc/microsocks/nginx-stream.conf"
INFO_FILE="${HOME}/socks5-proxy-info.txt"
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" && -d "/home/${SUDO_USER}" ]]; then
  INFO_FILE="/home/${SUDO_USER}/socks5-proxy-info.txt"
fi
BUILD_DIR="/tmp/microsocks-build-$$"
MICROSOCKS_REPO="https://github.com/rofl0r/microsocks.git"
MICROSOCKS_REF="v1.0.5"
MICROSOCKS_COMMIT="98421a21c4adc4c77c0cf3a5d650cc28ad3e0107"
TINYPROXY_WAS_INSTALLED=false
MICROSOCKS_BIN=""
ROTATE_CREDS=false
TLS_ONLY=false
TLS_DOMAIN=""
TLS_PORT=""
TLS_CERT=""
TLS_KEY=""
CONNECT_PORTS="443,563,8443,8888"
MAX_CLIENTS="${MAX_CLIENTS:-300}"
TLS_REQUESTED=false

usage() {
  cat <<'EOF'
用法: sudo bash install-socks5-proxy.sh [选项]
  --tls-domain 域名 --cert fullchain.pem --key privkey.pem  启用 nginx stream HTTPS 代理
  --tls-port 端口       TLS 监听端口（默认 8443）
  --tls-only            SOCKS5 和 HTTP 明文入口只监听本机（需启用 TLS）
  --rotate-creds        重新生成用户名和密码（保留原端口）
  --connect-ports 列表  允许 CONNECT 的端口，逗号分隔（默认 443,563,8443,8888）
  --max-clients 数量    tinyproxy 并发上限（默认 300，也可设置 MAX_CLIENTS）
EOF
}

while (( $# )); do
  case "$1" in
    --tls-only) TLS_ONLY=true; shift ;;
    --rotate-creds) ROTATE_CREDS=true; shift ;;
    --tls-domain|--tls-port|--cert|--key|--connect-ports|--max-clients)
      (( $# >= 2 )) || err "$1 缺少参数"
      [[ -n "$2" && "$2" != --* ]] || err "$1 缺少参数"
      case "$1" in
        --tls-domain) TLS_DOMAIN="$2"; TLS_REQUESTED=true ;;
        --tls-port) TLS_PORT="$2"; TLS_REQUESTED=true ;;
        --cert) TLS_CERT="$2"; TLS_REQUESTED=true ;;
        --key) TLS_KEY="$2"; TLS_REQUESTED=true ;;
        --connect-ports) CONNECT_PORTS="$2" ;;
        --max-clients) MAX_CLIENTS="$2" ;;
      esac
      shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) err "未知参数: $1" ;;
  esac
done

valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

[[ "${MAX_CLIENTS}" =~ ^[0-9]{1,5}$ ]] && (( 10#${MAX_CLIENTS} >= 1 && 10#${MAX_CLIENTS} <= 10000 )) || err "--max-clients 必须在 1-10000 之间"
[[ "${CONNECT_PORTS}" =~ ^[0-9,]+$ ]] || err "--connect-ports 必须是逗号分隔的 TCP 端口"
IFS=, read -ra CONNECT_PORT_LIST <<< "${CONNECT_PORTS}"
for port in "${CONNECT_PORT_LIST[@]}"; do
  valid_port "${port}" || err "无效的 CONNECT 端口: ${port}"
done
[[ "${CONNECT_PORTS}" != *, ]] || err "CONNECT 端口列表不能以逗号结尾"

cleanup_build() {
  rm -rf "${BUILD_DIR}"
}
trap cleanup_build EXIT

pkg_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$@"
}

valid_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

valid_cidr() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]
}

default_ipv4() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null \
    | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')
  valid_ipv4 "${ip}" || return 1
  printf '%s\n' "${ip}"
}

get_public_ip() {
  local ip
  ip=$(curl -4 -fsS --max-time 5 ifconfig.me 2>/dev/null || true)
  if valid_ipv4 "${ip}"; then
    printf '%s\n' "${ip}"
    return 0
  fi
  ip=$(curl -4 -fsS --max-time 5 icanhazip.com 2>/dev/null || true)
  if valid_ipv4 "${ip}"; then
    printf '%s\n' "${ip}"
    return 0
  fi
  default_ipv4 || echo "127.0.0.1"
}

pick_free_port() {
  local excluded_port="${1:-}"
  local port
  for _ in $(seq 1 50); do
    port=$(shuf -i 20000-65000 -n 1)
    if [[ "${port}" != "${excluded_port}" ]] \
       && ! ss -tln | awk '{print $4}' | grep -q ":${port}$"; then
      echo "${port}"
      return 0
    fi
  done
  err "无法找到可用端口"
}

ensure_user() {
  local user="$1"
  if id "${user}" >/dev/null 2>&1; then
    return 0
  fi
  useradd --system --no-create-home --shell /usr/sbin/nologin --user-group "${user}"
}

compiler_ready() {
  command -v gcc >/dev/null 2>&1 || return 1
  command -v make >/dev/null 2>&1 || return 1
  local probe="/tmp/microsocks-probe-$$"
  if printf '#include <unistd.h>\nint main(void){return 0;}\n' | gcc -x c - -o "${probe}" 2>/dev/null; then
    rm -f "${probe}"
    return 0
  fi
  rm -f "${probe}"
  return 1
}

install_packages() {
  export DEBIAN_FRONTEND=noninteractive

  log "更新软件包索引..."
  apt-get update -qq

  log "安装基础工具..."
  apt_install ca-certificates curl openssl iproute2
  if ! pkg_installed tinyproxy; then
    TINYPROXY_WAS_INSTALLED=false
  else
    TINYPROXY_WAS_INSTALLED=true
  fi
  apt_install tinyproxy
  if [[ -n "${TLS_DOMAIN}" ]]; then
    local nginx_preexisting=false
    if command -v nginx >/dev/null 2>&1; then
      nginx_preexisting=true
    fi
    apt_install nginx libnginx-mod-stream
    [[ -f /etc/nginx/modules-enabled/50-mod-stream.conf ]] \
      || err "找不到 nginx stream 模块配置"
    if [[ "${nginx_preexisting}" == false ]]; then
      # Package defaults would otherwise publish an unrelated HTTP site on port 80.
      systemctl disable --now nginx.service >/dev/null 2>&1 || true
    fi
  fi
  if ! command -v tinyproxy >/dev/null 2>&1; then
    err "tinyproxy 安装失败。请手动执行: apt-get install -y tinyproxy"
  fi
  if [[ "${TINYPROXY_WAS_INSTALLED}" == "false" ]]; then
    # 软件包会拉起一个只允许本机、且没有认证的默认实例。正式服务用独立 unit。
    systemctl disable --now tinyproxy.service >/dev/null 2>&1 || true
  fi

  if apt-cache show microsocks >/dev/null 2>&1; then
    log "安装发行版 microsocks..."
    apt_install microsocks
  fi

  if command -v microsocks >/dev/null 2>&1; then
    MICROSOCKS_BIN=$(command -v microsocks)
    log "microsocks 已就绪: ${MICROSOCKS_BIN}"
    return 0
  fi

  log "发行版没有 microsocks，准备从上游源码编译..."
  apt_install git build-essential
  if ! compiler_ready; then
    err "编译器不可用。请手动执行: apt-get install -y build-essential git"
  fi
  if ! command -v git >/dev/null 2>&1; then
    err "git 不可用。请手动安装 git 后重试。"
  fi

  log "编译 microsocks..."
  rm -rf "${BUILD_DIR}"
  git clone --depth 1 --branch "${MICROSOCKS_REF}" "${MICROSOCKS_REPO}" "${BUILD_DIR}"
  [[ "$(git -C "${BUILD_DIR}" rev-parse HEAD)" == "${MICROSOCKS_COMMIT}" ]] \
    || err "microsocks 源码版本校验失败，停止编译"
  make -C "${BUILD_DIR}"
  if [[ ! -x "${BUILD_DIR}/microsocks" ]]; then
    err "microsocks 编译失败"
  fi
  install -m 755 "${BUILD_DIR}/microsocks" /usr/local/bin/microsocks
  MICROSOCKS_BIN="/usr/local/bin/microsocks"
  log "microsocks 编译安装完成"
}

write_egress_script() {
  local dns_ips="$1"
  local local_cidrs="$2"
  local dns6_ips="$3"
  local ip cidr

  install -d -m 755 /etc/iptables
  cat > "${EGRESS_SCRIPT}" <<'EOF'
#!/bin/sh
# 只限制 microsocks / tinyproxy 自己发出的连接。
# 不修改 INPUT、FORWARD、NAT，也不碰 OpenVPN 链。
set -eu

if ! iptables -nL PROXY_EGRESS >/dev/null 2>&1; then
  iptables -N PROXY_EGRESS
else
  iptables -F PROXY_EGRESS
fi

EOF

  for ip in ${dns_ips}; do
    valid_ipv4 "${ip}" || continue
    cat >> "${EGRESS_SCRIPT}" <<EOF
iptables -A PROXY_EGRESS -p udp -d ${ip} --dport 53 -j ACCEPT
iptables -A PROXY_EGRESS -p tcp -d ${ip} --dport 53 -j ACCEPT
EOF
  done

  for cidr in \
    0.0.0.0/8 \
    10.0.0.0/8 \
    100.64.0.0/10 \
    127.0.0.0/8 \
    169.254.0.0/16 \
    172.16.0.0/12 \
    192.168.0.0/16 \
    192.0.2.0/24 \
    198.51.100.0/24 \
    203.0.113.0/24 \
    224.0.0.0/4 \
    240.0.0.0/4 \
    ${local_cidrs}
  do
    valid_cidr "${cidr}" || continue
    echo "iptables -A PROXY_EGRESS -d ${cidr} -j REJECT" >> "${EGRESS_SCRIPT}"
  done

  cat >> "${EGRESS_SCRIPT}" <<'EOF'
if ! ip6tables -nL PROXY_EGRESS >/dev/null 2>&1; then
  ip6tables -N PROXY_EGRESS
else
  ip6tables -F PROXY_EGRESS
fi
EOF
  for ip in ${dns6_ips}; do
    [[ "${ip}" =~ ^[0-9a-fA-F:]+$ ]] || continue
    cat >> "${EGRESS_SCRIPT}" <<EOF
ip6tables -A PROXY_EGRESS -p udp -d ${ip} --dport 53 -j ACCEPT
ip6tables -A PROXY_EGRESS -p tcp -d ${ip} --dport 53 -j ACCEPT
EOF
  done
  for cidr in ::/128 ::1/128 ::ffff:0:0/96 fc00::/7 fe80::/10 ff00::/8 2001:db8::/32 64:ff9b::/96; do
    echo "ip6tables -A PROXY_EGRESS -d ${cidr} -j REJECT" >> "${EGRESS_SCRIPT}"
  done
  while read -r cidr; do
    [[ "${cidr}" =~ ^[0-9a-fA-F:]+/[0-9]{1,3}$ ]] || continue
    echo "ip6tables -A PROXY_EGRESS -d ${cidr} -j REJECT" >> "${EGRESS_SCRIPT}"
  done < <({ ip -6 route show scope link 2>/dev/null | awk '{print $1}'; ip -6 -o addr show 2>/dev/null | awk '{split($4, a, "/"); print a[1] "/128"}'; } | sort -u)
  cat >> "${EGRESS_SCRIPT}" <<'EOF'
iptables -A PROXY_EGRESS -j ACCEPT
ip6tables -A PROXY_EGRESS -j ACCEPT

for user in microsocks tinyproxy; do
  if ! id "$user" >/dev/null 2>&1; then
    echo "missing user $user" >&2
    exit 1
  fi
  if ! iptables -C OUTPUT -m owner --uid-owner "$user" -j PROXY_EGRESS 2>/dev/null; then
    iptables -A OUTPUT -m owner --uid-owner "$user" -j PROXY_EGRESS
  fi
  if ! ip6tables -C OUTPUT -m owner --uid-owner "$user" -j PROXY_EGRESS 2>/dev/null; then
    ip6tables -A OUTPUT -m owner --uid-owner "$user" -j PROXY_EGRESS
  fi
done
EOF
  chmod 755 "${EGRESS_SCRIPT}"
}

open_listen_port() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${port}/tcp"
    log "已添加 ufw 规则: TCP ${port}"
  elif command -v iptables >/dev/null 2>&1; then
    if ! iptables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null; then
      # 追加到末尾，避免插到 OpenVPN 规则前面改变既有匹配顺序。
      iptables -A INPUT -p tcp --dport "${port}" -j ACCEPT
      log "已追加 iptables INPUT 规则: TCP ${port}（请自行持久化或使用 UFW）"
    else
      log "iptables INPUT 规则已存在: TCP ${port}"
    fi
  else
    warn "未启用 UFW 且未找到 iptables，请检查 nftables INPUT 与云安全组 TCP ${port}"
  fi
}

write_nft_egress() {
  local dns_ips="$1" local_cidrs="$2" dns6_ips="$3" ip cidr
  install -d -m 755 /etc/microsocks
  cat > "${NFT_CONFIG}" <<'EOF'
add table inet proxy_egress
add chain inet proxy_egress output { type filter hook output priority 0; policy accept; }
EOF
  for ip in ${dns_ips}; do
    valid_ipv4 "${ip}" || continue
    echo "add rule inet proxy_egress output meta skuid { \"microsocks\", \"tinyproxy\" } ip daddr ${ip} udp dport 53 accept" >> "${NFT_CONFIG}"
    echo "add rule inet proxy_egress output meta skuid { \"microsocks\", \"tinyproxy\" } ip daddr ${ip} tcp dport 53 accept" >> "${NFT_CONFIG}"
  done
  for ip in ${dns6_ips}; do
    [[ "${ip}" =~ ^[0-9a-fA-F:]+$ ]] || continue
    echo "add rule inet proxy_egress output meta skuid { \"microsocks\", \"tinyproxy\" } ip6 daddr ${ip} udp dport 53 accept" >> "${NFT_CONFIG}"
    echo "add rule inet proxy_egress output meta skuid { \"microsocks\", \"tinyproxy\" } ip6 daddr ${ip} tcp dport 53 accept" >> "${NFT_CONFIG}"
  done
  for cidr in \
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 \
    169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 \
    192.0.2.0/24 198.51.100.0/24 203.0.113.0/24 \
    224.0.0.0/4 240.0.0.0/4 ${local_cidrs}; do
    valid_cidr "${cidr}" || continue
    echo "add rule inet proxy_egress output meta skuid { \"microsocks\", \"tinyproxy\" } ip daddr ${cidr} reject" >> "${NFT_CONFIG}"
  done
  for cidr in ::/128 ::1/128 ::ffff:0:0/96 fc00::/7 fe80::/10 ff00::/8 2001:db8::/32 64:ff9b::/96; do
    echo "add rule inet proxy_egress output meta skuid { \"microsocks\", \"tinyproxy\" } ip6 daddr ${cidr} reject" >> "${NFT_CONFIG}"
  done
  # IPv6 local network routes also need protection (e.g. a public on-link /64).
  while read -r cidr; do
    [[ "${cidr}" =~ ^[0-9a-fA-F:]+/[0-9]{1,3}$ ]] || continue
    echo "add rule inet proxy_egress output meta skuid { \"microsocks\", \"tinyproxy\" } ip6 daddr ${cidr} reject" >> "${NFT_CONFIG}"
  done < <({ ip -6 route show scope link 2>/dev/null | awk '{print $1}'; ip -6 -o addr show 2>/dev/null | awk '{split($4, a, "/"); print a[1] "/128"}'; } | sort -u)
  chmod 600 "${NFT_CONFIG}"
}

configure_firewall() {
  local socks_port="$1" http_port="$2"
  local dns_ips dns6_ips local_cidrs use_nft=false

  if [[ "${TLS_ONLY}" == false ]]; then
    open_listen_port "${socks_port}"
    open_listen_port "${http_port}"
  fi
  if [[ -n "${TLS_DOMAIN}" ]]; then
    open_listen_port "${TLS_PORT}"
    if ip -6 -o addr show scope global 2>/dev/null | grep -q 'inet6'; then
      if ! command -v ufw >/dev/null 2>&1 || ! LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        if command -v ip6tables >/dev/null 2>&1; then
          if ! ip6tables -C INPUT -p tcp --dport "${TLS_PORT}" -j ACCEPT 2>/dev/null; then
            ip6tables -A INPUT -p tcp --dport "${TLS_PORT}" -j ACCEPT
            log "已追加 ip6tables INPUT 规则: TCP ${TLS_PORT}（请自行持久化）"
          fi
        else
          warn "IPv6 TLS 入口需在防火墙中手工放行 TCP ${TLS_PORT}"
        fi
      fi
    fi
  fi

  if ! command -v nft >/dev/null 2>&1 && ! command -v iptables >/dev/null 2>&1; then
    err "没有 nft/iptables，无法配置代理出站隔离"
  fi

  dns_ips=$(awk '/^nameserver / { print $2 }' /etc/resolv.conf 2>/dev/null | awk 'BEGIN{n=0} /^[0-9.]+$/ && n<4 { print; n++ }')
  if [[ -z "${dns_ips}" ]]; then
    dns_ips="8.8.8.8 8.8.4.4"
  fi
  dns6_ips=$(awk '/^nameserver / { print $2 }' /etc/resolv.conf 2>/dev/null | awk 'BEGIN{n=0} /^[0-9a-fA-F:]+$/ && /:/ && n<4 { print; n++ }')
  local_cidrs=$({ ip -4 route show scope link 2>/dev/null | awk '{print $1}' | grep '/' || true; ip -4 -o addr show 2>/dev/null | awk '{split($4, a, "/"); print a[1] "/32"}'; } | sort -u)

  if command -v nft >/dev/null 2>&1; then
    write_nft_egress "${dns_ips}" "${local_cidrs}" "${dns6_ips}"
    if nft -c -f "${NFT_CONFIG}"; then
      use_nft=true
    else
      warn "nft 规则检查失败，尝试 iptables/ip6tables 回退"
    fi
  fi
  if [[ "${use_nft}" == true ]]; then
    cat > /etc/systemd/system/proxy-egress.service <<EOF
[Unit]
Description=Restrict SOCKS5 and HTTP proxy egress to the public Internet
After=nftables.service
Before=microsocks.service tinyproxy-http.service

[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f ${NFT_CONFIG}
ExecStartPre=-/usr/sbin/nft delete table inet proxy_egress
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  else
    command -v iptables >/dev/null 2>&1 && command -v ip6tables >/dev/null 2>&1 \
      || err "需要可用的 nft，或同时安装 iptables 和 ip6tables，才能阻断内网访问"
    write_egress_script "${dns_ips}" "${local_cidrs}" "${dns6_ips}"
    cat > /etc/systemd/system/proxy-egress.service <<EOF
[Unit]
Description=Restrict SOCKS5 and HTTP proxy egress to the public Internet
Before=microsocks.service tinyproxy-http.service

[Service]
Type=oneshot
ExecStart=${EGRESS_SCRIPT}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  fi
  chmod 644 /etc/systemd/system/proxy-egress.service
  systemctl daemon-reload
  systemctl enable proxy-egress.service >/dev/null
  systemctl restart proxy-egress.service
  if [[ "${use_nft}" == true ]]; then
    # Drop only this installer's legacy OUTPUT jumps, not other firewall chains.
    for binary in iptables ip6tables; do
      command -v "${binary}" >/dev/null 2>&1 || continue
      for user in microsocks tinyproxy; do
        while "${binary}" -C OUTPUT -m owner --uid-owner "${user}" -j PROXY_EGRESS 2>/dev/null; do
          "${binary}" -D OUTPUT -m owner --uid-owner "${user}" -j PROXY_EGRESS
        done
      done
    done
  fi
  log "已限制代理用户访问内网、回环和本机网段"
}

write_units() {
  local socks_user="$1"
  local socks_pass="$2"
  local http_port="$3"
  local bind_ip="$4"
  local tinyproxy_bin="$5"
  local socks_listen="0.0.0.0"
  local http_listen="0.0.0.0"
  if [[ "${TLS_ONLY}" == true ]]; then
    socks_listen="127.0.0.1"
    http_listen="127.0.0.1"
  fi

  install -d -m 755 /etc/microsocks
  cat > "${CREDS_FILE}" <<EOF
SOCKS_PORT=${SOCKS_PORT}
HTTP_PORT=${http_port}
SOCKS_USER=${socks_user}
SOCKS_PASS=${socks_pass}
BIND_IP=${bind_ip}
TLS_DOMAIN=${TLS_DOMAIN}
TLS_PORT=${TLS_PORT}
TLS_CERT=${TLS_CERT}
TLS_KEY=${TLS_KEY}
TLS_ONLY=${TLS_ONLY}
EOF
  chown root:microsocks "${CREDS_FILE}"
  chmod 640 "${CREDS_FILE}"

  cat > /usr/local/bin/microsocks-start.sh <<EOF
#!/bin/bash
set -euo pipefail
source /etc/microsocks/credentials.env
args=(-i ${socks_listen} -p "\${SOCKS_PORT}" -u "\${SOCKS_USER}" -P "\${SOCKS_PASS}")
if [[ -n "\${BIND_IP:-}" ]]; then
  args+=(-b "\${BIND_IP}")
fi
exec ${MICROSOCKS_BIN} "\${args[@]}"
EOF
  chown root:root /usr/local/bin/microsocks-start.sh
  chmod 755 /usr/local/bin/microsocks-start.sh

  cat > /etc/systemd/system/microsocks.service <<'EOF'
[Unit]
Description=SOCKS5 proxy (microsocks)
After=network-online.target proxy-egress.service
Wants=network-online.target
Requires=proxy-egress.service

[Service]
Type=simple
User=microsocks
Group=microsocks
ExecStart=/usr/local/bin/microsocks-start.sh
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ProtectClock=yes
RestrictSUIDSGID=yes
RestrictRealtime=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictAddressFamilies=AF_INET AF_INET6
CapabilityBoundingSet=
AmbientCapabilities=
SystemCallArchitectures=native
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

  local bind_line=""
  if valid_ipv4 "${bind_ip}"; then
    bind_line="Bind ${bind_ip}"
  fi
  cat > "${TINYPROXY_CONFIG}" <<EOF
Port ${http_port}
Listen ${http_listen}
${bind_line}
Timeout 600
Syslog Off
LogLevel Info
PidFile "/run/tinyproxy-http/tinyproxy.pid"
MaxClients ${MAX_CLIENTS}
BasicAuth ${socks_user} ${socks_pass}
DisableViaHeader Yes
EOF
  local tinyproxy_version
  tinyproxy_version=$("${tinyproxy_bin}" -v | awk 'NR == 1 {print $2}')
  if dpkg --compare-versions "${tinyproxy_version}" lt 1.11; then
    cat >> "${TINYPROXY_CONFIG}" <<'EOF'
StartServers 2
MinSpareServers 1
MaxSpareServers 4
EOF
  fi
  for port in "${CONNECT_PORT_LIST[@]}"; do
    echo "ConnectPort $((10#${port}))" >> "${TINYPROXY_CONFIG}"
  done
  chown root:tinyproxy "${TINYPROXY_CONFIG}"
  chmod 640 "${TINYPROXY_CONFIG}"

  cat > /etc/systemd/system/tinyproxy-http.service <<EOF
[Unit]
Description=Authenticated HTTP CONNECT proxy (tinyproxy)
After=network-online.target proxy-egress.service
Wants=network-online.target
Requires=proxy-egress.service

[Service]
Type=simple
User=tinyproxy
Group=tinyproxy
RuntimeDirectory=tinyproxy-http
RuntimeDirectoryMode=0750
ExecStart=${tinyproxy_bin} -d -c ${TINYPROXY_CONFIG}
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ProtectClock=yes
RestrictSUIDSGID=yes
RestrictRealtime=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6
CapabilityBoundingSet=
AmbientCapabilities=
SystemCallArchitectures=native
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 /etc/systemd/system/microsocks.service /etc/systemd/system/tinyproxy-http.service
}

configure_tls() {
  [[ -n "${TLS_DOMAIN}" ]] || return 0
  local ipv6_listen=""
  if ip -6 -o addr show scope global 2>/dev/null | grep -q 'inet6'; then
    ipv6_listen="listen [::]:${TLS_PORT} ssl ipv6only=on;"
  fi
  cat > "${TLS_CONFIG}" <<EOF
include /etc/nginx/modules-enabled/*.conf;
pid /run/nginx-socks5-proxy.pid;
events { worker_connections 1024; }
stream {
    server {
        listen ${TLS_PORT} ssl;
        ${ipv6_listen}
        ssl_certificate ${TLS_CERT};
        ssl_certificate_key ${TLS_KEY};
        ssl_protocols TLSv1.2 TLSv1.3;
        proxy_pass 127.0.0.1:${HTTP_PORT};
        proxy_connect_timeout 5s;
        proxy_timeout 600s;
    }
}
EOF
  chmod 600 "${TLS_CONFIG}"
  nginx -t -c "${TLS_CONFIG}" || err "nginx TLS 配置检查失败；未启动 TLS 入口"
  cat > /etc/systemd/system/nginx-socks5-proxy.service <<EOF
[Unit]
Description=TLS frontend for authenticated HTTP proxy
After=network-online.target tinyproxy-http.service
Wants=network-online.target
Requires=tinyproxy-http.service

[Service]
Type=simple
ExecStart=/usr/sbin/nginx -c ${TLS_CONFIG} -g 'daemon off;'
ExecReload=/usr/sbin/nginx -c ${TLS_CONFIG} -s reload
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 /etc/systemd/system/nginx-socks5-proxy.service
  systemctl daemon-reload
  systemctl enable nginx-socks5-proxy.service >/dev/null
  systemctl restart nginx-socks5-proxy.service
  systemctl is-active --quiet nginx-socks5-proxy.service || err "nginx TLS 代理启动失败"
}

read_saved_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "${CREDS_FILE}" | head -n 1
}

if [[ -f "${CREDS_FILE}" ]]; then
  saved_socks_port=$(read_saved_value SOCKS_PORT)
  saved_http_port=$(read_saved_value HTTP_PORT)
  saved_user=$(read_saved_value SOCKS_USER)
  saved_pass=$(read_saved_value SOCKS_PASS)
  saved_bind_ip=$(read_saved_value BIND_IP)
  valid_port "${saved_socks_port}" && valid_port "${saved_http_port}" \
    && [[ "${saved_socks_port}" != "${saved_http_port}" ]] \
    && [[ "${saved_user}" =~ ^[a-zA-Z0-9_-]+$ && "${saved_pass}" =~ ^[a-zA-Z0-9_-]+$ ]] \
    || err "现有凭据文件无效，请修复 ${CREDS_FILE} 后重试"
  SOCKS_PORT="${saved_socks_port}"
  HTTP_PORT="${saved_http_port}"
  BIND_IP="${saved_bind_ip}"
  [[ -z "${BIND_IP}" ]] || valid_ipv4 "${BIND_IP}" || err "现有 BIND_IP 无效"
  if [[ "${TLS_REQUESTED}" == false ]]; then
    TLS_DOMAIN=$(read_saved_value TLS_DOMAIN)
    TLS_PORT=$(read_saved_value TLS_PORT)
    TLS_CERT=$(read_saved_value TLS_CERT)
    TLS_KEY=$(read_saved_value TLS_KEY)
  fi
  if [[ "${TLS_ONLY}" == false && "$(read_saved_value TLS_ONLY)" == true ]]; then
    TLS_ONLY=true
  fi
else
  SOCKS_PORT=""
  HTTP_PORT=""
  BIND_IP=""
fi

if [[ -n "${TLS_DOMAIN}${TLS_PORT}${TLS_CERT}${TLS_KEY}" ]]; then
  [[ -n "${TLS_DOMAIN}" && -n "${TLS_CERT}" && -n "${TLS_KEY}" ]] \
    || err "TLS 需要 --tls-domain、--cert 和 --key（重跑时也可复用原配置）"
  TLS_PORT="${TLS_PORT:-8443}"
  [[ "${TLS_DOMAIN}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && "${TLS_DOMAIN}" == *.* ]] \
    || err "TLS 域名无效"
  valid_port "${TLS_PORT}" || err "TLS 端口无效"
  [[ "${TLS_PORT}" != "${SOCKS_PORT}" && "${TLS_PORT}" != "${HTTP_PORT}" ]] || err "TLS 端口与代理端口冲突"
  [[ "${TLS_CERT}" = /* && "${TLS_KEY}" = /* && -r "${TLS_CERT}" && -r "${TLS_KEY}" ]] \
    || err "证书和私钥必须是可读的绝对路径"
  openssl x509 -in "${TLS_CERT}" -noout -checkhost "${TLS_DOMAIN}" | grep -q 'does match' \
    || err "证书与 TLS 域名不匹配"
  openssl x509 -in "${TLS_CERT}" -noout -checkend 0 >/dev/null \
    || err "TLS 证书已过期"
  cert_hash=$(openssl x509 -in "${TLS_CERT}" -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256)
  key_hash=$(openssl pkey -in "${TLS_KEY}" -passin pass: -pubout -outform DER 2>/dev/null | openssl dgst -sha256) \
    || err "私钥不可读取或已加密（服务启动时无法交互解密）"
  [[ "${cert_hash}" == "${key_hash}" ]] || err "证书与私钥不匹配"
  [[ "${TLS_CERT}" =~ ^/[a-zA-Z0-9_./+-]+$ && "${TLS_KEY}" =~ ^/[a-zA-Z0-9_./+-]+$ ]] \
    || err "证书路径只能包含字母、数字、下划线、点、斜线、加号和横线"
elif [[ "${TLS_ONLY}" == true ]]; then
  err "--tls-only 必须配合 TLS 参数使用"
fi

install_packages
ensure_user microsocks
if ! id tinyproxy >/dev/null 2>&1; then
  err "tinyproxy 用户不存在，软件包安装可能不完整"
fi
if [[ ! -x "${MICROSOCKS_BIN}" ]]; then
  err "microsocks 安装失败"
fi
TINYPROXY_BIN=$(command -v tinyproxy)

if [[ -n "${TLS_DOMAIN}" ]] \
   && ss -tlnH | awk '{print $4}' | grep -q ":${TLS_PORT}$"; then
  if ! systemctl is-active --quiet nginx-socks5-proxy.service 2>/dev/null \
     || [[ "${TLS_PORT}" != "$(read_saved_value TLS_PORT 2>/dev/null || true)" ]]; then
    err "TLS 端口 ${TLS_PORT} 已被其他服务占用，请更换 --tls-port"
  fi
fi

if [[ -z "${SOCKS_PORT}" ]]; then
  SOCKS_PORT=$(pick_free_port "${TLS_PORT}")
  HTTP_PORT=$(pick_free_port "${SOCKS_PORT}")
  while [[ "${HTTP_PORT}" == "${TLS_PORT}" ]]; do
    HTTP_PORT=$(pick_free_port "${SOCKS_PORT}")
  done
  BIND_IP=$(default_ipv4 || true)
fi
if ! valid_ipv4 "${BIND_IP:-}"; then
  BIND_IP=""
fi
if [[ -f "${CREDS_FILE}" && "${ROTATE_CREDS}" == false ]]; then
  SOCKS_USER="${saved_user}"
  SOCKS_PASS="${saved_pass}"
  log "保留现有端口和账号密码 (SOCKS5 ${SOCKS_PORT}, HTTP ${HTTP_PORT})"
else
  SOCKS_USER=$(openssl rand -hex 8)
  SOCKS_PASS=$(openssl rand -hex 12)
  log "生成随机账号密码 (SOCKS5 ${SOCKS_PORT}, HTTP ${HTTP_PORT})"
fi
if systemctl is-active --quiet microsocks.service 2>/dev/null \
   || systemctl is-active --quiet tinyproxy-http.service 2>/dev/null; then
  warn "检测到已有代理服务，重新部署（默认保留端口和凭据）"
  systemctl stop microsocks.service tinyproxy-http.service 2>/dev/null || true
fi

umask 077
write_units "${SOCKS_USER}" "${SOCKS_PASS}" "${HTTP_PORT}" "${BIND_IP}" "${TINYPROXY_BIN}"
configure_firewall "${SOCKS_PORT}" "${HTTP_PORT}"

log "启动 SOCKS5 与 HTTP 代理服务..."
systemctl daemon-reload
systemctl enable microsocks.service tinyproxy-http.service >/dev/null
systemctl restart microsocks.service tinyproxy-http.service
sleep 1

if ! systemctl is-active --quiet microsocks.service; then
  systemctl status microsocks.service --no-pager || true
  err "microsocks 服务启动失败"
fi
if ! systemctl is-active --quiet tinyproxy-http.service; then
  systemctl status tinyproxy-http.service --no-pager || true
  err "tinyproxy HTTP 服务启动失败"
fi
configure_tls

PUBLIC_IP=$(get_public_ip)
PLAIN_IP="${PUBLIC_IP}"
if [[ "${TLS_ONLY}" == true ]]; then
  PLAIN_IP="127.0.0.1"
fi
SOCKS_URL="socks5://${SOCKS_USER}:${SOCKS_PASS}@${PLAIN_IP}:${SOCKS_PORT}"
HTTP_URL="http://${SOCKS_USER}:${SOCKS_PASS}@${PLAIN_IP}:${HTTP_PORT}"
TLS_URL=""
if [[ -n "${TLS_DOMAIN}" ]]; then
  TLS_URL="https://${SOCKS_USER}:${SOCKS_PASS}@${TLS_DOMAIN}:${TLS_PORT}"
fi

umask 077
cat > "${INFO_FILE}" <<EOF
SOCKS5 + HTTP 代理连接信息
=========================
服务器:      ${PUBLIC_IP}
SOCKS5 端口: ${SOCKS_PORT}
HTTP 端口:   ${HTTP_PORT}
用户名:      ${SOCKS_USER}
密码:        ${SOCKS_PASS}

EOF
if [[ -n "${TLS_URL}" ]]; then
  printf 'HTTPS 代理 URL（推荐）:\n%s\n\n' "${TLS_URL}" >> "${INFO_FILE}"
fi
cat >> "${INFO_FILE}" <<EOF
SOCKS5 URL（${TLS_ONLY} 表示仅本机可用）:
${SOCKS_URL}

HTTP URL（${TLS_ONLY} 表示仅本机可用）:
${HTTP_URL}

服务管理:
  sudo systemctl status microsocks
  sudo systemctl status tinyproxy-http
  sudo systemctl status nginx-socks5-proxy
  sudo systemctl restart microsocks
  sudo systemctl restart tinyproxy-http
  sudo systemctl stop microsocks
  sudo systemctl stop tinyproxy-http

凭据文件: ${CREDS_FILE}
EOF
chmod 600 "${INFO_FILE}"
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
  chown "${SUDO_USER}:${SUDO_USER}" "${INFO_FILE}" 2>/dev/null || true
fi

test_proxy() {
  local proxy_url="$1"
  local -a curl_args=()
  if [[ -n "${2:-}" ]]; then
    curl_args=(--resolve "$2")
  fi
  # Keep the password out of the curl process command line during self-tests.
  printf 'proxy = "%s"\nproxy-user = "%s:%s"\nurl = "https://api.ipify.org"\nmax-time = 15\nsilent\nshow-error\nfail\n' \
    "${proxy_url}" "${SOCKS_USER}" "${SOCKS_PASS}" | curl "${curl_args[@]}" --config - >/dev/null
}

log "测试 SOCKS5 代理连接..."
if test_proxy "socks5://${PLAIN_IP}:${SOCKS_PORT}"; then
  log "SOCKS5 代理测试通过"
else
  warn "SOCKS5 代理测试未通过，请检查云安全组是否放行 TCP ${SOCKS_PORT}"
fi

log "测试 HTTP 代理连接（HTTPS CONNECT）..."
if test_proxy "http://${PLAIN_IP}:${HTTP_PORT}"; then
  log "HTTP 代理测试通过"
else
  warn "HTTP 代理测试未通过，请检查 TCP ${HTTP_PORT} 与代理服务"
fi
if [[ -n "${TLS_URL}" ]]; then
  log "测试 TLS 代理连接..."
  if test_proxy "https://${TLS_DOMAIN}:${TLS_PORT}" "${TLS_DOMAIN}:${TLS_PORT}:127.0.0.1"; then
    log "TLS 代理测试通过"
  else
    warn "TLS 代理本机测试未通过，请检查证书和服务；公网域名及安全组需另行验证"
  fi
fi

echo ""
echo "============================================"
echo -e "${GREEN}SOCKS5 + HTTP 代理部署完成${NC}"
echo "============================================"
echo "服务器:      ${PUBLIC_IP}"
echo "SOCKS5 端口: ${SOCKS_PORT}"
echo "HTTP 端口:   ${HTTP_PORT}"
echo "用户名:      ${SOCKS_USER}"
echo "密码:        ${SOCKS_PASS}"
echo ""
if [[ -n "${TLS_URL}" ]]; then
  echo "HTTPS 代理 URL（推荐）:"
  echo "  ${TLS_URL}"
  echo ""
fi
if [[ "${TLS_ONLY}" == true ]]; then
  echo "SOCKS5 与 HTTP 明文入口仅在 127.0.0.1 监听"
fi
echo "SOCKS5 URL:"
echo "  ${SOCKS_URL}"
echo ""
echo "HTTP URL（支持 HTTPS CONNECT）:"
echo "  ${HTTP_URL}"
echo ""
echo "信息已保存至: ${INFO_FILE}"
echo "============================================"
