#!/bin/bash
set -Eeuo pipefail

trap 'echo "错误：脚本在第 ${LINENO} 行执行失败，命令：${BASH_COMMAND}" >&2' ERR

log() {
    printf '\n========== %s ==========\n' "$*"
}

die() {
    echo "错误：$*" >&2
    exit 1
}

if [ "$(id -u)" -ne 0 ]; then
    die "请使用 root 用户运行此脚本"
fi

# 可选：从环境文件读取本机私有配置。默认仅在当前目录存在 ./frp.env 时加载。
# 不要将 frp.env、CA 证书或任何访问令牌提交到 Git。
# 由 generate-frp-installer.sh 构建的独立脚本会设为 1，以使用其内嵌配置。
FRP_SKIP_CONFIG_FILE="${FRP_SKIP_CONFIG_FILE:-0}"
case "${FRP_SKIP_CONFIG_FILE}" in
    0|1) ;;
    *) die "FRP_SKIP_CONFIG_FILE 只能为 0 或 1" ;;
esac

FRP_CONFIG_FILE="${FRP_CONFIG_FILE:-}"
if [ "${FRP_SKIP_CONFIG_FILE}" != "1" ]; then
    if [ -z "${FRP_CONFIG_FILE}" ] && [ -f "./frp.env" ]; then
        FRP_CONFIG_FILE="./frp.env"
    fi
    if [ -n "${FRP_CONFIG_FILE}" ]; then
        [ -f "${FRP_CONFIG_FILE}" ] || die "找不到配置文件：${FRP_CONFIG_FILE}"
        set -a
        # shellcheck disable=SC1090
        . "${FRP_CONFIG_FILE}"
        set +a
    fi
fi

# 所有实例相关的机密均从环境变量或 frp.env 读取，源码中不包含真实凭据。
FRP_VERSION="${FRP_VERSION:-v0.70.1}"
FRP_BASE_URL="${FRP_BASE_URL:-https://github.com/fatedier/frp/releases/download/${FRP_VERSION}}"
FRP_SERVER_ADDR="${FRP_SERVER_ADDR:-}"
FRP_SERVER_PORT="${FRP_SERVER_PORT:-7000}"
FRP_AUTH_TOKEN="${FRP_AUTH_TOKEN:-}"
FRP_CA_CERT_FILE="${FRP_CA_CERT_FILE:-}"
FRP_CA_CERT_PEM="${FRP_CA_CERT_PEM:-}"
# 设为 1 时强制轮换当前机器的 STCP 名称和访问密钥。
# 默认保留已有身份，避免重跑脚本后访问端配置失效。
FRP_ROTATE_IDENTITY="${FRP_ROTATE_IDENTITY:-0}"
ROOT_PASSWORD="${ROOT_PASSWORD:-}"

prompt_value() {
    local variable_name="$1"
    local prompt="$2"
    local secret="${3:-0}"
    local value="${!variable_name:-}"

    [ -n "${value}" ] && return 0
    [ -r /dev/tty ] || die "缺少 ${variable_name}；请通过环境变量或 frp.env 提供"

    if [ "${secret}" = "1" ]; then
        printf '%s' "${prompt}" > /dev/tty
        IFS= read -r -s value < /dev/tty
        printf '\n' > /dev/tty
    else
        printf '%s' "${prompt}" > /dev/tty
        IFS= read -r value < /dev/tty
    fi

    [ -n "${value}" ] || die "${variable_name} 不能为空"
    printf -v "${variable_name}" '%s' "${value}"
    export "${variable_name}"
}

prompt_value ROOT_PASSWORD "请输入 root SSH 密码：" 1
prompt_value FRP_SERVER_ADDR "请输入 FRPS 地址："
prompt_value FRP_AUTH_TOKEN "请输入 FRP Token：" 1

# 防止密码或 TOML 配置被换行符、分隔符破坏。
case "${ROOT_PASSWORD}" in
    *$'\n'*|*$'\r'*|*:*) die "ROOT_PASSWORD 不能包含换行符或冒号" ;;
