# 网站内高可用演练 — 调研

> 记录时间：2026-11-29 19:05（CST）
> 阶段：Research（只读调研，未修改任何代码/配置）

## 1. 需求

在网站上提供直观的 HA 演示：

1. 点击一个入口；
2. 页面显示当前主库所在服务器的数据库停止；
3. 备库通过命令升为主库；
4. 业务终端重新连接后继续读写。

要求保持“两节点手工主备 + `gs_ctl failover`”的课程方案，不引入 CM、Keepalived、ELB 或第三台仲裁。

## 2. 当前实际拓扑与状态

| 节点 | 私网 IP | 角色 | 当前状态 |
| --- | --- | --- | --- |
| 应用/旧主 ECS | `192.168.0.237` | 应用服务器 + 旧主库 | gaussdb 已停止；`book-backend`、Nginx 正常 |
| 新主 ECS | `192.168.0.197` | 当前主库 | `local_role: Primary`、`db_state: Normal` |

- 公网入口：`http://113.44.241.34/`（80 端口在 `.237` 的 Nginx）。
- `.237` 的后端当前连接：`jdbc:postgresql://192.168.0.197:5432/digital_book?currentSchema=digital_book`。
- `.237` 到 `.197:5432` 网络可达；`.237` 可用 `/root/.ssh/standby_key` 免密 SSH 到 `.197` 的 root。
- `.197` 的 `pg_hba.conf` 已有 `host replication repl_user 192.168.0.237/32 trust`，`repl_user` 存在且为 `SYSADMIN`。
- `.197` 上有指向 `.237` 的 `gauss-tunnel.service`（`127.0.0.1:15432/15433/15434` → `.237:5432/5433/5434`），目前 active。
- `.237` 上尚无反向隧道；`gauss-tunnel` inactive。
- 两台机器均为 2C4G、40G 磁盘；`.237` 当前可用内存约 2.9G，`.197` 约 2.3G；SELinux 均为 Disabled。
- `.237` 已安装 Python 3.11.6、sudo 1.9.15p5；`bookapp` 用户当前没有任何 sudo 权限。
- `book-backend` 以 `bookapp` 用户运行，`ExecStart` 为 8088 本机监听；Nginx 反代 `/book|/borrow|/detail|/dashboard|/system/` 到 8088。

## 3. 应用结构

### 3.1 前端

- Vue 2 + Element UI，构建产物在 `book-vue/dist`，ECS 上部署到 `/opt/book-web`。
- 路由：`book-vue/src/router/index.js`
  - 系统管理菜单在 `/sys`，子路由 `/userlist`、`/log`、`/backup`。
  - `/sys` 菜单只在 `canEdit`（管理员）时显示：`book-vue/src/components/Home.vue:43`。
- 页面参考：`book-vue/src/views/Backup.vue`
  - `this.$http.get/post` 调用后端；
  - 危险操作使用 `this.$confirm`；
  - 中文标题、面包屑、`page-toolbar`、`page-table` 等样式可复用。
- 主题：`book-vue/src/assets/css/theme.css`、`common.css`，宣纸/朱砂/黛青配色。

### 3.2 后端

- Spring Boot 2.3.4，打包为 WAR；`server.port=8088`。
- Gauss profile：`book-java/src/main/resources/application-gauss.yml`
  - `driver-class-name: org.postgresql.Driver`
  - URL 来自 `BOOK_DB_URL`。
- 权限：`UserUtils.checkPrivilege(Privilege.PRI_EDIT, ...)`，参考 `BackupController.java:71-73`。
- 统一返回：`ResultBody`（`code/msg/data`）。
- 外部命令执行参考：`BackupServiceImpl.run()`（`BackupServiceImpl.java:319-362`），使用 `ProcessBuilder`，3 分钟超时。
- **实际生效的 JDBC 驱动是 `huaweicloud-dws-jdbc-8.1.3.100.jar`**。WAR 中两个 jar 都包含 `org.postgresql.Driver`，DWS jar 在 classpath 中优先；启动日志中的堆栈显示 `org.postgresql.Driver` 来自 `huaweicloud-dws-jdbc-8.1.3.100.jar`。
- **但 WAR 打包顺序不稳定**：重新构建后官方 `postgresql-42.2.16.jar` 排到了前面，启动时报 `Invalid or unsupported by client SCRAM mechanisms`。实现阶段已从 `pom.xml` 移除官方 pgjdbc，WAR 只保留 DWS 驱动。

### 3.3 部署

- `deploy/ecs/03-install-app.sh`
  - 创建 `bookapp` 用户，加入 `dbgrp`；
  - 写 `/etc/book-app.env`，启动 `book-backend`；
  - Nginx 静态目录 `/opt/book-web`，API 反代 8088。
- 前端更新需要 `npm run build` 后把 `dist` 打包上传到 `/opt/book-web`。
- 后端更新需要重新打 WAR，替换 `/opt/book-app/digital-book-service.war` 后重启服务。

## 4. 可行性关键发现

