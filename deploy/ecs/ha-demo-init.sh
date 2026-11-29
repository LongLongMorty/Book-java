#!/bin/bash
#
# ha-demo-init.sh
# 把网站内 HA 演练环境初始化回：
#   .197 = Primary
#   .237 = Standby
#
# 运行位置：192.168.0.237，root。
# 适用状态：failover 之后（.237 Primary、.197 Stopped）。
# 注意：会清空 .237 当前数据目录，并从 .197 重新 basebackup；
#       执行前会自动把 .237 当前主库 gs_dump 到 /home/omm。
#
set -euo pipefail

GAUSSHOME=/opt/software/openGauss
DATA="$GAUSSHOME/data/single_node"
LOCAL_IP=192.168.0.237
REMOTE_IP=192.168.0.197
SSH_KEY=/root/.ssh/standby_key
LOG_FILE=/opt/book-app/ha-demo/failover.log
RUNNING_FILE=/opt/book-app/ha-demo/running

[ "$(id -u)" -eq 0 ] || { echo "请用 root 执行" >&2; exit 1; }

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

local_query() {
  su - omm -c "export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gs_ctl query -D $DATA" 2>&1 || true
}

remote_query() {
  ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=no "root@$REMOTE_IP" \
    "su - omm -c 'export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gs_ctl query -D $DATA'" 2>&1 || true
}

parse_field() {
  local key="$1"
  awk -F: -v k="$key" '
    {
      name=$1
      gsub(/^[ \t]+|[ \t]+$/, "", name)
      if (name == k) {
        value=$2
        gsub(/^[ \t]+|[ \t]+$/, "", value)
        print value
        exit
      }
    }'
}

local_role() { local_query | parse_field local_role; }
remote_role() { remote_query | parse_field local_role; }
remote_sync() { remote_query | parse_field sync_percent; }

wait_local_role() {
  local want="$1"
  local i
  for i in $(seq 1 45); do
    [ "$(local_role)" = "$want" ] && return 0
    sleep 2
  done
  return 1
}

wait_remote_role() {
  local want="$1"
  local i
  for i in $(seq 1 45); do
    [ "$(remote_role)" = "$want" ] && return 0
    sleep 2
  done
  return 1
}

echo "===== 当前状态 ====="
echo "local_role=$(local_role)"
echo "remote_role=$(remote_role)"

if [ "$(local_role)" = "Standby" ] && [ "$(remote_role)" = "Primary" ]; then
  echo "已经是初始主备状态，无需初始化。"
  /opt/book-app/bin/ha-demo.sh status 2>/dev/null || true
  exit 0
fi

if [ "$(local_role)" != "Primary" ]; then
  echo "当前 .237 不是 Primary，无法按 failover 后流程初始化，请手工检查。" >&2
  exit 2
fi

if [ -n "$(remote_role)" ]; then
  echo "当前 .197 仍有数据库角色（$(remote_role)），不是 Stopped；为避免双主/误清空，停止初始化。" >&2
  exit 6
fi

STAMP=$(date +%Y%m%d-%H%M%S)
DUMP="/home/omm/pre-init-$STAMP.sql"
echo "===== 1. 备份当前 .237 主库 ====="
su - omm -c "export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gs_dump -p 5432 -F p -f $DUMP digital_book"
ls -lh "$DUMP"

echo "===== 2. 停止 .237 当前主库 ====="
su - omm -c "export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gs_ctl stop -D $DATA -m fast"

echo "===== 3. 启动 .197 旧主库 ====="
cat >/tmp/ha-init-remote-start.sh <<'EOF'
#!/bin/bash
set -e
su - omm -c 'export GAUSSHOME=/opt/software/openGauss; export LD_LIBRARY_PATH=$GAUSSHOME/lib:$LD_LIBRARY_PATH; export PATH=$GAUSSHOME/bin:$PATH; gs_ctl start -D $GAUSSHOME/data/single_node'
EOF
chmod 755 /tmp/ha-init-remote-start.sh
scp -q -i "$SSH_KEY" -o StrictHostKeyChecking=no /tmp/ha-init-remote-start.sh "root@$REMOTE_IP:/tmp/ha-init-remote-start.sh"
ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no "root@$REMOTE_IP" 'bash /tmp/ha-init-remote-start.sh'
if ! wait_remote_role Primary; then
  echo ".197 未能启动为 Primary" >&2
  exit 3
fi
echo ".197 = Primary"

echo "===== 4. 清空 .237 并从 .197 basebackup ====="
find "$DATA" -mindepth 1 -delete
cat >/tmp/ha-init-basebackup.sh <<'EOF'
#!/bin/bash
set -euo pipefail
export GAUSSHOME=/opt/software/openGauss
export LD_LIBRARY_PATH="$GAUSSHOME/lib:${LD_LIBRARY_PATH:-}"
export PATH="$GAUSSHOME/bin:$PATH"
DATA="$GAUSSHOME/data/single_node"
IFS=: read -r _ _ _ _ REPL_PWD < /home/omm/.pgpass
[ -n "$REPL_PWD" ] || { echo "缺少 repl_user 密码"; exit 1; }
gs_basebackup -D "$DATA" -h 192.168.0.197 -p 5432 -U repl_user -W "$REPL_PWD"
EOF
chown omm:dbgrp /tmp/ha-init-basebackup.sh
chmod 755 /tmp/ha-init-basebackup.sh
su - omm -c /tmp/ha-init-basebackup.sh

echo "===== 5. 配置 .237 为 standby 并启动 ====="
cat >/tmp/ha-init-standby.sh <<'EOF'
#!/bin/bash
set -euo pipefail
export GAUSSHOME=/opt/software/openGauss
export LD_LIBRARY_PATH="$GAUSSHOME/lib:${LD_LIBRARY_PATH:-}"
export PATH="$GAUSSHOME/bin:$PATH"
DATA="$GAUSSHOME/data/single_node"
gs_guc set -D "$DATA" -c "listen_addresses='localhost,192.168.0.237'"
gs_guc set -D "$DATA" -c "replconninfo1='localhost=192.168.0.237 localport=5433 localheartbeatport=5434 localservice=5432 remotehost=127.0.0.1 remoteport=15433 remoteheartbeatport=15434 remoteservice=15432'"
gs_ctl start -D "$DATA" -M standby
EOF
chown omm:dbgrp /tmp/ha-init-standby.sh
chmod 755 /tmp/ha-init-standby.sh
su - omm -c /tmp/ha-init-standby.sh

echo "===== 6. 等待复制恢复 ====="
if ! wait_local_role Standby; then
  echo ".237 未能恢复为 Standby" >&2
  exit 4
fi
for i in $(seq 1 30); do
  [ "$(remote_sync)" = "100%" ] && break
  sleep 2
done
if [ "$(remote_sync)" != "100%" ]; then
  echo "复制未到 100%，当前：$(remote_sync)" >&2
  exit 5
fi

echo "===== 7. 清理演练日志 ====="
: >"$LOG_FILE"
rm -f "$RUNNING_FILE"
chown bookapp:bookapp "$LOG_FILE" 2>/dev/null || true

echo "===== 8. 最终状态 ====="
/opt/book-app/bin/ha-demo.sh status
curl -s -o /dev/null -w 'site=%{http_code}\n' http://127.0.0.1/ || true
echo "初始化完成：.197 Primary / .237 Standby / sync 100%"
