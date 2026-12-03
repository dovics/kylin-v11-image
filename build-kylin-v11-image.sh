#!/usr/bin/env bash
# build-kylin-v11-image.sh — 自举 Kylin V11（GA 2503）最小 rootfs 并构建 OCI 镜像（单脚本、单架构）。
#
# 用途：构建 dcsk 离线种子依赖闭包所需的 Kylin V11 构建容器 OS 镜像
# （dcsk-repo-server config/download-manifests/kylin-v11*.yaml 的 defaultOsImage，
# harbor-dev.insightst.com/library/kylin:v11-2503）。
#
# 设计（2026-12-03 重写，适配 Debian 开发机本地构建）：
#   - 不要求宿主机有 rpm/dnf/rpm2cpio：三步自举（primary.xml 解析引导包 →
#     rpm2cpio 解包工具链 → dnf --installroot 装 @core）整体在辅助容器内执行；
#   - 辅助容器固定用现有 V11 amd64 镜像（harbor-dev library/kylin:v11-2503，
#     V11 原生 dnf 4.16.2 + rpm 4.18.2）：它本身能跑在任意宿主上，且其原生
#     dnf 配合 --forcearch 可引导 aarch64 目标 rootfs（arm64 的 %post 脚本
#     由宿主 binfmt_misc 的 qemu-aarch64 处理，Docker 29 + containerd 存储
#     开箱即用；未注册时先执行：
#       docker run --privileged --rm tonistiigi/binfmt --install arm64）；
#   - 宿主只做 curl 下载与最后的 docker build，arm64/x86_64 用同一个脚本；
#   - GPG：官方仓库元数据不带 key 文件，脚本从 kylin-release 包提取
#     /etc/pki/rpm-gpg/RPM-GPG-KEY-kylin 放入 rootfs 供 dnf 验签；
#   - 最终镜像内写入官方源配置（对齐现存 amd64 v11-2503 的形态：构建链
#     依赖镜像自带源，种子构建侧目前没有源注入逻辑）。
#
# 约束（INSI-16）：按用户 2026-12-03 指示，kylin 镜像构建放在本地执行、
# 不托管到 GitLab；种子真实构建仍只在 aliyun ECS。
#
# 用法：
#   ./build-kylin-v11-image.sh                     # x86_64 层
#   BASEARCH=aarch64 ./build-kylin-v11-image.sh    # aarch64 层（需 qemu binfmt）
#   PUSH=1 ./build-kylin-v11-image.sh              # 构建后推送 arch 层
#   KEEP_ROOTFS=1 ./build-kylin-v11-image.sh       # 保留 rootfs 目录供检查
#   KYLIN_V11_IMAGE_DRYRUN=1 ./build-kylin-v11-image.sh
#
# 双架构合并（两个 arch 层都就绪后）：
#   export DOCKER_CLI_EXPERIMENTAL=enabled
#   docker manifest create ${IMAGE_NAME}:${IMAGE_TAG} \
#     --amend ${IMAGE_NAME}:${IMAGE_TAG}-x86_64 \
#     --amend ${IMAGE_NAME}:${IMAGE_TAG}-aarch64
#   docker manifest push ${IMAGE_NAME}:${IMAGE_TAG}
set -Eeuo pipefail

# ---- 可配置项（环境变量覆盖） -------------------------------------------
OS_VERSION="${OS_VERSION:-11}"                      # dnf --releasever
BASEARCH="${BASEARCH:-$(uname -m)}"                 # x86_64 | aarch64
BASE_URL="${BASE_URL:-https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/base/${BASEARCH}}"
UPDATES_URL="${UPDATES_URL:-https://update.cs2c.com.cn/NS/V11/2503/os/adv/lic/updates/${BASEARCH}}"
IMAGE_NAME="${IMAGE_NAME:-harbor-dev.insightst.com/library/kylin}"
IMAGE_TAG="${IMAGE_TAG:-v11-2503}"                  # arch 层 tag 为 v11-2503-<arch>
PUSH="${PUSH:-0}"                                   # 1 = 构建后推送 arch 层
HELPER_IMAGE="${HELPER_IMAGE:-harbor-dev.insightst.com/library/kylin:v11-2503}"
KEEP_ROOTFS="${KEEP_ROOTFS:-0}"                     # 1 = 保留 rootfs（root 属主，需容器内清理）
CONTAINER_CMD="${CONTAINER_CMD:-docker}"
WORKDIR="${WORKDIR:-$(mktemp -d /var/tmp/kylin-v11-image.XXXXXX)}"

