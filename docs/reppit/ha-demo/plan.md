# 网站内高可用演练 — 实施计划

> 阶段：Plan（等待确认后执行）
> 方案：B（真实一键 failover）
> 已确认：不做页面上的“一键重置”；重置先保留为服务器脚本/手工操作。

## 目标与验收

点击“系统管理 → 高可用演练”中的按钮后：

1. `.197` 的 gaussdb 被真实停止；
2. `.237` 的备库执行 `gs_ctl failover`，变为 Primary；
3. 网站不换 IP、`book-backend` 不重启，管理员会话不丢失；
4. 页面实时显示两台节点的角色/状态和命令日志；
5. 切换后通过 `book_app` 做一次事务内写入 + 回滚，证明新主库可读写；
6. 全流程证据写入 `docs/ECS高斯部署计划.md`。

### 不在本次范围

- 自动故障切换（CM/DCF/Keepalived/ELB/VIP）；
- 页面上的“一键重置/重建备库”；
- 整台 ECS 宕机时网站不中断（需要应用层双机 + ELB）。

---

## 阶段 0：安全备份与基线

### 0.1 备份 `.237` 当前配置和产物

在 `.237` 执行：

```bash
STAMP=$(date +%Y%m%d-%H%M%S)
mkdir -p /root/ha-demo-backup-$STAMP
cp -a /etc/book-app.env /root/ha-demo-backup-$STAMP/book-app.env
cp -a /opt/book-app/digital-book-service.war /root/ha-demo-backup-$STAMP/
cp -a /opt/software/openGauss/data/single_node/postgresql.conf /root/ha-demo-backup-$STAMP/
cp -a /opt/software/openGauss/data/single_node/pg_hba.conf /root/ha-demo-backup-$STAMP/
tar -czf /root/ha-demo-backup-$STAMP/book-web.tar.gz -C /opt/book-web .
ls -lh /root/ha-demo-backup-$STAMP
```

验证：

```bash
grep '^BOOK_DB_URL=' /etc/book-app.env
systemctl is-active book-backend nginx
```

期望：后端/ Nginx 均为 `active`，URL 仍指向 `.197`。

### 0.2 在 `.197` 做一次安全备份

在 `.197` 执行：

```bash
STAMP=$(date +%Y%m%d-%H%M%S)
su - omm -c "export GAUSSHOME=/opt/software/openGauss; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gs_dump -d digital_book -p 5432 -F p -f /home/omm/pre-ha-demo-$STAMP.sql"
ls -lh /home/omm/pre-ha-demo-$STAMP.sql
```

验证数据基线：

```bash
su - omm -c "export GAUSSHOME=/opt/software/openGauss; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gsql -d digital_book -p 5432 -tAc 'select count(*) from digital_book.book'"
```

期望：`26`（当前馆藏）。记录实际值到本文件末尾的“执行记录”。

### 0.3 记录当前角色

```bash
# .197
su - omm -c "... gs_ctl query -D \$GAUSSHOME/data/single_node"
# .237
su - omm -c "... gs_ctl query -D \$GAUSSHOME/data/single_node"
```

期望：`.197 = Primary / Normal`；`.237` 报 PID 文件不存在（已停止）。

### 0.4 回滚点

- 配置回滚：`/root/ha-demo-backup-*/book-app.env`；
- 应用回滚：备份的 WAR 和 `book-web.tar.gz`；
- 数据回滚：`.197` 的 `pre-ha-demo-*.sql`（尽量不用）。

---

## 阶段 1：把 `.237` 重建为 `.197` 的备库

> 破坏性步骤：会清空 `.237` 的旧数据目录。最新数据在 `.197`，阶段 0 已做安全备份。

### 1.1 在 `.237` 建反向 SSH 隧道

新增 `/etc/systemd/system/gauss-tunnel-197.service`：

