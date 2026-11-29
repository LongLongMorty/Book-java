# ECS 部署脚本（原生 openGauss 7.0.0 极简版）

适用于 Huawei Cloud EulerOS 3.0（兼容 openEuler 24.03 LTS SP1）/ 2C4G 及以上。

## 脚本顺序

| 脚本 | 作用 |
| --- | --- |
| `01-install-opengauss.sh` | 系统准备、安装依赖、下载并安装 openGauss 7.0.0、基础验证 |
| `02-init-db.sh` | 创建 `book_app`/`digital_book`、导入表结构和演示数据、授权 |
| `03-install-app.sh` | 安装 JDK/Nginx、部署 war 和前端、配置 systemd 与 Nginx |

## 标准流程

### 1. 安装 openGauss

root 登录 ECS 后执行：

```bash
curl -fsSL https://raw.githubusercontent.com/LongLongMorty/Book-java/main/deploy/ecs/01-install-opengauss.sh -o /root/01-install-opengauss.sh
bash /root/01-install-opengauss.sh
```

执行中会提示输入 `omm` 数据库密码。完成后应看到：

```text
db_state : Normal
```

### 2. 建库、建账号、导入数据

```bash
curl -fsSL https://raw.githubusercontent.com/LongLongMorty/Book-java/main/deploy/ecs/02-init-db.sh -o /root/02-init-db.sh
bash /root/02-init-db.sh
```

会提示输入 `book_app` 数据库密码，并写入 `/root/.gauss_app_pwd`（600）。完成后核对：

```text
book=24  book_detail=24  u_user=8  borrow_info=16  user_log=34
```

### 3. 本地构建并上传

在本地仓库执行：

```bash
cd book-java
mvn clean package -DskipTests

cd ../book-vue
npm run build
```

上传 war：

```bash
scp book-java/target/digital-book-service.war root@<ECS_IP>:/opt/book-app/
```

前端排除 `.map` 后打包上传：

```bash
tar -czf book-web.tar.gz --exclude='*.map' -C book-vue/dist .
scp book-web.tar.gz root@<ECS_IP>:/opt/
```

确认 `book-vue/dist/api.config.json` 为：

```json
{"BASE_URL": ""}
```

### 4. 部署后端与 Nginx

```bash
curl -fsSL https://raw.githubusercontent.com/LongLongMorty/Book-java/main/deploy/ecs/03-install-app.sh -o /root/03-install-app.sh
bash /root/03-install-app.sh
```

完成后：

```bash
systemctl status book-backend --no-pager
systemctl status nginx --no-pager
curl -s http://127.0.0.1/book/user/login/check
```

浏览器访问 `http://<ECS_IP>/`，账号 `admin / 123456`。

## 备份与恢复

应用内“立即备份”现在支持 Gauss：后端通过 `BOOK_GAUSS_DUMP=/opt/book-app/bin/gs_dump.sh` 调用 `gs_dump`，生成 `.sql`，列表/下载/删除沿用原界面。`02` 会把 schema、表、序列、函数所有权转给 `book_app`，`03` 会创建 `gs_dump` 包装脚本。恢复仍在服务器用 `gs_restore`。服务器侧定时备份：

```bash
mkdir -p /opt/book-backup
cp deploy/ecs/backup-gauss.sh /opt/book-backup/backup.sh
chown omm:dbgrp /opt/book-backup/backup.sh
chmod 755 /opt/book-backup/backup.sh
su - omm -c /opt/book-backup/backup.sh
```

每天凌晨 **2:00** 自动备份，保留最近 **7 天**（脚本内 `find ... -mtime +7 -delete`）：

```cron
0 2 * * * omm /opt/book-backup/backup.sh >>/opt/book-backup/backup.log 2>&1
```

恢复（先停后端，再用 `omm` 执行）：

```bash
systemctl stop book-backend
su - omm -c 'export GAUSSHOME=/opt/software/openGauss; export LD_LIBRARY_PATH=$GAUSSHOME/lib:$LD_LIBRARY_PATH; export PATH=$GAUSSHOME/bin:$PATH; gs_restore -d digital_book -p 5432 -c /opt/book-backup/digital_book_YYYY-MM-DD_HHMMSS.dump'
systemctl start book-backend
```

## 安全加固

- 安全组 22 只对管理员 IP `/32` 开放；不要再用 `0.0.0.0/0`。
- 删除 TCP 3389；Linux 不需要 RDP。
- 80/443 可以对公网开放；5432/8088 不要对公网开放。
- 后端 8088 只监听 `127.0.0.1`，由 Nginx 反代。
- HSS 开启登录防护/暴力破解阻断；收到“尝试暴力破解”告警先查 `/var/log/secure` 和 `lastb`。
- 后续建议改成 SSH 密钥 + 普通 sudo 用户，关闭 root 密码登录。

## 注意事项

- 华为云安全组放行 80；22 只对管理员 IP 开放。
- 所有密码只放 `/etc/book-app.env`（600）或本地 `密码.md`，不要提交到仓库。
- 2C4G 内存紧张时，按 `docs/ECS高斯部署计划.md` 降低 `shared_buffers` / JVM `-Xmx`。
- 若 `01` 的 `install.sh` 返回非 0，但 `gs_ctl query` 显示 `db_state : Normal`，通常是极简版最后导入示例 SQL 的已知段错误，可继续执行 `02`。
- 应用内“系统备份”在 Gauss 下不可用，使用 `gs_dump`。
