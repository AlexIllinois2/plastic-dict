#!/usr/bin/env bash
# 打包 AppImage: 组装 AppDir → linuxdeploy 收集动态库 → 输出单文件 AppImage
# 用法: 在 dev 容器内执行  bash tools/make_appimage.sh
#
# 说明:
#   - GUI 栈 (wgpu/winit) 运行时 dlopen 系统库 (libvulkan/wayland/X11),
#     无法做 musl 全静态; AppImage 是可移植与功能完整的最优解。
#   - 需要容器内有: cargo(rustup), patchelf, curl。
set -euo pipefail

# NixOS 宿主环境泄漏进 distrobox 会让容器 curl/ld 出错, 必须清掉
unset LD_LIBRARY_PATH LD_PRELOAD

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(grep -m1 '^version' Cargo.toml | sed 's/.*"\(.*\)".*/\1/')"
ARCH="$(uname -m)"                          # x86_64 / aarch64
APPIMAGE_NAME="plastic-dict-${VERSION}-${ARCH}.AppImage"
APPDIR="$ROOT/target/appdir"
BUILD="$ROOT/target/appimage-build"
BIN="$ROOT/target/release/plastic-dict"

# linuxdeploy 缓存 (官方 AppImage; 运行时先 --appimage-extract 解包执行)
LINUXDEPLOY="$BUILD/linuxdeploy-${ARCH}.AppImage"

mkdir -p "$BUILD"
if [ ! -x "$BIN" ]; then
  echo "==> cargo build --release"
  ~/.cargo/bin/cargo build --release
fi

if [ ! -x "$LINUXDEPLOY" ]; then
  echo "==> 下载 linuxdeploy"
  curl -fL -o "$LINUXDEPLOY" \
    "https://github.com/linuxdeploy/linuxdeploy/releases/download/continuous/linuxdeploy-${ARCH}.AppImage"
  chmod +x "$LINUXDEPLOY"
fi

echo "==> 组装 AppDir"
rm -rf "$APPDIR"
mkdir -p "$APPDIR/usr/bin" \
         "$APPDIR/usr/share/applications" \
         "$APPDIR/usr/share/icons/hicolor/256x256/apps" \
         "$APPDIR/usr/share/icons/hicolor/512x512/apps"
cp "$BIN" "$APPDIR/usr/bin/plastic-dict"
cp "$ROOT/tools/appimage/icon-256.png" "$APPDIR/usr/share/icons/hicolor/256x256/apps/plastic-dict.png"
cp "$ROOT/tools/appimage/icon-512.png" "$APPDIR/usr/share/icons/hicolor/512x512/apps/plastic-dict.png"

cat > "$APPDIR/usr/share/applications/plastic-dict.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=plastic-dict
GenericName=Dictionary
Comment=本地 MDX/MDD 词典 + 在线翻译 + 在线词典站
Exec=plastic-dict
Icon=plastic-dict
Categories=Dictionary;Office;Utility;
Keywords=dictionary;mdx;mdd;translate;
Terminal=false
StartupNotify=true
EOF

# type2 runtime 缓存 (appimagetool 打包时嵌入; 在线下载不稳定, 预先取好)
RUNTIME="$BUILD/runtime-${ARCH}"
if [ ! -x "$RUNTIME" ]; then
  echo "==> 下载 type2 runtime"
  curl -fL --retry 5 --retry-delay 3 --retry-all-errors -o "$RUNTIME" \
    "https://github.com/AppImage/type2-runtime/releases/download/continuous/runtime-${ARCH}"
  chmod +x "$RUNTIME"
fi

echo "==> linuxdeploy 收集动态库"
# 注: binfmt_misc 若注册了指向不存在文件的 appimage 处理器, AppImage 无法直接
# execve (--appimage-extract 也不行, 它本身就要先执行 runtime)。
# 因此按 Type-2 AppImage 的 squashfs 起始魔数 (hsqs) 偏移直接 unsquashfs 解包。
LINUXDEPLOY_RUN="$BUILD/squashfs-root/AppRun"
if [ ! -x "$LINUXDEPLOY_RUN" ]; then
  command -v unsquashfs >/dev/null || { echo "需要 squashfs-tools: sudo apt install squashfs-tools" >&2; exit 1; }
  OFFSET_OK=""
  for OFFSET in $(grep -abo 'hsqs' "$LINUXDEPLOY" | cut -d: -f1); do
    if (cd "$BUILD" && unsquashfs -q -f -o "$OFFSET" -d squashfs-root "$LINUXDEPLOY" >/dev/null 2>&1); then
      OFFSET_OK="$OFFSET"; break
    fi
  done
  [ -n "$OFFSET_OK" ] || { echo "linuxdeploy 解包失败" >&2; exit 1; }
fi

# -e/-d/-i: 二进制/desktop/icon 已放标准路径, linuxdeploy 会递归收集
# 依赖库并 patchelf 改写 RPATH 为 $ORIGIN 相对路径
"$LINUXDEPLOY_RUN" \
  --appdir "$APPDIR" \
  -e "$APPDIR/usr/bin/plastic-dict" \
  -d "$APPDIR/usr/share/applications/plastic-dict.desktop" \
  -i "$APPDIR/usr/share/icons/hicolor/512x512/apps/plastic-dict.png"

echo "==> appimagetool 打包"
# 直接调 plugin 自带的 appimagetool, 用预下载的 runtime (输出到 cwd)
APPIMAGETOOL="$BUILD/squashfs-root/plugins/linuxdeploy-plugin-appimage/usr/bin/appimagetool"
(cd "$ROOT" && "$APPIMAGETOOL" --runtime-file "$RUNTIME" "$APPDIR")

# appimagetool 按 <AppDir desktop 名>-<架构> 命名输出 (不带版本号), 统一改名
mv -f "$ROOT/plastic-dict-${ARCH}.AppImage" "$ROOT/$APPIMAGE_NAME"
echo "==> 完成: $ROOT/$APPIMAGE_NAME"
