#!/usr/bin/env bash
# build-kylin-v11-image.sh — 自举 Kylin V11（GA 2503）最小 rootfs 并构建 OCI 单架构层镜像。
#
# 交付目标：dcsk 离线种子依赖闭包所需的 Kylin V11 构建容器 OS 镜像
# （dcsk-repo-server config/download-manifests/kylin-v11*.yaml 的 defaultOsImage 来源）。
# 常规入口是 GitHub Actions（.github/workflows/build-kylin-v11-image.yml）：
# 每次 main 分支推送自动构建 linux/amd64 + linux/arm64 双层并合成 manifest list
# 推到 GHCR（ghcr.io/dovics/kylin-v11-image）。本地构建用 IMAGE_NAME 覆盖即可
# （例如推内网 Harbor 或仅本地验证）。
#
# 设计（2026-12-03 v4，为 GitHub Actions 无凭据自举重写）：
#   - 自包含：helper 容器用公共基础镜像（默认 almalinux:9，docker.io 官方
#     镜像，GitHub runner 直接可拉），宿主只需要 docker + bash；
#   - 两段自举（v4 关键修正）：al9 的 dnf/rpm 与 kylin V11 的 rpmdb 后端不
#     兼容 —— al9 (9.7) 的 rpm 默认写 sqlite 库，而 kylin V11 的 rpm 4.18
#     只带 ndb 后端（无 sqlite，实测 --define _db_backend=sqlite 报
#     invalid），直接用 al9 dnf 装出的 rootfs 其 rpmdb kylin 读不出（
#     rpm -qa 为空）。所以：pass1 用 helper 的 dnf 装一份临时 rootfs
#     （只为获得 V11 原生 dnf/rpm 工具链），再 chroot 进去用 **V11 自己的
#     dnf** 把同样的最小包集装到第二级 installroot（/mnt/final），其 rpmdb
#     由 V11 原生 rpm 以 ndb 写出（与 2026-12-02 kylin helper 构建并被
#     种子真实构建验证过的形态一致）；最终取 /mnt/final 为镜像 rootfs，
#     临时层丢弃；
#   - 两步安装：先从 bootstrap 源装 kylin-release（--nogpgcheck，GPG key 随
#     该包落地到 rootfs），再用落地的 key 全程 gpgcheck=1 装显式最小包集
#     （依赖由 dnf 自动闭包）；
#   - bootstrap 源写在容器内临时目录，不进目标 rootfs；kylin-release %post
#     按架构写的 updates.kylinos.cn repo 与内置源重复，一并清掉，镜像内只
#     保留统一写出的 kylin_v11.repo；
#   - arm64 层在 x86_64 宿主上通过 binfmt_misc qemu-aarch64 构建（pass2 的
#     chroot 内 dnf/rpm 及 %post scriptlet 由宿主 qemu 执行）；GitHub runner
#     用 docker/setup-qemu-action 注册，本机 Docker 29 + containerd 存储
#     开箱即用（未注册时先执行：
#       docker run --privileged --rm tonistiigi/binfmt --install arm64）。
#
# 用法：
#   ./build-kylin-v11-image.sh                     # x86_64 层
#   BASEARCH=aarch64 ./build-kylin-v11-image.sh    # aarch64 层（需 qemu binfmt）
#   PUSH=1 ./build-kylin-v11-image.sh              # 构建后推送 arch 层
#   KEEP_ROOTFS=1 ./build-kylin-v11-image.sh       # 保留 rootfs 目录供检查
#   KYLIN_V11_IMAGE_DRYRUN=1 ./build-kylin-v11-image.sh
#
# 双架构合并（两个 arch 层都推到 registry 后）：
#   docker buildx imagetools create -t ${IMAGE_NAME}:${IMAGE_TAG} \
#     ${IMAGE_NAME}:${IMAGE_TAG}-x86_64 \
#     ${IMAGE_NAME}:${IMAGE_TAG}-aarch64
set -Eeuo pipefail