esac
case "${FRP_SERVER_ADDR}" in
    *$'\n'*|*$'\r'*) die "FRP_SERVER_ADDR 不能包含换行符" ;;
esac
case "${FRP_AUTH_TOKEN}" in
    *$'\n'*|*$'\r'*) die "FRP_AUTH_TOKEN 不能包含换行符" ;;
esac

if [ -z "${FRP_CA_CERT_FILE}" ] && [ -z "${FRP_CA_CERT_PEM}" ]; then
    die "缺少 FRP_CA_CERT_FILE 或 FRP_CA_CERT_PEM，无法验证 FRPS TLS 证书"
fi
if [ -n "${FRP_CA_CERT_FILE}" ] && [ ! -s "${FRP_CA_CERT_FILE}" ]; then
    die "FRP_CA_CERT_FILE 不存在或为空：${FRP_CA_CERT_FILE}"
fi

case "${FRP_SERVER_PORT}" in
    ''|*[!0-9]*|0|[0-9][0-9][0-9][0-9][0-9][0-9]*)
        die "FRP_SERVER_PORT 必须是 1 到 65535 的整数"
        ;;
esac
[ "${FRP_SERVER_PORT}" -le 65535 ] || die "FRP_SERVER_PORT 必须是 1 到 65535 的整数"

export DEBIAN_FRONTEND=noninteractive

if [ ! -f /etc/os-release ]; then
    die "无法识别当前操作系统"
fi

. /etc/os-release

case "${ID:-}:${VERSION_ID:-}" in
    debian:12|ubuntu:24.04)
        ;;
    *)
        die "此脚本仅支持 Debian GNU/Linux 12 或 Ubuntu 24.04 LTS，当前系统：${PRETTY_NAME:-未知}"
        ;;
esac

log "当前系统信息"
echo "系统：${PRETTY_NAME}"
echo "架构：$(uname -m)"
echo "内核：$(uname -r)"

log "更新软件源"
apt-get \
    -o Acquire::Retries=3 \
    -o Acquire::http::Timeout=20 \
    -o Acquire::https::Timeout=20 \
    update

log "安装 OpenSSH 和必要工具"
apt-get install -y \
    --no-install-recommends \
    openssh-server \
    ca-certificates \
    wget \
    tar \
    procps \
    openssl

log "修改 root 密码"
printf 'root:%s\n' "${ROOT_PASSWORD}" | chpasswd

log "配置 SSH 允许 root 密码登录"
mkdir -p /run/sshd /etc/ssh/sshd_config.d

cat > /etc/ssh/sshd_config.d/00-enable-root-login.conf <<'EOF'
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
UsePAM yes
EOF

# 修改主配置内已有配置，降低其他配置项冲突的概率。
sed -ri 's/^[[:space:]#]*PermitRootLogin[[:space:]].*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -ri 's/^[[:space:]#]*PasswordAuthentication[[:space:]].*/PasswordAuthentication yes/' /etc/ssh/sshd_config

if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
fi

/usr/sbin/sshd -t

log "启动 SSH 服务"

start_ssh() {
    # 标准 Debian 12 / Ubuntu 24.04 systemd 环境。
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl enable ssh >/dev/null 2>&1 || true
        systemctl restart ssh
        return
    fi

    # 容器、WSL 或精简系统环境。
    if command -v service >/dev/null 2>&1; then
        service ssh restart >/dev/null 2>&1 || service ssh start >/dev/null 2>&1 || true
    elif [ -x /etc/init.d/ssh ]; then
        /etc/init.d/ssh restart >/dev/null 2>&1 || /etc/init.d/ssh start >/dev/null 2>&1 || true
    fi

    # init 脚本可能被 policy-rc.d 阻止，因此再次确认进程。
    if ! pgrep -x sshd >/dev/null 2>&1; then
        /usr/sbin/sshd
    fi
}

start_ssh

log "检查 SSH 配置"
PERMIT_ROOT="$(/usr/sbin/sshd -T | awk '$1=="permitrootlogin" && !found {value=$2; found=1} END {if (found) print value}')"
PASSWORD_AUTH="$(/usr/sbin/sshd -T | awk '$1=="passwordauthentication" && !found {value=$2; found=1} END {if (found) print value}')"

echo "PermitRootLogin：${PERMIT_ROOT}"
echo "PasswordAuthentication：${PASSWORD_AUTH}"

[ "${PERMIT_ROOT}" = "yes" ] || die "PermitRootLogin 未生效"
[ "${PASSWORD_AUTH}" = "yes" ] || die "PasswordAuthentication 未生效"
pgrep -x sshd >/dev/null 2>&1 || die "SSH 服务未成功启动"

log "识别 frpc 架构"
ARCH="$(uname -m)"

case "${ARCH}" in
    x86_64|amd64) FRP_ARCH="linux_amd64" ;;
    aarch64|arm64) FRP_ARCH="linux_arm64" ;;
    armv7l|armv7) FRP_ARCH="linux_arm" ;;
    *) die "不支持的处理器架构：${ARCH}" ;;
