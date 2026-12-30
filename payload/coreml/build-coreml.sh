#!/usr/bin/env bash
#
# build-coreml.sh — 构建并安装 CoreML ANE 加速后端（持久化）
#
# 把 whisper.cpp 编译到 ~/whisper-coreml/（启动盘，重启不丢失），
# 并编译 coreml_wrapper.dylib 供 Python ctypes 调用。
#
# 用法：
#   bash payload/coreml/build-coreml.sh
#
# 前置：
#   - Xcode Command Line Tools (cc, cmake, git)
#   - CoreML encoder 模型已放到 ~/Whisper-Input-Next/models/
#       ggml-large-v3-turbo-encoder.mlmodelc
#
set -euo pipefail

# ---------- 配置 ----------
PERSIST_DIR="${WHISPER_COREML_DIR:-$HOME/whisper-coreml}"
SRC_DIR="$PERSIST_DIR/whisper.cpp"
BUILD_DIR="$SRC_DIR/build"
WRAPPER_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/coreml_wrapper.c"
MODEL_DIR="${WHISPER_MODEL_DIR:-$HOME/Whisper-Input-Next/models}"

c()   { printf '\033[1;36m[coreml]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[coreml ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------- 前置检查 ----------
command -v git   >/dev/null 2>&1 || die "git 未安装 — 运行: xcode-select --install"
command -v cmake >/dev/null 2>&1 || die "cmake 未安装 — 运行: brew install cmake"
command -v cc    >/dev/null 2>&1 || die "cc 未找到 — 运行: xcode-select --install"
[ -f "$WRAPPER_SRC" ] || die "coreml_wrapper.c 未找到: $WRAPPER_SRC"

if ! ls "$MODEL_DIR"/*-encoder.mlmodelc >/dev/null 2>&1; then
  die "未找到 CoreML encoder 模型。请先下载：
    curl -L -o /tmp/encoder.zip \\
      https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-encoder.mlmodelc.zip
    unzip -q /tmp/encoder.zip -d '$MODEL_DIR/'
    # 注意：zip 解压后可能多一层嵌套目录，需把内层的 .mlmodelc 移动到 $MODEL_DIR/"
fi

# ---------- 1. 获取源码 ----------
mkdir -p "$PERSIST_DIR"
if [ -d "$SRC_DIR/.git" ]; then
  c "更新 whisper.cpp 源码 ..."
  git -C "$SRC_DIR" pull --ff-only 2>/dev/null || c "pull 失败，使用现有版本（继续）"
else
  c "克隆 whisper.cpp -> $SRC_DIR ..."
  git clone --depth 1 https://github.com/ggml-org/whisper.cpp.git "$SRC_DIR"
fi

# ---------- 2. 编译 whisper.cpp (CoreML) ----------
c "配置 CMake (WHISPER_COREML=1) ..."
cmake -B "$BUILD_DIR" -S "$SRC_DIR" \
  -DWHISPER_COREML=1 \
  -DCMAKE_BUILD_TYPE=Release >/dev/null

c "编译 whisper.cpp（首次可能需要几分钟）..."
cmake --build "$BUILD_DIR" -j"$(sysctl -n hw.ncpu)" >/dev/null

[ -f "$BUILD_DIR/bin/libwhisper.coreml.dylib" ] || die "CoreML 库未生成，检查 cmake 输出"
[ -f "$BUILD_DIR/bin/whisper-cli" ] || die "whisper-cli 未生成"

# ---------- 3. 编译 C 包装库 ----------
c "编译 coreml_wrapper.dylib ..."
cc -O3 -std=c11 \
  -I"$SRC_DIR/include" -I"$SRC_DIR/ggml/include" -I"$SRC_DIR/ggml" \
  -o "$BUILD_DIR/libcoreml_wrapper.dylib" \
  -shared "$WRAPPER_SRC" \
  -L"$BUILD_DIR/bin" -lwhisper \
  -framework CoreML -framework Foundation \
  -install_name @rpath/libcoreml_wrapper.dylib \
  -rpath "$BUILD_DIR/bin" \
  -current_version 1.0 -compatibility_version 1.0

# ---------- 4. 快速验证 ----------
c "验证安装 ..."
python3 - "$BUILD_DIR/libcoreml_wrapper.dylib" << 'PY'
import ctypes, sys
lib = ctypes.CDLL(sys.argv[1])
assert hasattr(lib, "whisper_coreml_init"), "符号缺失"
print("  ✅ 包装库可加载，符号完整")
PY

Model="$MODEL_DIR/ggml-large-v3-turbo.bin"
[ -f "$Model" ] || c "⚠️  未找到 ggml 模型: $Model （运行时请设置 WHISPER_MODEL_PATH）"

cat << BANNER

============================================================
 ✅ CoreML 后端安装完成
============================================================

 包装库: $BUILD_DIR/libcoreml_wrapper.dylib
 源码:   $SRC_DIR
 模型:   $MODEL_DIR

 说明:
   • rpath 已内置，运行时无需 DYLD_LIBRARY_PATH
   • 首次启动会编译 ANE 模型（约 30-40s），之后缓存生效（~0.5s）
   • 路径已持久化，重启不会丢失

 重启服务:
   launchctl kickstart -k gui/\$(id -u)/com.whisper-input-next.kit

 验证 CoreML 已生效:
   grep "CoreML ANE 后端可用" \\
     "$HOME/Whisper-Input-Next/logs/launchd.err.log"

============================================================
BANNER
