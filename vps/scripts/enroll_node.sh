#!/usr/bin/env bash
# 在主控上运行：给一台新节点生成「一条命令」，对方粘贴后自动完成注册（含公钥）。
#
# 用法：
#   sudo bash vps/scripts/enroll_node.sh us3                        # 主控域名自动读 site_config.json
#   sudo bash vps/scripts/enroll_node.sh voip.example.test us3      # 也可以手写主控域名
#
# 输出形如：
#   curl -fsSL https://<仓库>/vps/scripts/node_install.sh | sudo bash -s -- \
#     --enroll https://voip.example.test/v1/node/enroll --token <一次性token> --name us3
#
# 对方跑完后主控自动：登记节点、建 WSS 隧道、配 nginx /ws-<名>、把节点并进线路和 App 的服务器列表。
# 前提：节点域名（默认 <名>.<主控上级域名>，如 us3.example.test）已解析到节点公网 IP。
#
# token：48 位十六进制，1 小时过期，注册一次即失效。
set -euo pipefail

[ "$(id -u)" = "0" ] || { echo "请用 root 运行：sudo bash $0 <节点名>"; exit 2; }
[ $# -ge 1 ] || { echo "用法：sudo bash $0 [主控域名] <节点名>  例：sudo bash $0 us3"; exit 2; }
NAME="${2:-$1}"
DOMAIN=""
[[ $# -ge 2 && "$1" == *.* ]] && DOMAIN="$1"
[ -n "$DOMAIN" ] || DOMAIN="$(python3 -c 'import json; print(json.load(open("/opt/simvoice/site_config.json"))["api_host"])')" \
  || { echo "读不到 /opt/simvoice/site_config.json 里的主控域名，请写成：$0 <主控域名> <节点名>"; exit 2; }
[[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "域名不合法：$DOMAIN"; exit 2; }
[[ "$NAME" =~ ^[a-z0-9][a-z0-9_-]{0,27}$ && "$NAME" != us1 ]] || { echo "节点名只能用小写字母、数字、- 和 _，且不能是 us1（主控自己）：$NAME"; exit 2; }

APP_DIR=/opt/simvoice
SRC="$(cd "$(dirname "$0")" && pwd)"

# ---- 1. 确保注册服务在跑 ----
if [ ! -f "$APP_DIR/node_enroll.py" ]; then
  if [ -f "$SRC/../opt-simvoice/node_enroll.py" ]; then
    # node_enroll.py 会用到 node_rename.py
    for f in node_rename.py node_enroll.py; do install -m 755 "$SRC/../opt-simvoice/$f" "$APP_DIR/$f"; done
  else
    echo "缺少 $APP_DIR/node_enroll.py，请先部署仓库里的 vps/opt-simvoice/node_enroll.py"; exit 2
  fi
fi

cat > /etc/systemd/system/simvoice-enroll.service <<'UNIT'
[Unit]
Description=SimVoice node enrollment (one-time token, localhost only)
After=network.target

[Service]
Type=simple
User=root
ExecStart=/usr/bin/python3 /opt/simvoice/node_enroll.py
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT

# 节点用这个账号回传录音、拉设置；authorized_keys 里每把公钥都限定只能执行 node_ingest.py。
if ! id xdnode >/dev/null 2>&1; then
  useradd --system --user-group --home /var/lib/xdnode --create-home --shell /bin/sh xdnode
  usermod -aG asterisk xdnode
fi
install -d -m 700 -o xdnode -g xdnode /var/lib/xdnode/.ssh

mkdir -p /var/lib/simvoice/enroll /var/log/simvoice
chmod 700 /var/lib/simvoice/enroll
systemctl daemon-reload
systemctl enable simvoice-enroll >/dev/null 2>&1 || true
systemctl restart simvoice-enroll
sleep 1
systemctl is-active --quiet simvoice-enroll || {
  echo "注册服务启动失败："; journalctl -u simvoice-enroll -n 15 --no-pager; exit 3; }

# ---- 2. 生成一次性 token ----
TOKEN="$(openssl rand -hex 24)"
EXPIRES=$(( $(date +%s) + 3600 ))
printf '%s\n' "$EXPIRES" > "/var/lib/simvoice/enroll/$TOKEN"
chmod 600 "/var/lib/simvoice/enroll/$TOKEN"

# ---- 3. 把节点脚本挂到主控自己的网站上（不依赖 GitHub 是否已推送）----
SCRIPT_URL="https://raw.githubusercontent.com/tqwsecret/SimVoice-Open/main/vps/scripts/node_install.sh"
WEBROOT="/www/wwwroot/$DOMAIN"
[ -d "$WEBROOT" ] || WEBROOT=/var/www/simvoice      # 一键安装脚本的网页目录
if [ -f "$SRC/node_install.sh" ] && [ -d "$WEBROOT" ]; then
  install -d -m 755 "$WEBROOT/n"
  install -m 644 "$SRC/node_install.sh" "$WEBROOT/n/node_install.sh"
  # 一并发布更新器：节点本地仓库还是旧版时，脚本会从这里补下载
  for f in quick_update.sh install_update_timer.sh; do
    [ -f "$SRC/$f" ] && install -m 644 "$SRC/$f" "$WEBROOT/n/$f"
  done
  SCRIPT_URL="https://$DOMAIN/n/node_install.sh"
  echo "节点脚本已发布：$SCRIPT_URL"
fi

# ---- 3.5 节点要从主控下载的公开文件：提示音（不进 git）、WSS 隧道公钥 ----
# 节点的 vps/scripts/node_asterisk_setup.sh 会取 https://$DOMAIN/n/ 下的这几个文件。
if [ -d "$WEBROOT" ]; then
  install -d -m 755 "$WEBROOT/n"
  for f in simvoice-greeting.wav simvoice-nobodyavail.wav; do
    [ -s "/usr/share/asterisk/sounds/$f" ] && install -m 644 "/usr/share/asterisk/sounds/$f" "$WEBROOT/n/$f"
  done
  TUNNEL_KEY=/root/.ssh/id_ed25519_us2ws      # 历史名字；所有节点的 WSS 隧道共用这一把
  [ -f "$TUNNEL_KEY" ] || ssh-keygen -t ed25519 -N "" -C "simvoice-wstunnel@$DOMAIN" -f "$TUNNEL_KEY" -q
  install -m 644 "$TUNNEL_KEY.pub" "$WEBROOT/n/wstunnel.pub"
  echo "提示音和隧道公钥已发布到 https://$DOMAIN/n/"
fi

# ---- 4. 打印给对方的命令 ----
cat <<EOF

  节点名   : $NAME
  主控域名 : $DOMAIN
  token 有效: 1 小时，注册一次即失效

========== 把下面整段发给对方，让他粘贴执行 ==========
curl -fsSL $SCRIPT_URL \\
  | sudo bash -s -- --enroll https://$DOMAIN/v1/node/enroll --token $TOKEN --name $NAME
=====================================================

对方跑完会显示「已自动注册到主控」，你这边不用再做任何事。

之后在主控确认：
  grep "Accepted publickey for xdnode" /var/log/auth.log | tail -3
EOF
