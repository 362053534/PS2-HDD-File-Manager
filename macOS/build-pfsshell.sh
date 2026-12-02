#!/bin/bash
# 从 362053534/pfsshell 源码编译 Monterey 通用工具，不依赖 Rosetta 执行交叉构建。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE="$(cd "${1:?请指定 pfsshell 源码目录}" && pwd)"
OUTPUT="${2:?请指定输出文件}"
export MACOSX_DEPLOYMENT_TARGET=12.0

# 所需导出、会话、分区保护和 put 行为均由 362053534/pfsshell 源码提供。
# 构建过程不修改源码。

mkdir -p "$(dirname "$OUTPUT")"
# 独立构建目录避免旧架构或旧部署目标的对象文件被复用。
WORK="$(mktemp -d "${TMPDIR:-/tmp}/apanet-pfsshell.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
for architecture in arm64 x86_64; do
  family="$architecture"
  if [[ "$architecture" == arm64 ]]; then family=aarch64; fi
  cat > "$WORK/$architecture.ini" <<EOF
[binaries]
c = 'clang'
ar = 'ar'
strip = 'strip'
[properties]
needs_exe_wrapper = true
[host_machine]
system = 'darwin'
cpu_family = '$family'
cpu = '$architecture'
endian = 'little'
[built-in options]
c_args = ['-arch', '$architecture', '-mmacosx-version-min=12.0']
c_link_args = ['-arch', '$architecture', '-mmacosx-version-min=12.0']
EOF
  meson setup "$WORK/$architecture" "$SOURCE" --cross-file "$WORK/$architecture.ini" \
    --buildtype=release -Denable_pfs2tar=false
  meson compile -C "$WORK/$architecture" pfsshell
 done
xcrun lipo -create "$WORK/arm64/pfsshell" "$WORK/x86_64/pfsshell" -output "$WORK/pfsshell"
python3 "$ROOT/check-compatibility.py" "$WORK/pfsshell"
cp "$WORK/pfsshell" "$OUTPUT"
chmod +x "$OUTPUT"