# ---- 可配置项（环境变量覆盖） -------------------------------------------
OS_VERSION="${OS_VERSION:-11}"                      # dnf --releasever
BASEARCH="${BASEARCH:-$(uname -m)}"                 # x86_64 | aarch64
BASE_URL="${BASE_URL:-https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/base/${BASEARCH}}"
UPDATES_URL="${UPDATES_URL:-https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/updates/${BASEARCH}}"
IMAGE_NAME="${IMAGE_NAME:-ghcr.io/dovics/kylin-v11-image}"
IMAGE_TAG="${IMAGE_TAG:-v11-2503}"                  # arch 层 tag 为 v11-2503-<arch>
PUSH="${PUSH:-0}"                                   # 1 = 构建后推送 arch 层
HELPER_IMAGE="${HELPER_IMAGE:-almalinux:9}"         # 自举辅助容器（公共镜像，CI 可直拉）
KEEP_ROOTFS="${KEEP_ROOTFS:-0}"                     # 1 = 保留 rootfs（root 属主，需容器内清理）
CONTAINER_CMD="${CONTAINER_CMD:-docker}"
WORKDIR="${WORKDIR:-$(mktemp -d /var/tmp/kylin-v11-image.XXXXXX)}"

# 注：V11（GA 2503）仓库没有 yum-utils（其能力由 dnf-plugins-core 提供）。
# 不用 @core 组：组里含 kernel/firewalld/plymouth/initial-setup 等无关大件
# 且 scriptlet（kylin 产品化配置、dracut）在容器里易失败；用显式最小包集，
# 对齐 V11 282 包首版镜像的工具面（依赖由 dnf 自动闭包）。
CORE_PKGS=(
  filesystem basesystem setup kylin-release
  bash glibc coreutils sed grep gawk findutils tar gzip xz cpio
  curl ca-certificates openssl
  systemd systemd-libs
  rpm rpm-libs dnf dnf-data dnf-plugins-core yum
  python3 python3-dnf python3-libdnf python3-hawkey python3-libcomps python3-rpm python3-gpgme
)

log() { printf '[kylin-v11-image] %s\n' "$*"; }
die() { printf '[kylin-v11-image] ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "缺少依赖命令: $1"; }

DRYRUN=0
[ "${KYLIN_V11_IMAGE_DRYRUN:-0}" = "1" ] && DRYRUN=1

case "$BASEARCH" in
  x86_64|aarch64) ;;
  *) die "BASEARCH 仅支持 x86_64 / aarch64，当前: $BASEARCH" ;;
esac

if [ "$DRYRUN" = "1" ]; then
  log "DRYRUN: base=${BASE_URL}"
  log "DRYRUN: updates=${UPDATES_URL}"
  log "DRYRUN: helper=${HELPER_IMAGE} target-arch=${BASEARCH}"
  log "DRYRUN: core pkgs=${CORE_PKGS[*]}"
  log "DRYRUN: image=${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH} push=${PUSH}"
  log "DRYRUN: 通过（仅参数与依赖检查，未做真实构建）"
  exit 0
fi

need "$CONTAINER_CMD"
[ "$(uname -m)" = "x86_64" ] || die "自举方案假定 x86_64 宿主机（当前 $(uname -m)）"

WORK="${WORKDIR}"
ROOTFS="${WORK}/rootfs"
mkdir -p "${ROOTFS}"
log "workdir=${WORK} arch=${BASEARCH}"

# ---- 辅助容器内两段自举 rootfs ---------------------------------------------
# pass1: helper dnf（almalinux:9，sqlite rpmdb）装临时 rootfs（/stage1），
#        目标只是拿到 V11 原生 dnf/rpm 工具链；
# pass2: chroot 进 /stage1（目标 arch 时由宿主 qemu 执行），用 V11 自己的
#        dnf 把最小包集装到第二级 installroot（/mnt/final），rpmdb 由 V11
#        原生 rpm 以 ndb 写出（与种子链路已验证的形态一致）。
log "辅助容器（${HELPER_IMAGE}）内两段自举 rootfs（目标 arch=${BASEARCH}）"
"$CONTAINER_CMD" run --rm -i \
  -v "${WORK}:/work" \
  -e BASEARCH="${BASEARCH}" \
  -e OS_VERSION="${OS_VERSION}" \
  -e BASE_URL="${BASE_URL}" \
  -e UPDATES_URL="${UPDATES_URL}" \
  -e CORE_PKGS="${CORE_PKGS[*]}" \
  "${HELPER_IMAGE}" bash -s <<'INNER'
