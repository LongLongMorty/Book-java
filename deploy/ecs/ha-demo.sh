#!/bin/bash
#
# ha-demo.sh
# 网站内 openGauss 主备切换演练的服务器侧脚本。
#
# 仅允许通过 sudo 以 root 执行：
#   ha-demo.sh status
#   ha-demo.sh preflight
#   ha-demo.sh failover
#
# 约定：
#   - 本脚本固定运行在应用服务器 192.168.0.237；
#   - 初始主库为 192.168.0.197，初始备库为本机；
#   - 不接受外部参数，避免被 Web 接口拼接命令；
#   - failover 不重启 book-backend，不改 /etc/book-app.env。
#
set -euo pipefail

GAUSSHOME=/opt/software/openGauss
DATA="$GAUSSHOME/data/single_node"
LOCAL_IP=192.168.0.237
REMOTE_IP=192.168.0.197
SSH_KEY=/root/.ssh/standby_key
LOG_DIR=/opt/book-app/ha-demo
LOG_FILE="$LOG_DIR/failover.log"
RUNNING_FILE="$LOG_DIR/running"
LOCK_FILE=/var/lock/ha-demo.lock
APP_ENV=/etc/book-app.env

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "ha-demo.sh must run as root (use sudo)" >&2
    exit 1
  fi
}

log() {
  local line
  line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  printf '%s\n' "$line"
  if [ -d "$LOG_DIR" ]; then
    printf '%s\n' "$line" >>"$LOG_FILE"
  fi
}

local_query() {
  su - omm -c "export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gs_ctl query -D $DATA" 2>&1
}

remote_query() {
  ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=no "root@$REMOTE_IP" \
    "echo __SSH_OK__; su - omm -c 'export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gs_ctl query -D $DATA'" 2>&1
}