esac

FRP_VERSION_NUMBER="${FRP_VERSION#v}"
FRP_FILE="frp_${FRP_VERSION_NUMBER}_${FRP_ARCH}.tar.gz"
FRP_URL="${FRP_BASE_URL}/${FRP_FILE}"
TEMP_DIR="$(mktemp -d)"
FRP_PACKAGE="${TEMP_DIR}/${FRP_FILE}"

cleanup() {
    rm -rf "${TEMP_DIR}"
}
trap cleanup EXIT

log "下载并安装 frpc"
echo "版本：${FRP_VERSION}"
echo "架构：${FRP_ARCH}"
echo "地址：${FRP_URL}"

wget \
    --https-only \
    --timeout=30 \
    --tries=3 \
    --output-document="${FRP_PACKAGE}" \
    "${FRP_URL}"

[ -s "${FRP_PACKAGE}" ] || die "frpc 安装包下载失败或文件为空"
tar -tzf "${FRP_PACKAGE}" >/dev/null

FRPC_MEMBER="$(tar -tzf "${FRP_PACKAGE}" | awk '/(^|\/)frpc$/ && !found {value=$0; found=1} END {if (found) print value}')"
[ -n "${FRPC_MEMBER}" ] || die "压缩包中未找到 frpc"

log "停止旧的 frpc 进程"

# systemd 环境优先通过服务管理器停止。
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl stop frpc >/dev/null 2>&1 || true
fi

# 兼容 SysV、容器以及之前由脚本直接启动的 frpc。
if [ -s /run/frpc.pid ] && kill -0 "$(cat /run/frpc.pid)" 2>/dev/null; then
    OLD_FRPC_PID="$(cat /run/frpc.pid)"
    kill "${OLD_FRPC_PID}" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
        kill -0 "${OLD_FRPC_PID}" 2>/dev/null || break
        sleep 1
    done
    kill -9 "${OLD_FRPC_PID}" 2>/dev/null || true
fi
rm -f /run/frpc.pid

# 只结束使用本脚本配置文件运行的 frpc，避免影响其他实例。
pkill -TERM -f '^/usr/local/bin/frpc -c /etc/frp/frpc\.toml$' 2>/dev/null || true
sleep 1

# 不直接覆盖正在使用的可执行文件，先写临时文件再原子替换。
FRPC_INSTALL_TMP="$(mktemp /usr/local/bin/.frpc.XXXXXX)"
tar -xOf "${FRP_PACKAGE}" "${FRPC_MEMBER}" > "${FRPC_INSTALL_TMP}"
chmod 0755 "${FRPC_INSTALL_TMP}"
mv -f "${FRPC_INSTALL_TMP}" /usr/local/bin/frpc

log "配置 frpc 和 STCP SSH 提供者"
mkdir -p /etc/frp/ssl /var/log/frp

