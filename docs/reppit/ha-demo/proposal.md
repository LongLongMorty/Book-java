# 网站内高可用演练 — 方案对比

> 阶段：Propose（等待选择，不进入实现）
> 前置调研：`docs/reppit/ha-demo/research.md`

## 目标回顾

在网站上点击一个入口，直观看到：

1. 当前主库（`.197`）的 gaussdb 停止；
2. 备库（`.237`）执行命令升为主库；
3. 网站不换 IP、不重启后端，继续读写；
4. 页面实时显示角色变化、复制状态和命令日志。

---

## 方案 A：纯前端模拟演示

### 做法

- 新增 `book-vue/src/views/HaDemo.vue` 和 `/sys/ha` 路由。
- 用前端状态机模拟“主库停止 → 备库提升 → 应用重连”。
- 可选的“真实状态”只做只读探测（例如后端查询 `pg_is_in_recovery()`），但不执行任何停止/切换命令。

### 改动范围

- `book-vue/src/views/HaDemo.vue`（新增）
- `book-vue/src/router/index.js`
- 可选：`HaStatusController.java`、`HaStatusService.java`

### 优点

- 零运维风险，不会影响当前网站和数据库。
- 可反复演示，不受环境状态限制。
- 工作量最小，约半天。

### 缺点

- 是“演”的不是“真”的；老师追问“数据库真的停了吗”时没有证据。
- 与已经完成的真实 failover 演练脱节，价值有限。

### 适用

- 只想要一个好看的答辩动画，不要求现场真实操作。

---

## 方案 B：真实一键 failover + 实时状态页（推荐）

### 总体思路

把 `.237` 重建为 `.197` 的备库；网站仍运行在 `.237`。页面点击“模拟主库故障”后，由服务器侧脚本真实执行：

```text
SSH 到 .197 → gs_ctl stop（模拟主库故障）
.237 本地 → gs_ctl failover（备库升主）
后端多主机 JDBC → 自动连到 .237 新主库
脚本 → 事务内 INSERT + ROLLBACK 验证读写
```

网站公网 IP 不变，`book-backend` 不重启，管理员会话不丢失。

### 关键设计

1. **多主机 JDBC URL**
   ```text
   jdbc:postgresql://192.168.0.197:5432,192.168.0.237:5432/digital_book
     ?currentSchema=digital_book&targetServerType=master&connectTimeout=3
   ```
   已用 WAR 内 DWS 驱动验证：第一台宕机时会自动跳过，连接第二台。

2. **固定权限脚本**
   - `deploy/ecs/ha-demo.sh` 安装到 `/opt/book-app/bin/ha-demo.sh`；
   - root 所有、`750`，`bookapp` 只读/可执行；
   - sudoers 只允许：
     ```text
     bookapp ALL=(root) NOPASSWD: /opt/book-app/bin/ha-demo.sh failover, \
                                    /opt/book-app/bin/ha-demo.sh status
     ```
   - 脚本内部用 `flock` 防止并发触发。

3. **后端接口（仅管理员 PRI_EDIT）**
   - `GET /system/ha/status`：解析脚本输出的主备角色、`db_state`、`sync_percent`、可达性；
   - `GET /system/ha/log`：读取本次演练日志；
   - `POST /system/ha/failover`：校验确认参数后异步启动脚本，立即返回；
   - 状态/日志接口不查业务表，数据库切换期间也能用。

4. **前端页面**
   - 入口：系统管理 → 高可用演练（`/sys/ha`）；
   - 拓扑卡片：`.197` 主库、`.237` 应用+备库、复制箭头；
   - 红色按钮“模拟主库故障”，二次确认；
   - 实时终端日志 + 步骤时间线；
   - 切换完成后卡片翻转、显示“当前主库：192.168.0.237”；
   - 状态每 3 秒轮询，日志每 1 秒轮询。

### 改动范围

- 新增 `deploy/ecs/ha-demo.sh`
- 新增 `book-java/.../controller/HaDemoController.java`
- 新增 `book-java/.../service/HaDemoService.java`（及实现）
- 新增 `book-java/.../vo/HaStatusData.java`（可选）
- 修改 `book-java/src/main/resources/application-gauss.yml`（Hikari 超时，可选）
- 新增 `book-vue/src/views/HaDemo.vue`
- 修改 `book-vue/src/router/index.js`
- 修改 `deploy/ecs/03-install-app.sh`（安装脚本/sudoers，或单独脚本）
- 修改 `deploy/ecs/README.md`、`README.md`、`docs/ECS高斯部署计划.md`

### 运维前置（一次性）

