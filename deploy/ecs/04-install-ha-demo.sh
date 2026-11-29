#!/bin/bash
#
# 04-install-ha-demo.sh
# 在应用服务器 192.168.0.237 上安装 HA 演练脚本和最小 sudo 权限。
#
# 用法（root）：
#   bash 04-install-ha-demo.sh /root/ha-demo.sh
#
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "请用 root 执行" >&2; exit 1; }

SRC="${1:-/root/ha-demo.sh}"
[ -f "$SRC" ] || { echo "缺少脚本: $SRC" >&2; exit 1; }

echo "===== 1. 安装脚本 ====="
mkdir -p /opt/book-app/bin /opt/book-app/ha-demo
install -o root -g root -m 700 "$SRC" /opt/book-app/bin/ha-demo.sh
chown bookapp:bookapp /opt/book-app/ha-demo
chmod 750 /opt/book-app/ha-demo
ls -l /opt/book-app/bin/ha-demo.sh
stat -c '%U:%G %a %n' /opt/book-app/bin/ha-demo.sh /opt/book-app/ha-demo

echo "===== 2. 写 sudoers ====="
cat >/etc/sudoers.d/bookapp-ha-demo <<'EOF'
Defaults:bookapp !requiretty
Cmnd_Alias BOOK_HA_DEMO = /opt/book-app/bin/ha-demo.sh status, /opt/book-app/bin/ha-demo.sh preflight, /opt/book-app/bin/ha-demo.sh failover
bookapp ALL=(root) NOPASSWD: BOOK_HA_DEMO
EOF
chmod 440 /etc/sudoers.d/bookapp-ha-demo
visudo -cf /etc/sudoers.d/bookapp-ha-demo

echo "===== 3. sudo 权限 ====="
sudo -l -U bookapp

echo "===== 4. 以 bookapp 身份测试 status ====="
su -s /bin/bash - bookapp -c 'sudo -n /opt/book-app/bin/ha-demo.sh status'

echo "===== 5. 测试 preflight ====="
set +e
su -s /bin/bash - bookapp -c 'sudo -n /opt/book-app/bin/ha-demo.sh preflight'
RC=$?
set -e
echo "preflight_rc=$RC"
if [ "$RC" -ne 0 ]; then
  echo "WARN: preflight 未通过（当前可能不是初始主备状态），安装继续；演练前必须恢复到 normal。" >&2
fi

echo "===== 完成 ====="
echo "日志：/opt/book-app/ha-demo/failover.log"
echo "不要手工执行 failover，等页面联调完成后再演练。"
