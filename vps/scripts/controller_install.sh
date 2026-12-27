#!/usr/bin/env bash
# SimVoice 一键安装脚本 —— 主控 / 独立服务器
#
# 目标：在一台干净的 Ubuntu 22.04+ 或 Debian 12+ 上，一条命令装好 SimVoice 全套
#       （主控 server.py + Asterisk + Nginx + Let's Encrypt），
#       全部后台 systemd 托管。适合首次部署、或小规模单节点使用。
#
# 用法：
#   bash controller_install.sh <域名>
#
# 例：bash controller_install.sh test.example.com
#
# 依赖：root 或 sudo 权限。域名必须已经解析到这台机器的公网 IP。
#       UDP 端口 5080 (SIP) 和 10000-10039 (RTP) 必须在防火墙 / 云安全组放行。
#
# 如需"加入现有集群的新节点"，请用 node_install.sh（零凭据，只输出公钥）。
#
# 不做：国内 ICP 备案；iOS App 编译。
set -euo pipefail

# ---- 颜色输出 ----
info()    { printf "\033[34m[INFO]\033[0m %s\n" "$*"; }
ok()      { printf "\033[32m[ OK ]\033[0m %s\n" "$*"; }
warn()    { printf "\033[33m[WARN]\033[0m %s\n" "$*"; }
err()     { printf "\033[31m[FAIL]\033[0m %s\n" "$*" >&2; }
die()     { err "$*"; exit 1; }

# ---- 基本检查 ----
[ "$(id -u)" = "0" ] || die "请用 root 运行：sudo -i 然后再跑此脚本"
[ $# -ge 1 ] || { echo "用法：$0 <域名>"; exit 2; }
DOMAIN="$1"
PUBLIC_IP="$(curl -4 -sS https://api.ipify.org || curl -4 -sS https://ifconfig.me || true)"
[ -n "$PUBLIC_IP" ] || warn "拿不到公网 IP，SDP 里可能写内网地址，外网可能打不通电话"

. /etc/os-release
# 只按主版本号判断「足够新」，新 LTS（如 26.04）也能直接跑。
_os_major="${VERSION_ID%%.*}"
case "$_os_major" in ''|*[!0-9]*) _os_major=0 ;; esac
VERSION_OK=no
case "$ID" in
  ubuntu) if [ "$_os_major" -ge 22 ]; then VERSION_OK=yes; fi ;;
  debian) if [ "$_os_major" -ge 12 ]; then VERSION_OK=yes; fi ;;
esac
[ "$VERSION_OK" = "yes" ] || die "需要 Ubuntu 22.04+ 或 Debian 12+；当前是 ${PRETTY_NAME:-$ID $VERSION_ID}"

info "=== SimVoice 一键安装（主控） ==="
info "域名     : $DOMAIN"
info "公网 IP  : ${PUBLIC_IP:-未知}"
info "系统     : $PRETTY_NAME"
info "仓库     : https://github.com/tqwsecret/SimVoice-Open"
echo

# ---- 固定路径 ----
APP_DIR=/opt/simvoice
LIB_DIR=/var/lib/simvoice
ENV_FILE=/etc/simvoice.env
WWW_ROOT=/var/www/simvoice
ASTERISK_CONF=/etc/asterisk
OPT_SIMVOICE="$APP_DIR/vps/opt-simvoice"
VOICE_ROOT=/var/lib/simvoice-voice      # 来电脚本、转写、录音清理都用这个目录，不要改
SIP_PORT=5080                           # 与 node_install.sh、site_config.py 默认值一致

# ---- 随机凭据（运行时生成，不落盘到仓库）----
RANDOM_ADMIN_PW="$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 16)"
RANDOM_SIP_PW="$(openssl rand -hex 16)"     # 设备 1（端点 1001）
VOICE_SIP_PW="$(openssl rand -hex 16)"      # 管理员分机 1003
SIMVOICE_APP_TOKEN="$(head -c 48 /dev/urandom | base64 | tr -d '/+=' | head -c 48)"
SIMVOICE_DEVICE_TOKEN="$(head -c 48 /dev/urandom | base64 | tr -d '/+=' | head -c 48)"
SIMVOICE_SECRET_KEY="$(head -c 48 /dev/urandom | base64)"
DB_PATH="$LIB_DIR/sms.sqlite3"
SIP_SECRETS="$ASTERISK_CONF/.simvoice-sip-secrets"

