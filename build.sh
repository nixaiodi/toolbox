#!/bin/bash
set -euo pipefail

# ============================================================
# 工具箱构建脚本
#
# 版本命名规则：
#   CFBundleShortVersionString = 主版本号（如 1.1.2）
#   CFBundleVersion            = mmddhh（月日时，如 080316 = 8月3日16时）
#   每次发版前在 源码/Toolbox/Info.plist 中同时更新这两个字段。
#
# 构建完成后需替换 /Applications/工具箱.app
# ============================================================

APP_NAME="工具箱"
BUNDLE_ID="com.toolbox.app"
BUILD_DIR="$(dirname "$0")"
SRC_DIR="$BUILD_DIR/源码/Toolbox"
EXT_DIR="$BUILD_DIR/源码/FinderSyncExtension"
TEST_DIR="$BUILD_DIR/源码/Tests"
APP_BUNDLE="$BUILD_DIR/安装包/当前版本/$APP_NAME.app"
BINARY="$APP_BUNDLE/Contents/MacOS/Toolbox"
mkdir -p "$(dirname "$APP_BUNDLE")"
TARGET="arm64-apple-macos14.2"
# SDK 钉在 MacOSX26.5（2026-09 踩坑）：CLT 6.4 自带的 MacOSX27.0 SDK 把 @State 等
# SwiftUI 特性改为宏实现，但其宏插件 libSwiftUIMacros.dylib 未随 CLT 分发（打包缺陷），
# 用 27.0 SDK 编译必炸 50+ 个「SwiftUIMacros plugin not found」连锁错误；
# 26.5 SDK 仍是传统实现，编译正常。恢复用 SDKROOT 环境变量（xcrun --show-sdk-path 会跟随）。
export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
COMPATIBILITY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-edgedock-compatibility-tests"

