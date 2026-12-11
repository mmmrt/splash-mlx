#!/bin/zsh
# SplashMLX 构建脚本
#  1) 编译 makeicons.swift，生成菜单栏三态图标 + 应用图标(AppIcon.icns)
#  2) 编译 main.swift 成常驻菜单栏的 .app（无窗口、无 Dock 图标）
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
# **直接构建进 /Applications**（而不是 ~/Applications）。
#
# 旧写法构建到 $HOME/Applications，再由人工拷到 /Applications —— 结果是两份同名 App
# 长期并存、版本不一定一致：`spotlight`/`open`/开机自启都可能命中旧的那份，出现
# 「代码改了、也重新构建了、菜单却没变」。构建到哪里，就应该只存在哪一份。
#
# 这需要当前用户对 /Applications 有写权限（admin 组默认有）。
APP_DIR="/Applications/SplashMLX.app"
BIN_DIR="$APP_DIR/Contents/MacOS"
RES_DIR="$APP_DIR/Contents/Resources"
OBJ_DIR="$SRC_DIR/.build"
SDK="$(xcrun --show-sdk-path)"

# ── 构建锁：build.sh **不是并发安全的** ─────────────────────────────────────
# [1/7] 的 `rm -rf "$OBJ_DIR" "$APP_DIR"` 之后是分步重建，两个 build.sh 同时跑时，
# 后者会删掉前者刚产出的二进制。症状极具误导性、且完全不指向真实原因：
#   · 脚本打印 `✅ Build complete`、exit 0
#   · 但 Contents/MacOS/ 是空的、Contents/ 下没有 _CodeSignature
#   · codesign -v 报 "bundle format unrecognized, invalid, or unsuitable"
#   · 所有 CLI 返回 127
# 2026-12-11 因为两人并行构建连踩两次，故加互斥。锁必须放在 [0/7] 之前 ——
# [0/7] 会 pkill 正在跑的实例、杀掉托管引擎，同样是互斥资源。
#
# `mkdir` 是原子的（POSIX），macOS 不带 flock 命令，这是最省事的互斥手段。
# 锁里记 pid 是为了处理 stale 锁：上次构建被 SIGKILL / 断电打断时会留下锁目录，
# 若不做接管，**一次崩溃就永久锁死本地构建**，用户只能自己去 /tmp 里翻。
LOCK="/tmp/splashmlx-build.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  holder=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
    echo "❌ another build.sh is already running (pid $holder)" >&2
    echo "   lock: $LOCK — wait for it to finish, or 'kill $holder' first." >&2
    echo "   (running two at once yields 'Build complete' with an empty MacOS/ dir)" >&2
    exit 1
  fi
  echo "⚠ stale build lock from dead pid ${holder:-<unknown>} — taking it over" >&2
  /bin/rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || { echo "❌ cannot acquire $LOCK" >&2; exit 1; }
fi
echo $$ > "$LOCK/pid"
# trap 用双引号让 $LOCK 立即展开：EXIT 触发时可能已进入别的上下文
trap "/bin/rm -rf '$LOCK'" EXIT INT TERM

# 先退掉正在运行的实例，再重建。
# 原因：对一个**正在运行**的 .app 执行 rm -rf 时，macOS 会把整个 bundle 挪进废纸篓，
# 而旧进程继续从废纸篓里那份二进制运行 —— 结果就是"代码改了、也重新构建了、菜单栏却毫无变化"，
# 而且从 ~/Applications 完全看不出异常（那里确实是新的）。pkill 一次就不会踩。
#
# **必须连托管的引擎服务一起停**：pkill App 本体不会杀掉它 spawn 的引擎子进程，
# 那些进程会被 launchd 收养（ppid=1）继续抱着几十 GB 内存和端口不放 —— 菜单栏图标没了、
# 服务还在裸奔，重新打开 App 就会看到 "port held by an external process"。
#
# 引擎不止一层子进程，所以要**递归**杀整棵树：
#   splash: /opt/homebrew/bin/splash(wrapper) → python server.py → engine/splash serve-native
#   mlx-serve: 单进程（但保持同一套逻辑，不区分引擎）
# 只杀一层（pkill -P）会漏掉孙进程，留下仍然占着端口的残留。
descendants() {           # 递归收集某 pid 的全部后代，输出按"子在前、父在后"顺序便于逐个 TERM
  local parent=$1 child
  for child in $(pgrep -P "$parent" 2>/dev/null || true); do
    descendants "$child"
    echo "$child"
  done
}