# 重跑安装（例如证书没申请下来再来一次）：密钥、SIP 密码、管理员密码都沿用原来的。
# 换掉的话，数据库里加密的内容解不开，已经在用的板子和手机也全部连不上。
EXISTING=0
if grep -q '^SIMVOICE_SECRET_KEY=.' "$ENV_FILE" 2>/dev/null; then
  EXISTING=1
  v="$(sed -n 's/^SIP1001=//p' "$SIP_SECRETS" 2>/dev/null | head -1)"; [ -z "$v" ] || RANDOM_SIP_PW="$v"
  v="$(sed -n 's/^SIP1003=//p' "$SIP_SECRETS" 2>/dev/null | head -1)"; [ -z "$v" ] || VOICE_SIP_PW="$v"
  v="$(sed -n 's/^SIMVOICE_APP_DB=//p' "$ENV_FILE" | tail -1)"; [ -z "$v" ] || DB_PATH="$v"
  info "检测到已经装过：沿用原来的密钥和密码，数据不动"
fi

# ---- 1. 装系统依赖 ----
info "[1/9] 安装系统依赖（Asterisk + Nginx + Python + Certbot）"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# pjsip 模块随 asterisk-modules 包提供（没有单独的 asterisk-pjsip 包）。
apt-get install -y -qq \
  asterisk asterisk-modules \
  nginx certbot python3-certbot-nginx \
  python3 python3-pip python3-venv \
  curl git ufw sqlite3 procps iproute2 openssl \
  >/dev/null

# 防火墙
# 先放行再启用，而且必须带上 SSH：ufw 默认拒绝所有进来的连接，漏了它会把自己关在外面。
SSH_PORTS="$( { sshd -T 2>/dev/null | awk '$1=="port"{print $2}'; echo "${SSH_CONNECTION:-}" | awk '{print $4}'; echo 22; } | grep -E '^[0-9]+$' | sort -u)"
for port in $SSH_PORTS; do
  ufw allow "$port/tcp" >/dev/null || die "放行 SSH 端口 $port 失败，没有启用防火墙"
done
for port in 80/tcp 443/tcp "$SIP_PORT/udp" 10000:10039/udp; do
  ufw allow "$port" >/dev/null 2>&1 || true
done
ufw --force enable >/dev/null 2>&1 || warn "防火墙没有启用，请自行确认端口放行"
ok "依赖装完，防火墙已放行 SSH/SIP/RTP/HTTP/HTTPS"

# ---- 2. 拉 SimVoice 仓库 ----
info "[2/9] 下载 SimVoice"
if [ -d "$APP_DIR/.git" ]; then
  git -C "$APP_DIR" pull -q
else
  # 手工部署的老服务机（没有 .git）不能在这里删掉重装，里面有它自己的配置
  if [ -f "$APP_DIR/server.py" ] || [ -f "$APP_DIR/node_sync.py" ]; then
    die "$APP_DIR 里已经有手工部署的 SimVoice，为免删掉它，先停下；确认不要了再把这个目录改名后重跑"
  fi
  rm -rf "$APP_DIR"
  git clone --depth 1 https://github.com/tqwsecret/SimVoice-Open.git "$APP_DIR"
fi
ok "仓库已就位 ($APP_DIR)"

# ---- 3. 运行用户 + Python venv ----
info "[3/9] 准备运行用户和 Python 依赖"
id simvoice >/dev/null 2>&1 || useradd --system --home "$LIB_DIR" --shell /usr/sbin/nologin simvoice
mkdir -p "$LIB_DIR" "$WWW_ROOT" /var/log/simvoice /run/simvoice
usermod -aG asterisk simvoice           # 要写语音目录、读 SIP 分机密码底稿
chown -R simvoice:simvoice "$LIB_DIR"

