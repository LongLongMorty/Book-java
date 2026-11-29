#!/usr/bin/env bash
#
# 01-install-opengauss.sh
# 目标：Huawei Cloud EulerOS 3.0（兼容 openEuler 24.03 LTS SP1），2C4G
# 作用：系统准备 + 原生安装 openGauss 7.0.0 LTS 极简版 + 基础验证
# 用法：root 登录 ECS 后执行
#   curl -fsSL https://raw.githubusercontent.com/LongLongMorty/Book-java/main/deploy/ecs/01-install-opengauss.sh -o /root/01-install-opengauss.sh
#   bash /root/01-install-opengauss.sh
#
set -Eeuo pipefail

# 默认主库使用的 openEuler 24.03 包；备库如果是 openEuler 20.03，可传 OPENGAUSS_OS=openEuler20.03
OPENGAUSS_OS="${OPENGAUSS_OS:-openEuler24.03}"
# 2.9GiB 等低内存演示环境可传 ALLOW_LOW_MEM=1 跳过 3.5GiB 检查
ALLOW_LOW_MEM="${ALLOW_LOW_MEM:-0}"

log()  { echo -e "\n===== $* ====="; }
fail() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "请用 root 执行（RemoteShell 默认可能是 root）"

log "0. 预检"
cat /etc/os-release
nproc
free -h
df -h /
if ss -lntp 2>/dev/null | grep -E ':(80|8088|5432)\b'; then
  fail "80/8088/5432 已被占用，请先确认占用进程"
fi

grep -qiE 'EulerOS|openEuler' /etc/os-release || fail "当前系统不是 EulerOS/openEuler，停止"

mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
if [ "$ALLOW_LOW_MEM" != "1" ]; then
  [ "$mem_mb" -ge 3500 ] || fail "内存不足 3.5GB（当前 ${mem_mb}MB），2C4G 是最低线"
else
  echo "WARN: ALLOW_LOW_MEM=1，当前 ${mem_mb}MB，继续安装但需要低内存调参"
fi

disk_gb=$(df -BG / | awk 'NR==2 {gsub("G","",$4); print $4}')
[ "$disk_gb" -ge 15 ] || fail "根分区可用空间不足 15GB（当前 ${disk_gb}G）"

log "1. 安装基础依赖"
if command -v dnf >/dev/null 2>&1; then
  PM=dnf
else
  PM=yum
fi
$PM install -y tar bzip2 curl ca-certificates || fail "基础依赖安装失败"
# openblas 是 gaussdb 的必需动态库。
# HCE 3.0/openEuler 24.03 的 base 仓库直接有 openblas；openEuler 20.03 的 x86_64 包在 everything 仓库。
if [ "$OPENGAUSS_OS" = "openEuler20.03" ]; then
  if ! $PM install -y openblas; then
    cat >/etc/yum.repos.d/openEuler-everything.repo <<'EOF'
[openEuler-everything]
name=openEuler 20.03 everything
baseurl=https://repo.openeuler.org/openEuler-20.03-LTS/everything/x86_64/
enabled=1
gpgcheck=0
EOF
    $PM makecache >/dev/null 2>&1 || true
    $PM install -y openblas || fail "openblas 安装失败（gaussdb 依赖 libopenblas.so.0）"
  fi
else
  $PM install -y openblas || fail "openblas 安装失败（gaussdb 依赖 libopenblas.so.0）"
fi
$PM install -y libaio numactl python3 || echo "WARN: libaio/numactl/python3 有包未安装，继续"

log "2. 创建 omm 用户和安装目录"
getent group dbgrp >/dev/null || groupadd dbgrp
id omm >/dev/null 2>&1 || useradd -g dbgrp -m -s /bin/bash omm
mkdir -p /opt/software/openGauss
chown -R omm:dbgrp /opt/software/openGauss

log "3. 内核参数 / RemoveIPC / 文件句柄"
cat >/etc/sysctl.d/99-opengauss.conf <<'EOF'
kernel.sem = 250 85000 250 330
kernel.shmmax = 4294967296
kernel.shmall = 1048576
vm.swappiness = 10
fs.file-max = 6815744
EOF
sysctl --system >/dev/null