parse_field() {
  local text="$1"
  local key="$2"
  printf '%s\n' "$text" | awk -F: -v k="$key" '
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

collect_status() {
  local lout rout

  lout=$(local_query || true)
  L_ROLE=$(parse_field "$lout" local_role)
  L_DB=$(parse_field "$lout" db_state)
  [ -n "$L_ROLE" ] || L_ROLE=Stopped
  [ -n "$L_DB" ] || L_DB=Unknown

  rout=$(remote_query || true)
  R_REACHABLE=0
  if [[ "$rout" == *"__SSH_OK__"* ]]; then
    R_REACHABLE=1
    rout=${rout#*__SSH_OK__}
  fi

  R_ROLE=$(parse_field "$rout" local_role)
  R_DB=$(parse_field "$rout" db_state)
  if [ "$R_REACHABLE" = "1" ]; then
    [ -n "$R_ROLE" ] || R_ROLE=Stopped
    [ -n "$R_DB" ] || R_DB=Stopped
  else
    R_ROLE=Unreachable
    R_DB=Unknown
  fi

  SYNC_PERCENT=""
  SYNC_STATE=""
  PEER_STATE=""
  if [ "$R_ROLE" = "Primary" ]; then
    SYNC_PERCENT=$(parse_field "$rout" sync_percent)
    SYNC_STATE=$(parse_field "$rout" sync_state)
    PEER_STATE=$(parse_field "$rout" peer_state)
  elif [ "$L_ROLE" = "Primary" ]; then
    SYNC_PERCENT=$(parse_field "$lout" sync_percent)
    SYNC_STATE=$(parse_field "$lout" sync_state)
    PEER_STATE=$(parse_field "$lout" peer_state)
  fi

  if [ "$L_ROLE" = "Standby" ] && [ "$R_ROLE" = "Primary" ] \
      && [ "$L_DB" = "Normal" ] && [ "$R_DB" = "Normal" ]; then
    MODE=normal
  elif [ "$L_ROLE" = "Primary" ] && { [ "$R_ROLE" = "Stopped" ] || [ "$R_ROLE" = "Unreachable" ]; }; then
    MODE=post-failover
  else
    MODE=unknown
  fi

  CAN_FAILOVER=0
  if [ "$MODE" = "normal" ] && [ "$SYNC_PERCENT" = "100%" ] && [ "$PEER_STATE" = "Normal" ]; then
    CAN_FAILOVER=1
  fi
  TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
}

print_status() {
  cat <<EOF
LOCAL_HOST=$LOCAL_IP
REMOTE_HOST=$REMOTE_IP
LOCAL_ROLE=$L_ROLE
LOCAL_DB_STATE=$L_DB
REMOTE_ROLE=$R_ROLE
REMOTE_DB_STATE=$R_DB
REMOTE_REACHABLE=$R_REACHABLE
SYNC_PERCENT=${SYNC_PERCENT:-}
SYNC_STATE=${SYNC_STATE:-}
PEER_STATE=${PEER_STATE:-}
INITIAL_PRIMARY=$REMOTE_IP
INITIAL_STANDBY=$LOCAL_IP
MODE=$MODE
CAN_FAILOVER=$CAN_FAILOVER
RUNNING=$([ -f "$RUNNING_FILE" ] && echo 1 || echo 0)
TIMESTAMP=$TIMESTAMP
EOF
}

do_status() {
  collect_status
  print_status
}

do_preflight() {
  collect_status
  print_status
  if [ "$MODE" != "normal" ]; then
    echo "PREFLIGHT_FAIL mode=$MODE"
    return 3
  fi
  if [ "$SYNC_PERCENT" != "100%" ]; then
    echo "PREFLIGHT_FAIL sync_percent=$SYNC_PERCENT"
    return 4
  fi
  if [ "$PEER_STATE" != "Normal" ]; then
    echo "PREFLIGHT_FAIL peer_state=$PEER_STATE"
    return 5
  fi
  echo "PREFLIGHT_OK"
}

RESULT_WRITTEN=0

fail() {
  log "RESULT=FAILED $*"
  RESULT_WRITTEN=1
  exit 1
}

on_exit() {
  local rc=$?
  rm -f "$RUNNING_FILE"
  if [ "$RESULT_WRITTEN" -eq 0 ]; then
    if [ "$rc" -eq 0 ]; then
      log "RESULT=SUCCESS"
    else
      log "RESULT=FAILED rc=$rc"
    fi
  fi
}

run_remote_gs_ctl() {
  ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=no "root@$REMOTE_IP" \
    "su - omm -c 'export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; $*'" 2>&1
}

do_failover() {
  require_root
  mkdir -p "$LOG_DIR"
  touch "$LOG_FILE"
  chown bookapp:bookapp "$LOG_DIR" "$LOG_FILE" 2>/dev/null || true
  chmod 750 "$LOG_DIR"
  chmod 640 "$LOG_FILE"

  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    echo "HA failover already running" >&2
    exit 2
  fi

  : >"$LOG_FILE"
  date '+%Y-%m-%d %H:%M:%S' >"$RUNNING_FILE"
  chown bookapp:bookapp "$RUNNING_FILE" 2>/dev/null || true
  trap on_exit EXIT
  log "===== HA failover start ====="

  collect_status
  print_status | while IFS= read -r line; do log "$line"; done

  if [ "$MODE" != "normal" ]; then
    fail "mode=$MODE, expected normal"
  fi
  if [ "$SYNC_PERCENT" != "100%" ]; then
    fail "sync_percent=$SYNC_PERCENT, expected 100%"
  fi

  log "STEP 1/4: stop primary database on $REMOTE_IP"
  local stop_out stop_rc
  set +e
  stop_out=$(run_remote_gs_ctl "gs_ctl stop -D $DATA -m fast")
  stop_rc=$?
  set -e
  printf '%s\n' "$stop_out" | while IFS= read -r line; do log "  $line"; done
  if [ "$stop_rc" -ne 0 ]; then
    fail "gs_ctl stop on $REMOTE_IP returned $stop_rc"
  fi

  local i
  for i in $(seq 1 30); do
    collect_status
    [ "$R_ROLE" = "Stopped" ] && break
    sleep 1
  done
  if [ "$R_ROLE" != "Stopped" ]; then
    fail "remote database did not stop, role=$R_ROLE"
  fi
  log "remote database is stopped"

  log "STEP 2/4: promote local standby with gs_ctl failover"
  local fo_out fo_rc
  set +e
  fo_out=$(su - omm -c "export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gs_ctl failover -D $DATA" 2>&1)
  fo_rc=$?
  set -e
  printf '%s\n' "$fo_out" | while IFS= read -r line; do log "  $line"; done
  if [ "$fo_rc" -ne 0 ]; then
    fail "gs_ctl failover returned $fo_rc"
  fi

  for i in $(seq 1 60); do
    collect_status
    [ "$L_ROLE" = "Primary" ] && break
    sleep 1
  done
  if [ "$L_ROLE" != "Primary" ]; then
    fail "local database did not become primary, role=$L_ROLE"
  fi
  if [ "$L_DB" != "Normal" ]; then
    fail "local database state is $L_DB"
  fi
  log "local database is Primary / Normal"

  log "STEP 3/4: read/write probe as book_app (transaction rollback)"
  local app_pwd probe_sql probe_out probe_rc isbn
  app_pwd=$(sed -n 's/^BOOK_DB_PASSWORD=//p' "$APP_ENV" | tr -d '"' | head -1)
  if [ -z "$app_pwd" ]; then
    fail "BOOK_DB_PASSWORD not found in $APP_ENV"
  fi
  isbn="HA-DEMO-$(date +%s)"
  probe_sql="/tmp/ha-demo-probe-$$.sql"
  cat >"$probe_sql" <<SQL
BEGIN;
INSERT INTO digital_book.book(book_name, book_author, isbn, stock)
VALUES ('ha-demo-probe', 'ha-demo', '$isbn', 1);
SELECT count(*) FROM digital_book.book WHERE isbn = '$isbn';
ROLLBACK;
SQL
  set +e
  probe_out=$(su - omm -c "export GAUSSHOME=$GAUSSHOME; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gsql -h 127.0.0.1 -p 5432 -U book_app -W '$app_pwd' -d digital_book -v ON_ERROR_STOP=1 -f '$probe_sql'" 2>&1)
  probe_rc=$?
  set -e
  rm -f "$probe_sql"
  printf '%s\n' "$probe_out" | while IFS= read -r line; do log "  $line"; done
  if [ "$probe_rc" -ne 0 ]; then
    fail "read/write probe returned $probe_rc"
  fi
  log "READ_WRITE_OK"

  log "STEP 4/4: final status"
  rm -f "$RUNNING_FILE"
  collect_status
  print_status | while IFS= read -r line; do log "$line"; done
  log "===== HA failover done ====="
}

case "${1:-}" in
  status)
    require_root
    do_status
    ;;
  preflight)
    require_root
    do_preflight
    ;;
  failover)
    do_failover
    ;;
  *)
    echo "usage: $0 {status|preflight|failover}" >&2
    exit 1
    ;;
esac
