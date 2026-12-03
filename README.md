# kylin-image

麒麟（Kylin）容器 OS 镜像的构建仓库，负责维护 dcsk 离线种子构建所依赖的
Kylin 构建容器镜像（`harbor-dev.insightst.com/library/kylin:v11-*`）。

> 按用户要求（INSI-16，2026-12-03）：**本仓库只放在本地，不托管到 GitLab**。
> （2026-12-03 曾误推到 `infra/kylin-image`，内容与本地一致，可忽略或删除。）

## 背景

dcsk 离线种子的 RPM 依赖闭包（repoquery 递归解析）必须在容器内跑与目标
OS 一致的 rpm/dnf 工具链，因此每个 Kylin OS 版本都需要一个对应的构建容器
OS 镜像（见 `dcsk-repo-server` 的 `config/download-manifests/kylin-*.yaml`
的 `defaultOsImage`）。

麒麟官方不发布公开容器镜像（发行以 ISO/整包为主），Docker Hub 无可信的
V11 tag，第三方 macrosan 只覆盖到 V10 SP3。V11 镜像只能从官方 yum 源
自制；本仓库即该自制链路的落点。

## 当前镜像资产

| tag | 架构 | 来源 | 状态 |
| --- | --- | --- | --- |
| `v11-2503`（manifest list） | amd64 + arm64 | 2026-12-03 本机双架构重建并推送，digest `sha256:3d4aaef6…`；amd64 digest `sha256:a3c1891f…`，arm64 digest `sha256:5f823c1c…` | 在用（kylin-v11-amd64/arm64 profile） |
| `v11-2503` | amd64（旧单层） | 2026-12-02 `dnf --installroot` + `docker import` 单层镜像，digest `sha256:8bfdf5c5…`，已被上面的 manifest list 取代 | 已被覆盖 |
| `v10-sp3-2403` | amd64/arm64 | 第三方 macrosan（V10 沿用，不归本仓库管） | 在用 |

arm64 层构建于本机（Debian + Docker 29 containerd 存储 + binfmt
qemu-aarch64-static），非原生机器。

## 构建方法

在本地开发机（x86_64 Docker 宿主）执行；aarch64 层依赖 binfmt_misc 的
qemu-aarch64-static（Docker 29 + containerd 存储自带；未注册时先
`docker run --privileged --rm tonistiigi/binfmt --install arm64`）：

```bash
# 干跑检查
KYLIN_V11_IMAGE_DRYRUN=1 ./build-kylin-v11-image.sh
KYLIN_V11_IMAGE_DRYRUN=1 BASEARCH=aarch64 ./build-kylin-v11-image.sh

# 真实构建 + 推送（amd64 / aarch64 各一次）
./build-kylin-v11-image.sh
BASEARCH=aarch64 ./build-kylin-v11-image.sh
PUSH=1 ./build-kylin-v11-image.sh                      # 构建后推送
```

原理（单脚本、宿主无关；宿主机不需要 rpm/dnf）：

1. 宿主 curl 拉取官方源 repomd/primary 元数据（update.cs2c.com.cn
   `NS/V11/2503/` base+updates，双架构同构），解析引导包下载路径并下载；
2. 辅助容器（现有 amd64 V11 镜像，V11 原生 dnf 4.16.2 + rpm 4.18.2）内，
   用 `dnf --installroot --forcearch=<arch>` 装出目标架构最小 rootfs：
   先装 kylin-release（官方 GPG key 随包落地），再装显式最小包集
   （~170 包，对齐原 282 包镜像的工具面，刻意不含 @core 组的
   kernel/firewalld/plymouth/initial-setup 等容器内无意义大件）；
   aarch64 目标时包的 %post scriptlet 由宿主 binfmt 的 qemu 执行；
3. 写入统一官方源配置（update.cs2c.com.cn，gpgcheck=1），
   `docker build --platform linux/<arch> --provenance=false` 为单架构
   多层镜像，`repo.url`/`repo.repomd.revision` 写入 label；
4. 双层就绪后 manifest create/push 合成 `v11-2503` manifest list。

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
| `IMAGE_NAME` | `harbor-dev.insightst.com/library/kylin` | 目标 Harbor 仓库 |
| `IMAGE_TAG` | `v11-2503` | 镜像 tag（arch 层加 `-<arch>` 后缀） |
| `PUSH` | `0` | 1 = 构建后推送 |
| `HELPER_IMAGE` | `library/kylin:v11-2503`（amd64） | 自举辅助容器 |
| `KEEP_ROOTFS` | `0` | 1 = 保留 rootfs 供检查（root 属主） |
| `CONTAINER_CMD` | `docker` | 可换 podman |
| `KYLIN_V11_IMAGE_DRYRUN` | `0` | 1 = 仅参数与依赖检查 |

## 构建前提

- x86_64 Docker 宿主；arm64 层需 binfmt_misc 已注册 `qemu-aarch64`
  （本机 Docker 29 已内置；`ls /proc/sys/fs/binfmt_misc/` 可查）。
- 辅助镜像 `library/kylin:v11-2503`（amd64）可拉取（自举 bootstrap 端）。
- 构建机可访问 `update.cs2c.com.cn` 与目标 Harbor。

## 待办

- [ ] 首次种子构建走一遍 arm64 profile（`kylin-v11-arm64`，full-closure），
      验证镜像在种子链路里真实可用（历史上 amd64 层已在 aliyun ECS 构建中
      验证过 [2/12]~[3/12] 阶段）
- [ ] 采集 V11 节点 rpm-qa 基线后收敛 arm64 profile 包量
- [ ] 如需严格复现，把 `BASE_URL`/`UPDATES_URL` 指向快照源