# 注：V11（GA 2503）仓库没有 yum-utils（其能力由 dnf-plugins-core 提供）。
# 不用 @core 组：组里含 kernel/firewalld/plymouth/initial-setup 等无关大件
# 且 scriptlet（kylin 产品化配置、dracut）在容器里易失败；用显式最小包集，
# 对齐现存 282 包 amd64 v11-2503 镜像的工具面（依赖由 dnf 自动闭包）。
BOOTSTRAP_PKGS=(kylin-release filesystem basesystem setup rpm rpm-libs dnf dnf-plugins-core)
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
  log "DRYRUN: bootstrap pkgs=${BOOTSTRAP_PKGS[*]}"
  log "DRYRUN: core pkgs=${CORE_PKGS[*]}"
  log "DRYRUN: image=${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH} push=${PUSH}"
  log "DRYRUN: 通过（仅参数与依赖检查，未做真实构建）"
  exit 0
fi

for c in "$CONTAINER_CMD" curl python3; do need "$c"; done
[ "$(uname -m)" = "x86_64" ] || die "辅助容器方案假定 x86_64 宿主机（当前 $(uname -m)）"

WORK="${WORKDIR}"
ROOTFS="${WORK}/rootfs"
mkdir -p "${ROOTFS}" "${WORK}/pkgs"
log "workdir=${WORK} arch=${BASEARCH}"

# ---- step 1: 解析仓库元数据，定位引导 RPM ----------------------------------
curl -fsSL "${BASE_URL}/repodata/repomd.xml" -o "${WORK}/repomd.xml"
PRIMARY_HREF="$(python3 -c "import re;print(re.search(r'<data type=\"primary\">.*?<location href=\"([^\"]+)\"',open('${WORK}/repomd.xml').read(),re.S).group(1))")"
curl -fsSL "${BASE_URL}/${PRIMARY_HREF}" -o "${WORK}/primary.xml.gz"
REV="$(grep -o '<revision>[^<]*</revision>' "${WORK}/repomd.xml" | head -1 | sed 's/<[^>]*>//g')"
log "仓库 repomd revision: ${REV}"

python3 - "${WORK}/primary.xml.gz" "${WORK}/pkgs.txt" "${BOOTSTRAP_PKGS[@]}" <<'PYEOF'
import gzip, re, sys
data = gzip.open(sys.argv[1], 'rt', errors='replace').read()
pkgs = {}
for name in sys.argv[3:]:
    best = None
    # primary.xml 中 name/version/location 分行存放，必须 re.S 跨行匹配
    for m in re.finditer(
        r'<name>(%s)</name>.*?<version epoch="(\d+)" ver="([^"]+)" rel="([^"]+)"\s*/>.*?<location href="([^"]+)"'
        % re.escape(name), data, re.S):
        ver = m.group(3)
        if best is None or (ver, m.group(2)) > (best[0], best[1]):
            best = (ver, m.group(5))
    if best:
        pkgs[name] = best[1]
missing = [n for n in sys.argv[3:] if n not in pkgs]
if missing:
    sys.exit("bootstrap packages not found in repo metadata: %s" % ", ".join(missing))
with open(sys.argv[2], "w") as f:
    for n, loc in pkgs.items():
        f.write("%s %s\n" % (n, loc))
PYEOF
log "引导包解析完成: $(wc -l < "${WORK}/pkgs.txt") 个"

# ---- step 2: 宿主 curl 下载引导 RPM（kylin-release + 备用工具链） ------------
# 仅 kylin-release 会预装（落地 GPG key + 官方源配置），其余包由 dnf 从官方
# 源直接拉取（与预下载版本可能不同步，以元数据解析的为准）；备用包仅当
# helper 无 cpio 时才需要（现方案不需要，保留目录便于排查）。
while read -r name loc; do
  log "下载引导包 ${name} -> $(basename "${loc}")"
  curl -fsSL "${BASE_URL}/${loc}" -o "${WORK}/pkgs/$(basename "${loc}")"
done < "${WORK}/pkgs.txt"
mkdir -p "${WORK}/repos.d"
mv "${WORK}/pkgs.txt" "${WORK}/repos.d/" 2>/dev/null || true
# bootstrap 源配置（容器内 dnf --setopt=reposdir 指向这里，与目标 rootfs 隔离）
cat > "${WORK}/repos.d/kylin_v11_bootstrap.repo" <<EOF
[kylin-v11-base]
name=Kylin V11 Base - \$basearch
baseurl=${BASE_URL}
enabled=1
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-kylin

[kylin-v11-updates]
name=Kylin V11 Updates - \$basearch
baseurl=${UPDATES_URL}
enabled=1
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-kylin
EOF

