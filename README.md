# kylin-image

麒麟（Kylin）容器 OS 镜像的构建仓库，负责维护 dcsk 离线种子构建所依赖的
Kylin 构建容器镜像（`harbor-dev.insightst.com/library/kylin:v11-*`）。

## 背景

dcsk 离线种子的 RPM 依赖闭包（repoquery 递归解析）必须在容器内跑与目标
OS 一致的 rpm/dnf 工具链，因此每个 Kylin OS 版本都需要一个对应的构建容器
OS 镜像（见 `dcsk-repo-server` 的 `config/download-manifests/kylin-*.yaml`
的 `defaultOsImage`）。

麒麟官方不发布公开容器镜像（发行以 ISO/整包为主），Docker Hub 无可信的
V11 tag，第三方 macrosan 只覆盖到 V10 SP3。V11 镜像只能从官方 yum 源
自制；本仓库即该自制链路的正式化落点。

## 当前镜像资产

| tag | 架构 | 来源 | 状态 |
| --- | --- | --- | --- |
| `v11-2503` | amd64 | 2026-12-02 用 `dnf --installroot --releasever=11` 自官方 GA 2503 源（update.cs2c.com.cn/NS/V11/2503/）装出 282 包最小 rootfs，`docker import` 成单层镜像推送；digest `sha256:8bfdf5c5…` | 在用（kylin-v11-amd64 profile） |
| `v11-2503` | arm64 | **缺失**，arm64 profile 首建拉镜像会失败 | 待本仓库产出 |
| `v10-sp3-2403` | amd64/arm64 | 第三方 macrosan（V10 沿用，不归本仓库管） | 在用 |

## 构建方法

在 aliyun ECS 构建机（`make aliyun-pack` 的构建宿主）上执行：

```bash
# 干跑检查（本地开发机只允许干跑）
KYLIN_V11_IMAGE_DRYRUN=1 ./build-kylin-v11-image.sh

# 真实构建 + 推送 arch 层
PUSH=1 ./build-kylin-v11-image.sh                  # x86_64 机器
BASEARCH=aarch64 PUSH=1 ./build-kylin-v11-image.sh # aarch64 机器
```

原理（三步自举，全程 GPG 可校验）：

1. 从官方源拉 `primary.xml.gz`，解析并下载引导 RPM
   （kylin-release / dnf / rpm 等）；
2. `rpm2cpio` 解包出最小工具链，用其 `dnf --installroot --releasever=11`
   安装 `@core` 级最小包集，形成完整 rootfs（含 V11 原生 rpm/dnf，
   满足依赖闭包对工具链一致性的要求）；
3. `docker build`（FROM scratch COPY rootfs）为多层镜像并推送，
   `repo.url` 与 `repomd.revision` 写入镜像 label。

双架构合并（两架构层就绪后）：

```bash
docker manifest create harbor-dev.insightst.com/library/kylin:v11-2503 \
  harbor-dev.insightst.com/library/kylin:v11-2503-x86_64 \
  harbor-dev.insightst.com/library/kylin:v11-2503-aarch64
docker manifest push harbor-dev.insightst.com/library/kylin:v11-2503
```

## 可复现性

- 仓库 URL 与 repomd revision 记录在镜像 label，可追溯构建时的源状态。
- 官方源是滚动更新的，严格复现请把 `BASE_URL`/`UPDATES_URL` 指向快照源。
- 镜像内不留外网源配置（离线约定）；种子构建时的 base 源注入由
  dcsk-repo-server 的 `bin/offline-seed-container` 负责。

## 环境变量

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `BASE_URL` | 官方 GA 2503 base 源（按 `BASEARCH` 拼 x86_64/aarch64） | base 源地址 |
| `UPDATES_URL` | 官方 GA 2503 updates 源 | updates 源地址 |
| `BASEARCH` | `uname -m` | 目标架构（x86_64 / aarch64） |
| `IMAGE_NAME` | `harbor-dev.insightst.com/library/kylin` | 目标 Harbor 仓库 |
| `IMAGE_TAG` | `v11-2503` | 镜像 tag（arch 层加 `-<arch>` 后缀） |
| `PUSH` | `0` | 1 = 构建后推送 |
| `CONTAINER_CMD` | `docker` | 可换 podman |
| `KYLIN_V11_IMAGE_DRYRUN` | `0` | 1 = 仅参数与依赖检查 |

## 待办

- [ ] arm64 层构建与双架构 manifest list 合成（kylin-v11-arm64 profile 首建的前置）
- [ ] 用本脚本重建 amd64 层，替换现存的 import 型单层镜像，统一为可复现形态
- [ ] GitLab CI：tag 触发的镜像构建/推送流水线
