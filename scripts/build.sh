#!/bin/bash
# LC-iOSNative 构建脚本：在 macOS 上用 Xcode 自带 clang 把 Sources/*.m
# 编成 arm64 动态库，产物 dist/LC-iOSNative_v<VERSION>.dylib。
#
# 注意：不要加 -rpath / 预置 LC_RPATH。LiveContainer 签名注入时会自己加，
# 重复的 LC_RPATH 会导致 dlopen 失败。
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p dist logs

VERSION="$(tr -d '[:space:]' < VERSION 2>/dev/null || true)"
if [[ -z "$VERSION" ]]; then
  echo "error: VERSION file is missing or empty" >&2
  exit 2
fi
OUTPUT="dist/LC-iOSNative_v${VERSION}.dylib"

build() {
  local sdk_path
  sdk_path="$(xcrun --sdk iphoneos --show-sdk-path)"
  echo "SDK: ${sdk_path}"
  echo "Version: ${VERSION}"
  echo "Output: ${OUTPUT}"

  shopt -s nullglob
  local sources=(Sources/*.m)
  shopt -u nullglob
  if [[ ${#sources[@]} -eq 0 ]]; then
    echo "error: no Objective-C sources found under Sources/" >&2
    return 2
  fi
  echo "Sources: ${sources[*]}"

  python3 scripts/check_floating_state.py
  rm -f "$OUTPUT" dist/LC-iOSNative_v"${VERSION}"_open*.dylib dist/LC-iOSNative_v"${VERSION}"_switch*.dylib
  local clang_status=0
  set -x
  xcrun --sdk iphoneos clang \
    -isysroot "$sdk_path" \
    -arch arm64 \
    -miphoneos-version-min=16.0 \
    -fobjc-arc \
    -fblocks \
    -Oz \
    -g0 \
    -fvisibility=hidden \
    -fvisibility-inlines-hidden \
    -Wl,-dead_strip \
    -dynamiclib \
    -install_name "@rpath/LC-iOSNative.dylib" \
    -framework UIKit \
    -framework Foundation \
    -framework CoreGraphics \
    -framework QuartzCore \
    -framework UniformTypeIdentifiers \
    -framework LocalAuthentication \
    -framework Security \
    -framework AVFoundation \
    -framework AVKit \
    -framework ImageIO \
    -framework PhotosUI \
    -framework WebKit \
    -lz \
    -I Sources \
    "${sources[@]}" \
    -o "$OUTPUT" || clang_status=$?
  set +x
  if [[ $clang_status -ne 0 || ! -f "$OUTPUT" ]]; then
    echo "error: clang link failed (exit ${clang_status})" >&2
    return 1
  fi
  if ! strip -x "$OUTPUT"; then
    echo "error: strip failed for ${OUTPUT}" >&2
    return 1
  fi
  
  ls -l dist/
  echo "BUILD OK -> ${OUTPUT}"
}

# 编译输出同时落日志；失败时把 error: 行单独打出来，
# 供 GitHub Actions workflow 转成 ::error:: 标注。
set +e
build 2>&1 | tee logs/build.log
status=${PIPESTATUS[0]}
set -e

if [[ $status -ne 0 ]]; then
  echo "----- build failed (exit ${status}), error lines -----" >&2
  grep -E 'error:' logs/build.log | head -n 20 >&2 || true
  exit "$status"
fi

# incomplete-implementation 曾对应真机问题，出现即判构建失败，不靠人工查日志。
if grep -q 'incomplete-implementation' logs/build.log; then
  echo "----- build failed: incomplete-implementation warnings -----" >&2
  grep -E 'incomplete-implementation' logs/build.log | head -n 20 >&2 || true
  exit 1
fi
