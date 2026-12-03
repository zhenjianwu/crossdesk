#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
用法：build-all.sh [--help]

在 macOS 上并行构建 CrossDesk 的三个 Release 产物：
  server/  Ubuntu 22.04 对应架构的 Linux 服务端和管理界面资源
  ios/     arm64 真机用的未签名 CrossDeskMobile.app
  macos/   当前 Mac 架构的 CrossDesk .pkg 安装包

需要 Xcode、Xmake 3.1.1+、CMake、Python 3 和已启动的 Docker（含 Buildx）。
两个 Git 仓库默认放在同一个父目录。

可选环境变量：
  SERVER_DIR         服务端源码目录，默认使用同级的 crossdesk-server
  SERVER_ARCH        amd64 或 arm64，默认与当前 Mac 的架构对应
  SERVER_BASE_IMAGE  Ubuntu 22.04 基础镜像，默认从 AWS Public ECR 拉取
  MACOS_VERSION      安装包版本，默认读取桌面工程的 Xmake 配置
  OUTPUT_DIR         输出根目录，默认使用两个仓库所在目录下的 dist

每次执行创建独立的输出目录，logs/ 下保存各端的构建日志。
HELP
}

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
esac
if [[ $# -ne 0 ]]; then
    usage >&2
    exit 2
fi

[[ "$(uname -s)" == Darwin ]] || fail "请在装有 Xcode 的 Mac 上运行此脚本。"
case "$(uname -m)" in
    arm64) MAC_ARCH=arm64; PACKAGE_ARCH=arm64; NATIVE_SERVER_ARCH=arm64 ;;
    x86_64) MAC_ARCH=x86_64; PACKAGE_ARCH=x64; NATIVE_SERVER_ARCH=amd64 ;;
    *) fail "当前 Mac 的架构不受支持。" ;;
esac

CLIENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORKSPACE_DIR="$(dirname "$CLIENT_DIR")"
SERVER_DIR="${SERVER_DIR:-$WORKSPACE_DIR/crossdesk-server}"
SERVER_ARCH="${SERVER_ARCH:-$NATIVE_SERVER_ARCH}"
case "$SERVER_ARCH" in
    amd64|arm64) ;;
    *) fail "SERVER_ARCH 只接受 amd64 或 arm64。" ;;
esac
SERVER_DIR="$(cd "$SERVER_DIR" && pwd -P)" || fail "请通过 SERVER_DIR 指定服务端源码目录。"
[[ -f "$SERVER_DIR/xmake.lua" ]] || fail "服务端目录缺少 xmake.lua：$SERVER_DIR"

OUTPUT_DIR="${OUTPUT_DIR:-$WORKSPACE_DIR/dist}"
mkdir -p "$OUTPUT_DIR" "$CLIENT_DIR/.xmake"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd -P)"
BUILD_LOCK="$CLIENT_DIR/.xmake/build-all.lock"
mkdir "$BUILD_LOCK" 2>/dev/null || fail "无法创建构建锁：$BUILD_LOCK。若另一轮构建正在运行，请等它完成。"
trap 'rmdir "$BUILD_LOCK"' EXIT
RUN_DIR="$(mktemp -d "$OUTPUT_DIR/build.XXXXXX")"
mkdir "$RUN_DIR/logs"