install_ca_certificate() {
    if [ -n "${FRP_CA_CERT_FILE}" ]; then
        [ -s "${FRP_CA_CERT_FILE}" ] || die "FRP_CA_CERT_FILE 不存在或为空：${FRP_CA_CERT_FILE}"
        install -m 0644 "${FRP_CA_CERT_FILE}" /etc/frp/ssl/ca.crt
    elif [ -n "${FRP_CA_CERT_PEM}" ]; then
        printf '%s\n' "${FRP_CA_CERT_PEM}" > /etc/frp/ssl/ca.crt
        chmod 0644 /etc/frp/ssl/ca.crt
    else
        die "缺少 FRP_CA_CERT_FILE 或 FRP_CA_CERT_PEM，无法验证 FRPS TLS 证书"
    fi

    openssl x509 -in /etc/frp/ssl/ca.crt -noout >/dev/null 2>&1 || \
        die "提供的 FRP CA 证书不是有效的 PEM X.509 证书"
}

install_ca_certificate

# 为每台被控机器生成并持久保存唯一的 STCP 身份。
# 不再依赖 /etc/machine-id：部分云沙箱从同一镜像克隆，machine-id 会重复，
# 导致多个虚拟机注册同名 STCP 代理并互相冲突。
case "${FRP_ROTATE_IDENTITY}" in
    0|1) ;;
    *) die "FRP_ROTATE_IDENTITY 只能为 0 或 1" ;;
esac

generate_stcp_identity() {
    echo "ssh-stcp-$(openssl rand -hex 8)" > /etc/frp/stcp_proxy_name
    openssl rand -hex 24 > /etc/frp/xtcp_secret
}

if [ "${FRP_ROTATE_IDENTITY}" = "1" ]; then
    log "轮换 STCP 身份"
    generate_stcp_identity
elif [ ! -s /etc/frp/stcp_proxy_name ]; then
    generate_stcp_identity
elif [ ! -s /etc/frp/xtcp_secret ]; then
    openssl rand -hex 24 > /etc/frp/xtcp_secret
fi

STCP_PROXY_NAME="$(tr -d '\r\n' < /etc/frp/stcp_proxy_name)"
STCP_SECRET_KEY="$(tr -d '\r\n' < /etc/frp/xtcp_secret)"
chmod 0600 /etc/frp/stcp_proxy_name /etc/frp/xtcp_secret

toml_string() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "${value}"
}

FRP_SERVER_ADDR_TOML="$(toml_string "${FRP_SERVER_ADDR}")"
FRP_AUTH_TOKEN_TOML="$(toml_string "${FRP_AUTH_TOKEN}")"

cat > /etc/frp/frpc.toml <<EOF
serverAddr = "${FRP_SERVER_ADDR_TOML}"
serverPort = ${FRP_SERVER_PORT}

auth.method = "token"
auth.token = "${FRP_AUTH_TOKEN_TOML}"

transport.tls.enable = true
transport.tls.trustedCaFile = "/etc/frp/ssl/ca.crt"

[[proxies]]
name = "${STCP_PROXY_NAME}"
type = "stcp"
secretKey = "${STCP_SECRET_KEY}"
localIP = "127.0.0.1"
localPort = 22
transport.useEncryption = true
EOF
chmod 0600 /etc/frp/frpc.toml

/usr/local/bin/frpc verify -c /etc/frp/frpc.toml

# 生成访问端配置样例。访问端也需要安装 ca.crt 和 frpc。
cat > /etc/frp/frpc-stcp-visitor.toml.example <<EOF
serverAddr = "${FRP_SERVER_ADDR_TOML}"
serverPort = ${FRP_SERVER_PORT}

auth.method = "token"
auth.token = "${FRP_AUTH_TOKEN_TOML}"

transport.tls.enable = true
transport.tls.trustedCaFile = "/etc/frp/ssl/ca.crt"