# ---- step 3: 辅助容器内用 V11 原生 dnf --installroot 自举 -------------------
# 说明：不预先解包引导 RPM（arm64 的 ELF 无法在 x86_64 helper 内直接运行，
# 本机又无 rpm2cpio）——直接用 helper 自带的 V11 原生 dnf 装 kylin-release
# 等引导包：kylin-release 在目标 rootfs 里落官方源配置 + GPG key，其自身
# 与各包的 %post 脚本由 helper（x86_64）或 binfmt qemu（aarch64）执行。
log "辅助容器（${HELPER_IMAGE}）内自举 rootfs（目标 arch=${BASEARCH}）"
docker run --rm -i \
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
ROOTFS=/work/rootfs

# 3a. 独立 bootstrap 源（gpgcheck=1 全程验签，不用 helper 镜像自带的源配置）
mkdir -p "${ROOTFS}/etc/yum.repos.d" "${ROOTFS}/etc/pki/rpm-gpg"
cat > "${ROOTFS}/etc/yum.repos.d/kylin_v11_bootstrap.repo" <<EOF
[kylin-v11-base]
name=Kylin V11 Base - \$basearch
baseurl=${BASE_URL}
enabled=1
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-kylin

[kylin-v11-updates]
name=Kylin V11 Updates - \$basearch
baseurl=${UPDATES_URL}
enabled=1
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-kylin
EOF

# 3a. 装 kylin-release（带 GPG key 落地），后续包全部验签安装
rpm -q --root "${ROOTFS}" kylin-release 2>/dev/null || \
  dnf --installroot="${ROOTFS}" --releasever="${OS_VERSION}" --forcearch="${BASEARCH}" \
      --setopt=reposdir=/work/repos.d --nogpgcheck --setopt=install_weak_deps=False \
      -y install /work/pkgs/kylin-release-*.rpm
KEY="${ROOTFS}/etc/pki/rpm-gpg/RPM-GPG-KEY-kylin"
[ -s "$KEY" ] || { echo "kylin-release 未落地 GPG key" >&2; exit 1; }

# 3c. V11 原生 dnf --installroot 装显式最小包集（依赖自动闭包，gpg 验签）
dnf --installroot="${ROOTFS}" --releasever="${OS_VERSION}" --forcearch="${BASEARCH}" \
    --setopt=reposdir=/work/repos.d \
    -y --setopt=install_weak_deps=False install "${CORE_PKGS[@]}"

# 3e. 收尾：os-release 校验、清缓存与 bootstrap 源
grep -q 'VERSION_ID="V11"' "${ROOTFS}/etc/os-release" || { echo "os-release 非 V11 形态" >&2; exit 1; }
rm -rf "${ROOTFS}/var/cache/"*/* "${ROOTFS}/var/lib/dnf"/*
rm -f "${ROOTFS}/etc/yum.repos.d/kylin_v11_bootstrap.repo"
# kylin-release %post 还会按机写成 /etc/yum.repos.d/kylin_${BASEARCH}.repo
# （baseurl 指向 updates.kylinos.cn，与 update.cs2c.com.cn 等价但可达性差），
# 与内置源重复，一并清掉，只留统一写出的 kylin_v11.repo
rm -f "${ROOTFS}/etc/yum.repos.d/kylin_${BASEARCH}.repo"

# 3e. 写入镜像内置官方源（对齐现存 v11-2503 形态：构建链依赖镜像自带源，
# repo-server 侧目前无源注入逻辑）
cat > "${ROOTFS}/etc/yum.repos.d/kylin_v11.repo" <<EOF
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

echo "[inner] rootfs 包数: $(rpm --root=${ROOTFS} -qa | wc -l)"
INNER

# ---- step 5: docker build 为单架构镜像 --------------------------------------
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

# ---- step 6: 推送（可选）与清理 ---------------------------------------------
if [ "$PUSH" = "1" ]; then
  docker push "${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}"
fi

if [ "$KEEP_ROOTFS" != "1" ]; then
  # rootfs 由辅助容器 root 写出，宿主普通用户删不掉，用容器清理
  "$CONTAINER_CMD" run --rm -v "${WORK}:/work" "${HELPER_IMAGE}" \
    rm -rf /work/rootfs /work/pkgs /work/repos.d /work/primary.xml.gz /work/Dockerfile /work/.dockerignore
  rmdir "${WORK}" 2>/dev/null || true
fi
log "完成: ${IMAGE_NAME}:${IMAGE_TAG}-${BASEARCH}（workdir=${WORK}）"