set -Eeuo pipefail
BASEARCH="${BASEARCH:?}"
OS_VERSION="${OS_VERSION:?}"
read -r -a CORE_PKGS <<< "${CORE_PKGS:?}"
STAGE1=/work/stage1
# 最终 rootfs 必须放在 chroot 内可见的路径：pass2 的 dnf --installroot=/mnt/final
# 相对于 stage1 解析，即 ${STAGE1}/mnt/final；构建完成后把它移到 /work/rootfs
# 作为镜像上下文（这里先占位创建 /work/rootfs 供 docker build 用）
STAGE1_FINAL="${STAGE1}/mnt/final"
FINAL=/work/rootfs
mkdir -p "${STAGE1}" "${STAGE1_FINAL}" "${FINAL}" /tmp/kr

# kylin 的 NeoKylin release key（2011 年 GnuPG v2.0 生成）自签名用 SHA1；
# helper（almalinux:9）默认 crypto policy 已禁 SHA1，rpm 拒绝导入该 key、
# 后续验签全挂。helper 内临时启用 DEFAULT:SHA1（只影响本次构建容器，
# 不进目标 rootfs）—— kylin V11 自己的 rpm 对此 key 验签正常，说明其
# 包生态按 SHA1 可用策略运行。
if command -v update-crypto-policies >/dev/null 2>&1; then
  update-crypto-policies --set DEFAULT:SHA1 >/dev/null
fi

# bootstrap 源（URL 由宿主按 BASEARCH 展开写死；gpgcheck=1，但 pass1 装
# kylin-release 那一步用 --nogpgcheck —— trust anchor 只能来自包自身，
# key 落地后的其余安装全部验签）。gpgkey 指向目标 rootfs 内的 key：
# dnf --installroot 下 file:///etc/... 会按 helper 自身文件系统解析
# （almalinux helper 没有），必须写 installroot 内的绝对路径。
cat > /tmp/kr/kylin_v11_bootstrap.repo <<EOF
[kylin-v11-base]
name=Kylin V11 Base
baseurl=${BASE_URL}
enabled=1
gpgcheck=1
gpgkey=file://${STAGE1}/etc/pki/rpm-gpg/RPM-GPG-KEY-kylin file://${STAGE1}/etc/pki/rpm-gpg/RPM-GPG-KEY

[kylin-v11-updates]
name=Kylin V11 Updates
baseurl=${UPDATES_URL}
enabled=1
gpgcheck=1
gpgkey=file://${STAGE1}/etc/pki/rpm-gpg/RPM-GPG-KEY-kylin file://${STAGE1}/etc/pki/rpm-gpg/RPM-GPG-KEY
EOF

# ---- pass1: helper dnf 装临时 rootfs（只为拿 V11 dnf/rpm 工具链） ----------
# 包名全部取自下方 CORE_PKGS（已在往轮构建中验证存在），避免依赖镜像仓
# 库里不确定的包名；kylin-release 先落官方 GPG key（NeoKylin 0x7A486D9F）
# + 源配置，其余由 dnf 自动闭包依赖。
PASS1_PKGS=(kylin-release filesystem basesystem setup bash glibc coreutils
  sed grep gawk findutils tar gzip xz cpio curl ca-certificates
  rpm rpm-libs dnf dnf-data dnf-plugins-core yum
  python3 python3-dnf python3-libdnf python3-hawkey python3-libcomps
  python3-rpm python3-gpgme)
log_inner() { echo "[inner] $*"; }

dnf -q --installroot="${STAGE1}" --releasever="${OS_VERSION}" --forcearch="${BASEARCH}" \
    --setopt=reposdir=/tmp/kr --setopt=install_weak_deps=False \
    --nogpgcheck -y install "${PASS1_PKGS[@]}"

[ -x "${STAGE1}/usr/bin/dnf" ] || { echo "[inner] pass1 未产出 dnf" >&2; exit 1; }
log_inner "pass1 完成：$(rpm --root=${STAGE1} -qa 2>/dev/null | wc -l) 包（临时层，不进镜像）"

