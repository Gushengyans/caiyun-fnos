#!/bin/bash
# 下载上游 caiyun 的发行产物并校验 SHA256。
#
# 本仓库不提交二进制（38MB）和前端产物，首次部署跑一次这个脚本即可。
# 支持直连 GitHub；直连不通时自动走 gh-proxy 镜像（国内常见情况）。
#
# 用法：
#   ./scripts/fetch-release.sh            # 默认 v1.1.2
#   ./scripts/fetch-release.sh v1.1.3
set -euo pipefail

VERSION="${1:-v1.1.2}"
OWNER="3238614968"
REPO="caiyun"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

BASE="https://github.com/${OWNER}/${REPO}/releases/download/${VERSION}"
MIRROR="https://gh-proxy.com/https://github.com/${OWNER}/${REPO}/releases/download/${VERSION}"

fetch() {
    local name="$1" dest="$2" url
    printf '→ %-34s' "$name"
    for url in "${BASE}/${name}" "${MIRROR}/${name}"; do
        if curl -fsSL --connect-timeout 10 --max-time 600 -o "$dest" "$url" 2>/dev/null; then
            printf ' 下载完成 (%s)\n' "$(du -h "$dest" | cut -f1)"
            return 0
        fi
    done
    printf ' 失败\n'
    echo "  直连与镜像都不通，请手动下载： ${BASE}/${name}" >&2
    return 1
}

echo "下载 caiyun ${VERSION} 发行产物…"
fetch caiyun-linux                     "${TMP}/caiyun-linux"
fetch caiyun-frontend-${VERSION}.tar.gz "${TMP}/frontend.tar.gz"
fetch caiyun-migrations-${VERSION}.tar.gz "${TMP}/migrations.tar.gz"
fetch SHA256SUMS                       "${TMP}/SHA256SUMS"

echo "校验 SHA256…"
( cd "$TMP" && sha256sum -c --ignore-missing SHA256SUMS ) || {
    echo "SHA256 校验失败，已中止。若上游更新了产物，请核对版本号。" >&2
    exit 1
}

echo "展开…"
mkdir -p "${ROOT}/backend/migrations" "${ROOT}/frontend"
install -m 0755 "${TMP}/caiyun-linux" "${ROOT}/backend/caiyun-linux"
tar xzf "${TMP}/migrations.tar.gz" -C "${ROOT}/backend/migrations" --strip-components=1 2>/dev/null \
    || tar xzf "${TMP}/migrations.tar.gz" -C "${ROOT}/backend/migrations"
tar xzf "${TMP}/frontend.tar.gz" -C "${ROOT}/frontend" --strip-components=1 2>/dev/null \
    || tar xzf "${TMP}/frontend.tar.gz" -C "${ROOT}/frontend"

echo
echo "完成。接下来："
echo "  cp .env.example .env   # 填好所有 CHANGE_ME"
echo "  sudo ./manage.sh up"
