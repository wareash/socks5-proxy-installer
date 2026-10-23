#!/bin/bash
#
# SOCKS5 + HTTP 代理一键部署脚本 (microsocks + tinyproxy)
# 用法: sudo bash install-socks5-proxy.sh
#
# 兼容: Debian 10+, Ubuntu 18.04+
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
INFO_FILE="${HOME}/socks5-proxy-info.txt"
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" && -d "/home/${SUDO_USER}" ]]; then
  INFO_FILE="/home/${SUDO_USER}/socks5-proxy-info.txt"
fi
BUILD_DIR="/tmp/microsocks-build-$$"
MICROSOCKS_REPO="https://github.com/rofl0r/microsocks.git"
TINYPROXY_WAS_INSTALLED=false
MICROSOCKS_BIN=""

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
  git clone --depth 1 "${MICROSOCKS_REPO}" "${BUILD_DIR}"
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

iptables -A PROXY_EGRESS -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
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
iptables -A PROXY_EGRESS -j ACCEPT

for user in microsocks tinyproxy; do
  if ! id "$user" >/dev/null 2>&1; then
    echo "missing user $user" >&2
    exit 1
  fi
  if ! iptables -C OUTPUT -m owner --uid-owner "$user" -j PROXY_EGRESS 2>/dev/null; then
    iptables -A OUTPUT -m owner --uid-owner "$user" -j PROXY_EGRESS
  fi
done
EOF
  chmod 755 "${EGRESS_SCRIPT}"
}

open_listen_port() {
  local port="$1"
  if command -v iptables >/dev/null 2>&1; then
    if ! iptables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null; then
      # 追加到末尾，避免插到 OpenVPN 规则前面改变既有匹配顺序。
      iptables -A INPUT -p tcp --dport "${port}" -j ACCEPT
      log "已追加 iptables INPUT 规则: TCP ${port}"
    else
      log "iptables INPUT 规则已存在: TCP ${port}"
    fi
  elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${port}/tcp"
    log "已添加 ufw 规则: TCP ${port}"
  else
    warn "未检测到 iptables/ufw，请在云安全组放行 TCP ${port}"
  fi
}

configure_firewall() {
  local socks_port="$1"
  local http_port="$2"
  local dns_ips local_cidrs

  open_listen_port "${socks_port}"
  open_listen_port "${http_port}"

  if ! command -v iptables >/dev/null 2>&1; then
    warn "没有 iptables，跳过代理出站隔离"
    return 0
  fi

  dns_ips=$(awk '/^nameserver / { print $2 }' /etc/resolv.conf 2>/dev/null | awk 'BEGIN{n=0} /^[0-9.]+$/ && n<4 { print; n++ }')
  if [[ -z "${dns_ips}" ]]; then
    dns_ips="8.8.8.8 8.8.4.4"
  fi
  local_cidrs=$(ip -4 route show scope link 2>/dev/null | awk '{ print $1 }' | grep '/' || true)

  write_egress_script "${dns_ips}" "${local_cidrs}"

  cat > /etc/systemd/system/proxy-egress.service <<'EOF'
[Unit]
Description=Restrict SOCKS5 and HTTP proxy egress to the public Internet
Before=microsocks.service tinyproxy-http.service

[Service]
Type=oneshot
ExecStart=/etc/iptables/add-proxy-egress.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable proxy-egress.service >/dev/null
  systemctl restart proxy-egress.service
  log "已限制代理用户访问内网、回环和本机网段"
}