```ini
[Unit]
Description=SSH tunnel .237 -> .197 for openGauss replication
After=network.target

[Service]
User=root
ExecStart=/usr/bin/ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=no -i /root/.ssh/standby_key -L 15432:127.0.0.1:5432 -L 15433:127.0.0.1:5433 -L 15434:127.0.0.1:5434 root@192.168.0.197
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

启用：

```bash
systemctl daemon-reload
systemctl enable --now gauss-tunnel-197
sleep 2
ss -lntp | grep -E ':(15432|15433|15434)\s'
```

验证：三个端口均为 `LISTEN`。

### 1.2 清空 `.237` 旧数据目录

确认本地 gaussdb 已停止：

```bash
ss -lntp | grep -E ':(5432|5433|5434)\s' || echo "no gauss ports"
ls -l /opt/software/openGauss/data/single_node/postmaster.pid 2>/dev/null || echo "no pid"
```

清空：

```bash
find /opt/software/openGauss/data/single_node -mindepth 1 -delete
ls -la /opt/software/openGauss/data/single_node
```

期望：目录为空，属主仍为 `omm:dbgrp`。

### 1.3 从 `.197` 做 basebackup

在 `.237` 执行：

```bash
su - omm -c 'export GAUSSHOME=/opt/software/openGauss; export LD_LIBRARY_PATH=$GAUSSHOME/lib:$LD_LIBRARY_PATH; export PATH=$GAUSSHOME/bin:$PATH; gs_basebackup -D $GAUSSHOME/data/single_node -h 192.168.0.197 -p 5432 -U repl_user'
```

说明：`.197` 的 `pg_hba.conf` 已有 `host replication repl_user 192.168.0.237/32 trust`，正常不会提示密码。若被要求输入密码，使用 `密码.md` 中的 `repl_user` 密码，不要写入仓库。

验证：

```bash
ls -l /opt/software/openGauss/data/single_node/postgresql.conf
du -sh /opt/software/openGauss/data/single_node
```

期望：目录约 1G，包含 `postgresql.conf`、`pg_hba.conf`。

### 1.4 配置 `.237` 为 standby

```bash
su - omm -c '
export GAUSSHOME=/opt/software/openGauss
export LD_LIBRARY_PATH=$GAUSSHOME/lib:$LD_LIBRARY_PATH
export PATH=$GAUSSHOME/bin:$PATH
DATA=$GAUSSHOME/data/single_node
gs_guc set -D "$DATA" -c "listen_addresses='"'"'localhost,192.168.0.237'"'"'"
gs_guc set -D "$DATA" -c "replconninfo1='"'"'localhost=192.168.0.237 localport=5433 localheartbeatport=5434 localservice=5432 remotehost=127.0.0.1 remoteport=15433 remoteheartbeatport=15434 remoteservice=15432'"'"'"
'
```

检查 `pg_hba.conf` 至少包含（从 `.197` 克隆后通常已有）：

```text
local   all             all                                     trust
host    all             all             127.0.0.1/32            trust
host    replication     omm             127.0.0.1/32            trust
host    all             all             192.168.0.0/24          sha256
```

若缺少 `host replication omm 127.0.0.1/32 trust`，追加后 `gs_ctl reload`。

### 1.5 启动 standby 并验证复制

```bash
su - omm -c '
export GAUSSHOME=/opt/software/openGauss
export LD_LIBRARY_PATH=$GAUSSHOME/lib:$LD_LIBRARY_PATH
export PATH=$GAUSSHOME/bin:$PATH
gs_ctl start -D $GAUSSHOME/data/single_node -M standby
sleep 5
gs_ctl query -D $GAUSSHOME/data/single_node
'
```

期望 `.237`：

```text
local_role : Standby
db_state   : Normal
```

在 `.197` 验证：

```bash
su - omm -c '... gs_ctl query ...'
```

期望：

```text
local_role : Primary
Senders info:
  peer_role   : Standby
  peer_state  : Normal
  state       : Streaming
  sync_percent: 100%
