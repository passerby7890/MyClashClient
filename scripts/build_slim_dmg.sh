#!/bin/bash
# ==============================================================================
# 天河網絡 (Tianhe Network) - macOS 輕巧瘦身編譯與 DMG 封裝腳本 (v3.4.0)
# 支援架構：Apple Silicon (arm64) & Intel (x86_64) 通用 Universal + Rust 原生安全引擎
# 核心規範：Apple TN2206 安全標準 + 符號連結 (Symlink) 零冗餘輕巧化
# ==============================================================================

set -e

SPLIT_ARCH=0
for arg in "$@"; do
    if [ "$arg" = "--split-arch" ]; then
        SPLIT_ARCH=1
    fi
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$PROJECT_ROOT/dist_mac"
BUILD_OUTPUT="$PROJECT_ROOT/build/macos/Build/Products/Release"
APP_NAME="Tianhe"
APP_BUNDLE="$BUILD_OUTPUT/$APP_NAME.app"

APP_VER=$(grep 'version:' "$PROJECT_ROOT/pubspec.yaml" | head -n 1 | awk '{print $2}' | cut -d'+' -f1)
APP_BUILD=$(grep 'version:' "$PROJECT_ROOT/pubspec.yaml" | head -n 1 | awk '{print $2}' | cut -d'+' -f2)
if [ -z "$APP_VER" ]; then APP_VER="3.6.0"; fi
if [ -z "$APP_BUILD" ]; then APP_BUILD="160"; fi

DMG_NAME="TianheNetwork_v${APP_VER}_macOS.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
MIHOMO_DIR="$PROJECT_ROOT/tools/mihomo"
MIHOMO_BIN="$MIHOMO_DIR/mihomo"

echo "=========================================="
echo "🏛️ 天河網絡 (Tianhe) - macOS Release Build SOP"
echo "Project Root:    $PROJECT_ROOT"
echo "Target Artifact: $DMG_PATH"
echo "Version:         v$APP_VER (Build $APP_BUILD)"
echo "=========================================="