write_units() {
  local socks_user="$1"
  local socks_pass="$2"
  local http_port="$3"
  local bind_ip="$4"
  local tinyproxy_bin="$5"

  install -d -m 755 /etc/microsocks
  cat > "${CREDS_FILE}" <<EOF
SOCKS_PORT=${SOCKS_PORT}
HTTP_PORT=${http_port}
SOCKS_USER=${socks_user}
SOCKS_PASS=${socks_pass}
BIND_IP=${bind_ip}
EOF
  chown root:microsocks "${CREDS_FILE}"
  chmod 640 "${CREDS_FILE}"

  cat > /usr/local/bin/microsocks-start.sh <<EOF
#!/bin/bash
set -euo pipefail
source /etc/microsocks/credentials.env
args=(-i 0.0.0.0 -p "\${SOCKS_PORT}" -u "\${SOCKS_USER}" -P "\${SOCKS_PASS}")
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
Wants=network-online.target proxy-egress.service

[Service]
Type=simple
User=microsocks
Group=microsocks
ExecStart=/usr/local/bin/microsocks-start.sh
Restart=on-failure
RestartSec=5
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
Listen 0.0.0.0
${bind_line}
Timeout 600
Syslog Off
LogLevel Info
PidFile "/run/tinyproxy-http/tinyproxy.pid"
MaxClients 100
StartServers 2
MinSpareServers 1
MaxSpareServers 4
BasicAuth ${socks_user} ${socks_pass}
DisableViaHeader Yes
ConnectPort 443
ConnectPort 563
EOF
  chown root:tinyproxy "${TINYPROXY_CONFIG}"
  chmod 640 "${TINYPROXY_CONFIG}"

  cat > /etc/systemd/system/tinyproxy-http.service <<EOF
[Unit]
Description=Authenticated HTTP CONNECT proxy (tinyproxy)
After=network-online.target proxy-egress.service
Wants=network-online.target proxy-egress.service

[Service]
Type=simple
User=tinyproxy
Group=tinyproxy
RuntimeDirectory=tinyproxy-http
RuntimeDirectoryMode=0750
ExecStart=${tinyproxy_bin} -d -c ${TINYPROXY_CONFIG}
Restart=on-failure
RestartSec=5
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
}

if systemctl is-active --quiet microsocks.service 2>/dev/null \
   || systemctl is-active --quiet tinyproxy-http.service 2>/dev/null; then
  warn "检测到已有代理服务，将重新部署并生成新凭据"
  systemctl stop microsocks.service tinyproxy-http.service 2>/dev/null || true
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

SOCKS_PORT=$(pick_free_port)
HTTP_PORT=$(pick_free_port "${SOCKS_PORT}")
SOCKS_USER=$(openssl rand -hex 8)
SOCKS_PASS=$(openssl rand -hex 12)
BIND_IP=$(default_ipv4 || true)
if ! valid_ipv4 "${BIND_IP:-}"; then
  BIND_IP=""
fi

log "生成随机凭据 (SOCKS5 ${SOCKS_PORT}, HTTP ${HTTP_PORT})..."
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

PUBLIC_IP=$(get_public_ip)
SOCKS_URL="socks5://${SOCKS_USER}:${SOCKS_PASS}@${PUBLIC_IP}:${SOCKS_PORT}"
HTTP_URL="http://${SOCKS_USER}:${SOCKS_PASS}@${PUBLIC_IP}:${HTTP_PORT}"

umask 077
cat > "${INFO_FILE}" <<EOF
SOCKS5 + HTTP 代理连接信息
=========================
服务器:      ${PUBLIC_IP}
SOCKS5 端口: ${SOCKS_PORT}
HTTP 端口:   ${HTTP_PORT}
用户名:      ${SOCKS_USER}
密码:        ${SOCKS_PASS}

SOCKS5 URL:
${SOCKS_URL}

HTTP URL（支持 HTTPS CONNECT）:
${HTTP_URL}

服务管理:
  sudo systemctl status microsocks
  sudo systemctl status tinyproxy-http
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

log "测试 SOCKS5 代理连接..."
if curl -s --max-time 15 -x "${SOCKS_URL}" https://api.ipify.org >/dev/null; then
  log "SOCKS5 代理测试通过"
else
  warn "SOCKS5 代理测试未通过，请检查云安全组是否放行 TCP ${SOCKS_PORT}"
fi

log "测试 HTTP 代理连接（HTTPS CONNECT）..."
if curl -s --max-time 15 -x "${HTTP_URL}" https://api.ipify.org >/dev/null; then
  log "HTTP 代理测试通过"
else
  warn "HTTP 代理测试未通过，请检查云安全组是否放行 TCP ${HTTP_PORT}"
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
echo "SOCKS5 URL:"
echo "  ${SOCKS_URL}"
echo ""
echo "HTTP URL（支持 HTTPS CONNECT）:"
echo "  ${HTTP_URL}"
echo ""
echo "信息已保存至: ${INFO_FILE}"
echo "============================================"
