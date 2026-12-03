# kylin-v11-image

麒麟 Kylin V11 容器 OS 镜像的构建仓库，负责维护 dcsk 离线种子构建所依赖的
Kylin 构建容器镜像。托管在 GitHub `dovics/kylin-v11-image`，每次 main 分支
推送由 GitHub Actions 自动构建混合架构（linux/amd64 + linux/arm64）镜像并推
到 GitHub 容器镜像仓库 **GHCR**：

```
ghcr.io/dovics/kylin-v11-image:v11-2503            # manifest list（amd64 + arm64）
ghcr.io/dovics/kylin-v11-image:v11-2503-x86_64     # 单架构层
ghcr.io/dovics/kylin-v11-image:v11-2503-aarch64    # 单架构层
```

> 2026-12-03 迁移记录：镜像发布从内网 `harbor-dev.insightst.com/library/kylin`
> 改为 GHCR（用户指定）；仓库 upstream 为 `git@github.com:dovics/kylin-v11-image.git`。
> 注：本机出口 SSH:22 不通，push 走 `ssh://git@ssh.github.com:443/`。

## 背景

dcsk 离线种子的 RPM 依赖闭包（repoquery 递归解析）必须在容器内跑与目标
OS 一致的 rpm/dnf 工具链，因此每个 Kylin OS 版本都需要一个对应的构建容器
OS 镜像（见 `dcsk-repo-server` 的 `config/download-manifests/kylin-*.yaml`
的 `defaultOsImage`）。

麒麟官方不发布公开容器镜像（发行以 ISO/整包为主），Docker Hub 无可信的
V11 tag，第三方 macrosan 只覆盖到 V10 SP3。V11 镜像只能从官方 yum 源
自制；本仓库即该自制链路的落点。

## 镜像资产

| 镜像 | 架构 | 说明 |
| --- | --- | --- |
| `ghcr.io/dovics/kylin-v11-image:v11-2503` | amd64 + arm64 | **当前发布渠道**（manifest list，Actions 每次 main 推送重建） |
| `harbor-dev.insightst.com/library/kylin:v11-2503` | amd64 + arm64 | 2026-12-03 本机构建的历史版本，仍在用（repo-server 现行 profile 指向它；迁移仓库侧指向 GHCR 后废弃） |
| `harbor-dev.insightst.com/library/kylin:v10-sp3-2403` | amd64/arm64 | V10 沿用（第三方 macrosan 来源，不归本仓库管） |

## CI（GitHub Actions）

`.github/workflows/build-kylin-v11-image.yml`：每次 push 到 main 自动

1. 矩阵并行构建 `x86_64` / `aarch64` 单架构层（aarch64 由
   `docker/setup-qemu-action` 注册 binfmt 后在 x86_64 runner 上构建），
   推 `ghcr.io/dovics/kylin-v11-image:v11-2503-<arch>`；
2. 每个单架构层跑容器内 smoke test（boot / rpm & dnf 工具链 / dnf
   makecache 官方源可达 / repoquery 依赖闭包 / dnf download / rpm-qa
   queryformat）；
3. 双层就绪后 `docker buildx imagetools create` 合成 `v11-2503`
   manifest list 并推送。

GHCR 凭据用内置 `secrets.GITHUB_TOKEN`（`packages: write` 权限），无需配置
任何 secret。首次发布后如包可见性为 private，在 GitHub 包页面把它改为
public（repo-server 构建侧拉取更省事），或在拉取侧配置 GHCR 凭据。

## 本地构建

x86_64 Docker 宿主即可（元数据解析、RPM 下载、dnf 全部在 helper 容器内
执行，宿主机不需要 rpm/dnf/curl/python3）；aarch64 层依赖 binfmt_misc 已
注册 `qemu-aarch64`（Docker 29 + containerd 存储自带；未注册时先
`docker run --privileged --rm tonistiigi/binfmt --install arm64`）：