```

如果 `Disconnected`：
1. 检查 `.237` 的 `gauss-tunnel-197` 是否 active；
2. 检查 `.197` 的 `gauss-tunnel` 是否 active；
3. 检查两边 `replconninfo1` 是否分别指向 `127.0.0.1:15433`；
4. 查看 `.237` 和 `.197` 的 `pg_log` 最新日志。

### 1.6 验证备库只读连接与多主机驱动

备库读测试：

```bash
APP_PWD=$(grep '^BOOK_DB_PASSWORD=' /etc/book-app.env | cut -d= -f2- | tr -d '"')
su - omm -c "export GAUSSHOME=/opt/software/openGauss; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; export PATH=\$GAUSSHOME/bin:\$PATH; gsql -h 192.168.0.237 -p 5432 -U book_app -W '$APP_PWD' -d digital_book -tAc 'select pg_is_in_recovery()'"
```

期望：`t`。

多主机驱动测试（复用阶段 0 的 `/tmp/pgtest`，不存在则从 WAR 解压 DWS jar）：

```bash
# 备库排在前面，targetServerType=master 应跳过备库，连到 .197 主库
java -cp /tmp/pgtest/dws.jar /tmp/pgtest/PgTest.java \
  'jdbc:postgresql://192.168.0.237:5432,192.168.0.197:5432/digital_book?currentSchema=digital_book&targetServerType=master&connectTimeout=3&socketTimeout=5' \
  book_app "$APP_PWD"
```

期望：`CONNECTED ... recovery=false`。

### 1.7 切换后端到多主机 URL（仅此一次重启）

```bash
cp -a /etc/book-app.env /etc/book-app.env.bak-multihost
python3 - <<'PY'
from pathlib import Path
p = Path('/etc/book-app.env')
lines = p.read_text().splitlines()
url = ('jdbc:postgresql://192.168.0.197:5432,192.168.0.237:5432/digital_book'
       '?currentSchema=digital_book&targetServerType=master&connectTimeout=3')
out = []
for line in lines:
    if line.startswith('BOOK_DB_URL='):
        line = 'BOOK_DB_URL=' + url
    out.append(line)
p.write_text('\n'.join(out) + '\n')
PY
grep '^BOOK_DB_URL=' /etc/book-app.env
systemctl restart book-backend
```

等待后端：

```bash
for i in $(seq 1 30); do
  CODE=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8088/book/user/login/check || true)
  [ "$CODE" = "200" ] && break
  sleep 2
done
echo "backend=$CODE"
```

验证网站与数据：

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://113.44.241.34/
# 用 admin 登录后：
curl -s -b cookies.txt http://113.44.241.34/dashboard/overview
```

期望：首页 200、登录 200、`bookTotal=26`。

### 1.8 阶段 1 回滚

若多主机 URL 导致后端异常：

```bash
cp -a /etc/book-app.env.bak-multihost /etc/book-app.env
systemctl restart book-backend
```

`.197` 仍是主库，网站恢复原状；`.237` standby 可停止：

```bash
su - omm -c '... gs_ctl stop -D $GAUSSHOME/data/single_node -m fast'
```

---

## 阶段 2：服务器侧 HA 脚本与 sudo 权限

### 2.1 新增 `deploy/ecs/ha-demo.sh`

文件：`deploy/ecs/ha-demo.sh`

职责：

```text
ha-demo.sh status     输出 KEY=VALUE 状态（不写业务表）
ha-demo.sh preflight  校验本地 Standby / 远端 Primary / sync_percent=100%
ha-demo.sh failover   预检 -> 停远端 -> 本地 gs_ctl failover -> 验证读写 -> 写日志
```

关键约束：

- `set -euo pipefail`；
- 启动时检查 `id -u`，非 root 直接退出；
- `flock -n /var/lock/ha-demo.lock` 防止并发；
- 只允许固定 IP/固定数据目录，不接受外部参数；
- 日志：`/opt/book-app/ha-demo/failover.log`，目录属主 `bookapp`；
- 结果行：`RESULT=SUCCESS` / `RESULT=FAILED`；
- 读写验证使用事务内 `INSERT` + `ROLLBACK`，不留下测试数据；
- 不重启 `book-backend`、不改 `/etc/book-app.env`。

`status` 输出示例：

```text
LOCAL_HOST=192.168.0.237
LOCAL_ROLE=Standby
LOCAL_DB_STATE=Normal
REMOTE_HOST=192.168.0.197
REMOTE_ROLE=Primary
REMOTE_DB_STATE=Normal
REMOTE_REACHABLE=1
SYNC_PERCENT=100%
SYNC_STATE=Async
PEER_STATE=Normal
PRIMARY_HOST=192.168.0.197
STANDBY_HOST=192.168.0.237
MODE=normal
TIMESTAMP=2026-11-29 19:30:00
```