### 4.1 多主机 JDBC 已验证可用

用 WAR 内的 DWS 驱动做连接测试（只读，不修改数据）：

```text
jdbc:postgresql://192.168.0.237:5432,192.168.0.197:5432/digital_book
  ?currentSchema=digital_book&targetServerType=master&connectTimeout=3&socketTimeout=5
```

`.237` 数据库当前是停止状态，驱动仍然在 246ms 内跳过 `.237`、连上 `.197`：

```text
CONNECTED in 246ms recovery=false version=9.2.4
```

这说明：

- DWS 驱动支持多主机 URL 和 `targetServerType=master`；
- 主库故障后，只要新主库已升主，后端**不需要重启**即可重新建立连接；
- 可以避免“切换时重启 Java 导致登录会话丢失/页面中断”的问题。

### 4.2 可以把 `.237` 重建为 `.197` 的备库

现有条件满足：

- `.197` 是 Primary，`repl_user` 可用；
- `.197` 的 hba 已允许 `.237` 用 `repl_user` 做复制；
- `.237` 可 SSH 到 `.197`，可建立反向 SSH 隧道；
- `.237` 数据目录当前无进程使用，可清空后从 `.197` 做 `gs_basebackup`；
- `.237` 的 `gauss-tunnel` 可配置为 `127.0.0.1:15432/15433/15434` → `.197:5432/5433/5434`，用于绕开 openGauss 7.0 初始用户远程限制。

重建后拓扑会变成：

```text
业务终端 → Nginx(.237) → book-backend(.237) → 多主机 JDBC
                                                   ├─ .197:5432（主库）
                                                   └─ .237:5432（备库）
```

这样停止 `.197` 的 gaussdb 时，网站仍由 `.237` 提供；`.237` 的备库执行 `gs_ctl failover` 升主，后端通过多主机 JDBC 自动连回本机新主库。公网 IP 不变，最适合课堂演示。

### 4.3 状态展示方式

- `pg_is_in_recovery()` 可区分主/备；`hot_standby=on`，备库预计可接受只读连接（重建后需实测）。
- `pg_stat_replication` 没有 `sync_percent` 字段，只有 `state/sync_state` 等；精确复制进度要用 `gs_ctl query` 的 `sync_percent`。
- 因此推荐由服务器侧脚本统一采集 `gs_ctl query`，后端只解析脚本输出，避免 JDBC 状态在“备库只读/主库切换中”产生歧义。

### 4.4 触发方式

- `bookapp` 没有 sudo 权限，不能直接执行 `gs_ctl` 或 `su - omm`。
- 可新增一条最小化 sudoers：只允许 `bookapp` 以 root 执行一个固定路径、固定参数的脚本。
- 脚本内部完成：
  - 预检（本地 Standby、远端 Primary、`sync_percent=100%`）；
  - SSH 到 `.197` 执行 `gs_ctl stop`；
  - 在 `.237` 执行 `gs_ctl failover`；
  - 等待本地变 Primary；
  - 用 `book_app` 做一次事务内写入 + 回滚，验证读写；
  - 输出日志和结果。
- 该脚本必须 root 所有、不可被 `bookapp` 修改；Web 接口仅管理员可调用，并要求二次确认。

## 5. 约束与风险

1. **必须先重建 `.237` 为备库**：当前 `.237` 的 gaussdb 已停止，`.197` 是唯一主库；不重建就无法演示“停主库 → 备库升主 → 网站继续”。
2. **重建会清空 `.237` 的旧数据目录**：最新数据在 `.197`，理论上无损失，但属于破坏性运维操作，需要确认。
3. **多主机 JDBC 的故障恢复**：首次失败连接可能让个别请求报错一次，Hikari 随后重建连接；演示页本身不依赖业务表，因此不会中断。
4. **不要重启 `book-backend`**：调研时实际是 Spring Session JDBC（日志里有 `JdbcIndexedSessionRepository`），切换期间每个请求都会查 `spring_session` 表；实现阶段已改为 `spring.session.store-type=none`，使用 Tomcat 内存 Session，保证演练页在切换瞬间仍可轮询。后端重启仍会导致管理员退出登录，方案 B 通过多主机 URL 避免重启。
5. **安全面**：新增的 Web 接口具备“停止数据库”的能力，必须仅管理员可用、二次确认、固定脚本、记录操作日志；不建议在生产环境保留。
6. **一键重置**：切换后 `.197` 变成停止状态，若要反复演示，需要把 `.197` 重建为 `.237` 的备库；该过程约 2-5 分钟，失败模式较多，建议作为可选项分阶段做。

## 6. 待确认

1. 选择“纯前端模拟”还是“真实执行 failover”？
2. 是否同意把 `.237` 重建为 `.197` 的备库（清空 `.237` 旧数据目录）？
3. 是否需要“一键重置演练环境”按钮，还是只做一次 failover、重置用服务器脚本手动执行？
4. 页面入口是否放在“系统管理 → 高可用演练”？