```bash
# 干跑检查
KYLIN_V11_IMAGE_DRYRUN=1 ./build-kylin-v11-image.sh
KYLIN_V11_IMAGE_DRYRUN=1 BASEARCH=aarch64 ./build-kylin-v11-image.sh

# 真实构建 + 推送（amd64 / aarch64 各一次；GHCR 需先 docker login ghcr.io）
./build-kylin-v11-image.sh
BASEARCH=aarch64 ./build-kylin-v11-image.sh
PUSH=1 ./build-kylin-v11-image.sh

# 双架构 manifest list
docker buildx imagetools create -t ghcr.io/dovics/kylin-v11-image:v11-2503 \
  ghcr.io/dovics/kylin-v11-image:v11-2503-x86_64 \
  ghcr.io/dovics/kylin-v11-image:v11-2503-aarch64
```

原理（单脚本、自包含）：

1. 辅助容器用公共基础镜像 `almalinux:9`（自带 dnf4 + rpm，公共镜像 CI
   可直拉）；
2. helper 内从麒麟官方源（update.cs2c.com.cn `NS/V11/2503/` base+updates，
   双架构同构）装出目标架构最小 rootfs：先装 kylin-release（官方 GPG key
   随包落地，仅此一步 `--nogpgcheck`），再全程 gpgcheck=1 装显式最小包集
   （~170 包，对齐首版 282 包镜像的工具面，刻意不含 @core 组的
   kernel/firewalld/plymouth/initial-setup 等容器内无意义大件）；
   aarch64 目标时包的 %post scriptlet 由宿主 binfmt 的 qemu 执行；
3. 写入统一官方源配置（update.cs2c.com.cn，gpgcheck=1），
   `docker build --platform linux/<arch> --provenance=false` 为单架构
   多层镜像，`repo.url`/`repo.repomd.revision` 写入 label；
4. 双层推送到 registry 后 manifest 合成 `v11-2503` manifest list
   （CI 自动；本地用 `docker buildx imagetools create`）。

## 可复现性

- 仓库 URL 与 repomd revision 记录在镜像 label，可追溯构建时的源状态。
- 官方源滚动更新，严格复现请把 `BASE_URL`/`UPDATES_URL` 指向快照源。
- 全程 GPG 验签（kylin-release 先导，NeoKylin key `0x7A486D9F`）。
- 镜像内保留官方源配置（种子构建容器依赖自带源拉依赖闭包）。

## 环境变量

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `BASEARCH` | `uname -m` | 目标架构（x86_64 / aarch64） |
| `BASE_URL` / `UPDATES_URL` | 官方 GA 2503 源（按 `BASEARCH` 拼） | base/updates 源地址 |
| `IMAGE_NAME` | `ghcr.io/dovics/kylin-v11-image` | 目标镜像仓库（本地推 Harbor 用 `IMAGE_NAME=harbor-dev.insightst.com/library/kylin`） |
| `IMAGE_TAG` | `v11-2503` | 镜像 tag（arch 层加 `-<arch>` 后缀） |
| `PUSH` | `0` | 1 = 构建后推送 arch 层 |
| `HELPER_IMAGE` | `almalinux:9` | 自举辅助容器（公共镜像，可换任意带 dnf 的镜像） |
| `KEEP_ROOTFS` | `0` | 1 = 保留 rootfs 供检查（root 属主） |
| `CONTAINER_CMD` | `docker` | 可换 podman |
| `KYLIN_V11_IMAGE_DRYRUN` | `0` | 1 = 仅参数与依赖检查 |

## 构建前提

- x86_64 Docker 宿主（CI：ubuntu-latest）；arm64 层需 binfmt_misc 已注册
  `qemu-aarch64`（CI 用 setup-qemu-action；本机 Docker 29 已内置，
  `ls /proc/sys/fs/binfmt_misc/` 可查）。
- 构建机可访问 `update.cs2c.com.cn`；推送时需目标 registry 凭据
  （GHCR 用 workflow 内置 token）。

## 待办

- [ ] 首次种子构建走一遍 arm64 profile（`kylin-v11-arm64`，full-closure），
      验证镜像在种子链路里真实可用
- [ ] 采集 V11 节点 rpm-qa 基线后收敛 arm64 profile 包量
- [ ] repo-server 侧 kylin-v11 profile 的 `defaultOsImage` 切到 GHCR
      （内网构建机需能拉 ghcr.io，或由 aliyun 构建侧同步进内网 registry）
- [ ] 如需严格复现，把 `BASE_URL`/`UPDATES_URL` 指向快照源