[[visitors]]
name = "${STCP_PROXY_NAME}-visitor"
type = "stcp"
serverName = "${STCP_PROXY_NAME}"
secretKey = "${STCP_SECRET_KEY}"
bindAddr = "127.0.0.1"
bindPort = 6000
EOF
chmod 0600 /etc/frp/frpc-stcp-visitor.toml.example

log "安装并启动 frpc 服务"

cat > /etc/systemd/system/frpc.service <<'EOF'
[Unit]
Description=FRP Client
Wants=network-online.target
After=network-online.target ssh.service

[Service]
Type=simple
ExecStart=/usr/local/bin/frpc -c /etc/frp/frpc.toml
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/init.d/frpc <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          frpc
# Required-Start:    $network $remote_fs
# Required-Stop:     $network $remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: FRP client
### END INIT INFO

DAEMON=/usr/local/bin/frpc
CONFIG=/etc/frp/frpc.toml
PIDFILE=/run/frpc.pid
LOGFILE=/var/log/frp/frpc.log

case "$1" in
    start)
        [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null && exit 0
        start-stop-daemon --start --quiet --background --make-pidfile \
            --pidfile "$PIDFILE" --exec "$DAEMON" -- -c "$CONFIG" >>"$LOGFILE" 2>&1
        ;;
    stop)
        start-stop-daemon --stop --quiet --retry=TERM/10/KILL/5 \
            --pidfile "$PIDFILE" || true
        rm -f "$PIDFILE"
        ;;
    restart|force-reload)
        "$0" stop
        "$0" start
        ;;
    status)
        if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
            echo "frpc is running"
            exit 0
        fi
        echo "frpc is not running"
        exit 3
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}"
        exit 1
        ;;
esac
EOF
chmod 0755 /etc/init.d/frpc

start_frpc_directly() {
    if [ -s /run/frpc.pid ] && kill -0 "$(cat /run/frpc.pid)" 2>/dev/null; then
        kill "$(cat /run/frpc.pid)" 2>/dev/null || true
        sleep 1
    fi
    nohup /usr/local/bin/frpc -c /etc/frp/frpc.toml >>/var/log/frp/frpc.log 2>&1 &
    echo $! > /run/frpc.pid
}

if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reload
    systemctl enable frpc >/dev/null 2>&1
    systemctl restart frpc
    sleep 2
    systemctl is-active --quiet frpc || {
        systemctl status frpc --no-pager || true
        die "frpc 服务启动失败"
    }
else
    command -v update-rc.d >/dev/null 2>&1 && update-rc.d frpc defaults >/dev/null 2>&1 || true
    if command -v service >/dev/null 2>&1; then
        service frpc restart >/dev/null 2>&1 || true
    else
        /etc/init.d/frpc restart >/dev/null 2>&1 || true
    fi

    sleep 2
    if [ ! -s /run/frpc.pid ] || ! kill -0 "$(cat /run/frpc.pid)" 2>/dev/null; then
        start_frpc_directly
        sleep 2
    fi

    if [ ! -s /run/frpc.pid ] || ! kill -0 "$(cat /run/frpc.pid)" 2>/dev/null; then
        tail -n 30 /var/log/frp/frpc.log 2>/dev/null || true
        die "frpc 服务启动失败"
    fi
fi

log "安装完成"
echo "SSH 服务：运行中"
echo "root SSH 密码登录：允许"
echo "frpc 路径：/usr/local/bin/frpc"
echo "frpc 版本：$(/usr/local/bin/frpc --version)"
echo "frpc 配置：/etc/frp/frpc.toml"
echo "STCP 代理名称：${STCP_PROXY_NAME}"
echo "STCP 访问密钥：已保存到 /etc/frp/xtcp_secret（权限 0600）"
echo "访问端配置样例：/etc/frp/frpc-stcp-visitor.toml.example（权限 0600）"
echo "访问端启动 visitor 后连接：ssh -p 6000 root@127.0.0.1"
echo "强制轮换 STCP 身份：FRP_ROTATE_IDENTITY=1 bash frp.sh"
