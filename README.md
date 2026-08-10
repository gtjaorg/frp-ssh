# frp-ssh

面向 Debian 12 与 Ubuntu 24.04 的 FRP STCP SSH 一键部署脚本：安装 OpenSSH 与 frpc，配置基于 TLS/Token 的 STCP SSH 隧道，并在 CloudStudio 环境自动启用原生保活。

支持功能：

- 安装并启动 OpenSSH Server；
- 设置 root SSH 密码，并启用 root 密码登录；
- 下载并安装 `frpc`；
- 配置一个将本机 `127.0.0.1:22` 暴露给 FRPS 的 **STCP 提供者**；
- 在检测到 CloudStudio Workspace API 时，自动注册平台原生保活任务。

公开源码不含任何服务器地址、Token、CA 证书、root 密码或现有 STCP 密钥。

## 前置条件

1. 一台已配置好 Token 认证、TLS 和 STCP 的 FRPS；
    推荐使用雨云的服务器
    https://www.rainyun.com/Mzk5NjI3_

2. FRPS TLS 证书对应的 CA PEM 文件；
3. 目标机器可使用 root 执行脚本；
4. 目标系统为 Debian 12 或 Ubuntu 24.04。

支持 `x86_64`、`aarch64` 与 `armv7`。

## 配置

```bash
cp frp.env.example frp.env
chmod 600 frp.env
```

编辑 `frp.env`，至少填写：

```bash
ROOT_PASSWORD="你的 root SSH 密码"
FRP_SERVER_ADDR="你的 FRPS 地址"
FRP_SERVER_PORT="7000"
FRP_AUTH_TOKEN="你的 FRP Token"
FRP_CA_CERT_FILE="/绝对路径/ca.crt"
```

将实际 CA 文件放到 `FRP_CA_CERT_FILE` 指定位置。`frp.env` 与常见证书扩展名均已被 `.gitignore` 忽略。

## 安装

```bash
chmod +x frp.sh
sudo bash ./frp.sh
```

脚本会自动读取同目录下的 `frp.env`；也可以指定其他位置：

```bash
sudo FRP_CONFIG_FILE=/root/frp.env bash ./frp.sh
```

不使用环境文件时，脚本会从终端交互读取 `ROOT_PASSWORD`、`FRP_SERVER_ADDR` 和 `FRP_AUTH_TOKEN`；CA 文件仍需通过 `FRP_CA_CERT_FILE` 或 `FRP_CA_CERT_PEM` 提供。

## 连接 STCP SSH

安装完成后，提供者侧生成：

- 配置：`/etc/frp/frpc.toml`
- STCP 名称：`/etc/frp/stcp_proxy_name`
- STCP 密钥：`/etc/frp/xtcp_secret`
- 访问者配置样例：`/etc/frp/frpc-stcp-visitor.toml.example`

将访问者配置样例及同一 CA 文件安全地复制到访问端。访问端安装同版本 `frpc` 后启动：

```bash
frpc -c /path/to/frpc-stcp-visitor.toml
```

随后通过访问端本机端口连接：

```bash
ssh -p 6000 root@127.0.0.1
```

## 重跑与轮换

默认重跑脚本会复用已有 STCP 名称和访问密钥，访问端配置不会变化。

需要创建一套新的 STCP 身份时：

```bash
sudo FRP_ROTATE_IDENTITY=1 FRP_CONFIG_FILE=/root/frp.env bash ./frp.sh
```

轮换后，需要将新生成的 `/etc/frp/frpc-stcp-visitor.toml.example` 同步到访问端。

## 生成独立安装脚本

项目根目录中的 `generate-frp-installer.sh` 会读取被 Git 忽略的 `frp.env` 和 CA 文件，生成不依赖外部配置文件的 `dist/frp-install.sh`。生成文件内嵌 root 密码、FRP Token 与 CA，仅用于受控部署。

```bash
./generate-frp-installer.sh
# 输出：dist/frp-install.sh
```

可将生成结果复制到目标主机后直接执行：

```bash
sudo bash ./frp-install.sh
```

`dist/` 已被 Git 忽略，不会被提交到公开仓库。

## CloudStudio 原生保活

脚本仅在本机探测到 CloudStudio Workspace API 后才启用该项。它会调用本机的 `/healthz/registry` 并由平台 supervisor 管理一个每 30 秒续期的进程；普通 Debian/Ubuntu 主机不会安装这部分保活进程。

已删除 防止收到邮件

## 自定义 FRP 下载源

默认从 `fatedier/frp` 官方 Release 下载 `v0.70.1`。如需使用镜像，设置：

```bash
FRP_VERSION="v0.70.1"
FRP_BASE_URL="https://your-mirror.example/frp"
```

镜像目录中应包含类似 `frp_0.70.1_linux_amd64.tar.gz` 的发行包。