stop_managed_engine() {
  local pidf="$1"
  [ -f "$pidf" ] || return 0
  local pid
  # set -e + pipefail 下命令替换失败会中断整个构建，这里显式兜底
  pid=$(awk 'NR==1{print $1}' "$pidf" 2>/dev/null || true)
  [ -n "$pid" ] || { /bin/rm -f "$pidf"; return 0; }

  local tree
  tree="$(descendants "$pid" | tr '\n' ' ')"
  echo "[0/7] stop the managed engine $(basename "$pidf") (pid $pid${tree:+, children $tree}) so it does not survive as an orphan"

  # 先子后父：父进程被杀后就没机会带走子进程，子进程会变孤儿
  local p
  for p in $tree $pid; do kill -TERM "$p" 2>/dev/null || true; done
  sleep 2
  # 大模型卸载可能来不及响应 SIGTERM，升级 SIGKILL 兜底
  for p in $tree $pid; do
    kill -0 "$p" 2>/dev/null && kill -KILL "$p" 2>/dev/null || true
  done
  /bin/rm -f "$pidf"
}

# 双引擎并行后 Chat 与 Image 各记一个 pidfile，**两个都得清** ——
# 只清一个的话，另一个引擎会被 launchd 收养、继续抱着几十 GB 内存和端口不放。
# 第三个是单页签时代的老文件名：App 启动时才会把它迁移成新的两个，
# 而构建脚本可能在一个从未跑过新 App 的机器上执行（或迁移被跳过），
# 所以这里也一并兜住，否则那个进程就成了谁都停不掉的孤儿。
#
# **`SKIP_ENGINE_STOP=1` 保留引擎**：纯 UI 改动（菜单项、文案、扫描逻辑）不需要重载权重，
# 而杀一棵已加载 20 GB 级权重的引擎树、再让用户等它重新读完，纯属浪费。
# 引擎是 `POSIX_SPAWN_SETSID` 起的独立会话，pkill App 本体不会带走它；
# 新 App 启动时 `Service.managed()` 会照 pidfile 认领它（`--dump-menu` 里显示
# `running (managed)` 就是认领成功的证据），既不会重复 spawn、也不会报端口被占。
# 默认仍为清空 —— 引擎二进制/启动参数有变动时必须走默认路径，否则改了不生效。
if [ "${SKIP_ENGINE_STOP:-0}" = "1" ]; then
  echo "[0/7] SKIP_ENGINE_STOP=1 — leaving the managed engine running"
else
  APP_SUPPORT="$HOME/Library/Application Support/SplashMLX"
  for pidfile in "$APP_SUPPORT/splash-mlx-chat.pid" \
                 "$APP_SUPPORT/splash-mlx-image.pid" \
                 "$APP_SUPPORT/splash-mlx.pid"; do
    stop_managed_engine "$pidfile"
  done
fi

if pgrep -f "$APP_DIR/Contents/MacOS/" >/dev/null 2>&1; then
  echo "[0/7] quit the running instance (otherwise the old bundle ends up in the Trash)"
  pkill -f "$APP_DIR/Contents/MacOS/" 2>/dev/null || true
  sleep 1
fi

echo "[1/7] clean previous build"
rm -rf "$OBJ_DIR" "$APP_DIR"
mkdir -p "$OBJ_DIR" "$BIN_DIR" "$RES_DIR"

echo "[2/7] compile icon generator"
xcrun swiftc -O -swift-version 5 -sdk "$SDK" \
  -target arm64-apple-macosx13.0 \
  -o "$OBJ_DIR/makeicons" "$SRC_DIR/makeicons.swift"

echo "[3/7] generate icons"
"$OBJ_DIR/makeicons" "$OBJ_DIR" | sed 's/^/      /'
iconutil -c icns "$OBJ_DIR/AppIcon.iconset" -o "$RES_DIR/AppIcon.icns"
cp "$OBJ_DIR"/menubar_*.png "$RES_DIR/"

echo "[4/7] compile main app (AppKit)"
xcrun swiftc -O -swift-version 5 -sdk "$SDK" \
  -target arm64-apple-macosx13.0 \
  -o "$BIN_DIR/SplashMLX" "$SRC_DIR/main.swift"

echo "[5/7] assemble .app bundle"
cp "$SRC_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"
chmod +x "$BIN_DIR/SplashMLX"

echo "[6/7] clear quarantine + ad-hoc sign"
xattr -dr com.apple.quarantine "$APP_DIR" 2>/dev/null || true
codesign --force --sign - --deep "$APP_DIR" 2>/dev/null || \
  echo "      codesign skipped (app still runs locally)"

echo "[7/7] clean intermediates"
rm -rf "$OBJ_DIR"

echo
echo "✅ Build complete: $APP_DIR"
echo "   resources: $(ls "$RES_DIR" | wc -l | tr -d ' ') files"
echo "   launch: open $APP_DIR"