if [ -f /etc/systemd/logind.conf ]; then
  sed -i 's/^#\?RemoveIPC=.*/RemoveIPC=no/' /etc/systemd/logind.conf
  grep -q '^RemoveIPC=' /etc/systemd/logind.conf || echo 'RemoveIPC=no' >>/etc/systemd/logind.conf
  systemctl daemon-reload
  # 重启 logind 可能让当前 RemoteShell 连接闪断；重连后重新执行本脚本即可，
  # 已创建的用户/参数/swap 都是幂等的，已安装的数据目录会自动跳过。
  systemctl restart systemd-logind || true
fi

cat >/etc/security/limits.d/99-opengauss.conf <<'EOF'
omm soft nofile 65536
omm hard nofile 65536
omm soft nproc 65536
omm hard nproc 65536
EOF

log "4. SELinux / firewalld"
setenforce 0 2>/dev/null || true
[ -f /etc/selinux/config ] && sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/selinux/config || true
systemctl stop firewalld 2>/dev/null || true
systemctl disable firewalld 2>/dev/null || true

log "5. 2GB swap 兜底"
if ! grep -q '^/swapfile ' /proc/swaps; then
  if [ ! -f /swapfile ]; then
    fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
  fi
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
fi

log "6. 下载并解压 openGauss 7.0.0 极简版"
cd /opt/software/openGauss
TARBALL="openGauss-Server-7.0.0-${OPENGAUSS_OS}-x86_64.tar.bz2"
URL="https://opengauss.obs.cn-south-1.myhuaweicloud.com/7.0.0/${OPENGAUSS_OS}/x86/${TARBALL}"
if [ ! -f "$TARBALL" ]; then
  curl -fL --retry 3 --connect-timeout 20 -o "$TARBALL" "$URL"
fi
tar -jxvf "$TARBALL" >/dev/null
chown -R omm:dbgrp /opt/software/openGauss

INSTALL_SH=$(find /opt/software/openGauss -path '*/simpleInstall/install.sh' -print -quit)
[ -n "$INSTALL_SH" ] || fail "未找到 simpleInstall/install.sh，安装包结构异常"
INSTALL_ROOT=$(dirname "$(dirname "$INSTALL_SH")")
log "安装目录：$INSTALL_ROOT"

log "7. 安装 openGauss（需要输入 omm 数据库密码）"
if [ -d "$INSTALL_ROOT/data/single_node" ]; then
  echo "检测到已安装数据目录，跳过 install.sh，仅做验证。"
else
  if [ -z "${GAUSS_PWD:-}" ]; then
    echo "密码要求：至少 8 位，包含大小写字母、数字、特殊字符中的三类；不要包含单引号。"
    read -rsp "请输入 openGauss omm 密码: " GAUSS_PWD
    echo
  fi
  [ -n "$GAUSS_PWD" ] || fail "密码不能为空"
  QUOTED=$(printf '%q' "$GAUSS_PWD")

  set +e
  su - omm -c "export GAUSSHOME='$INSTALL_ROOT'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; cd '$INSTALL_ROOT/simpleInstall' && sh install.sh -w ${QUOTED} -p 5432"
  INSTALL_RC=$?
  set -e
  echo "install.sh exit=$INSTALL_RC"
  if [ "$INSTALL_RC" -ne 0 ]; then
    echo "WARN: install.sh 返回 $INSTALL_RC；7.0.0 极简版可能在最后导入示例 SQL 时段错误，继续检查数据库状态"
  fi
  unset GAUSS_PWD QUOTED
fi

log "8. 验证"
# 安装脚本会往 .bashrc 写一个超过 hard limit 的 ulimit，改成 65535 避免噪声
sed -i 's/^ulimit -n .*/ulimit -n 65535/' /home/omm/.bashrc 2>/dev/null || true

QUERY_OUT=$(su - omm -c "export GAUSSHOME='$INSTALL_ROOT'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gs_ctl query -D \$GAUSSHOME/data/single_node" 2>&1 || true)
echo "$QUERY_OUT"
if ! echo "$QUERY_OUT" | grep -qE 'db_state[[:space:]]*:[[:space:]]*Normal'; then
  fail "openGauss 未正常启动，请把上面的 gs_ctl query 输出贴回来"
fi

su - omm -c "export GAUSSHOME='$INSTALL_ROOT'; export PATH=\$GAUSSHOME/bin:\$PATH; export LD_LIBRARY_PATH=\$GAUSSHOME/lib:\$LD_LIBRARY_PATH; gsql -d postgres -p 5432 -l" 2>&1 | head -20

log "完成"
echo "openGauss 已安装。下一步：运行 02-init-db.sh 建库、建应用账号并导入演示数据。"
