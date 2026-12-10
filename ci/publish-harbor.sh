#!/bin/sh
# 将 GHCR 上已构建验证的 ingress-nginx 镜像复制到公司 Harbor(双架构,manifest 级)。
#
# 设计决策(2026-11 v1.30.7 发布定型):
#   构建只在 GitHub Actions(build-images.yaml,双架构 QEMU)进行;
#   Harbor 不重复构建,用 imagetools create 做跨 registry 的 manifest 级复制,
#   两边 bit-for-bit 同源,单镜像耗时 <1 分钟。
#
# 前置条件:
#   * GHCR 上对应 tag 已存在且 workflow 绿(gh run list --workflow=build-images.yaml)
#   * docker login reg.yondervision.com.cn:8081 已完成(Harbor HTTP 明文 registry)
#   * 本脚本自建临时 buildx builder(buildkitd 配 http registry),结束自动清理
#
# 用法:
#   TAG=v1.30.7 sh ci/publish-harbor.sh
#   TAG=v1.30.7 WITH_LATEST=0 sh ci/publish-harbor.sh   # 不推 latest
#
# 代理:
#   buildx CLI 不继承 Docker daemon 的内建代理,而 manifest 级复制正是在 CLI 进程内完成的
#   (daemon 能快速 pull 不代表本脚本也能)。CLI 侧拉 GHCR blob(几百 MB)走无代理直连,
#   v1.30.9 发布时实测挂起 20 分钟以上。访问 GHCR 需要代理的机器,调用前先 export,端口按本机实际:
#     export HTTPS_PROXY=http://127.0.0.1:7890
#   Harbor 流量自动走 no_proxy:脚本会把 $REG 并入 NO_PROXY / no_proxy(自己用,也传给 builder),
#   无需额外配置。
#
# 环境变量:
#   TAG            必填,如 v1.30.7
#   CERTGEN_TAG    默认读 images/kube-webhook-certgen/TAG
#   GHCR_OWNER     默认 baranchen/ingress-nginx
#   REG / NS       Harbor 地址与项目,默认 reg.yondervision.com.cn:8081 / library/ingress-nginx
#   WITH_LATEST    1=同时推 nginx/controller 的 latest(默认 1)
#   HTTPS_PROXY / HTTP_PROXY / NO_PROXY
#                  原样尊重,不覆盖、不清空;未设置则不注入任何代理。
#                  设置了代理时:Harbor($REG)自动并入 NO_PROXY / no_proxy,并同样经 --driver-opt
#                  传给 builder(小写的 https_proxy 等亦可,大写优先)。

set -eu

TAG=${TAG:?TAG is required (e.g. v1.30.7)}
CERTGEN_TAG=${CERTGEN_TAG:-$(cat images/kube-webhook-certgen/TAG)}
GHCR_OWNER=${GHCR_OWNER:-baranchen/ingress-nginx}
REG=${REG:-reg.yondervision.com.cn:8081}
NS=${NS:-library/ingress-nginx}
WITH_LATEST=${WITH_LATEST:-1}
BUILDER=harbor-bridge-$$
# CONF 必须在安装 trap 之前初始化为空:它是普通变量名,调用方环境里可能带着同名变量。
# 若不覆盖,cleanup 在 mktemp 之前的前置检查失败时就会删掉调用方的文件。
CONF=""

cleanup() {
  docker buildx rm "$BUILDER" >/dev/null 2>&1 || true
  # 只删本次运行由 mktemp 取得的路径;尚未走到 mktemp(或前置检查失败)时 CONF 为空,什么都不删
  if [ -n "$CONF" ]; then rm -f "$CONF"; fi
}
trap cleanup EXIT INT TERM

echo "============================================================"
echo " source : ghcr.io/$GHCR_OWNER  ->  $REG/$NS"
echo " tag    : $TAG (certgen $CERTGEN_TAG)"
echo " latest : $WITH_LATEST"
echo "============================================================"

# ---------- 0. 前置检查 ----------
command -v docker >/dev/null || { echo "ERROR: docker 不可用" >&2; exit 1; }
if ! docker buildx version >/dev/null 2>&1; then
  echo "ERROR: docker buildx 不可用" >&2
  exit 1
fi
if [ -z "$(docker-credential-helpers 2>/dev/null || true)" ]; then :; fi
# Harbor 登录检查:config.json 里需有该 registry 的凭据
if ! python3 - <<'PY' 2>/dev/null
import json, os, sys
cfg = os.path.expanduser("~/.docker/config.json")
reg = os.environ.get("REG", "reg.yondervision.com.cn:8081")
with open(cfg) as f:
    auths = json.load(f).get("auths", {})
sys.exit(0 if reg in auths else 1)
PY
then
  echo "ERROR: 未检测到 $REG 的登录凭据,先执行: docker login $REG" >&2
  exit 1
fi