### 2.2 新增 `deploy/ecs/04-install-ha-demo.sh`

文件：`deploy/ecs/04-install-ha-demo.sh`

职责：

- 安装 `ha-demo.sh` 到 `/opt/book-app/bin/ha-demo.sh`；
- `root:root`、`700`（`bookapp` 不能读/改，只能通过 sudo 以 root 执行）；
- 创建 `/opt/book-app/ha-demo`，`bookapp:bookapp`、`750`；
- 写 `/etc/sudoers.d/bookapp-ha-demo`：

```text
Defaults:bookapp !requiretty
Cmnd_Alias BOOK_HA_DEMO = /opt/book-app/bin/ha-demo.sh status, /opt/book-app/bin/ha-demo.sh preflight, /opt/book-app/bin/ha-demo.sh failover
bookapp ALL=(root) NOPASSWD: BOOK_HA_DEMO
```

- `visudo -cf /etc/sudoers.d/bookapp-ha-demo`；
- 用 `bookapp` 身份测试 `status`。

验证：

```bash
su -s /bin/bash - bookapp -c 'sudo -n /opt/book-app/bin/ha-demo.sh status'
```

期望：输出 `LOCAL_ROLE=Standby`、`REMOTE_ROLE=Primary`、`SYNC_PERCENT=100%`。

只测试预检，不触发切换：

```bash
su -s /bin/bash - bookapp -c 'sudo -n /opt/book-app/bin/ha-demo.sh preflight'
echo "preflight=$?"
```

期望：`0`。

### 2.3 安全校验

```bash
ls -l /opt/book-app/bin/ha-demo.sh
stat -c '%U:%G %a' /opt/book-app/bin/ha-demo.sh
sudo -l -U bookapp
```

期望：`root:root 700`；`bookapp` 只能通过 sudo 执行这三条固定命令。

---

## 阶段 3：后端接口

### 3.1 新增文件

- `book-java/src/main/java/com/bit/dbs/controller/HaDemoController.java`
- `book-java/src/main/java/com/bit/dbs/service/HaDemoService.java`
- `book-java/src/main/java/com/bit/dbs/service/impl/HaDemoServiceImpl.java`
- `book-java/src/main/java/com/bit/dbs/vo/HaStatusData.java`
- `book-java/src/main/java/com/bit/dbs/vo/HaLogData.java`（可选）

### 3.2 接口

| 方法 | 路径 | 作用 | 权限 |
| --- | --- | --- | --- |
| GET | `/system/ha/status` | 解析脚本 `status` 输出 | PRI_EDIT |
| GET | `/system/ha/log` | 读取最近 N 行日志/结果 | PRI_EDIT |
| POST | `/system/ha/failover` | 异步启动 `failover` | PRI_EDIT + 确认参数 |

请求体：

```json
{"confirm": "FAILOVER"}
```

返回：

```json
{"code":200,"msg":"切换已启动","data":{"started":true}}
```

实现要点：

- 使用 `ProcessBuilder("sudo","-n","/opt/book-app/bin/ha-demo.sh","status")`；
- `status` 超时 10 秒，`failover` 异步启动后立即返回；
- `failover` 前检查 `status` 的 `MODE=normal`，否则拒绝；
- 日志读取限制大小和行数（例如最后 200 行），避免大文件；
- 不访问业务表，确保数据库切换期间接口可用；
- 所有异常转成 `ResultBody.error`，不把密码/路径敏感信息暴露给前端。

### 3.3 配置

在 `application.yml` 增加：

```yaml
book:
  ha-demo:
    enabled: ${BOOK_HA_DEMO_ENABLED:true}
    script: ${BOOK_HA_DEMO_SCRIPT:/opt/book-app/bin/ha-demo.sh}
    log-file: ${BOOK_HA_DEMO_LOG:/opt/book-app/ha-demo/failover.log}
```

