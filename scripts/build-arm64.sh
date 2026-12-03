#!/usr/bin/env bash
# 从上游 3238614968/caiyun 源码原生构建后端二进制（自动支持 arm64 / amd64，自动套用 patches/*.patch）
#
# 用法：
#   ./scripts/build-arm64.sh                # 默认构建 master，自动识别本机架构
#   ./scripts/build-arm64.sh v1.1.2         # 指定上游 tag
#   ./scripts/build-arm64.sh master arm64   # 显式指定目标架构（arm64 或 amd64）
set -euo pipefail

REF="${1:-master}"
ARCH="${2:-}"
if [ -z "$ARCH" ]; then
  case "$(uname -m)" in
    aarch64|arm64) ARCH="arm64" ;;
    x86_64|amd64)  ARCH="amd64" ;;
    *) echo "不支持的 CPU 架构: $(uname -m)" >&2; exit 1 ;;
  esac
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "→ 克隆上游 3238614968/caiyun (${REF})…"
git clone --depth 1 --branch "$REF" https://github.com/3238614968/caiyun.git "$TMP/src"

for p in "$ROOT"/patches/*.patch; do
  [ -f "$p" ] || continue
  echo "→ 应用补丁: $(basename "$p")"
  git -C "$TMP/src" apply "$p"
done

BUILD_TIME="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
COMMIT="$(git -C "$TMP/src" rev-parse --short HEAD)"
UID_GID="$(id -u):$(id -g)"

DK="docker"
if [ "$(id -u)" != "0" ] && ! docker ps >/dev/null 2>&1; then
  DK="sudo docker"
fi

echo "→ 在 Go 容器内运行 auth 单元测试并编译 linux/${ARCH} 二进制…"
$DK run --rm \
  -v "$TMP/src/backend:/src" \
  -v "$ROOT/backend:/out" \
  -w /src \
  golang:1.26.11-alpine \
  sh -c "go test ./internal/core/auth/... && \
    CGO_ENABLED=0 GOOS=linux GOARCH=${ARCH} go build -trimpath \
      -ldflags \"-s -w -X caiyun/internal/version.Version=${REF}-patched -X caiyun/internal/version.Commit=${COMMIT} -X caiyun/internal/version.BuildTime=${BUILD_TIME}\" \
      -o /out/caiyun-linux ./cmd/caiyun && chmod 0755 /out/caiyun-linux && chown ${UID_GID} /out/caiyun-linux"

echo "✅ 完成: $ROOT/backend/caiyun-linux (${REF}-patched / linux/${ARCH} / commit ${COMMIT})"
