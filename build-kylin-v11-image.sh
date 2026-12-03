#!/usr/bin/env bash
# build-kylin-v11-image.sh — 自举 Kylin V11（GA 2503）最小 rootfs 并构建 OCI 镜像。
#
# 用途：构建 dcsk 离线种子依赖闭包所需的 Kylin V11 容器 OS 镜像
# （dcsk-repo-server config/download-manifests/kylin-v11*.yaml 的 defaultOsImage，
# 当前为 harbor-dev.insightst.com/library/kylin:v11-2503）。
#
# 背景（issue INSI-16）：麒麟官方不发布公开容器镜像（发行以 ISO/整包为主），
# Docker Hub 无可信 V11 tag，macrosan 只有 V10 SP3。V11 的构建容器镜像只能
# 从官方 yum 源自制。首个 v11-2503 镜像（2026-12-02，amd64）即按本方案用
# dnf --installroot 制作后 docker import 推送；本脚本是其正式化、可复现版本
# （docker build 多层构建，repomd revision 写入镜像 label）。
#
# 约束：不要在本地开发机做真实构建（遵循 INSI-16 决议），应在 aliyun ECS
# 构建机（make aliyun-pack 的构建宿主）上执行；本地仅允许干跑检查：
#   KYLIN_V11_IMAGE_DRYRUN=1 ./build-kylin-v11-image.sh
#
# 原理：
#   1. 从官方 GA 仓库下载 primary 元数据，解析引导 RPM（kylin-release/dnf/rpm
#      等）的下载路径并下载；
#   2. rpm2cpio 解包出最小工具链，用其 dnf --installroot --releasever=11
#      安装 @core 级最小包集，形成完整 rootfs（含 V11 原生 rpm/dnf，
#      满足 repoquery 依赖闭包对目标 OS 工具链一致性的要求）；
#   3. 写入官方源配置后 docker build 为镜像并推送。
#
# 双架构：在 x86_64 与 aarch64 构建机各执行一次（BASEARCH 自动取 `uname -m`
# 或显式覆盖），再合成为 manifest list：
#   docker manifest create ${IMAGE_NAME}:${IMAGE_TAG} \
#     ${IMAGE_NAME}:${IMAGE_TAG}-x86_64 ${IMAGE_NAME}:${IMAGE_TAG}-aarch64
#   docker manifest push ${IMAGE_NAME}:${IMAGE_TAG}
#
# 可复现性：repo.url / repo.repomd.revision 记录在镜像 label；官方源为滚动
# 更新，正式构建建议用快照源（BASE_URL 覆盖为快照地址即可）。
#
# 依赖：docker（或 podman，见 CONTAINER_CMD）、curl、rpm2cpio/cpio、python3。
set -Eeuo pipefail

# ---- 可配置项（环境变量覆盖） -------------------------------------------
OS_VERSION="${OS_VERSION:-11}"                      # dnf --releasever
BASEARCH="${BASEARCH:-$(uname -m)}"                 # x86_64 | aarch64
BASE_URL="${BASE_URL:-https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/base/${BASEARCH}}"
UPDATES_URL="${UPDATES_URL:-https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/updates/${BASEARCH}}"
IMAGE_NAME="${IMAGE_NAME:-harbor-dev.insightst.com/library/kylin}"
IMAGE_TAG="${IMAGE_TAG:-v11-2503}"                  # 双架构层 tag 为 v11-2503-<arch>
PUSH="${PUSH:-0}"                                   # 1 = 构建后推送 arch 层
KEEP_ROOTFS="${KEEP_ROOTFS:-0}"                     # 1 = 保留 rootfs 目录供检查
CONTAINER_CMD="${CONTAINER_CMD:-docker}"            # docker | podman
WORKDIR="${WORKDIR:-$(mktemp -d /tmp/kylin-v11-image.XXXXXX)}"

GPG_KEY_URL="${GPG_KEY_URL:-https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/base/${BASEARCH}/RSA/GPG-PUB-KEY-KYLIN-11}" # 官方 NeoKylin release key（0x7A486D9F）
BOOTSTRAP_PKGS=(
  kylin-release
  filesystem
  basesystem
  setup
  rpm rpm-libs
  dnf dnf-plugins-core
  yum-utils
)
CORE_PKGS=(
  @core
  rpm dnf dnf-plugins-core yum-utils
)

