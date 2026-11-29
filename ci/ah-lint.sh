#!/bin/sh
# 本地运行 artifacthub 的 `ah lint`,与 CI「Chart / Lint」job 用同一个二进制、同一版本。
#
# 为什么需要它:
#   Chart.yaml 的 artifacthub.io/changes 注解有严格的引号规则(含 :{}[] 等字符必须加引号),
#   helm lint / helm unittest 都不检查它,只有 `ah lint` 查。v1.30.8 升级时一个未加引号的
#   冒号漏过本地门禁,推上去才红。
#
# 为什么在 Docker 里跑:
#   artifacthub 官方 release 只提供 linux/windows 包,没有 macOS 原生二进制。
#   在容器里跑 linux 包,本地与 CI 是 bit 级同一个二进制,结论一致。
#
# 用法:
#   sh ci/ah-lint.sh                 # 默认 charts/ingress-nginx
#   sh ci/ah-lint.sh path/to/chart
#
# 前置条件: docker 可用。到 GitHub 需要代理时设置 HTTPS_PROXY(脚本原样传进容器)。
set -eu

CHART_PATH="${1:-charts/ingress-nginx}"
AH_VERSION="1.20.0"
# SHA256 来自官方签名文件 ah_${AH_VERSION}_checksums.txt(与 ci.yaml 中写死的 amd64 值一致)
AH_SHA_AMD64="9027626f19ff9f3ac668f222917130ac885e289e922e1428bfd2e7f066324e31"
AH_SHA_ARM64="591cd912c1225d4f2c7f96d797c424a8c5b0e7aa87968a86737f796fc339720c"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHART_ABS="$(cd "${REPO_ROOT}/${CHART_PATH}" && pwd)"
case "${CHART_ABS}/" in
  "${REPO_ROOT}/"*) ;;
  *) echo "chart path must be inside the repository: ${CHART_PATH}" >&2; exit 2 ;;
esac
REL_PATH="${CHART_ABS#"${REPO_ROOT}"/}"

case "$(docker version --format '{{.Server.Arch}}' 2>/dev/null)" in
  aarch64|arm64) AH_ARCH="arm64"; AH_SHA="${AH_SHA_ARM64}" ;;
  x86_64|amd64)  AH_ARCH="amd64"; AH_SHA="${AH_SHA_AMD64}" ;;
  *) echo "cannot determine docker server architecture" >&2; exit 2 ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

URL="https://github.com/artifacthub/hub/releases/download/v${AH_VERSION}/ah_${AH_VERSION}_linux_${AH_ARCH}.tar.gz"
echo "downloading ${URL}"
if [ -n "${HTTPS_PROXY:-}${https_proxy:-}" ]; then
  PROXY="${HTTPS_PROXY:-${https_proxy:-}}"
  curl --fail -sSL --max-time 120 -x "${PROXY}" "${URL}" --output "${WORK}/ah.tar.gz"
else
  curl --fail -sSL --max-time 120 "${URL}" --output "${WORK}/ah.tar.gz"
fi

echo "${AH_SHA}  ${WORK}/ah.tar.gz" | shasum -a 256 --check --quiet || {
  echo "checksum mismatch for ah_${AH_VERSION}_linux_${AH_ARCH}.tar.gz" >&2
  echo "expected ${AH_SHA}" >&2
  echo "got      $(shasum -a 256 "${WORK}/ah.tar.gz" | cut -d' ' -f1)" >&2
  exit 3
}
tar -xzf "${WORK}/ah.tar.gz" -C "${WORK}" ah
chmod +x "${WORK}/ah"

# alpine 保持最小;仓库与二进制都只读挂载,参数与 CI 的 `ah lint --path charts/ingress-nginx` 一致。
# 退出码原样返回,这样它才能当门禁用。
set +e
docker run --rm --platform "linux/${AH_ARCH}" \
  -v "${REPO_ROOT}:/repo:ro" \
  -v "${WORK}/ah:/ah:ro" \
  -w /repo \
  --entrypoint /ah \
  alpine:3 \
  lint --path "${REL_PATH}"
RC=$?
set -e
echo "---"
echo "ah lint exit=${RC}"
exit "${RC}"
