#!/usr/bin/env bash
#
# 02-init-db.sh
# 作用：创建 book_app 账号、digital_book 数据库，导入表结构和演示数据，并授权
# 前置：01-install-opengauss.sh 已执行，openGauss 正常监听 127.0.0.1:5432
# 用法：root 登录 ECS 后执行
#   bash /root/02-init-db.sh
#
set -Eeuo pipefail

log()  { echo -e "\n===== $* ====="; }
fail() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "请用 root 执行"

APP_PWD_FILE=/root/.gauss_app_pwd
if [ ! -s "$APP_PWD_FILE" ]; then
  echo "密码要求：至少 8 位，包含大小写字母、数字、特殊字符中的三类；不要包含单引号。"
  read -rsp "设置 book_app 数据库密码: " APP_PWD
  echo
  [ -n "$APP_PWD" ] || fail "book_app 密码为空"
  printf '%s' "$APP_PWD" > "$APP_PWD_FILE"
  chmod 600 "$APP_PWD_FILE"
fi
APP_PWD=$(tr -d '\r\n' < "$APP_PWD_FILE")
[ -n "$APP_PWD" ] || fail "book_app 密码为空"
APP_PWD_SQL=${APP_PWD//\'/\'\'}

GAUSSHOME=/opt/software/openGauss
export GAUSSHOME
export PATH="$GAUSSHOME/bin:$PATH"
# 注意：不要在这里导出 LD_LIBRARY_PATH。openGauss 自带的 libcurl 较旧，
# 会导致系统 curl 报 undefined symbol: curl_easy_header；gsql 调用处再单独设置。

BASE=https://raw.githubusercontent.com/LongLongMorty/Book-java/main
SQL_DIR=/opt/book-app/sql
mkdir -p "$SQL_DIR"

log "1. 下载建表与演示数据 SQL"
env -u LD_LIBRARY_PATH curl -fsSL "$BASE/book-java/book-gauss-init.sql" -o "$SQL_DIR/book-gauss-init.sql"
env -u LD_LIBRARY_PATH curl -fsSL "$BASE/book-java/book-gauss-data.sql" -o "$SQL_DIR/book-gauss-data.sql"
chown -R omm:dbgrp "$SQL_DIR" 2>/dev/null || true
ls -l "$SQL_DIR"

log "2. 创建 book_app 用户和 digital_book 数据库"
cat >/tmp/init-db.sql <<SQL
CREATE USER book_app WITH PASSWORD '${APP_PWD_SQL}';
CREATE DATABASE digital_book WITH ENCODING='UTF8' DBCOMPATIBILITY='PG' OWNER book_app;
SQL
chmod 600 /tmp/init-db.sql
chown omm:dbgrp /tmp/init-db.sql

# 已存在时 CREATE 会报错；这里忽略，再用下面的查询确认对象确实存在
su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d postgres -p 5432 -f /tmp/init-db.sql" || true

printf "SELECT count(*) FROM pg_roles WHERE rolname='book_app';\n" >/tmp/check_user.sql
printf "SELECT count(*) FROM pg_database WHERE datname='digital_book';\n" >/tmp/check_db.sql
chown omm:dbgrp /tmp/check_user.sql /tmp/check_db.sql

USER_OK=$(su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d postgres -p 5432 -tA -f /tmp/check_user.sql" 2>/dev/null | grep -E '^[[:space:]]*[0-9]+[[:space:]]*$' | head -1 | tr -d '[:space:]')
DB_OK=$(su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d postgres -p 5432 -tA -f /tmp/check_db.sql" 2>/dev/null | grep -E '^[[:space:]]*[0-9]+[[:space:]]*$' | head -1 | tr -d '[:space:]')
[ "$USER_OK" = "1" ] || fail "book_app 用户创建失败"
[ "$DB_OK" = "1" ] || fail "digital_book 数据库创建失败"

log "3. 导入表结构"
su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d digital_book -p 5432 -v ON_ERROR_STOP=1 -f '$SQL_DIR/book-gauss-init.sql'"

log "4. 导入演示数据（book 表为空时才导入）"
printf "SELECT count(*) FROM digital_book.book;\n" >/tmp/check_book.sql
chown omm:dbgrp /tmp/check_book.sql
BOOK_COUNT=$(su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d digital_book -p 5432 -tA -f /tmp/check_book.sql" 2>/dev/null | grep -E '^[[:space:]]*[0-9]+[[:space:]]*$' | head -1 | tr -d '[:space:]')
if [ "${BOOK_COUNT:-0}" = "0" ]; then
  su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d digital_book -p 5432 -v ON_ERROR_STOP=1 -f '$SQL_DIR/book-gauss-data.sql'"
else
  echo "book 表已有 ${BOOK_COUNT} 行，跳过数据导入"
fi

log "5. 授权给 book_app"
cat >/tmp/grant.sql <<'SQL'
GRANT CONNECT ON DATABASE digital_book TO book_app;
GRANT USAGE ON SCHEMA digital_book TO book_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA digital_book TO book_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA digital_book TO book_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA digital_book GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO book_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA digital_book GRANT USAGE, SELECT ON SEQUENCES TO book_app;
SQL
chmod 600 /tmp/grant.sql
chown omm:dbgrp /tmp/grant.sql
su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d digital_book -p 5432 -v ON_ERROR_STOP=1 -f /tmp/grant.sql"

log "5.1 把业务对象所有权转给 book_app"
env -u LD_LIBRARY_PATH curl -fsSL "$BASE/deploy/ecs/transfer-owner.sql" -o /tmp/transfer-owner.sql
chown omm:dbgrp /tmp/transfer-owner.sql
su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d digital_book -p 5432 -v ON_ERROR_STOP=1 -f /tmp/transfer-owner.sql"

log "6. 数据量核对"
cat >/tmp/counts.sql <<'SQL'
SELECT 'book' AS t, count(*) FROM digital_book.book
UNION ALL SELECT 'book_detail', count(*) FROM digital_book.book_detail
UNION ALL SELECT 'u_user', count(*) FROM digital_book.u_user
UNION ALL SELECT 'user_role', count(*) FROM digital_book.user_role
UNION ALL SELECT 'role_privilege', count(*) FROM digital_book.role_privilege
UNION ALL SELECT 'borrow_info', count(*) FROM digital_book.borrow_info
UNION ALL SELECT 'user_log', count(*) FROM digital_book.user_log
ORDER BY t;
SQL
chown omm:dbgrp /tmp/counts.sql
su - omm -c "export GAUSSHOME='$GAUSSHOME'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d digital_book -p 5432 -f /tmp/counts.sql"

rm -f /tmp/init-db.sql /tmp/check_user.sql /tmp/check_db.sql /tmp/check_book.sql /tmp/grant.sql /tmp/counts.sql /tmp/transfer-owner.sql
chmod 600 "$APP_PWD_FILE" 2>/dev/null || true

log "完成"
echo "digital_book 已初始化。下一步：运行 03-install-app.sh 部署后端和 Nginx。"