# Dynamically collect all Swift sources under Toolbox/.
# New files are picked up automatically (no manual registration needed).
# Tests live under 源码/Tests/, outside SRC_DIR, so they are naturally excluded from the app binary.
SOURCES=()
while IFS= read -r f; do SOURCES+=("$f"); done < <(find "$SRC_DIR" -name "*.swift" -type f | sort)
if [[ ${#SOURCES[@]} -eq 0 ]]; then
  echo "error: no Swift sources found under $SRC_DIR" >&2
  exit 1
fi

# Optimization flags: Release by default; TOOLBOX_DEBUG=1 enables #if DEBUG code paths.
SWIFT_OPTS=(-O)
if [[ "${TOOLBOX_DEBUG:-}" == "1" ]]; then
  SWIFT_OPTS=(-D DEBUG -O)
  echo "Debug mode: -D DEBUG enabled (debug logging active)"
fi

# Run the shared service lease registry check（共用服务引用计数底座）.
LEASE_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-servicelease-tests"
swiftc \
  "$SRC_DIR/Core/SharedServiceLeaseRegistry.swift" \
  "$TEST_DIR/SharedServiceLeaseTests.swift" \
  -o "$LEASE_TEST_BINARY"
"$LEASE_TEST_BINARY"
rm -f "$LEASE_TEST_BINARY"

# Run the shared retention cleanup policy gate（剪贴板与截图共用定时清理策略门禁）.
RETENTION_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-retention-tests"
swiftc \
  "$SRC_DIR/Core/RetentionCleanupPolicy.swift" \
  "$TEST_DIR/RetentionCleanupPolicyTests.swift" \
  -o "$RETENTION_TEST_BINARY"
"$RETENTION_TEST_BINARY"
rm -f "$RETENTION_TEST_BINARY"

# Run the clipboard filter, polling, and clothesline layout gates（晾衣绳剪贴板核心纯逻辑门禁）.
CLIP_FILTER_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-clipfilter-tests"
swiftc \
  "$SRC_DIR/Clipboard/ClipboardFilterPolicy.swift" \
  "$TEST_DIR/ClipboardFilterPolicyTests.swift" \
  -o "$CLIP_FILTER_TEST_BINARY"
"$CLIP_FILTER_TEST_BINARY"
rm -f "$CLIP_FILTER_TEST_BINARY"

CLIP_POLLING_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-clippolling-tests"
swiftc \
  "$SRC_DIR/Clipboard/ClipboardPollingPolicy.swift" \
  "$TEST_DIR/ClipboardPollingPolicyTests.swift" \
  -o "$CLIP_POLLING_TEST_BINARY"
"$CLIP_POLLING_TEST_BINARY"
rm -f "$CLIP_POLLING_TEST_BINARY"

CLIP_LAYOUT_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-cliplayout-tests"
swiftc \
  "$SRC_DIR/Clipboard/ClotheslineLayoutPolicy.swift" \
  "$TEST_DIR/ClotheslineLayoutPolicyTests.swift" \
  -o "$CLIP_LAYOUT_TEST_BINARY"
"$CLIP_LAYOUT_TEST_BINARY"
rm -f "$CLIP_LAYOUT_TEST_BINARY"

CLIP_PASTE_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-clippaste-tests"
swiftc \
  "$SRC_DIR/Clipboard/ClipboardPastePolicy.swift" \
  "$TEST_DIR/ClipboardPastePolicyTests.swift" \
  -o "$CLIP_PASTE_TEST_BINARY"
"$CLIP_PASTE_TEST_BINARY"
rm -f "$CLIP_PASTE_TEST_BINARY"

# Run the screenshot OCR policy gate（截图本地 OCR 语言锁定与排版门禁）.
SCREENSHOT_OCR_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-screenshot-ocr-tests"
swiftc \
  "$SRC_DIR/Screenshot/CaptureKit/ScreenshotOCRPolicy.swift" \
  "$TEST_DIR/ScreenshotOCRPolicyTests.swift" \
  -o "$SCREENSHOT_OCR_TEST_BINARY"
"$SCREENSHOT_OCR_TEST_BINARY"
rm -f "$SCREENSHOT_OCR_TEST_BINARY"

# Run the screenshot Translate policy gate（截图本地英译中英文过滤与段落聚合门禁）.
SCREENSHOT_TRANSLATE_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-screenshot-translate-tests"
swiftc \
  "$SRC_DIR/Screenshot/CaptureKit/ScreenshotOCRPolicy.swift" \
  "$SRC_DIR/Screenshot/CaptureKit/ScreenshotTranslatePolicy.swift" \
  "$TEST_DIR/ScreenshotTranslatePolicyTests.swift" \
  -o "$SCREENSHOT_TRANSLATE_TEST_BINARY"
"$SCREENSHOT_TRANSLATE_TEST_BINARY"
rm -f "$SCREENSHOT_TRANSLATE_TEST_BINARY"

# Run the long screenshot policy gate（纯手动长截图拼接/粘性剥离/几何门禁）.
LONG_SCREENSHOT_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-long-screenshot-tests"
swiftc \
  "$SRC_DIR/Screenshot/CaptureKit/LongScreenshotPolicy.swift" \
  "$TEST_DIR/LongScreenshotPolicyTests.swift" \
  -o "$LONG_SCREENSHOT_TEST_BINARY"
"$LONG_SCREENSHOT_TEST_BINARY"
rm -f "$LONG_SCREENSHOT_TEST_BINARY"

# Run the screen recording policy gate（录屏偶数尺寸/码率/双轨暂停偏移/屏蔽列表门禁）.
SCREEN_RECORD_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-screen-recording-tests"
swiftc \
  "$SRC_DIR/ScreenRecording/ScreenRecordingPolicy.swift" \
  "$TEST_DIR/ScreenRecordingPolicyTests.swift" \
  -o "$SCREEN_RECORD_TEST_BINARY"
"$SCREEN_RECORD_TEST_BINARY"
rm -f "$SCREEN_RECORD_TEST_BINARY"

# Run the screen recording edit policy gate（录屏预览剪辑/变速/导出路由与采样门禁）.
SCREEN_RECORD_EDIT_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-screen-recording-edit-tests"
swiftc \
  "$SRC_DIR/ScreenRecording/ScreenRecordingPolicy.swift" \
  "$SRC_DIR/ScreenRecording/ScreenRecordingEditPolicy.swift" \
  "$TEST_DIR/ScreenRecordingEditPolicyTests.swift" \
  -o "$SCREEN_RECORD_EDIT_TEST_BINARY"
"$SCREEN_RECORD_EDIT_TEST_BINARY"
rm -f "$SCREEN_RECORD_EDIT_TEST_BINARY"

# Run the screen recording annotation model gate（录屏批注模型/热键冲突/采样过滤门禁）.
SCREEN_RECORD_ANNOTATE_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-screen-recording-annotate-tests"
swiftc \
  "$SRC_DIR/Screenshot/HotkeyKit/HotkeyCombo.swift" \
  "$SRC_DIR/ScreenRecording/ScreenRecordingPolicy.swift" \
  "$SRC_DIR/ScreenRecording/ScreenRecordingAnnotationModel.swift" \
  "$TEST_DIR/ScreenRecordingAnnotationTests.swift" \
  -o "$SCREEN_RECORD_ANNOTATE_TEST_BINARY"
"$SCREEN_RECORD_ANNOTATE_TEST_BINARY"
rm -f "$SCREEN_RECORD_ANNOTATE_TEST_BINARY"

# Run the pure compatibility regression check before touching the running app.
# This protects the Xiaomi jump-peek rule from being silently removed during
# later EdgeDock refactors.
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockWindowCompatibility.swift" \
  "$TEST_DIR/EdgeDockWindowCompatibilityTests.swift" \
  -o "$COMPATIBILITY_TEST_BINARY"
"$COMPATIBILITY_TEST_BINARY"
rm -f "$COMPATIBILITY_TEST_BINARY"

# Run the AX value safety check. AXUIElementCopyAttributeValue 返回 .success
# 不等于值是 AXValue；类型不符时必须返回 nil，而不是返回 (0,0)/0×0 伪值
# 继续参与窗口匹配（2026-09-09 P0-3/P1-7 的修复资产）。
AX_HELPERS_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-axvaluehelpers-tests"
swiftc \
  "$SRC_DIR/Utils/AXValueHelpers.swift" \
  "$TEST_DIR/AXValueHelpersTests.swift" \
  -o "$AX_HELPERS_TEST_BINARY"
"$AX_HELPERS_TEST_BINARY"
rm -f "$AX_HELPERS_TEST_BINARY"

# Run the color index allocation check. 同一边缘内索引必须唯一（P1-9：
# 旧实现用「现有会话个数」当索引，取回中间会话后新窗口会撞号同色）。
COLOR_INDEX_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-colorindex-tests"
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockColorIndex.swift" \
  "$TEST_DIR/EdgeDockColorIndexTests.swift" \
  -o "$COLOR_INDEX_TEST_BINARY"
"$COLOR_INDEX_TEST_BINARY"
rm -f "$COLOR_INDEX_TEST_BINARY"

# Run the EdgeDock hit-strip geometry check（EDGE-HIT-1，李工 2026-10-22 报修）。
# 线条命中区收缩成「贴边 1pt」后，「鼠标纵向落在哪条线上」完全靠这份几何：
# 几何必须与视觉排版同源，否则会出现「看着点中了却取回别的窗口 / 点空」。
# 用例覆盖：命中宽度 1pt、index 0 在最上、条间 4pt 间距是死区、条带上下越界不命中。
STRIP_GEOMETRY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-stripgeometry-tests"
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockStripGeometry.swift" \
  "$TEST_DIR/EdgeDockStripGeometryTests.swift" \
  -o "$STRIP_GEOMETRY_TEST_BINARY"
"$STRIP_GEOMETRY_TEST_BINARY"
rm -f "$STRIP_GEOMETRY_TEST_BINARY"

# Run the EdgeDock activation-recall gate check（EDGE-MULTI-1，李工 2026-10-22 报修）。
# 点一条线会 activate 目标应用，激活通知若照常召回会把同应用其它吸附窗一起呼出；
# 判据必须门禁化：自激活回声抑制，Dock/⌘Tab 与过期标记照常召回。
ACTIVATION_GATE_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-activationgate-tests"
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockActivationGate.swift" \
  "$TEST_DIR/EdgeDockActivationGateTests.swift" \
  -o "$ACTIVATION_GATE_TEST_BINARY"
"$ACTIVATION_GATE_TEST_BINARY"
rm -f "$ACTIVATION_GATE_TEST_BINARY"

# Run the EdgeDock session-liveness policy check（EDGE-DEAD-1，李工 2026-12-03 报修）。
# 单窗关闭但 App 未退出时，必须通过 CGWindowListCreateDescriptionFromArray 识别死会话
# 并静默清理，绝不残留孤儿高亮条或误弹「窗口吸附异常，请重试」，同时不得误杀屏外/跨 Space 活窗。
SESSION_LIVENESS_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-sessionliveness-tests"
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockSessionLivenessPolicy.swift" \
  "$TEST_DIR/EdgeDockSessionLivenessPolicyTests.swift" \
  -o "$SESSION_LIVENESS_TEST_BINARY"
"$SESSION_LIVENESS_TEST_BINARY"
rm -f "$SESSION_LIVENESS_TEST_BINARY"

# Run the EdgeDock floating-orb policy check（EDGEDOCK-ORB-1）.
# 保护悬浮球展示门禁、左右半贴边静息态、归一化跨屏还原及气泡窗口防出屏几何。
ORB_POLICY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-orbpolicy-tests"
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockOrbPolicy.swift" \
  "$TEST_DIR/EdgeDockOrbPolicyTests.swift" \
  -o "$ORB_POLICY_TEST_BINARY"
"$ORB_POLICY_TEST_BINARY"
rm -f "$ORB_POLICY_TEST_BINARY"

# Run the EdgeDock window-level contract check（EDGE-MC-1，李工 2026-10-22 报修）。
# MC 检测把 CGWindowLevel 2...19 一律当 MC 覆盖窗；EdgeDock 的 overlay/命中条若落进
# 该区间，每次吸附/呼出都会产生假 MC 信号，最坏把 isMCActive 卡死数分钟 →
# 拖拽吸附整体失效（「再吸附不生效」）。所有 EdgeDock 窗口层级必须 >19。
WINDOW_LEVELS_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-windowlevels-tests"
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockWindowLevels.swift" \
  "$TEST_DIR/EdgeDockWindowLevelsTests.swift" \
  -o "$WINDOW_LEVELS_TEST_BINARY"
"$WINDOW_LEVELS_TEST_BINARY"
rm -f "$WINDOW_LEVELS_TEST_BINARY"

# Run the persistence schema check. 旧版本写入的吸附记录必须仍能整份解码
# （新增字段必须保持 Optional，否则升级后首次启动一个窗口都不恢复）。
PERSIST_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-persisted-session-tests"
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockPersistedSession.swift" \
  "$TEST_DIR/EdgeDockPersistedSessionTests.swift" \
  -o "$PERSIST_TEST_BINARY"
"$PERSIST_TEST_BINARY"
rm -f "$PERSIST_TEST_BINARY"

# Run the window-visibility policy check. EdgeDock 屏外救援契约：
# 停放窗口在屏外时必须能被判定并算回可见区（显示器热插拔后不留在屏外）。
POLICY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-policy-tests"
swiftc \
  "$SRC_DIR/Core/WindowVisibilityPolicy.swift" \
  "$TEST_DIR/WindowVisibilityPolicyTests.swift" \
  -o "$POLICY_TEST_BINARY"
"$POLICY_TEST_BINARY"
rm -f "$POLICY_TEST_BINARY"

# Run the MC close-match policy check（MDI-1b）。⌘W 关窗的判定逻辑是纯数学的，
# 但关错窗 = 丢数据，故必须门禁化：含真机失败样本（改前全部 abort → 必须全部
# close）与「真歧义 / 真窗被尺寸过滤 / 形状完全不像 / 32×32 兜底框」四类对抗
# 用例（必须 refuse，宁可吞键不关）。
CLOSE_MATCH_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-closematch-tests"
swiftc \
  "$SRC_DIR/Core/WindowCloseMatchPolicy.swift" \
  "$TEST_DIR/WindowCloseMatchPolicyTests.swift" \
  -o "$CLOSE_MATCH_TEST_BINARY"
"$CLOSE_MATCH_TEST_BINARY"
rm -f "$CLOSE_MATCH_TEST_BINARY"

# Run the external-display DDC packet gate（DISPLAY-1）。息屏指令的封包/校验和/
# 回包解析是纯逻辑，但错一位 = 显示器不认指令或解析出错误电源态，故必须门禁化：
# Set/Get VCP 的字节序、XOR 校验、开/关取值、合法回包与坏回包都必须钉死。
EXTERNAL_DISPLAY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-externaldisplay-tests"
swiftc \
  "$SRC_DIR/Core/ExternalDisplayDDCPacket.swift" \
  "$TEST_DIR/ExternalDisplayDDCPacketTests.swift" \
  -o "$EXTERNAL_DISPLAY_TEST_BINARY"
"$EXTERNAL_DISPLAY_TEST_BINARY"
rm -f "$EXTERNAL_DISPLAY_TEST_BINARY"

# Run the external-display soft-disconnect policy gate（DISPLAY-2）.
EXTERNAL_DISPLAY_CONN_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-externaldisplay-conn-tests"
swiftc \
  "$SRC_DIR/Core/ExternalDisplayConnectionPolicy.swift" \
  "$TEST_DIR/ExternalDisplayConnectionPolicyTests.swift" \
  -o "$EXTERNAL_DISPLAY_CONN_TEST_BINARY"
"$EXTERNAL_DISPLAY_CONN_TEST_BINARY"
rm -f "$EXTERNAL_DISPLAY_CONN_TEST_BINARY"

# Run the MC overlay window description gate（MC-FIX-1）。
# CGWindowListCreateDescriptionFromArray 要求传裸 CGWindowID 的 CFArray，
# 误传 [NSNumber] 会静默返回空数组导致 MC 检测与看门狗全面失效。
MC_OVERLAY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-mcoverlay-tests"
swiftc \
  "$SRC_DIR/Core/MCOverlayWindowPolicy.swift" \
  "$TEST_DIR/MCOverlayWindowPolicyTests.swift" \
  -o "$MC_OVERLAY_TEST_BINARY"
"$MC_OVERLAY_TEST_BINARY"
rm -f "$MC_OVERLAY_TEST_BINARY"

# Run the MC hover badge policy gate（MC-HUD-1）。
# 保护方案 D 停顿渐显胶囊：关闭热区仅限左侧圆钮（展开文字区绝不误关窗）、
# 快捷键开关联动、缩略图锚定与右边界钳制。
MC_BADGE_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-mcbadge-tests"
swiftc \
  "$SRC_DIR/Core/MissionControlBadgePolicy.swift" \
  "$TEST_DIR/MissionControlBadgePolicyTests.swift" \
  -o "$MC_BADGE_TEST_BINARY"
"$MC_BADGE_TEST_BINARY"
rm -f "$MC_BADGE_TEST_BINARY"

# Run the MC exit-effect policy gate（MC-EXIT-FX）.
# 保护 Metal Uniform 96 字节布局、元数据解析、画布几何与坐标换算契约。
MC_EXIT_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-mcexit-tests"
swiftc \
  "$SRC_DIR/Core/MCExitEffects/MCExitEffectPolicy.swift" \
  "$TEST_DIR/MCExitEffectPolicyTests.swift" \
  -o "$MC_EXIT_TEST_BINARY"
"$MC_EXIT_TEST_BINARY"
rm -f "$MC_EXIT_TEST_BINARY"

# Run the pure scroll-flip policy gate（SCROLL-PURE-1）.
# 保护设备归因回退、三字段写回顺序契约及 85ms 编码器物理回弹杂散去抖状态机。
SCROLL_FLIP_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-scrollflip-tests"
swiftc \
  "$SRC_DIR/Core/ScrollFlipPolicy.swift" \
  "$TEST_DIR/ScrollFlipPolicyTests.swift" \
  -o "$SCROLL_FLIP_TEST_BINARY"
"$SCROLL_FLIP_TEST_BINARY"
rm -f "$SCROLL_FLIP_TEST_BINARY"

# Run the scroll gesture phase gate.
# 保护 Tracking / Momentum 两段式手势相位序列契约。
SCROLL_PHASE_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-scrollphase-tests"
swiftc \
  "$SRC_DIR/Core/ScrollGesturePhase.swift" \
  "$TEST_DIR/ScrollGesturePhaseTests.swift" \
  -o "$SCROLL_PHASE_TEST_BINARY"
"$SCROLL_PHASE_TEST_BINARY"
rm -f "$SCROLL_PHASE_TEST_BINARY"

# Run the scroll smoothing & momentum engine gate.
# 保护两段惯性阻尼、首格像素保底、口径补偿及高速物理回弹去抖契约。
SCROLL_SMOOTH_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-scrollsmooth-tests"
swiftc \
  "$SRC_DIR/Core/ScrollGesturePhase.swift" \
  "$SRC_DIR/Core/ScrollSmoothingEngine.swift" \
  "$TEST_DIR/ScrollSmoothingEngineTests.swift" \
  -o "$SCROLL_SMOOTH_TEST_BINARY"
"$SCROLL_SMOOTH_TEST_BINARY"
rm -f "$SCROLL_SMOOTH_TEST_BINARY"

# Run the Finder enhancement policy gate（FINDER-ENHANCE-1：新建文件、重名防覆盖、剪切态、移动路径安全及 ⌘X/⌘V 保护）.
FINDER_POLICY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-finderpolicy-tests"
swiftc \
  "$SRC_DIR/FinderEnhancement/FinderEnhancementPolicy.swift" \
  "$TEST_DIR/FinderEnhancementPolicyTests.swift" \
  -o "$FINDER_POLICY_TEST_BINARY"
"$FINDER_POLICY_TEST_BINARY"
rm -f "$FINDER_POLICY_TEST_BINARY"

# Run the system monitor policy gate（3.0：CPU/内存/磁盘/网速纯逻辑算法、.app 聚合与进程保护名单）.
SYSMON_POLICY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-sysmonpolicy-tests"
swiftc \
  "$SRC_DIR/SystemMonitor/SystemMetricsPolicy.swift" \
  "$TEST_DIR/SystemMetricsPolicyTests.swift" \
  -o "$SYSMON_POLICY_TEST_BINARY"
"$SYSMON_POLICY_TEST_BINARY"
rm -f "$SYSMON_POLICY_TEST_BINARY"

# Run the app uninstaller policy gate（3.0：残留匹配、系统与自身保护、危险路径黑名单与 Shell 转义）.
UNINSTALL_POLICY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-uninstallpolicy-tests"
swiftc \
  "$SRC_DIR/SystemMonitor/AppUninstallerPolicy.swift" \
  "$TEST_DIR/AppUninstallerPolicyTests.swift" \
  -o "$UNINSTALL_POLICY_TEST_BINARY"
"$UNINSTALL_POLICY_TEST_BINARY"
rm -f "$UNINSTALL_POLICY_TEST_BINARY"

# Run the disk analyzer policy gate（3.0：APFS 跳过规则、危险路径保护、旭日图扇区与节点扣减）.
DISK_POLICY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-diskpolicy-tests"
swiftc \
  "$SRC_DIR/SystemMonitor/DiskAnalyzerPolicy.swift" \
  "$TEST_DIR/DiskAnalyzerPolicyTests.swift" \
  -o "$DISK_POLICY_TEST_BINARY"
"$DISK_POLICY_TEST_BINARY"
rm -f "$DISK_POLICY_TEST_BINARY"

# Run the junk cleaner policy gate（硬黑名单保护、更新残留/开发缓存分类、运行中匹配、删除路径越界防护）.
JUNK_POLICY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-junkpolicy-tests"
swiftc \
  "$SRC_DIR/SystemMonitor/JunkCleanerPolicy.swift" \
  "$TEST_DIR/JunkCleanerPolicyTests.swift" \
  -o "$JUNK_POLICY_TEST_BINARY"
"$JUNK_POLICY_TEST_BINARY"
rm -f "$JUNK_POLICY_TEST_BINARY"

# ============================================================
# 截图模块回归门禁（F3，原轻截图 SelfTest 并入）：
# 82 个像素级/坐标语义用例（外接屏基准、渲染方向、橡皮擦时序、序号回收等
# 五次坐标修正的守护资产）。Kit 源码 + 自测运行器独立编译运行，
# 任一失败即构建失败——防止截图几何回归静默入库。
# ============================================================
SCREENSHOT_SELFTEST_BIN="${TMPDIR:-/tmp}/toolbox-screenshot-selftest"
FS_KIT_SOURCES=()
while IFS= read -r f; do FS_KIT_SOURCES+=("$f"); done < <(find "$SRC_DIR/Screenshot/CaptureKit" "$SRC_DIR/Screenshot/HotkeyKit" "$SRC_DIR/Screenshot/AnnotateKit" -name "*.swift" -type f | sort)
if [[ ${#FS_KIT_SOURCES[@]} -eq 0 ]]; then
  echo "error: no screenshot kit sources found under $SRC_DIR/Screenshot" >&2
  exit 1
fi
# ⚠ 必须与主构建同 -target：缺省时宿主目标 ≥15.0 会把 CGDisplayCreateImage
# （快速通道兼容层，14.4 废弃、15.0 移除）从警告升级为硬错误。
swiftc \
  -target "$TARGET" \
  "${FS_KIT_SOURCES[@]}" \
  "$TEST_DIR/ScreenshotSelfTest/main.swift" \
  -o "$SCREENSHOT_SELFTEST_BIN"
if "$SCREENSHOT_SELFTEST_BIN" > "${TMPDIR:-/tmp}/toolbox-selftest-out.txt" 2>&1; then
  tail -2 "${TMPDIR:-/tmp}/toolbox-selftest-out.txt"
else
  echo "error: 截图模块 SelfTest 未全部通过，明细如下：" >&2
  cat "${TMPDIR:-/tmp}/toolbox-selftest-out.txt" >&2
  rm -f "$SCREENSHOT_SELFTEST_BIN"
  exit 1
fi
rm -f "$SCREENSHOT_SELFTEST_BIN"


# ============================================================
# 截图 UI 交互探针（F4-11/F4-12）：离屏窗口合成鼠标/滚轮事件，
# 回归「画完即选中+滚轮直调」、每工具参数槽位、滑条一步撤销、
# 直线/椭圆形态落库与椭圆环命中。UI 层全量源码参与编译。
# ============================================================
SCREENSHOT_UI_PROBE_BIN="${TMPDIR:-/tmp}/toolbox-ui-probe"
UI_SOURCES=()
while IFS= read -r f; do UI_SOURCES+=("$f"); done < <(find "$SRC_DIR/Screenshot" "$SRC_DIR/Core/ToolboxStorage.swift" "$SRC_DIR/Models/AppSettings.swift" "$SRC_DIR/Utils/Logger.swift" "$SRC_DIR/Utils/WindowBackingScale.swift" "$SRC_DIR/Utils/ClosureMenuItem.swift" "$SRC_DIR/UI/ToolboxLiquidGlass.swift" -name "*.swift" -type f ! -name "ScreenshotModule.swift" | sort)
if swiftc -target "$TARGET" "${UI_SOURCES[@]}" \
  "$TEST_DIR/ScreenshotUIProbe/main.swift" \
  -o "$SCREENSHOT_UI_PROBE_BIN" 2> "${TMPDIR:-/tmp}/toolbox-uiprobe-err.txt"; then
  if "$SCREENSHOT_UI_PROBE_BIN" > "${TMPDIR:-/tmp}/toolbox-uiprobe-out.txt" 2>&1; then
    tail -2 "${TMPDIR:-/tmp}/toolbox-uiprobe-out.txt"
  else
    echo "error: 截图 UI 探针未全部通过，明细如下：" >&2
    cat "${TMPDIR:-/tmp}/toolbox-uiprobe-out.txt" >&2
    rm -f "$SCREENSHOT_UI_PROBE_BIN"
    exit 1
  fi
else
  echo "error: 截图 UI 探针编译失败，明细如下：" >&2
  cat "${TMPDIR:-/tmp}/toolbox-uiprobe-err.txt" >&2
  rm -f "$SCREENSHOT_UI_PROBE_BIN"
  exit 1
fi
rm -f "$SCREENSHOT_UI_PROBE_BIN"

# Kill running app (match the executable path precisely, not any command line
# that merely contains the app name — avoids killing unrelated processes).
pkill -f "$APP_NAME.app/Contents/MacOS/Toolbox" 2>/dev/null || true
pkill -f "ToolboxFinderSync.appex/Contents/MacOS/ToolboxFinderSync" 2>/dev/null || true
sleep 0.5

# Clean and create app bundle
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

# Copy Info.plist
cp "$SRC_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# ============================================================
# 版本号硬性规则（李工 2026-08-21 明确，构建脚本机械强制）：
#   1. CFBundleShortVersionString（主版本号本体，当前 2.1.2）源文件任何人都
#      不得修改——本脚本不改写源 Info.plist。
#   2. CFBundleVersion（括号中的时间戳）= 月日时分 (mmddhhmm)，
#      每次打包由本脚本自动盖为当前时间，例如 11261530 = 11月26日15时30分。
#   3. 版本标签（李工 2026-09-16 裁定，见 PROJECT_CONVENTIONS.md §1.2）：
#      主线（main 分支打包）= 版本号.月日Z，例 2.1.2.1126Z
#      支线（task/* 等分支打包）= 版本号.月日beta，例 2.1.2.1126beta
#      盖到**产物内副本**的 CFBundleShortVersionString，源文件不回写。
# ============================================================
BUILD_STAMP="$(date +%m%d%H%M)"
BUILD_MMDD="$(date +%m%d)"
BASE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo '2.1.2')"
GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
if [[ "$GIT_BRANCH" == "main" ]]; then
  VERSION_SUFFIX="Z"
else
  VERSION_SUFFIX="beta"
fi
VERSION_LABEL="${BASE_VERSION}.${BUILD_MMDD}${VERSION_SUFFIX}"
plutil -replace CFBundleVersion -string "$BUILD_STAMP" "$APP_BUNDLE/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION_LABEL" "$APP_BUNDLE/Contents/Info.plist"
echo "Build stamp: ${BUILD_STAMP}（版本标签 ${VERSION_LABEL}，分支 ${GIT_BRANCH}，主版本号本体 ${BASE_VERSION} 不变）"

# Copy AppIcon
ICON_SRC="$SRC_DIR/Resources/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
  cp "$ICON_SRC" "$APP_BUNDLE/Contents/Resources/"
fi

# Copy built-in MC Exit Metal effects
EFFECTS_SRC="$SRC_DIR/Resources/Effects"
if [[ -d "$EFFECTS_SRC" ]]; then
  mkdir -p "$APP_BUNDLE/Contents/Resources/Effects"
  cp "$EFFECTS_SRC"/*.metal "$APP_BUNDLE/Contents/Resources/Effects/"
  if [[ -f "$EFFECTS_SRC/LICENSE-Exit-MIT.txt" ]]; then
    cp "$EFFECTS_SRC/LICENSE-Exit-MIT.txt" "$APP_BUNDLE/Contents/Resources/Effects/"
  fi
fi

# Compile
echo "Compiling ${#SOURCES[@]} Swift files..."
swiftc \
  -target "$TARGET" \
  -sdk "$(xcrun --show-sdk-path)" \
  -framework Cocoa \
  -framework FinderSync \
  -framework Metal \
  -framework MetalKit \
  -framework AVFoundation \
  -framework AVKit \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework VideoToolbox \
  "${SWIFT_OPTS[@]}" \
  -o "$BINARY" \
  "${SOURCES[@]}"

echo "Build succeeded: $BINARY"

# Build and sign embedded FinderSync extension (.appex) before signing outer app bundle
APPEX_BUNDLE="$APP_BUNDLE/Contents/PlugIns/ToolboxFinderSync.appex"
APPEX_BINARY="$APPEX_BUNDLE/Contents/MacOS/ToolboxFinderSync"
mkdir -p "$APPEX_BUNDLE/Contents/MacOS"
mkdir -p "$APPEX_BUNDLE/Contents/Resources/Templates"
cp "$EXT_DIR/Info.plist" "$APPEX_BUNDLE/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_STAMP" "$APPEX_BUNDLE/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION_LABEL" "$APPEX_BUNDLE/Contents/Info.plist"
if [[ -d "$EXT_DIR/Resources/Templates" ]]; then
  cp "$EXT_DIR/Resources/Templates"/* "$APPEX_BUNDLE/Contents/Resources/Templates/"
fi

swiftc \
  -target "$TARGET" \
  -sdk "$(xcrun --show-sdk-path)" \
  -parse-as-library \
  -Xlinker -e -Xlinker _NSExtensionMain \
  -framework Cocoa \
  -framework FinderSync \
  -module-name ToolboxFinderSync \
  "${SWIFT_OPTS[@]}" \
  -o "$APPEX_BINARY" \
  "$SRC_DIR/FinderEnhancement/FinderEnhancementPolicy.swift" \
  "$SRC_DIR/FinderEnhancement/FinderCutStateStore.swift" \
  "$EXT_DIR/ToolboxFinderSync.swift"

echo "Extension build succeeded: $APPEX_BINARY"

# Code sign (nested .appex first with Sandbox entitlements, then outer .app; errors must be visible, never swallowed)
SIGNING_IDENTITY="${TOOLBOX_SIGNING_IDENTITY:-Toolbox Developer}"
codesign --force --entitlements "$EXT_DIR/Entitlements.plist" --sign "$SIGNING_IDENTITY" "$APPEX_BUNDLE"
codesign --force --sign "$SIGNING_IDENTITY" "$APP_BUNDLE"
echo "Code signed ($SIGNING_IDENTITY)"

# Run if requested
if [[ "${1:-}" == "run" ]]; then
  echo "Launching $APP_NAME..."
  open "$APP_BUNDLE"
fi