build_server() (
    cd "$RUN_DIR"
    local_version="$(git -C "$SERVER_DIR" describe --tags --match 'v[0-9]*' --always --dirty)"

    # The repository's runtime Dockerfile expects a prebuilt server binary.
    # Match the Ubuntu baseline used by the server's build workflow.
    docker buildx build --platform "linux/$SERVER_ARCH" --progress plain \
        --build-arg SERVER_BASE_IMAGE \
        --build-arg "CROSSDESK_SERVER_VERSION=$local_version" \
        --output type=local,dest=.server -f - "$SERVER_DIR" <<'DOCKERFILE'
ARG SERVER_BASE_IMAGE=public.ecr.aws/docker/library/ubuntu:22.04
FROM ${SERVER_BASE_IMAGE} AS build
ENV DEBIAN_FRONTEND=noninteractive XMAKE_ROOT=y
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates gnupg software-properties-common git curl unzip build-essential perl pkg-config \
    && add-apt-repository -y ppa:xmake-io/xmake \
    && apt-get update && apt-get install -y --no-install-recommends xmake \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
COPY xmake.lua ./
COPY src/ ./src/
COPY tests/ ./tests/
COPY thirdparty/ ./thirdparty/
ARG CROSSDESK_SERVER_VERSION
RUN export GITHUB_REF_TYPE=tag GITHUB_REF_NAME="$CROSSDESK_SERVER_VERSION" \
    && xmake f -p linux -m release -y \
    && xmake b -y crossdesk_server \
    && mkdir /out \
    && install -m 755 build/linux/*/release/crossdesk_server /out/crossdesk_server \
    && cp -R src/admin/web /out/admin

FROM scratch
COPY --from=build /out/ /
DOCKERFILE

    [[ -x .server/crossdesk_server ]] || fail "未找到服务端二进制。"
    mv .server server
)

build_ios() (
    cd "$CLIENT_DIR"
    local_derived_data="$CLIENT_DIR/apps/ios/DerivedDataBuildAll"
    xcodebuild -project apps/ios/CrossDeskMobile.xcodeproj -scheme CrossDeskMobile \
        -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
        -derivedDataPath "$local_derived_data" ARCHS=arm64 \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO COMPILER_INDEX_STORE_ENABLE=NO build

    app="$local_derived_data/Build/Products/Release-iphoneos/CrossDeskMobile.app"
    xcrun lipo "$app/CrossDeskMobile" -verify_arch arm64
    mkdir "$RUN_DIR/ios"
    ditto "$app" "$RUN_DIR/ios/CrossDeskMobile.app"
)

build_macos() (
    cd "$CLIENT_DIR"
    version="${MACOS_VERSION:-$(awk '
        /^    option\("CROSSDESK_VERSION"\)/ { version_option = 1 }
        version_option && /set_default\("/ {
            split($0, fields, "\""); print fields[2]; exit
        }
    ' apps/desktop/xmake/options.lua)}"
    [[ "$version" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]] || fail "请通过 MACOS_VERSION 指定数字版本，例如 1.7.7。"

    "${XMAKE_BIN:-xmake}" f -p macosx -a "$MAC_ARCH" -m release -o build -y \
        --target_minver=14.0 --CROSSDESK_VERSION="$version" --USE_CUDA=false \
        --CROSSDESK_BUILD_DESKTOP=true --CROSSDESK_BUILD_CLI=false
    "${XMAKE_BIN:-xmake}" b -y crossdesk

    # The packager stages fixed filenames at its project root.
    package_root="$RUN_DIR/.macos-package"
    package_scripts="$package_root/apps/desktop/scripts/macos"
    trap 'rm -rf "$package_root"' EXIT
    mkdir -p "$package_scripts"
    ditto apps/desktop/scripts/macos "$package_scripts"
    ln -s "$CLIENT_DIR/build" "$package_root/build"
    ln -s "$CLIENT_DIR/apps/desktop/resources" "$package_root/apps/desktop/resources"
    bash "$package_scripts/pkg_$PACKAGE_ARCH.sh" "$version"

    package="$package_root/crossdesk-macos-$PACKAGE_ARCH-$version.pkg"
    [[ -s "$package" ]] || fail "未找到 macOS 安装包。"
    mkdir "$RUN_DIR/macos"
    mv "$package" "$RUN_DIR/macos/"
)

if [[ ! -f "$CLIENT_DIR/deps/submodules/minirtc/xmake.lua" ]]; then
    git -C "$CLIENT_DIR" submodule update --init --recursive
fi

printf '构建目录：%s\n' "$RUN_DIR"
targets=(server ios macos)
pids=()
for target in "${targets[@]}"; do
    "build_$target" >"$RUN_DIR/logs/$target.log" 2>&1 &
    pids+=("$!")
done

trap 'kill "${pids[@]}" 2>/dev/null || true; wait; exit 130' INT TERM
failed=0
for index in "${!targets[@]}"; do
    target="${targets[$index]}"
    if wait "${pids[$index]}"; then
        printf '完成 %s：%s/%s\n' "$target" "$RUN_DIR" "$target"
    else
        printf '失败 %s：%s/logs/%s.log\n' "$target" "$RUN_DIR" "$target" >&2
        failed=1
    fi
done
exit "$failed"
