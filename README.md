# SOCKS5 + HTTP Proxy Installer

基于 [microsocks](https://github.com/rofl0r/microsocks) 和 [tinyproxy](https://tinyproxy.github.io/) 的一键 SOCKS5 + HTTP 代理部署脚本。

> **项目状态：持续维护。** 适用于 Debian / Ubuntu 服务器的轻量代理部署；脚本需要 root 权限并会修改 systemd 与防火墙配置。
>
> 默认 HTTP 入口仍为明文 `http://` 代理；可选 nginx stream TLS 入口提供客户端到代理的加密 `https://` 代理，适合跨境链路。

## 功能

- 自动安装 tinyproxy；优先安装发行版 microsocks，没有软件包时从上游固定提交编译
- 同时部署 SOCKS5 与带 Basic Auth 的 HTTP 代理
- 首次安装随机生成端口和共用账号密码；重跑默认保留，`--rotate-creds` 才轮换密码
- 配置独立的 systemd 服务，以非 root 用户开机自启
- 可选 TLS 加密入口及 `--tls-only` 本机明文监听；支持指定 CONNECT 端口
- tinyproxy 默认 MaxClients 300，服务文件描述符上限 65536
- 活跃 UFW 优先放行入口；出站隔离优先 nftables，否则回退 iptables + ip6tables，不修改 FORWARD、NAT 或已有 OpenVPN 链
- 部署完成后输出连接信息并保存到仅所有者可读的本地文件

## 快速安装

先下载并查看脚本，再运行：

```bash
curl -fsSL -o install-socks5-proxy.sh https://raw.githubusercontent.com/wareash/socks5-proxy-installer/main/install-socks5-proxy.sh
sudo bash install-socks5-proxy.sh
```

已审查过脚本内容时，也可以一行执行：

```bash
curl -fsSL https://raw.githubusercontent.com/wareash/socks5-proxy-installer/main/install-socks5-proxy.sh | sudo bash
```

## 启用 TLS 加密代理

准备解析到服务器公网 IP 的域名及**已签发的有效证书**（fullchain 和私钥）。脚本不会自动签证书；证书续期由你的现有 ACME 工具负责。证书续期后重载独立的代理实例：`sudo systemctl reload nginx-socks5-proxy`。首次安装或升级现有节点均可运行：

```bash
sudo bash install-socks5-proxy.sh \
  --tls-domain proxy.example.com --tls-port 8443 \
  --cert /etc/letsencrypt/live/proxy.example.com/fullchain.pem \
  --key /etc/letsencrypt/live/proxy.example.com/privkey.pem \
  --tls-only
```

脚本验证域名、证书有效期及私钥匹配，安装 nginx 的 stream 模块，将 TLS 流量转到本机的 tinyproxy HTTP 端口；代理运行在独立的 `nginx-socks5-proxy.service`，不修改已有 nginx 站点与 stream 配置；包管理器安装 stream 模块时仍可能触发发行版的 nginx 重载。TLS 和原 HTTP 代理使用同一 Basic Auth 凭据。云安全组仅需放行 TLS 端口（如 TCP 8443，使用 IPv6 时也要放行 IPv6）；`--tls-only` 使 SOCKS5 和 HTTP 明文监听在 `127.0.0.1`，不再允许远端访问。旧的 UFW/iptables 放行规则不会自动删除，按实际规则人工清理即可。

```bash
curl -x https://proxy.example.com:8443 --proxy-user 用户名 https://gemini.google.com/app
```

`--tls-only` 不会部署加密 SOCKS5；仅 HTTPS 代理入口可远程使用。不要将 `http://` 或 `socks5://` 明文端口用于跨境敏感域名；这些握手中的域名和认证信息可能被链路设备读取或干扰。Chrome `--proxy-server`、Docker daemon 等不支持 HTTPS 上游代理的客户端，可在客户端本机使用监听 `127.0.0.1` 的 HTTP→HTTPS 转发器，或通过 SSH `-D` 建立加密 SOCKS5 隧道；**不要直接改用公网明文端口**。

重新运行脚本默认沿用端口、账号密码及已保存的 TLS 设置；证书路径或域名变更时重新传入全部 TLS 参数。若需要轮换密码，增加 `--rotate-creds`（端口仍保留，客户端需同步更新）。增加 `--connect-ports 443,563,8443,8888` 可自定义 CONNECT 白名单（不会取消出站隔离）；增加 `--max-clients 300` 或设置 `MAX_CLIENTS=300` 可调整并发上限。启用 `--tls-only` 后重跑仍保持本机监听。

## 要求

- Debian / Ubuntu 系统（已在 Debian 12、Ubuntu 20.04/22.04/24.04 容器检查配置；Ubuntu 20.04 的 tinyproxy 1.10 使用旧版 prefork 参数；Debian 11 等旧系统若软件源返回 404，需先修复软件源或升级 OS）
- IPv4 接入与出站；有公网 IPv6 时 TLS 同时监听 IPv6，但不支持仅有 IPv6 的 VPS
- root 权限及配置防火墙所需的 `CAP_NET_ADMIN`；受限的 OpenVZ/LXC 容器可能缺少该权限，脚本会失败而不是不设出站隔离
- 云服务器需在安全组中放行使用的 TCP 端口：默认 SOCKS5/HTTP 两个端口，TLS-only 模式仅 TLS 端口

## 安全建议

- 生产环境优先在云安全组中限制允许访问的源 IP。默认 SOCKS5 和 HTTP Basic 认证在公网链路上是明文，建议启用 TLS 与 `--tls-only`。
- 在共享主机上不要将代理密码写进 `curl -x` 命令行（可能出现在进程列表）；使用 `--proxy-user 用户名` 让 curl 提示输入密码。脚本自测通过标准输入传递密码。
- 部署后妥善保存 `credentials.env` 和 `socks5-proxy-info.txt`。两者分别是 `640` 和 `600`，不要提交连接信息或真实凭据到 Git 仓库。
- 使用 `curl | bash` 前建议先下载并审查脚本；凭据疑似泄露时用 `--rotate-creds` 轮换。
- 若系统防火墙管理器在安装后执行全量清空规则（例如自定义 `nft flush ruleset`），出站隔离可能暂时失效。重启 `proxy-egress.service` 恢复规则；使用自定义防火墙管理器的 VPS 需将此规则纳入其持久化配置或避免全量清空。
- 若 nginx 为本脚本新安装，将停用包自带的默认 HTTP 服务，避免无关的 80 端口暴露；已有 nginx 服务不受影响。TLS 证书续期后需重载 `nginx-socks5-proxy`。公网明文端口的既有云安全组/UFW 规则需自行清理。
- 脚本不会解除 apt hold，不会使用 `dpkg --force-depends`，也不会下载没有校验和的预编译二进制；源码回退固定到 microsocks v1.0.5 的指定提交。
- 出站隔离只匹配 `microsocks` 和 `tinyproxy` 用户，阻止代理访问内网、回环和本机地址（含 IPv6）；如果没有 nft 或 iptables + ip6tables，脚本会停止安装而不是放行代理出站。OpenVPN 的 FORWARD、NAT 规则不会被修改。

## 服务管理

```bash
sudo systemctl status microsocks
sudo systemctl status tinyproxy-http
sudo systemctl status nginx-socks5-proxy  # 启用 TLS 时
sudo systemctl restart microsocks
sudo systemctl restart tinyproxy-http
sudo systemctl stop microsocks
sudo systemctl stop tinyproxy-http
```

## 查看连接信息

部署完成后，连接信息保存在 `~/socks5-proxy-info.txt`，也可查看凭据文件：

```bash
cat ~/socks5-proxy-info.txt
sudo cat /etc/microsocks/credentials.env
```

输出示例：

```
服务器:      203.0.113.10
SOCKS5 端口: 38921
HTTP 端口:   41876
用户名:      a1b2c3d4e5f6g7h8
密码:        x9y8z7w6v5u4t3s2r1q0p9o8

SOCKS5 URL:
socks5://a1b2c3d4e5f6g7h8:x9y8z7w6v5u4t3s2r1q0p9o8@203.0.113.10:38921

HTTP URL（支持 HTTPS CONNECT，默认未加密）:
http://a1b2c3d4e5f6g7h8:x9y8z7w6v5u4t3s2r1q0p9o8@203.0.113.10:41876

# 启用 TLS 时，加密代理 URL 会优先出现在文件顶部：
# https://a1b2c3d4e5f6g7h8:x9y8z7w6v5u4t3s2r1q0p9o8@proxy.example.com:8443
```

---

## 配合 Sub2API 使用

本脚本可与 [Sub2API](https://github.com/Wei-Shaw/sub2api) 的 **IP 管理** 功能配合，实现「一号一 IP」：Sub2API 网关部署在一台服务器，上游 AI 请求通过独立 VPS 上的 SOCKS5 或 HTTP 代理出站，避免多账号共用同一出口 IP。

```
客户端 → Sub2API 网关 → SOCKS5 / HTTP 代理（本脚本部署）→ OpenAI / Anthropic / Gemini
```

> **注意**：Sub2API 的 IP 管理是**按账号绑定代理**，不是系统级 `HTTP_PROXY`。给某个上游账号选了代理后，该账号的请求才会从对应 IP 出去。

### 第一步：在代理服务器部署代理

找一台与 Sub2API **不同地区 / 不同 IP** 的 VPS（例如美国节点），执行快速安装命令。

部署完成后记录任一 **连接 URL**：

```
https://用户名:密码@域名:TLS端口  # 推荐：启用 TLS 时
socks5://用户名:密码@IP:SOCKS5端口  # 默认明文
http://用户名:密码@IP:HTTP端口  # 默认明文
```

**必做**：在云厂商安全组中放行准备使用的 **TCP 端口**（脚本会尝试配置 iptables/ufw，但安全组必须手动放行）。

验证代理可用（在任意能访问该 IP 的机器上）：

```bash
# SOCKS5
curl -x "socks5://服务器IP:端口" --proxy-user 用户名 https://httpbin.org/ip

# HTTP 代理转发 HTTPS 网站
curl -x "http://服务器IP:端口" --proxy-user 用户名 https://httpbin.org/ip
```

返回的 IP 应是代理服务器公网 IP。

### 第二步：进入 Sub2API IP 管理

1. 登录 Sub2API 管理后台（默认 `http://你的Sub2API地址:8080`）
2. 左侧菜单进入 **IP 管理**（路由 `/admin/proxies`）

Sub2API 支持的协议：`http`、`https`、`socks5`、`socks5h`。启用 TLS 后优先选 `https`。

### 第三步：导入代理

#### 方式 A：批量添加（推荐）

1. 点击 **添加代理** → 切换到 **批量添加**
2. 每行粘贴一条代理 URL：

```
https://用户名:密码@代理域名:TLS端口
socks5://用户名:密码@服务器IP:端口
http://用户名:密码@服务器IP:端口
```

3. 确认解析结果后，点击 **导入**

多台 VPS 各跑一遍脚本时，把每台的 URL 各占一行粘贴即可。

#### 方式 B：标准添加（单条）

| 字段 | 示例 |
|------|------|
| 名称 | `us-proxy-01` |
| 协议 | `socks5` 或 `http` |
| 主机 | `203.0.113.10` |
| 端口 | 对应协议输出的 `38921` 或 `41876` |
| 用户名 | `a1b2c3d4e5f6g7h8` |
| 密码 | `x9y8z7w6v5u4t3s2r1q0p9o8` |

#### 方式 C：JSON 导入（适合迁移）

点击 **导入**，上传 JSON 文件：

```json
{
  "exported_at": "2026-05-22T00:00:00Z",
  "proxies": [
    {
      "name": "us-proxy-01",
      "protocol": "http",
      "host": "203.0.113.10",
      "port": 41876,
      "username": "a1b2c3d4e5f6g7h8",
      "password": "x9y8z7w6v5u4t3s2r1q0p9o8",
      "status": "active"
    }
  ],
  "accounts": []
}
```

### 第四步：测试代理

在 IP 管理列表中对刚添加的代理：

1. 点击 **测试连接** — 检查延迟、出口 IP、地理位置
2. （可选）点击 **质量检测** — 检测对 OpenAI / Anthropic / Gemini 的连通性

| 现象 | 可能原因 |
|------|----------|
| 连接超时 | 云安全组未放行 TCP 端口 |
| 认证失败 | 用户名/密码与凭据文件不一致 |
| 测试通过但账号仍失败 | 账号未绑定该代理 |

### 第五步：绑定到上游账号

1. 进入 **账号管理**（`/admin/accounts`）
2. 新建或编辑上游账号
3. 在 **代理 IP** 下拉框中选择刚导入的代理（选「无代理」表示直连 Sub2API 服务器 IP）
4. 保存

绑定后，该账号所有上游请求的出口 IP = 代理服务器 IP。

#### 一号一 IP 建议

| 场景 | 做法 |
|------|------|
| 1 个 Claude 账号 | 1 台 VPS + 1 条代理 + 1 个 Sub2API 账号绑定 |
| 多个账号 | 每台 VPS 各部署脚本，各导入一条，分别绑定 |
| 同一代理多账号 | 技术上可行，但出口 IP 相同，关联风控风险更高 |

### 完整示例

```bash
# === 在美国 VPS 上 ===
curl -fsSL https://raw.githubusercontent.com/wareash/socks5-proxy-installer/main/install-socks5-proxy.sh | sudo bash
# 记下输出的 socks5://... 或 http://... URL，并在云安全组放行对应 TCP 端口

# === Sub2API 管理后台 ===
# IP 管理 → 添加代理 → 批量添加 → 粘贴 URL → 导入
# IP 管理 → 测试连接（确认出口 IP 正确）
# 账号管理 → 编辑账号 → 代理 IP 选该代理 → 保存
```

### 常见问题

**Sub2API 部署在阿里云，加了美国代理，请求来源 IP 是哪个？**

账号绑定代理后，来源 IP 是**代理服务器 IP**，不是 Sub2API 所在机器 IP。

**用 `socks5` 还是 `socks5h`？**

粘贴 `socks5://...` 即可；Sub2API 内部会将 `socks5` 升级为 `socks5h`，DNS 也走代理，避免 DNS 泄漏。

**HTTP 代理能访问 HTTPS 网站吗？**

可以。tinyproxy 使用标准 `CONNECT` 隧道转发 HTTPS 流量，代理地址仍填写 `http://用户名:密码@IP:端口`。开启 TLS 后，应改用 `https://用户名:密码@代理域名:TLS端口`，保护客户端到代理的链路。

**重新运行安装脚本会怎样？**

默认保留端口、账号密码和 TLS 设置。只有传入 `--rotate-creds` 才会更换账号密码；更换后需在 Sub2API 更新连接信息。

**Sub2API 和代理可以同一台机器吗？**

可以，但出口 IP 仍是该机器 IP，无法做 IP 隔离；一般建议分开部署。

---

## 许可证

MIT