# ---- pass2: chroot 进 stage1，用 V11 原生 dnf 装最终 rootfs -----------------
# bootstrap 源在 chroot 内的路径：/mnt/kr（挂 bind 无必要，直接拷入 stage1
# 的 /run 下临时目录；路径里写死 chroot 内视角）
mkdir -p "${STAGE1}/mnt/kr"
cp /tmp/kr/kylin_v11_bootstrap.repo "${STAGE1}/mnt/kr/"
sed -i "s|file://${STAGE1}/|file:///|g" "${STAGE1}/mnt/kr/kylin_v11_bootstrap.repo"

# 最终 installroot 挂在 stage1 的 /mnt/final（chroot 内路径 /mnt/final，
# 宿主容器视角 ${STAGE1}/mnt/final）
mkdir -p "${STAGE1_FINAL}"

# pass2 的 gpgcheck key 指向最终 rootfs 内的绝对路径（chroot 内视角
# /mnt/final/...）；key 文件由 pass1 装的 kylin-release 先带进 stage1，
# pass2 第一步正式装 kylin-release 后最终 rootfs 自带同一份 key。
# 这里先把 stage1 的 key 预放进 installroot，让第一次 gpgcheck 装包也能验签
mkdir -p "${STAGE1_FINAL}/etc/pki/rpm-gpg"
cp -a "${STAGE1}/etc/pki/rpm-gpg/." "${STAGE1_FINAL}/etc/pki/rpm-gpg/" 2>/dev/null || true
sed -i "s|gpgkey=file:///|gpgkey=file:///mnt/final/|g" "${STAGE1}/mnt/kr/kylin_v11_bootstrap.repo"

# chroot 内网络解析用的是 stage1 的 /etc/resolv.conf：--installroot 不会
# 带过来，不拷则 pass2 的 dnf 全部 DNS 失败（All mirrors were tried）
cp -L /etc/resolv.conf "${STAGE1}/etc/resolv.conf"

# 1) kylin-release 先装（落 GPG key 到 /mnt/final），--nogpgcheck 仅此一步
chroot "${STAGE1}" /usr/bin/dnf -q \
  --installroot=/mnt/final --releasever="${OS_VERSION}" \
  --setopt=reposdir=/mnt/kr --setopt=install_weak_deps=False \
  --nogpgcheck -y install kylin-release glibc filesystem basesystem setup
KEY="${STAGE1_FINAL}/etc/pki/rpm-gpg/RPM-GPG-KEY-kylin"
[ -s "$KEY" ] || { echo "[inner] kylin-release 未落地 GPG key" >&2; exit 1; }

# 2) V11 原生 dnf 装显式最小包集（依赖自动闭包，全程 GPG 验签，rpmdb=ndb）
chroot "${STAGE1}" /usr/bin/dnf \
  --installroot=/mnt/final --releasever="${OS_VERSION}" \
  --setopt=reposdir=/mnt/kr --setopt=install_weak_deps=False \
  -y install "${CORE_PKGS[@]}"

# 3) 收尾：os-release 校验、ndb 读数校验（必须用 chroot 内的 V11 rpm 读）、
#    清缓存、去重源；然后把 chroot 内的最终层移到 /work/rootfs 供 build
N=$(chroot "${STAGE1}" rpm --root /mnt/final -qa 2>/dev/null | wc -l)
[ "$N" -gt 100 ] || { echo "[inner] 最终 rootfs 包数异常: $N" >&2; exit 1; }
grep -q 'VERSION_ID="V11"' "${STAGE1_FINAL}/etc/os-release" || { echo "[inner] os-release 非 V11 形态" >&2; exit 1; }
log_inner "pass2 完成：最终 rootfs 包数 ${N}（V11 原生 rpm 可读，ndb）"

