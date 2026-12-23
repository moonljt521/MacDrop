#!/bin/bash
# 对端「假活/冻结」发送回归测试：
#   场景 1：接收进程被 SIGSTOP 冻结（内核照常 TCP 握手、但 HTTP 无人响应，复刻 Android 后台被 ROM 冻结的现场），
#           冻结持续 32 秒（超过旧版两轮重试约 25 秒就判失败的窗口）后 SIGCONT 解冻，
#           发送端必须在唤醒等待窗口内自动重试并成功送达、内容一致。
#   场景 2：对方明确返回 403 拒绝（MACDROP_AUTO_REJECT=1）时，必须立即失败，不能进入 90 秒唤醒重试空等。
#
# 所有临时文件都在项目内 .test-tmp/，不写 /tmp。
set -e
cd "$(dirname "$0")"

ROOT="$(pwd)"
TMP="$ROOT/.test-tmp"
BIN="$ROOT/.build/release/MoonDrop"
P1=52431
P2=52432
P3=52433
RX_NAME="MoonDropFreezeRx"
WORK="$TMP/wake-retry-$$"
mkdir -p "$WORK/rx1" "$WORK/rx2" "$WORK/tx"

RX_PID=""
TX_PID=""
cleanup() {
    if [ -n "$RX_PID" ] && kill -0 "$RX_PID" 2>/dev/null; then
        kill -CONT "$RX_PID" 2>/dev/null || true
        kill "$RX_PID" 2>/dev/null || true
    fi
    if [ -n "$TX_PID" ] && kill -0 "$TX_PID" 2>/dev/null; then
        kill "$TX_PID" 2>/dev/null || true
    fi
    for pid in $RX_PID $TX_PID; do
        [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
    done
}
trap cleanup EXIT

echo "==> 场景 1：对端进程冻结 32 秒后解冻，发送端应自动等到恢复并送达"
SRC="$WORK/freeze-payload.bin"
/usr/bin/python3 -c "
with open('$SRC', 'wb') as f:
    f.write(b'wake-retry-test-' * 8192)
"
SRC_HASH=$(shasum -a 256 "$SRC" | awk '{print $1}')

MACDROP_RECV_DIR="$WORK/rx1" MACDROP_PORT=$P1 MACDROP_NAME="$RX_NAME" MACDROP_ID="freeze-rx-$$" \
    MACDROP_AUTO_ACCEPT=1 "$BIN" > "$WORK/rx1.log" 2>&1 &
RX_PID=$!
sleep 3

if ! lsof -nP -iTCP:$P1 -sTCP:LISTEN >/dev/null 2>&1; then
    echo "✗ 接收端未监听 $P1"; cat "$WORK/rx1.log"; exit 1
fi

echo "  冻结接收进程（SIGSTOP，模拟 cgroup freezer）…"
kill -STOP "$RX_PID"
sleep 1

# 验证假活现象：内核 TCP 握手仍能成功，但 HTTP 请求超时
if nc -z -w 2 127.0.0.1 $P1; then
    echo "  ✓ 冻结期间内核 TCP 仍可握手（与真机一致）"
fi
if curl -s --connect-timeout 1 --max-time 2 "http://127.0.0.1:$P1/macdrop/ping" | grep -q .; then
    echo "✗ SIGSTOP 后进程不应还能回答 HTTP"; exit 1
else
    echo "  ✓ 冻结期间 HTTP 无响应（复现假活现场）"
fi

START=$(date +%s)
MACDROP_RECV_DIR="$WORK/tx" MACDROP_PORT=$P2 MACDROP_NAME="MoonDropFreezeTx" MACDROP_ID="freeze-tx-$$" \
    MACDROP_AUTO_SEND="$RX_NAME:$SRC" \
    "$BIN" > "$WORK/tx.log" 2>&1 &
TX_PID=$!

echo "  冻结保持 32 秒（旧版此时早已报发送失败）…"
sleep 32

if [ -f "$WORK/rx1/freeze-payload.bin" ]; then
    echo "✗ 进程仍处于冻结状态，文件不应提前落盘"; exit 1
fi

echo "  解冻接收进程（SIGCONT）…"
kill -CONT "$RX_PID"

DEADLINE=$(( $(date +%s) + 45 ))
while [ $(date +%s) -lt $DEADLINE ]; do
    [ -f "$WORK/rx1/freeze-payload.bin" ] && break
    sleep 1
done

if [ ! -f "$WORK/rx1/freeze-payload.bin" ]; then
    echo "✗ 解冻后 45 秒内仍未收到文件"
    grep "MoonDrop" "$WORK/tx.log" | tail -n 20 | sed 's/^/    /' || true
    exit 1
fi

DST_HASH=$(shasum -a 256 "$WORK/rx1/freeze-payload.bin" | awk '{print $1}')
if [ "$SRC_HASH" != "$DST_HASH" ]; then
    echo "✗ 文件 SHA256 不一致"; exit 1
fi
echo "  ✓ 解冻后自动恢复发送成功，SHA256 一致（总耗时 $(($(date +%s) - START))s）"

if kill -0 "$TX_PID" 2>/dev/null; then kill "$TX_PID" 2>/dev/null || true; wait "$TX_PID" 2>/dev/null || true; fi
if kill -0 "$RX_PID" 2>/dev/null; then kill "$RX_PID" 2>/dev/null || true; wait "$RX_PID" 2>/dev/null || true; fi
TX_PID=""; RX_PID=""

echo
echo "==> 场景 2：对端明确 403 拒绝时立即失败，不进入唤醒等待"
MACDROP_RECV_DIR="$WORK/rx2" MACDROP_PORT=$P3 MACDROP_NAME="MoonDropRejectRx" MACDROP_ID="reject-rx-$$" \
    MACDROP_AUTO_REJECT=1 "$BIN" > "$WORK/rx2.log" 2>&1 &
RX_PID=$!
sleep 2

R_START=$(date +%s)
MACDROP_RECV_DIR="$WORK/tx" MACDROP_PORT=$((P2 + 10)) MACDROP_NAME="MoonDropRejectTx" MACDROP_ID="reject-tx-$$" \
    MACDROP_AUTO_SEND="MoonDropRejectRx:$SRC" \
    "$BIN" > "$WORK/tx-reject.log" 2>&1 &
TX_PID=$!

DEADLINE=$(( $(date +%s) + 20 ))
REJECTED=0
while [ $(date +%s) -lt $DEADLINE ]; do
    if grep -q "对方已拒绝接收" "$WORK/tx-reject.log" 2>/dev/null; then
        REJECTED=1
        break
    fi
    sleep 1
done
R_ELAPSED=$(( $(date +%s) - R_START ))

if [ "$REJECTED" -ne 1 ]; then
    echo "✗ 20 秒内未收到 403 拒绝结果"
    grep "MoonDrop" "$WORK/tx-reject.log" | tail -n 20 | sed 's/^/    /' || true
    exit 1
fi
if [ "$R_ELAPSED" -gt 15 ]; then
    echo "✗ 403 拒绝耗时 ${R_ELAPSED}s，仍在无谓重试"
    exit 1
fi
if grep -q "唤醒等待窗口内" "$WORK/tx-reject.log" 2>/dev/null; then
    echo "✗ 403 后错误地进入了唤醒等待窗口"
    exit 1
fi
echo "  ✓ ${R_ELAPSED}s 内立即返回「对方已拒绝接收」，未做无谓重试"

echo
echo "==> 场景 3：局域网专用会话必须显式关闭系统代理（防 Clash 等代理把 IPv6 请求劫成 502）"
cat > "$WORK/main.swift" <<'SWIFT'
import Foundation
let dict = LANHttp.session.configuration.connectionProxyDictionary
guard let dict else {
    print("connectionProxyDictionary 为 nil（会沿用系统代理）"); exit(1)
}
guard dict.isEmpty else {
    print("代理字典非空：\(dict)"); exit(1)
}
print("  ✓ LANHttp.session 已显式禁用全部系统代理")
SWIFT
if ! swiftc -O "$ROOT/Sources/MoonDrop/Core/LANHttp.swift" "$WORK/main.swift" -o "$WORK/proxy_check" 2>"$WORK/proxy_build.log"; then
    echo "✗ 代理检查脚本编译失败："; cat "$WORK/proxy_build.log"; exit 1
fi
"$WORK/proxy_check"

rm -rf "$WORK"
echo
echo "==> 假活唤醒、403 快速失败与代理隔离测试全部通过（临时文件已清理）"