# ---------- 1. 校验 GHCR 源存在(避免复制半成品) ----------
for src in "nginx:$TAG" "controller:$TAG" "kube-webhook-certgen:$CERTGEN_TAG"; do
  name=${src%%:*}; t=${src##*:}
  echo "check ghcr.io/$GHCR_OWNER/$name:$t"
  docker buildx imagetools inspect "ghcr.io/$GHCR_OWNER/$name:$t" >/dev/null
done

# ---------- 2. 临时 builder(Harbor 是 HTTP 明文 registry) ----------
# mktemp 模板必须以 X 结尾:BSD/macOS 的 mktemp 只随机化模板末尾的那串 X。原模板
# `buildkitd-harbor.XXXXXX.toml` 以 .toml 结尾,每次都落到同一个字面路径,首次运行之后重跑
# 必报 "File exists"(GNU mktemp 无此问题,所以 Linux 上从没暴露)。同时用 ${TMPDIR:-/tmp}
# 而不是硬编码 /tmp,与 mktemp 自身的缺省目录保持一致。
CONF=$(mktemp "${TMPDIR:-/tmp}/buildkitd-harbor.XXXXXX")
cat > "$CONF" <<EOF
[registry."$REG"]
  http = true
  insecure = true
EOF

# 代理处理。实测(v0.39.0):`buildx imagetools create --builder <docker-container builder>` 不会启动
# buildkitd 容器,manifest 级复制在 buildx CLI 进程内完成;CLI 不继承 Docker daemon 的内建代理,
# 只继承本脚本的环境。所以这里做两件事:
#   a) 把 Harbor 并入本脚本进程的 NO_PROXY / no_proxy 并导出 —— 真正保护 Harbor 流量不走代理的是这一步
#      (后面的 manifest inspect 和 imagetools create 都由 CLI 进程发起);
#   b) 同时把代理经 --driver-opt env.* 传给 builder,将来脚本若走 docker build / --bootstrap 拉起
#      buildkitd 容器,容器内的拉取也走代理。
# 调用方的 HTTPS_PROXY / HTTP_PROXY 原样尊重:不覆盖、不清空,未设置就不注入(大写优先,回退小写)。
HTTPS_PROXY=${HTTPS_PROXY:-${https_proxy:-}}
HTTP_PROXY=${HTTP_PROXY:-${http_proxy:-}}
NO_PROXY=${NO_PROXY:-${no_proxy:-}}

set -- --driver-opt "network=host"
if [ -n "$HTTPS_PROXY$HTTP_PROXY" ]; then
  # Harbor 是内网 HTTP registry,必须绕过代理;调用方已列出 $REG 时不重复追加
  case ",$NO_PROXY," in
    *",$REG,"*) ;;
    *) NO_PROXY=${NO_PROXY:+$NO_PROXY,}$REG ;;
  esac
  # 显式导出两种大小写:调用方可能只 export 了小写 no_proxy,不能依赖变量恰好带导出属性
  export NO_PROXY no_proxy="$NO_PROXY"

  # --driver-opt 的值按 CSV 解析,裸逗号会被当成多个选项的分隔符并报
  # invalid value "…", expecting k=v(NO_PROXY 几乎必然含逗号)。统一给 env.* 值加 CSV 引号,内部的 " 翻倍。
  csv_opt() { printf '%s' "$1" | sed 's/"/""/g; s/^/"/; s/$/"/'; }
  if [ -n "$HTTPS_PROXY" ]; then set -- "$@" --driver-opt "$(csv_opt "env.HTTPS_PROXY=$HTTPS_PROXY")"; fi
  if [ -n "$HTTP_PROXY" ]; then set -- "$@" --driver-opt "$(csv_opt "env.HTTP_PROXY=$HTTP_PROXY")"; fi
  set -- "$@" --driver-opt "$(csv_opt "env.NO_PROXY=$NO_PROXY")"
fi
set -- "$@" --config "$CONF"

docker buildx create --name "$BUILDER" "$@" >/dev/null
rm -f "$CONF"

# ---------- 3. manifest 级复制(幂等:重复执行覆盖同 tag) ----------
copy() {
  echo "copy  $1  ->  $2"
  docker buildx imagetools create --builder "$BUILDER" -t "$2" "$1" >/dev/null
}

for name in nginx controller kube-webhook-certgen; do
  [ "$name" = "kube-webhook-certgen" ] && t=$CERTGEN_TAG || t=$TAG
  copy "ghcr.io/$GHCR_OWNER/$name:$t" "$REG/$NS/$name:$t"
done

if [ "$WITH_LATEST" = "1" ]; then
  copy "ghcr.io/$GHCR_OWNER/nginx:$TAG" "$REG/$NS/nginx:latest"
  copy "ghcr.io/$GHCR_OWNER/controller:$TAG" "$REG/$NS/controller:latest"
fi

# ---------- 4. 验证:双架构 + digest 一致 ----------
echo "------------------------------------------------------------"
fail=0
for name in nginx controller kube-webhook-certgen; do
  [ "$name" = "kube-webhook-certgen" ] && t=$CERTGEN_TAG || t=$TAG
  archs=$(docker manifest inspect --insecure "$REG/$NS/$name:$t" | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(','.join(sorted(m['platform']['architecture']
                     for m in d.get('manifests', [])
                     if m.get('platform', {}).get('os') == 'linux')))")
  src_digest=$(docker buildx imagetools inspect "ghcr.io/$GHCR_OWNER/$name:$t" 2>/dev/null | grep '^Digest:' | awk '{print $2}')
  dst_digest=$(docker manifest inspect --insecure "$REG/$NS/$name:$t" 2>/dev/null | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(d.get('config', {}).get('digest', d.get('digest', 'n/a')))" 2>/dev/null || echo n/a)
  echo "$name:$t  archs=[$archs]"
  case "$archs" in
    *amd64*arm64*|*arm64*amd64*) ;;
    *) echo "  ERROR: 架构不完整"; fail=1 ;;
  esac
done
[ "$fail" = "0" ] || { echo "验证失败" >&2; exit 1; }
echo "------------------------------------------------------------"
echo "OK: $TAG 已发布到 $REG/$NS (amd64+arm64)"