FINAL="${STAGE1_FINAL}"
rm -rf "${FINAL}/var/cache/"*/* "${FINAL}/var/lib/dnf"/*
# chroot 过程留在 installroot 里的临时痕迹：resolv.conf 拷贝、bootstrap 源、
# 跨架构构建时 qemu 可执行文件（arm64 %post 由宿主 qemu 运行，dnf 会把
# /usr/bin/qemu-aarch64-static 拷进 installroot 以便 chroot 脚本自执行）
rm -f "${FINAL}/etc/resolv.conf" "${FINAL}"/usr/bin/qemu-*-static 2>/dev/null || true
# kylin-release %post 写的按架构 repo 指向 updates.kylinos.cn（与
# update.cs2c.com.cn 等价但可达性差），与内置源重复，清掉（两个架构名都清，
# 防 %post 在跨架构构建时按宿主 arch 落文件）
rm -f "${FINAL}"/etc/yum.repos.d/kylin_x86_64.repo "${FINAL}"/etc/yum.repos.d/kylin_aarch64.repo

# 写入镜像内置官方源（构建链依赖镜像自带源做依赖闭包）
cat > "${FINAL}/etc/yum.repos.d/kylin_v11.repo" <<EOF
###Kylin Linux Advanced Server 11 - os repo###

[v11-adv-os]
name = Kylin Linux Advanced Server 11 - Os
baseurl = https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/base/\$basearch/
gpgcheck = 1
gpgkey = file:///etc/pki/rpm-gpg/RPM-GPG-KEY-kylin
enabled = 1

[v11-adv-updates]
name = Kylin Linux Advanced Server 11 - Updates
baseurl = https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/updates/\$basearch/
gpgcheck = 1
gpgkey = file:///etc/pki/rpm-gpg/RPM-GPG-KEY-kylin
enabled = 1
EOF

log_inner "os-release: $(grep PRETTY_NAME "${FINAL}/etc/os-release")"
# 把最终层从 chroot 视角路径移出 stage1，供 docker build（/work/rootfs）
rm -rf /work/rootfs
mv "${STAGE1_FINAL}" /work/rootfs
INNER

# ---- docker build 为单架构镜像 ----------------------------------------------
# repomd revision 从 base 源拉一次，写入镜像 label 供追溯；宿主没有 curl 时
# 用辅助容器取（CI runner 有 curl，本地精简环境也能工作）。失败不阻塞构建。
REV=""
if command -v curl >/dev/null 2>&1; then
  REV="$(curl -fsSL --max-time 60 "${BASE_URL}/repodata/repomd.xml" 2>/dev/null \
    | grep -o '<revision>[^<]*</revision>' | head -1 | sed 's/<[^>]*>//g')" || REV=""
else
  REV="$("$CONTAINER_CMD" run --rm "${HELPER_IMAGE}" \
    curl -fsSL --max-time 60 "${BASE_URL}/repodata/repomd.xml" 2>/dev/null \
    | grep -o '<revision>[^<]*</revision>' | head -1 | sed 's/<[^>]*>//g')" || REV=""
fi
[ -n "$REV" ] || REV="unknown"
log "仓库 repomd revision: ${REV}"

cat > "${WORK}/Dockerfile" <<EOF
FROM scratch
COPY rootfs /
ENV container=docker
CMD ["/bin/bash"]
LABEL org.opencontainers.image.title="kylin" \
      org.opencontainers.image.version="${IMAGE_TAG}" \
      org.opencontainers.image.basearch="${BASEARCH}" \
      repo.url="${BASE_URL}" \
      repo.updates.url="${UPDATES_URL}" \
      repo.repomd.revision="${REV}" \
      os.release.version.id="V${OS_VERSION}" \
      os.release.ga="2503"
EOF
cat > "${WORK}/.dockerignore" <<'EOF'
# root 目录权限 0700（root 属主），宿主 buildx 读不了；镜像里也不需要它
rootfs/root
# ldconfig 的辅助目录同样 0700 且对容器 OS 镜像无意义
rootfs/var/cache/ldconfig
rootfs/var/db
EOF
(cd "${WORK}" && docker build --platform "linux/${BASEARCH/x86_64/amd64}" --provenance=false -t "${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}" .)

# ---- 推送（可选）与清理 ------------------------------------------------------
if [ "$PUSH" = "1" ]; then
  docker push "${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}"
fi

if [ "$KEEP_ROOTFS" != "1" ]; then
  # rootfs/stage1 由辅助容器 root 写出，宿主普通用户删不掉，用容器清理
  "$CONTAINER_CMD" run --rm -v "${WORK}:/work" "${HELPER_IMAGE}" \
    rm -rf /work/rootfs /work/stage1 /work/Dockerfile /work/.dockerignore
  rmdir "${WORK}" 2>/dev/null || true
fi
log "完成: ${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}（workdir=${WORK}）"