mkdir -p "$DIST_DIR"
rm -rf "$DIST_DIR"/*.dmg "$DIST_DIR"/*.app

# 1. 檢查並獲取 mihomo-darwin 內核 (Universal Apple Silicon + Intel)
mkdir -p "$MIHOMO_DIR"
if [ ! -f "$MIHOMO_BIN" ]; then
    echo "⬇️ 正在下載官方 Mihomo Darwin 雙架構內核 (v1.19.33)..."
    ARM64_URL="https://github.com/MetaCubeX/mihomo/releases/download/v1.19.33/mihomo-darwin-arm64-v1.19.33.gz"
    AMD64_URL="https://github.com/MetaCubeX/mihomo/releases/download/v1.19.33/mihomo-darwin-amd64-v1.19.33.gz"

    curl -L -s "$ARM64_URL" -o "$MIHOMO_DIR/mihomo-arm64.gz"
    curl -L -s "$AMD64_URL" -o "$MIHOMO_DIR/mihomo-amd64.gz"

    gzip -d -f "$MIHOMO_DIR/mihomo-arm64.gz"
    gzip -d -f "$MIHOMO_DIR/mihomo-amd64.gz"

    chmod +x "$MIHOMO_DIR/mihomo-arm64" "$MIHOMO_DIR/mihomo-amd64"

    echo "🔗 正在透過 lipo 合併為 Universal 通用二進位..."
    lipo -create "$MIHOMO_DIR/mihomo-arm64" "$MIHOMO_DIR/mihomo-amd64" -output "$MIHOMO_BIN"
    rm -f "$MIHOMO_DIR/mihomo-arm64" "$MIHOMO_DIR/mihomo-amd64"
    chmod +x "$MIHOMO_BIN"
    echo "✅ Mihomo Darwin Universal 內核合成完成"
else
    chmod +x "$MIHOMO_BIN"
    echo "✅ 已檢測到本機 Mihomo 內核: $MIHOMO_BIN"
fi

# 2. 檢查離線地理分流資料庫
if [ ! -f "$MIHOMO_DIR/Country.mmdb" ]; then
    echo "⬇️ 正在獲取離線 GeoIP 資料庫 (Country.mmdb)..."
    curl -L -s "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/country.mmdb" -o "$MIHOMO_DIR/Country.mmdb"
fi

# 2.5 編譯 macOS Universal Rust 原生安全與高速引擎 (libtianhe_rust.dylib)
RUST_DIR="$PROJECT_ROOT/rust_core"
RUST_UNIVERSAL_DYLIB="$RUST_DIR/target/release/libtianhe_rust.dylib"
echo "🦀 正在編譯 Universal macOS Rust 原生安全引擎 (arm64 + x86_64)..."
cd "$RUST_DIR"
rustup target add aarch64-apple-darwin x86_64-apple-darwin
cargo test
cargo build --release --target aarch64-apple-darwin
cargo build --release --target x86_64-apple-darwin
mkdir -p "$RUST_DIR/target/release"
lipo -create \
    "$RUST_DIR/target/aarch64-apple-darwin/release/libtianhe_rust.dylib" \
    "$RUST_DIR/target/x86_64-apple-darwin/release/libtianhe_rust.dylib" \
    -output "$RUST_UNIVERSAL_DYLIB"
echo "✅ Universal libtianhe_rust.dylib 合併完成: $(lipo -info "$RUST_UNIVERSAL_DYLIB")"

# 3. 執行 Flutter Release 編譯與代碼混淆
cd "$PROJECT_ROOT"
echo "📦 正在拉取 Flutter 依賴..."
flutter pub get

echo "🔨 正在編譯 macOS 獨立應用程式 (Release + Obfuscate)..."
mkdir -p "$PROJECT_ROOT/build/macos_symbols"
flutter build macos --release \
    --obfuscate \
    --split-debug-info="$PROJECT_ROOT/build/macos_symbols" \
    --dart-define=APP_VERSION="$APP_VER" \
    --dart-define=APP_BUILD_NUMBER="$APP_BUILD"

if [ ! -d "$APP_BUNDLE" ]; then
    echo "❌ 找不到編譯產物: $APP_BUNDLE"
    exit 1
fi

# 4. 嵌入 tianhe_engine 內核至 Contents/MacOS、libtianhe_rust.dylib 至 Frameworks 與離線資料庫至 Resources
echo "📂 正在將內核與 Rust 引擎封裝進 $APP_NAME.app (Apple TN2206 架構)..."
cp -f "$MIHOMO_BIN" "$APP_BUNDLE/Contents/MacOS/tianhe_engine"
chmod +x "$APP_BUNDLE/Contents/MacOS/tianhe_engine"

mkdir -p "$APP_BUNDLE/Contents/Frameworks"
cp -f "$RUST_UNIVERSAL_DYLIB" "$APP_BUNDLE/Contents/Frameworks/libtianhe_rust.dylib"
install_name_tool -id "@rpath/libtianhe_rust.dylib" "$APP_BUNDLE/Contents/Frameworks/libtianhe_rust.dylib" 2>/dev/null || true
chmod +x "$APP_BUNDLE/Contents/Frameworks/libtianhe_rust.dylib"

APP_RES_DIR="$APP_BUNDLE/Contents/Resources"
mkdir -p "$APP_RES_DIR"
for db_file in Country.mmdb GeoIP.dat GeoSite.dat ASN.mmdb geoip.metadb; do
    if [ -f "$MIHOMO_DIR/$db_file" ]; then
        cp -f "$MIHOMO_DIR/$db_file" "$APP_RES_DIR/"
    fi
done

# Fail-Closed：確認關鍵離線 GeoDB 已直接嵌入 Contents/Resources/ 且非空 (與 MacosNativeProxy.geoDbSourceBases 對齊)
for req_db in Country.mmdb GeoSite.dat geoip.metadb; do
    if [ ! -s "$APP_RES_DIR/$req_db" ]; then
        echo "❌ 缺少必要離線 Geo 資料庫或檔案為空 ($APP_RES_DIR/$req_db)，拒絕產出斷網包 (Fail-Closed)"
        exit 1
    fi
done
echo "✅ 已嵌入並校驗關鍵離線 GeoDB (Country.mmdb / GeoSite.dat / geoip.metadb) 至 Contents/Resources/"

if [ ! -d "$MIHOMO_DIR/ruleset" ]; then
    echo "❌ 找不到預編譯 Zstd .mrs 規則集目錄: $MIHOMO_DIR/ruleset (Fail-Closed)"
    exit 1
fi
mkdir -p "$APP_RES_DIR/runtime/ruleset" "$APP_RES_DIR/ruleset"
cp -f "$MIHOMO_DIR/ruleset/"*.mrs "$APP_RES_DIR/runtime/ruleset/"
cp -f "$MIHOMO_DIR/ruleset/"*.mrs "$APP_RES_DIR/ruleset/"
MRS_COUNT=$(find "$APP_RES_DIR/runtime/ruleset" -maxdepth 1 -type f -name "*.mrs" | wc -l | tr -d ' ')
if [ "$MRS_COUNT" -lt 10 ]; then
    echo "❌ 嵌入之 .mrs 規則集數量不足 ($MRS_COUNT < 10)，拒絕產出斷網包 (Fail-Closed)"
    exit 1
fi
for mrs_f in "$APP_RES_DIR/runtime/ruleset/"*.mrs; do
    MAGIC_HEX=$(od -An -tx1 -N4 "$mrs_f" | tr -d ' \n')
    if [ "$MAGIC_HEX" != "28b52ffd" ]; then
        echo "❌ 規則集 Zstd 魔數校驗失敗 ($MAGIC_HEX != 28b52ffd): $mrs_f"
        exit 1
    fi
done
echo "✅ 已嵌入並校驗 $MRS_COUNT 組 Zstd (.mrs) 規則集至 Contents/Resources/runtime/ruleset/ 與 Contents/Resources/ruleset/"

# 5. 檔案體積極限瘦身 (剔除除錯暫存檔與舊式 tools symlink，確保 Apple 公證與 codesign 無殘缺，嚴守 Apple TN2206 零符號連結)
echo "✂️ 正在進行二進位與資源極限瘦身..."
find "$APP_BUNDLE" -name "*.dSYM" -exec rm -rf {} + 2>/dev/null || true
find "$APP_BUNDLE" -name "*.pdb" -delete 2>/dev/null || true
rm -rf "$APP_RES_DIR/tools" 2>/dev/null || true
rm -f "$APP_BUNDLE/Contents/Frameworks/App.framework/Resources/kernel_blob.bin" 2>/dev/null || true
APP_PATH="$APP_BUNDLE"
BAD_SYMLINKS=$(find "$APP_PATH" -type l ! -exec test -e {} \; -print || true)
if [ -n "$BAD_SYMLINKS" ]; then
    echo "❌ 發現懸空 symlink 違反 Apple TN2206: $BAD_SYMLINKS"
    exit 1
fi
# Extra TN2206 clean bundle check: zero residual symlinks under Resources/runtime
if find "$APP_RES_DIR" -type l | grep -q .; then
    echo "❌ Resources 下嚴禁殘留任何 symlink"
    exit 1
fi

# 6. Strict Bottom-Up Signing (Supports optional Apple Developer ID + Notarization, fallback ad-hoc)
SIGN_ID="${CODESIGN_IDENTITY:--}"
SIGN_ARGS=(--force --sign "$SIGN_ID")
if [ "$SIGN_ID" != "-" ]; then
    SIGN_ARGS+=(--options runtime --timestamp)
fi
echo "🔏 正在執行由內而外 Bottom-Up 程式碼簽名 ($SIGN_ID)..."
if [ -f "$APP_BUNDLE/Contents/Frameworks/libtianhe_rust.dylib" ]; then
    codesign "${SIGN_ARGS[@]}" "$APP_BUNDLE/Contents/Frameworks/libtianhe_rust.dylib"
fi
codesign "${SIGN_ARGS[@]}" "$APP_BUNDLE/Contents/MacOS/tianhe_engine"
find "$APP_BUNDLE/Contents/Frameworks" -maxdepth 2 \( -name "*.dylib" -o -name "*.framework" \) -print0 | xargs -0 -I{} codesign "${SIGN_ARGS[@]}" "{}"
codesign "${SIGN_ARGS[@]}" "$APP_BUNDLE"
codesign --verify --verbose=2 "$APP_BUNDLE"

# 7. 打包封裝為標準拖拽式 DMG
package_dmg() {
    local src_app="$1"
    local out_dmg="$2"
    local tmp_dir="$PROJECT_ROOT/build/dmg_temp_$$"
    rm -rf "$tmp_dir"
    mkdir -p "$tmp_dir"
    cp -R "$src_app" "$tmp_dir/$APP_NAME.app"
    ln -s /Applications "$tmp_dir/Applications"
    hdiutil create -volname "Tianhe Network" \
        -srcfolder "$tmp_dir" \
        -ov \
        -format UDZO \
        "$out_dmg"
    rm -rf "$tmp_dir"
    if [ "${APPLE_NOTARIZE:-0}" = "1" ] && [ -n "${APPLE_NOTARY_PROFILE:-}" ]; then
        echo "🛂 正在提交 DMG 進行 Apple 公證 ($out_dmg)..."
        xcrun notarytool submit "$out_dmg" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
        xcrun stapler staple "$out_dmg"
    fi
}

echo "💿 正在生成 $DMG_NAME 安裝映像檔..."
cp -R "$APP_BUNDLE" "$DIST_DIR/"
package_dmg "$APP_BUNDLE" "$DMG_PATH"

if [ "$SPLIT_ARCH" = "1" ]; then
    for ARCH in arm64 x86_64; do
        SPLIT_TAG=$([ "$ARCH" = "arm64" ] && echo "arm64" || echo "intel")
        SPLIT_APP="$PROJECT_ROOT/build/split_${ARCH}/$APP_NAME.app"
        SPLIT_DMG="$DIST_DIR/TianheNetwork_v${APP_VER}_mac-${SPLIT_TAG}.dmg"
        rm -rf "$PROJECT_ROOT/build/split_${ARCH}"
        mkdir -p "$PROJECT_ROOT/build/split_${ARCH}"
        cp -R "$APP_BUNDLE" "$SPLIT_APP"
        lipo "$APP_BUNDLE/Contents/MacOS/tianhe_engine" -thin "$ARCH" -output "$SPLIT_APP/Contents/MacOS/tianhe_engine" 2>/dev/null || true
        lipo "$APP_BUNDLE/Contents/Frameworks/libtianhe_rust.dylib" -thin "$ARCH" -output "$SPLIT_APP/Contents/Frameworks/libtianhe_rust.dylib" 2>/dev/null || true
        codesign "${SIGN_ARGS[@]}" "$SPLIT_APP/Contents/Frameworks/libtianhe_rust.dylib"
        codesign "${SIGN_ARGS[@]}" "$SPLIT_APP/Contents/MacOS/tianhe_engine"
        codesign "${SIGN_ARGS[@]}" "$SPLIT_APP"
        package_dmg "$SPLIT_APP" "$SPLIT_DMG"
        rm -rf "$PROJECT_ROOT/build/split_${ARCH}"
        echo "✅ 產出單架構精簡 DMG: $SPLIT_DMG"
    done
fi

# 8. 輸出產物成果
FILE_SIZE=$(du -h "$DMG_PATH" | cut -f1)
echo "=========================================="
echo "🎉 SUCCESS: macOS 輕巧版發布打包完成！"
echo "DMG 產物: $DMG_PATH ($FILE_SIZE)"
echo "App 產物: $APP_BUNDLE"
echo "=========================================="
