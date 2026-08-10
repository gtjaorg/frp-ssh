#!/usr/bin/env bash
# 根据本目录的 frp.env 和 CA 证书生成自包含的部署脚本。
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ENV_FILE="${ENV_FILE:-${SCRIPT_DIR}/frp.env}"
TEMPLATE_FILE="${TEMPLATE_FILE:-${SCRIPT_DIR}/frp.sh}"
OUTPUT_FILE="${1:-${SCRIPT_DIR}/dist/frp-install.sh}"

log() {
    printf '[generate] %s\n' "$*"
}

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

absolute_path() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s/%s\n' "$(pwd -P)" "$1" ;;
    esac
}

ENV_FILE="$(absolute_path "${ENV_FILE}")"
TEMPLATE_FILE="$(absolute_path "${TEMPLATE_FILE}")"
OUTPUT_FILE="$(absolute_path "${OUTPUT_FILE}")"
ENV_DIR="$(cd -- "$(dirname -- "${ENV_FILE}")" && pwd -P)"

[ -f "${ENV_FILE}" ] || die "找不到 env 文件：${ENV_FILE}"
[ -f "${TEMPLATE_FILE}" ] || die "找不到模板脚本：${TEMPLATE_FILE}"
[ "${OUTPUT_FILE}" != "${TEMPLATE_FILE}" ] || die "输出文件不能覆盖模板脚本"
command -v openssl >/dev/null 2>&1 || die "缺少 openssl"

set -a
# shellcheck disable=SC1090
. "${ENV_FILE}"
set +a

for variable_name in ROOT_PASSWORD FRP_SERVER_ADDR FRP_SERVER_PORT FRP_AUTH_TOKEN; do
    value="${!variable_name:-}"
    [ -n "${value}" ] || die "${variable_name} 未在 ${ENV_FILE} 中设置"
done

case "${FRP_SERVER_PORT}" in
    ''|*[!0-9]*|0|[0-9][0-9][0-9][0-9][0-9][0-9]*)
        die "FRP_SERVER_PORT 必须是 1 到 65535 的整数"
        ;;
esac
[ "${FRP_SERVER_PORT}" -le 65535 ] || die "FRP_SERVER_PORT 必须是 1 到 65535 的整数"

if [ -n "${FRP_CA_CERT_PEM:-}" ]; then
    CA_PEM="${FRP_CA_CERT_PEM}"
else
    CA_FILE="${FRP_CA_CERT_FILE:-}"
    [ -n "${CA_FILE}" ] || die "需要设置 FRP_CA_CERT_FILE 或 FRP_CA_CERT_PEM"
    case "${CA_FILE}" in
        /*) ;;
        *) CA_FILE="${ENV_DIR}/${CA_FILE}" ;;
    esac
    [ -s "${CA_FILE}" ] || die "CA 文件不存在或为空：${CA_FILE}"
    CA_PEM="$(cat "${CA_FILE}")"
fi
printf '%s\n' "${CA_PEM}" | openssl x509 -noout >/dev/null 2>&1 || \
    die "CA 不是有效的 PEM X.509 证书"

FRP_VERSION="${FRP_VERSION:-v0.70.1}"
FRP_BASE_URL="${FRP_BASE_URL:-https://github.com/fatedier/frp/releases/download/${FRP_VERSION}}"

OUTPUT_DIR="$(dirname -- "${OUTPUT_FILE}")"
mkdir -p "${OUTPUT_DIR}"
TMP_FILE="$(mktemp "${OUTPUT_DIR}/.frp-install.XXXXXX")"
cleanup() { rm -f "${TMP_FILE}"; }
trap cleanup EXIT

emit_export() {
    printf 'export %s=%q\n' "$1" "$2"
}

{
    cat <<'HEADER'
#!/usr/bin/env bash
# 此文件由 generate-frp-installer.sh 自动生成，包含部署所需的私有配置。
# 请仅在受控主机上使用，不要提交到版本库。
HEADER
    emit_export FRP_SKIP_CONFIG_FILE 1
    emit_export ROOT_PASSWORD "${ROOT_PASSWORD}"
    emit_export FRP_VERSION "${FRP_VERSION}"
    emit_export FRP_BASE_URL "${FRP_BASE_URL}"
    emit_export FRP_SERVER_ADDR "${FRP_SERVER_ADDR}"
    emit_export FRP_SERVER_PORT "${FRP_SERVER_PORT}"
    emit_export FRP_AUTH_TOKEN "${FRP_AUTH_TOKEN}"
    emit_export FRP_CA_CERT_PEM "${CA_PEM}"
    printf '%s\n\n' 'unset FRP_CA_CERT_FILE'
    # 去掉模板的首行 shebang，保持生成结果只有一个解释器声明。
    tail -n +2 "${TEMPLATE_FILE}"
} > "${TMP_FILE}"

chmod 0700 "${TMP_FILE}"
mv -f "${TMP_FILE}" "${OUTPUT_FILE}"
trap - EXIT

log "已生成：${OUTPUT_FILE}"
log "语法校验：bash -n ${OUTPUT_FILE}"