python3 -m venv /opt/simvoice-venv
/opt/simvoice-venv/bin/pip install -q --upgrade pip
/opt/simvoice-venv/bin/pip install -q \
  requests paho-mqtt cryptography bcrypt python-apns2 2>/dev/null || true
ok "Python 环境就绪（/opt/simvoice-venv）"

# ---- 4. site_config.json（让 server.py 的 require_configured 通过）----
info "[4/9] 生成 site_config.json"
cat > "$OPT_SIMVOICE/site_config.json" <<JSON
{
  "api_host": "$DOMAIN",
  "voice_routes": {"us1": "$DOMAIN"},
  "web_servers": [{"host": "$DOMAIN", "ws_path": "/ws"}],
  "retired_voice_hosts": [],
  "privacy_email": "privacy@$DOMAIN",
  "apns_topic": "test.$DOMAIN",
  "sip_port": $SIP_PORT,
  "stun_port": 3478,
  "node_sync_ssh": "xdnode@$DOMAIN",
  "nginx_extension_conf": ""
}
JSON
chown simvoice:simvoice "$OPT_SIMVOICE/site_config.json"
# systemd 单元、拨号计划和节点脚本都写的是 /opt/simvoice/<文件名>：用软链指到仓库里的同一份，更新代码后自动跟上。
for f in "$OPT_SIMVOICE"/*.py "$OPT_SIMVOICE"/*.sh "$OPT_SIMVOICE/site_config.json"; do
  case "$(basename "$f")" in test_*) continue ;; esac
  ln -sfn "$f" "$APP_DIR/$(basename "$f")"
done
chmod 755 "$OPT_SIMVOICE/voice_agi.py" "$OPT_SIMVOICE/node_ingest.py" "$OPT_SIMVOICE/pjsip_reload.sh"
ok "site_config.json 已生成，api_host=$DOMAIN"

# ---- 5. 环境变量 ----
info "[5/9] 生成 /etc/simvoice.env"
if [ $EXISTING = 0 ]; then
( umask 077; : > "$ENV_FILE" )
cat > "$ENV_FILE" <<EOF
# Generated by SimVoice controller_install.sh on $(date -Iseconds)
SIMVOICE_APP_DB=$DB_PATH
SIMVOICE_APP_TOKEN=$SIMVOICE_APP_TOKEN
SIMVOICE_DEVICE_TOKEN=$SIMVOICE_DEVICE_TOKEN
SIMVOICE_SECRET_KEY=$SIMVOICE_SECRET_KEY
SIMVOICE_APP_ORIGIN=https://$DOMAIN
SIMVOICE_SIP_HOST=127.0.0.1
SIMVOICE_SIP_PORT=$SIP_PORT
SIMVOICE_HOST=$DOMAIN
SIMVOICE_PUBLIC_IP=${PUBLIC_IP:-}
SIMVOICE_VOICE_ROOT=$VOICE_ROOT
SIMVOICE_VOICE_CONFIG=/etc/simvoice-voice.json
SIMVOICE_FIRMWARE_DIR=/var/lib/simvoice/firmware
EOF
fi
chmod 600 "$ENV_FILE"
( umask 077; printf '{"host": "%s", "port": %s, "username": "1003", "password": "%s"}\n' "$DOMAIN" "$SIP_PORT" "$VOICE_SIP_PW" > /etc/simvoice-voice.json )
chown root:simvoice /etc/simvoice-voice.json; chmod 640 /etc/simvoice-voice.json
ok "环境变量已写好"

# ---- 6. Asterisk 配置 ----
info "[6/9] 生成 Asterisk 配置"
EXT_IP="${PUBLIC_IP:-$DOMAIN}"
cat > "$ASTERISK_CONF/pjsip.conf" <<EOF
; 由 controller_install.sh 生成 —— $DOMAIN
[global]
type=global
user_agent=SimVoice-QuickInstall

[transport-simvoice-udp]
type=transport
protocol=udp
bind=0.0.0.0:$SIP_PORT
external_signaling_address=$EXT_IP
external_media_address=$EXT_IP
local_net=127.0.0.1/32

[transport-simvoice-ws]
type=transport
protocol=ws
bind=0.0.0.0:8088
external_signaling_address=$EXT_IP
external_media_address=$EXT_IP
local_net=127.0.0.1/32

; 1001 = 设备 1；其余板子、App 和网页的端点由 server.py 渲染到 /var/lib/simvoice/asterisk（文件末尾引用）。
[1001]
type=endpoint
transport=transport-simvoice-udp
context=from-device
disallow=all
allow=ulaw,alaw
auth=auth-1001
aors=1001
direct_media=no
rtp_symmetric=yes
force_rport=yes
rewrite_contact=yes
dtmf_mode=inband
rtp_timeout=90

[auth-1001]
type=auth
auth_type=userpass
username=1001
password=$RANDOM_SIP_PW

[1001]
type=aor
max_contacts=1
remove_existing=yes
qualify_frequency=300

#include "simvoice-app.conf"
#include "simvoice-gateways.conf"
#include "simvoice-apps.conf"
#include "simvoice-web-endpoints.conf"
EOF

# 机器在 NAT 后面（多数云主机）时，网页 / App 的 ICE 候选要把内网 IP 换成公网 IP。
LOCAL_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
{
  printf '[general]\nrtpstart=10000\nrtpend=10039\nicesupport=yes\nstrictrtp=yes\n'
  if [ -n "$PUBLIC_IP" ] && [ -n "$LOCAL_IP" ] && [ "$LOCAL_IP" != "$PUBLIC_IP" ]; then
    printf '\n[ice_host_candidates]\n%s => %s\n' "$LOCAL_IP" "$PUBLIC_IP"
  fi
} > "$ASTERISK_CONF/rtp.conf"

# 老的 chan_sip 会抢走 /ws 上的 SIP 连接，App / 网页会一直提示密码错误。
MODS="$ASTERISK_CONF/modules.conf"
if [ -f "$MODS" ] && ! grep -q '^noload => chan_sip.so' "$MODS"; then
  sed -i '/^\[modules\]/a noload => chan_sip.so' "$MODS"
fi

cat > "$ASTERISK_CONF/http.conf" <<'EOF'
[general]
enabled=yes
bindaddr=127.0.0.1
bindport=8088
prefix=
EOF

# Asterisk 的 runtime 目录必须存在
mkdir -p /run/asterisk /var/lib/asterisk/sounds 2>/dev/null || true
chown -R asterisk:asterisk "$ASTERISK_CONF" 2>/dev/null || \
  chown -R debian-asterisk:debian-asterisk "$ASTERISK_CONF" 2>/dev/null || true

# SIP 分机密码底稿：server.py 按它渲染 1003、给设备 1 下发 1001 的密码。
( umask 077; printf 'SIP1001=%s\nSIP1003=%s\n' "$RANDOM_SIP_PW" "$VOICE_SIP_PW" > "$ASTERISK_CONF/.simvoice-sip-secrets" )
chown root:asterisk "$ASTERISK_CONF/.simvoice-sip-secrets"; chmod 640 "$ASTERISK_CONF/.simvoice-sip-secrets"

# server.py 渲染端点的目录；先放空文件，否则 pjsip.conf 引用不到会整份加载失败。
install -d -m 2750 -o simvoice -g asterisk "$LIB_DIR/asterisk"
for f in simvoice-app.conf simvoice-gateways.conf simvoice-apps.conf simvoice-web-endpoints.conf; do
  [ -e "$LIB_DIR/asterisk/$f" ] || install -m 640 -o simvoice -g asterisk /dev/null "$LIB_DIR/asterisk/$f"
  ln -sfn "$LIB_DIR/asterisk/$f" "$ASTERISK_CONF/$f"
done
# 拨号计划直接用仓库里的（软链），自动更新后 dialplan reload 就生效。
for f in extensions.conf simvoice-outbound.conf simvoice-answer.conf simvoice-app-dialplan.conf; do
  ln -sfn "$APP_DIR/vps/etc-asterisk/$f" "$ASTERISK_CONF/$f"
done
# 提示音不在仓库里（用 vps/etc-asterisk/make_greeting.sh 自己生成）；没有时只响一声「嘀」就开始录留言。
for f in simvoice-greeting.wav simvoice-nobodyavail.wav; do
  if [ -s "$APP_DIR/vps/etc-asterisk/$f" ]; then
    install -m 644 "$APP_DIR/vps/etc-asterisk/$f" "/usr/share/asterisk/sounds/$f"
  elif [ ! -s "/usr/share/asterisk/sounds/$f" ]; then
    warn "没有提示音 ${f}：自动接听时对方听不到说明，可用 make_greeting.sh 生成后放到 /usr/share/asterisk/sounds/"
  fi
done
ok "Asterisk 配置已生成"

# ---- 7. Nginx + 证书 + 网页 ----
info "[7/9] 配置 Nginx、申请证书、部署网页版"
if [ -d "$APP_DIR/vps/h5" ]; then
  cp -r "$APP_DIR/vps/h5/." "$WWW_ROOT/"      # 不清空目录：n/ 里有给语音节点下载的文件
fi

cat > /etc/nginx/sites-available/simvoice <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    root $WWW_ROOT;
    location /.well-known/acme-challenge/ { root $WWW_ROOT; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
ln -sf /etc/nginx/sites-available/simvoice /etc/nginx/sites-enabled/simvoice
rm -f /etc/nginx/sites-enabled/default
nginx -t >/dev/null && nginx -s reload 2>/dev/null || nginx

# 申请证书（失败就降级自签，不阻塞）
CERT_OK=0
if certbot --nginx -d "$DOMAIN" --email admin@"$DOMAIN" --agree-tos --non-interactive --redirect \
    >/var/log/simvoice/certbot.log 2>&1; then
  CERT_OK=1
  TLS_CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  TLS_KEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
else
  warn "certbot 申请失败（DNS 可能没就绪），先用自签证书跑起来。日志：/var/log/simvoice/certbot.log"
  openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
    -keyout /etc/ssl/private/simvoice-self.key \
    -out    /etc/ssl/certs/simvoice-self.pem \
    -subj "/CN=$DOMAIN" 2>/dev/null
  TLS_CERT=/etc/ssl/certs/simvoice-self.pem
  TLS_KEY=/etc/ssl/private/simvoice-self.key
fi

# 已经加过语音节点的，保留到各节点的转发（node_enroll.py 生成的文件）
NODES_INC=""
[ ! -f /etc/nginx/simvoice-ws-nodes.inc ] || NODES_INC="    include /etc/nginx/simvoice-ws-nodes.inc;"
cat > /etc/nginx/sites-available/simvoice <<NGINXEOF
server {
    listen 80; server_name $DOMAIN;
    root $WWW_ROOT;
    location /.well-known/acme-challenge/ { root $WWW_ROOT; }
    location / { return 301 https://\$host\$request_uri; }
}
server {
    listen 443 ssl http2; server_name $DOMAIN;
    root $WWW_ROOT;
    ssl_certificate     $TLS_CERT;
    ssl_certificate_key $TLS_KEY;
    ssl_protocols TLSv1.2 TLSv1.3;

    # 板子的长连接（来电、短信即时推送）
    location = /v1/device/link {
        proxy_pass http://127.0.0.1:8788;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3700s;
        proxy_send_timeout 3700s;
        proxy_buffering off;
    }
    # 板子的长轮询最长挂 55 秒，超时要比它长
    location = /v1/device/poll {
        proxy_pass http://127.0.0.1:8787;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_read_timeout 75s;
        proxy_cache off;
    }
    # 语音节点自助注册（enroll_node.sh 启动的服务）
    location = /v1/node/enroll {
        proxy_pass http://127.0.0.1:8789;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_read_timeout 90s;
    }
$NODES_INC
    location ^~ /v1/ {
        proxy_pass http://127.0.0.1:8787;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_read_timeout 30s;
        proxy_cache off;
    }
    location = /ws {
        proxy_pass http://127.0.0.1:8088/ws;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
    location / {
        try_files \$uri \$uri/ /index.html;
        add_header Cache-Control "no-store";
    }
}
NGINXEOF
nginx -t && systemctl reload nginx
if [ "$CERT_OK" = "1" ]; then
  ok "Let's Encrypt 证书已申请，HTTPS 已启用"
else
  ok "自签证书已就位（浏览器会警告，测试用可以忽略）"
fi

# ---- 8. systemd + 启动 + 初始化 ----
info "[8/9] 注册 systemd 服务并启动"
cat > /etc/systemd/system/simvoice.service <<EOF
[Unit]
Description=SimVoice API
After=network.target asterisk.service
Requires=asterisk.service

[Service]
User=simvoice
Group=simvoice
SupplementaryGroups=asterisk
WorkingDirectory=$OPT_SIMVOICE
EnvironmentFile=$ENV_FILE
ExecStart=/opt/simvoice-venv/bin/python3 server.py
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=false
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable asterisk >/dev/null 2>&1 || true
systemctl restart asterisk      # apt 安装时已用默认配置启动过，必须重启才会绑定新端口
sleep 2

# 语音目录：来电脚本以 asterisk 身份写录音，server.py 以 simvoice 身份读写同一个库，靠 asterisk 组共用。
install -d -m 2770 -o asterisk -g asterisk "$VOICE_ROOT" "$VOICE_ROOT/recordings" "$VOICE_ROOT/trash"

# 先建好数据库再交给 systemd。必须以 simvoice 身份建：root 建的库服务写不进去。
set -a; . "$ENV_FILE"; set +a
cd "$OPT_SIMVOICE"
as_simvoice() { ( umask 077; runuser -u simvoice -- env PYTHONDONTWRITEBYTECODE=1 /opt/simvoice-venv/bin/python3 "$@" ); }
as_simvoice -c "
import os, server
server.init(os.environ['SIMVOICE_APP_DB'])
server.voice_storage.init(os.environ['SIMVOICE_VOICE_ROOT'], server.DEFAULTS)
" || die "数据库初始化失败，请把上面的报错发给开发者"
chown asterisk:asterisk "$VOICE_ROOT/voice.sqlite3"; chmod 660 "$VOICE_ROOT/voice.sqlite3"
ok "数据库初始化成功"
# 占位账号还在 = 管理员还没建过（包括上次装到一半就失败的情况）；建过了就不动，密码沿用。
ACCOUNTS="$(as_simvoice user_admin.py list)" || die "读取账号失败，请把上面的报错发给开发者"
if printf '%s\n' "$ACCOUNTS" | grep -q 'owner@simvoice.local'; then
  as_simvoice user_admin.py owner "admin@$DOMAIN" "$RANDOM_ADMIN_PW" >/dev/null || die "管理员账号创建失败"
  ADMIN_PW_TEXT="$RANDOM_ADMIN_PW"
else
  ADMIN_PW_TEXT="沿用原来的（忘了可用 user_admin.py reset 重置）"
fi

# server.py 写好 SIP 端点后由这个 root 单元重载 Asterisk（服务自己没有权限）；再装录音清理和通知发送。
[ -f /etc/simvoice-telegram.env ] || install -m 600 /dev/null /etc/simvoice-telegram.env
for u in simvoice-pjsip-reload.service simvoice-pjsip-reload.path simvoice-pjsip-reload.timer \
         simvoice-recording-cleanup.service simvoice-recording-cleanup.timer \
         simvoice-tgnotify.service simvoice-tgnotify.timer; do
  install -m 644 "$APP_DIR/vps/systemd/$u" "/etc/systemd/system/$u"
done
systemctl daemon-reload
systemctl enable --now simvoice-pjsip-reload.path simvoice-pjsip-reload.timer \
  simvoice-recording-cleanup.timer simvoice-tgnotify.timer >/dev/null

systemctl enable simvoice >/dev/null 2>&1
systemctl restart simvoice      # 重跑安装时服务已经在跑，要重启才会用上新配置
sleep 3

# 运维巡检（每 5 分钟查板子离线、服务、磁盘；配了 /etc/simvoice-telegram.env 才发告警，没配只写日志）。
if [ -f "$APP_DIR/vps/systemd/simvoice-ops-health.service" ]; then
  cp "$APP_DIR/vps/systemd/simvoice-ops-health.service" /etc/systemd/system/simvoice-ops-health.service
  cp "$APP_DIR/vps/systemd/simvoice-ops-health.timer" /etc/systemd/system/simvoice-ops-health.timer
  systemctl daemon-reload
  systemctl enable --now simvoice-ops-health.timer >/dev/null 2>&1 \
    && ok "运维巡检已启用（每 5 分钟）" || warn "运维巡检启用失败，稍后可手动 systemctl enable --now simvoice-ops-health.timer"
fi

# ---- 9. 自动更新（开机先更新 + 每 10 分钟同步）----
info "[9/9] 安装自动更新（开机更新 + 每 10 分钟 + 自动重启）"
if [ -f "$APP_DIR/vps/scripts/install_update_timer.sh" ]; then
  bash "$APP_DIR/vps/scripts/install_update_timer.sh" 10m >/dev/null 2>&1 \
    && ok "自动更新已启用（开机先更新 + 每 10 分钟）" \
    || warn "自动更新安装失败，稍后可重跑 /opt/simvoice/vps/scripts/install_update_timer.sh"
else
  warn "没找到 vps/scripts/install_update_timer.sh，自动更新跳过"
fi

# ---- 自检 ----
echo
info "=== 自检 ==="
all_ok=1
for svc in asterisk simvoice nginx; do
  if systemctl is-active --quiet "$svc"; then
    ok "systemd $svc active"
  else
    warn "systemd $svc 不活跃"
    systemctl status "$svc" --no-pager -l | head -10 || true
    all_ok=0
  fi
done
ss -lunp 2>/dev/null | grep -q ":$SIP_PORT" && ok "SIP $SIP_PORT/udp 监听" || warn "SIP $SIP_PORT/udp 没监听"
ss -ltnp 2>/dev/null | grep -q ':8787'  && ok "API  8787/tcp 监听"   || warn "API  8787/tcp 没监听"
ss -ltnp 2>/dev/null | grep -q ':443'   && ok "HTTPS 443/tcp 监听"   || warn "HTTPS 443/tcp 没监听"
if [ "$CERT_OK" = "1" ]; then
  WEB_CODE="$(curl -k -sS -o /dev/null -w '%{http_code}' "https://$DOMAIN/" 2>/dev/null || echo 000)"
  [ "$WEB_CODE" != "000" ] && ok "https://$DOMAIN/ 可达 ($WEB_CODE)" || warn "https://$DOMAIN 暂时不可达"
fi

# ---- 打印最终信息 ----
cat <<EOF

======================================================================
  SimVoice 主控部署完成
======================================================================

访问地址       : https://$DOMAIN
管理员账号     : admin@$DOMAIN
管理员密码     : $ADMIN_PW_TEXT
设备密钥等     : 在 ${ENV_FILE}（只有 root 能读，不要外发）
数据库         : $DB_PATH

维护命令
  查状态      : systemctl status asterisk simvoice nginx
  看实时日志  : journalctl -u simvoice -f
  Asterisk 日志: tail -f /var/log/asterisk/messages
  重启服务    : systemctl restart simvoice

自动更新（每 10 分钟 + 开机时）
  手动立即拉  : systemctl start simvoice-update
  看下次触发  : systemctl list-timers simvoice-update.timer
  看更新日志  : tail -f /var/log/simvoice/update.log
  改频率      : systemctl edit simvoice-update.timer
                （加一行 OnCalendar=*-*-* 00/2:00:00 改每 2 小时）
  临时关闭    : systemctl disable --now simvoice-update.timer
  启用/停止联动节点更新：在 /etc/simvoice.env 里加一行 NODE_SSH_US2="user@us2.host"
                （同理 NODE_SSH_HK / NODE_SSH_CA）；下次 timer 触发会自动 ssh 过去

测速/连不通时看这几个
  1. 域名 DNS 必须解析到 ${PUBLIC_IP}（dig ${DOMAIN}）
  2. UDP $SIP_PORT 和 10000-10039 在云安全组/本机 UFW 都放了（ufw status）
  3. 证书失败的话浏览器会有警告，测试阶段忽略即可，DNS 通了之后
     手动跑 certbot --nginx -d $DOMAIN 重新申请

录音转文字需要另外安装识别模型，默认不启用；其余功能装完即可使用。
======================================================================
EOF
exit 0