1. 在 `.237` 建反向 SSH 隧道 `15432/15433/15434 → .197`；
2. 停止并清空 `.237` 旧数据目录；
3. 从 `.197` 做 `gs_basebackup`；
4. 配置 `.237` 的 `listen_addresses`、`replconninfo1`，以 standby 启动；
5. 确认 `.237` `local_role=Standby`、`.197` 主库 `sync_percent=100%`；
6. 把 `/etc/book-app.env` 的 `BOOK_DB_URL` 改为多主机 URL，重启一次后端；
7. 之后演示不再重启后端。

### 优点

- 真实执行 `gs_ctl stop` + `gs_ctl failover`，有命令、有日志、有状态证据。
- 网站不换 IP，后端不重启，演示连贯。
- 与已完成的 HA 演练文档一致，答辩说服力最强。
- 多主机 JDBC 已实测可行，技术风险可控。

### 缺点 / 风险

- 需要一次破坏性重建 `.237` 数据目录（最新数据在 `.197`）。
- 新增了可停止数据库的管理接口，必须严格限制权限；不适合生产保留。
- 切换后环境处于“`.237` 主库、`.197` 停止”状态；重复演示需要重置。
- 2C4G 上同时跑应用 + 备库，内存偏紧，需要观察。

### 预估工作量

- 运维重建与验证：1-2 小时
- 脚本 + 后端接口：2-3 小时
- 前端页面 + 联调：3-4 小时
- 文档与演练：1 小时
- 合计约 1 个工作日（不含反复排障）

### 可选扩展：一键重置

在页面上增加“重置演练环境”：

- 把停止的 `.197` 清空，从 `.237` 新主库做 basebackup，重建为备库；
- 过程约 2-5 分钟，实时日志；
- 风险高于 failover，建议作为第二阶段，先确认 failover 稳定后再做。

---

## 方案 C：独立 HA Demo Agent

### 做法

- 在 `.237` 上新增一个 root 运行的轻量服务（Python Flask / FastAPI / Go），只监听 `127.0.0.1:9091`；
- 服务持有 token，暴露 `/status`、`/failover`、`/reset`；
- Java 后端只做管理员鉴权和代理，或 Nginx 直接反代并校验 token；
- 所有 `gs_ctl`、SSH、basebackup 逻辑放在 agent 内。

### 改动范围

- 新增 `deploy/ecs/ha-agent.py`（或 Go 二进制）
- 新增 systemd 服务 `ha-demo-agent.service`
- 新增 Nginx location 或 Java 代理
- 前端页面同方案 B

### 优点

- 权限隔离最干净：Java 进程完全不需要 sudo。
- agent 可独立于后端运行，后端重启也不影响演练状态。
- 后续做 reset、定时巡检、状态缓存都更容易。

### 缺点

- 多一个常驻服务、端口、token 和部署步骤。
- 当前方案 B 已经用多主机 JDBC 避免了后端重启，agent 的主要优势不明显。
- 对课程项目来说偏重，排障面更大。

### 预估工作量

- 2-3 个工作日。

---

## 对比

| 维度 | A 纯前端 | B 真实 failover | C 独立 agent |
| --- | --- | --- | --- |
| 真实性 | 低 | 高 | 高 |
| 网站中断 | 无 | 切换瞬间个别请求可能失败 | 同 B |
| 后端重启 | 不需要 | 不需要 | 不需要 |
| 运维前置 | 无 | 重建 `.237` 备库 | 重建 + agent |
| 安全面 | 最小 | 中（sudo 固定脚本） | 中（本地 token 服务） |
| 重复演示 | 容易 | 需重置 | 需重置，但 agent 可封装 |
| 工作量 | 0.5 天 | 约 1 天 | 2-3 天 |
| 答辩效果 | 一般 | 最好 | 好 |

## 推荐

**推荐方案 B。**

理由：

1. 老师的要求是“命令式 failover”，方案 B 真实执行 `gs_ctl stop` / `gs_ctl failover`，证据链完整。
2. 多主机 JDBC 已用实际驱动验证，网站可以不换 IP、不重启后端。
3. 相比方案 C，少一个常驻服务和 token，排障面更小；sudo 只开放一个固定脚本，风险可控。
4. 方案 A 只能算动画，和现有真实演练成果不匹配。

建议分两阶段：

- **阶段一（本次）**：重建 `.237` 备库 + 真实一键 failover 页面；
- **阶段二（可选）**：一键重置 / 反向重建备库。

## 需要你决定

1. 选 A、B 还是 C？
2. 是否同意清空 `.237` 旧数据目录，从 `.197` 重建为备库？
3. 是否需要“一键重置”按钮，还是先只做 failover？
4. 页面入口用“系统管理 → 高可用演练”是否可以？