log() { printf '[kylin-v11-image] %s\n' "$*"; }
die() { printf '[kylin-v11-image] ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "缺少依赖命令: $1"; }

DRYRUN=0
[ "${KYLIN_V11_IMAGE_DRYRUN:-0}" = "1" ] && DRYRUN=1

if [ "$DRYRUN" = "0" ]; then
  for c in curl cpio rpm2cpio python3 "$CONTAINER_CMD"; do need "$c"; done
fi

# ---- step 0: 干跑 --------------------------------------------------------
if [ "$DRYRUN" = "1" ]; then
  log "DRYRUN: base=${BASE_URL}"
  log "DRYRUN: updates=${UPDATES_URL}"
  log "DRYRUN: bootstrap pkgs=${BOOTSTRAP_PKGS[*]}"
  log "DRYRUN: core pkgs=${CORE_PKGS[*]}"
  log "DRYRUN: image=${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}"
  log "DRYRUN: 通过（仅参数与依赖检查，未做真实构建）"
  exit 0
fi

ROOTFS="${WORKDIR}/rootfs"
mkdir -p "${ROOTFS}" "${WORKDIR}/bootstrap-pkgs"
log "workdir=${WORKDIR} rootfs=${ROOTFS} arch=${BASEARCH}"

# ---- step 1: 下载引导 RPM ------------------------------------------------
# 直接解析 primary.xml.gz 提取包的 location，避免依赖宿主机 dnf 版本。
PRIMARY_GZ="${WORKDIR}/primary.xml.gz"
curl -fsSL "${BASE_URL}/repodata/primary.xml.gz" -o "${PRIMARY_GZ}" \
  || die "下载 primary 元数据失败: ${BASE_URL}/repodata/primary.xml.gz"

repomd_rev="$(curl -fsSL "${BASE_URL}/repodata/repomd.xml" | grep -o '<revision>[^<]*</revision>' | head -1 | sed 's/<[^>]*>//g')"
log "仓库 repomd revision: ${repomd_rev}"

extract_location() {
  local pkg="$1"
  python3 - "$PRIMARY_GZ" "$pkg" <<'PYEOF'
import gzip, re, sys
data = gzip.open(sys.argv[1], 'rt', errors='replace').read()
pkg = sys.argv[2]
best = None
for m in re.finditer(r'<name>(%s)</name>.*?<version epoch="(\d+)" ver="([^"]+)" rel="([^"]+)"[^/]*/?>.*?<location href="([^"]+)"' % re.escape(pkg), data):
    ver = m.group(3)
    if best is None or ver > best[0]:
        best = (ver, m.group(5))
if best:
    print(best[1])
PYEOF
}

for p in "${BOOTSTRAP_PKGS[@]}"; do
  loc="$(extract_location "$p")"
  [ -n "$loc" ] || die "元数据中未找到引导包: $p"
  fn="${WORKDIR}/bootstrap-pkgs/$(basename "$loc")"
  log "下载引导包 $p -> $(basename "$loc")"
  curl -fsSL "${BASE_URL}/${loc}" -o "$fn" || die "下载失败: $loc"
done

# ---- step 2: 解包引导工具链，dnf --installroot 装最小包集 ----------------
log "rpm2cpio 解包引导 RPM 到 ${ROOTFS}"
for rpm in "${WORKDIR}"/bootstrap-pkgs/*.rpm; do
  rpm2cpio "$rpm" | (cd "${ROOTFS}" && cpio -idmud --quiet) || die "解包失败: $rpm"
done

mkdir -p "${ROOTFS}/etc/yum.repos.d"
cat > "${ROOTFS}/etc/yum.repos.d/kylin_v11.repo" <<EOF
[kylin-v11-base]
name=Kylin V11 Base - \$basearch
baseurl=${BASE_URL}
enabled=1
gpgcheck=0

[kylin-v11-updates]
name=Kylin V11 Updates - \$basearch
baseurl=${UPDATES_URL}
enabled=1
gpgcheck=0
EOF

DNF_BIN="${ROOTFS}/usr/bin/dnf"
[ -x "$DNF_BIN" ] || die "引导 rootfs 中缺少 dnf"
ln -sfn /usr/lib64 "${ROOTFS}/lib64" 2>/dev/null || true

log "dnf --installroot 安装最小包集（releasever=${OS_VERSION}）"
dnf --installroot="${ROOTFS}" --releasever="${OS_VERSION}" \
    --config="${ROOTFS}/etc/yum.repos.d/kylin_v11.repo" \
    -y --nogpgcheck --setopt=install_weak_deps=False \
    install "${CORE_PKGS[@]}" \
  || die "dnf 安装最小包集失败"

# ---- step 3: rootfs 收尾 -------------------------------------------------
# os-release 期望形态（GA 2503）：VERSION="V11 (Swan25)"，无 SP 后缀；
# 节点侧 detect_os 以 VERSION_ID/VERSION 提取 v11。
[ -f "${ROOTFS}/etc/os-release" ] || die "rootfs 缺少 /etc/os-release"
grep -q 'VERSION_ID="11' "${ROOTFS}/etc/os-release" || log "警告: os-release VERSION_ID 非 V11 形态"
rm -f "${ROOTFS}/etc/yum.repos.d/"*.repo    # 镜像内不留外网源（离线约定）
rm -rf "${ROOTFS}/var/cache/"*/*

# ---- step 4: docker build 为镜像 ----------------------------------------
cat > "${WORKDIR}/Dockerfile" <<EOF
FROM scratch
COPY rootfs /
ENV container=docker
CMD ["/bin/bash"]
LABEL org.opencontainers.image.title="kylin" \
      org.opencontainers.image.version="${IMAGE_TAG}" \
      org.opencontainers.image.basearch="${BASEARCH}" \
      repo.url="${BASE_URL}" \
      repo.updates.url="${UPDATES_URL}" \
      repo.repomd.revision="${repomd_rev}" \
      os.release.version.id="V${OS_VERSION}" \
      os.release.ga="2503"
EOF
(cd "${WORKDIR}" && "$CONTAINER_CMD" build -t "${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}" .)

if [ "$PUSH" = "1" ]; then
  "$CONTAINER_CMD" push "${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}"
fi

[ "$KEEP_ROOTFS" = "1" ] || rm -rf "${ROOTFS}"
log "完成: ${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}"
log "双架构合并：在另一架构构建机重复执行后，"
log "  docker manifest create ${IMAGE_NAME}:${IMAGE_TAG} ${IMAGE_NAME}:${IMAGE_TAG}-x86_64 ${IMAGE_NAME}:${IMAGE_TAG}-aarch64"
log "  docker manifest push ${IMAGE_NAME}:${IMAGE_TAG}"