可选：在 `application-gauss.yml` 增加 Hikari 超时，缩短切换期间的等待：

```yaml
spring:
  datasource:
    hikari:
      connection-timeout: 5000
      validation-timeout: 2000
```

### 3.4 验证

构建：

```powershell
$env:JAVA_HOME="C:\Program Files\Java\jdk-11.0.12"
& "D:\apache-maven-3.6.3-bin\apache-maven-3.6.3\bin\mvn.cmd" -q -DskipTests package
```

若 `mvn.cmd` 仍异常，使用已验证的 classworlds 方式：

```powershell
$mh="D:\apache-maven-3.6.3-bin\apache-maven-3.6.3"
& "$env:JAVA_HOME\bin\java.exe" -classpath "$mh\boot\plexus-classworlds-2.6.0.jar" `
  "-Dclassworlds.conf=$mh\bin\m2.conf" "-Dmaven.home=$mh" `
  "-Dmaven.multiModuleProjectDirectory=E:\Downloads\图书管理系统\图书管理系统\book-java" `
  org.codehaus.plexus.classworlds.launcher.Launcher -q -DskipTests package
```

部署到 `.237`：

```bash
systemctl stop book-backend
cp /opt/book-app/digital-book-service.war /opt/book-app/digital-book-service.war.bak-before-ha
# 上传新 war 后：
systemctl start book-backend
```

未登录访问：

```bash
curl -s http://127.0.0.1:8088/system/ha/status
```

期望：`code=401` 或 `403`（不能匿名）。

登录后：

```bash
curl -s -b cookies.txt http://127.0.0.1:8088/system/ha/status
```

期望：`code=200`，`data.localRole=Standby`、`data.remoteRole=Primary`。

---

## 阶段 4：前端页面

### 4.1 新增页面

文件：`book-vue/src/views/HaDemo.vue`

页面结构：

- 面包屑：首页 / 系统管理 / 高可用演练；
- 说明条：两节点手工主备，切换由 `gs_ctl failover` 完成；
- 拓扑：
  - 左卡片：`.237` 应用 + 备库；
  - 中间：流复制箭头、`sync_percent`；
  - 右卡片：`.197` 主库；
  - 状态徽标：主库/备库/已停止/未知；
- 操作区：
  - 红色按钮“模拟主库故障”；
  - 二次确认对话框，要求输入 `FAILOVER`；
  - 切换中禁用按钮；
- 时间线：预检 → 停止主库 → 备库升主 → 验证读写；
- 日志终端：黑底等宽字体，自动滚动；
- 成功后横幅：当前主库 `192.168.0.237`，网站未中断。

### 4.2 路由与菜单

文件：`book-vue/src/router/index.js`

在 `/sys` 的 children 中增加：

```js
{
  path: '/ha',
  hidden: true,
  component: (resolve) => require(['@/views/HaDemo'], resolve),
  name: '高可用演练'
}
```

菜单仍由 `Home.vue` 的 `/sys` 分组自动渲染，仅管理员可见。

### 4.3 构建与部署

```powershell
cd E:\Downloads\图书管理系统\图书管理系统\book-vue
$env:NODE_OPTIONS="--openssl-legacy-provider"
npm run build
tar -czf book-web.tar.gz --exclude='*.map' -C dist .
```

上传到 `.237`：

```bash
cp -a /opt/book-web /opt/book-web.bak-ha
rm -rf /opt/book-web/*
tar -xzf /opt/book-web.tar.gz -C /opt/book-web
chown -R nginx:nginx /opt/book-web
nginx -t && systemctl reload nginx
```

验证：

- `curl -s -o /dev/null -w '%{http_code}' http://113.44.241.34/` → 200；
- 浏览器登录后打开 `http://113.44.241.34/#/sys/ha`；
- 页面无控制台报错；
- 状态卡片与 `ha-demo.sh status` 输出一致；
- 按钮在 `SYNC_PERCENT=100%` 时可点击，否则禁用并提示原因。

---

## 阶段 5：真实切换演练与证据

### 5.1 切换前检查

```bash
# .197
gs_ctl query → Primary / Normal
# .237
gs_ctl query → Standby / Normal
# 页面上
SYNC_PERCENT=100%，按钮可点击
```

### 5.2 点击执行

在页面输入 `FAILOVER` 并确认。观察：

1. 日志出现“停止主库”；
2. `.197` 卡片变为“已停止”；
3. 日志出现“执行 gs_ctl failover”；
4. `.237` 卡片变为“主库”；
5. 日志出现 `RESULT=SUCCESS`。

### 5.3 服务端验证

```bash
# .197
ls /opt/software/openGauss/data/single_node/postmaster.pid 2>/dev/null || echo "197 stopped"
# .237
su - omm -c '... gs_ctl query ...'
```

期望：

```text
local_role : Primary
db_state   : Normal
```

### 5.4 网站与读写验证

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://113.44.241.34/
# admin 登录
curl -s -b cookies.txt http://113.44.241.34/dashboard/overview
```

期望：首页 200、登录 200、`bookTotal=26`。

确认后端未重启：

```bash
systemctl show book-backend -p MainPID --value
# 与切换前记录一致
```

脚本已用事务内写入 + 回滚验证新主库可写；日志中应出现：

```text
READ_WRITE_OK
RESULT=SUCCESS
```

### 5.5 记录

把实际命令输出、切换前后角色、`bookTotal`、后端 PID 写入：

- 本文件末尾“执行记录”；
- `docs/ECS高斯部署计划.md` 第 13 节。

---

## 阶段 6：文档与提交

### 6.1 文档

- `docs/ECS高斯部署计划.md`：新增“13. 网站内高可用演练”：
  - 页面入口；
  - 多主机 JDBC 配置；
  - 脚本与 sudoers；
  - 切换步骤；
  - 当前状态与限制。
- `deploy/ecs/README.md`：
  - 安装 `ha-demo.sh`/sudoers；
  - 多主机 URL；
  - 安全注意事项；
  - 手工重置备库的说明（本次不做页面按钮）。
- `README.md`：在部署/HA 章节加链接。

### 6.2 安全检查

```bash
git status --short
git check-ignore -v 密码.md
grep -R "Repl@\|BOOK_DB_PASSWORD=.*[^}]" --include='*.md' --include='*.sh' --include='*.yml' .
```

期望：`密码.md` 被忽略；仓库内不出现明文密码。

### 6.3 提交

```bash
git add deploy/ecs/ha-demo.sh deploy/ecs/04-install-ha-demo.sh \
        book-java/src/main/java/com/bit/dbs/controller/HaDemoController.java \
        book-java/src/main/java/com/bit/dbs/service/HaDemoService.java \
        book-java/src/main/java/com/bit/dbs/service/impl/HaDemoServiceImpl.java \
        book-java/src/main/java/com/bit/dbs/vo/HaStatusData.java \
        book-vue/src/views/HaDemo.vue book-vue/src/router/index.js \
        README.md deploy/ecs/README.md docs/ECS高斯部署计划.md
git commit -m "feat: 增加网站内 openGauss 主备切换演练"
```

---

## 风险与回滚

| 风险 | 处理 |
| --- | --- |
| basebackup 失败 | `.197` 仍是主库；恢复 `/etc/book-app.env` 指向 `.197`，重启后端即可 |
| standby 复制不上 | 检查两条隧道、`replconninfo1`、pg_log；必要时重做 basebackup |
| 多主机 URL 导致后端启动失败 | 恢复 `book-app.env.bak-multihost`，重启后端 |
| failover 后应用连接不上 | 确认 `.237` 已 Primary；重启后端作为兜底（会丢会话） |
| 脚本权限错误 | `visudo -cf`、`sudo -l -U bookapp`、查看 `/var/log/secure` |
| 页面误触 | 二次确认输入 `FAILOVER`；按钮仅在 `MODE=normal` 且同步 100% 时可用 |

---

## 实施偏差

- 页面路由实际为 `/sys/ha`（Vue Router 使用相对子路由 `ha`），不是文档草稿里的 `/ha`。
- 未实现页面“一键重置”；演练后用手工步骤恢复，已实际执行一次。
- 为保证切换瞬间页面仍可轮询，Gauss profile 的 Session 从 Spring Session JDBC 改为 Tomcat 内存 Session。
- 构建时发现官方 pgjdbc 与华为 DWS 驱动同名冲突，已从 `pom.xml` 移除官方 `org.postgresql:postgresql`。

## 执行记录

> 实现阶段逐项填写；未执行前不要勾选。

- [x] 阶段 0 备份完成，book 基线 = 26
  - `.237` 备份：`/root/ha-demo-backup-20261129-194749`（36M）
  - `.197` gs_dump：`/home/omm/pre-ha-demo-20261129-194853.sql`（32K）
  - 切换前后端 PID：`105134`
- [x] 阶段 1 `.237` Standby / `.197` Primary，sync_percent = 100%
  - `.237`：`local_role=Standby`、`db_state=Normal`
  - `.197`：`local_role=Primary`、`peer_role=Standby`、`state=Streaming`、`sync_percent=100%`
  - 隧道：`.237 127.0.0.1:15432/15433/15434 -> .197:5432/5433/5434` active
- [x] 阶段 1 多主机 URL 验证通过，网站 bookTotal = 26
  - 备库排前 + `targetServerType=master`：`CONNECTED ... recovery=false`
  - 仅备库 + `targetServerType=any`：`CONNECTED ... recovery=true`
  - 后端已改为多主机 URL，PID `119736`，公网首页 200、登录 200、仪表盘正常
- [x] 阶段 2 `ha-demo.sh status/preflight` 通过
  - `bookapp` 只被授权 `status/preflight/failover` 三条固定命令
  - `status`：Standby / Primary / `SYNC_PERCENT=100%` / `CAN_FAILOVER=1`
  - `preflight`：`PREFLIGHT_OK`，rc=0
- [x] 阶段 3 后端接口验证通过
  - 未登录 `/system/ha/status` → 401
  - 管理员 → 200，返回 `mode=normal`、`canFailover=true`
  - 错误确认字 → 400「危险操作：请输入 FAILOVER 确认」
  - 发现并修复 WAR 内 pgjdbc 与华为 DWS 驱动同名冲突：从 pom 移除官方 `org.postgresql:postgresql`，WAR 只保留 `huaweicloud-dws-jdbc-8.1.3.100.jar`
  - Gauss profile 改为 Tomcat 内存 Session（`spring.session.store-type=none`），切换瞬间状态轮询不查 `spring_session` 表
- [x] 阶段 4 前端页面构建/部署完成
  - 入口：系统管理 → 高可用演练，URL `#/sys/ha`
  - 页面含主备拓扑、流复制 100%、步骤时间线、实时日志、二次确认
  - 构建：`NODE_OPTIONS=--openssl-legacy-provider npm run build`
  - 部署前把 `dist/api.config.json` 改为 `{"BASE_URL": ""}`
- [x] 阶段 5 真实切换成功，`RESULT=SUCCESS`，后端 PID 未变
  - 切换前：`.197 Primary / .237 Standby / sync 100%`
  - 点击后日志：`gs_ctl stopped` → `gs_ctl failover` → `READ_WRITE_OK` → `RESULT=SUCCESS`
  - 切换后：`.237 Primary / Normal`，`.197` 停止
  - 后端 PID 始终为 `125647`（未重启）
  - 管理员会话未丢：`/book/user/login/check` 200
  - 仪表盘：`bookTotal=26`、`stockTotal=64`
  - 实测耗时约 5.4 秒（页面从点击到出现 `RESULT=SUCCESS`）
- [x] 阶段 5 后已手动恢复初始主备，页面按钮重新可用
  - `.197` 重新启动为 Primary
  - `.237` 清空后从 `.197` basebackup，重新作为 Standby
  - 当前 `mode=normal`、`syncPercent=100%`、`canFailover=true`
  - 说明：切换后新增的登录日志未保留；`book` 表数据仍为 26 条
- [x] 阶段 6 文档/提交完成
  - 文档：`README.md`、`deploy/ecs/README.md`、`docs/ECS高斯部署计划.md` 第 13 节
  - 提交：`6ed9aa6 feat: 增加网站内 openGauss 主备切换演练`
