#!/bin/bash
# 文字发送端到端测试：发送端把一段文字按「拖文字进悬浮窗」的同一条路
# （先写成 剪贴板-时间戳.txt，再走文件通道）发出去，
# 接收端必须收到这个 txt，且内容一个字都不差。
#
# 所有临时文件都在项目内 .test-tmp/，不写 /tmp。
set -e
cd "$(dirname "$0")"

ROOT="$(pwd)"
TMP="$ROOT/.test-tmp"
BIN="$ROOT/.build/release/MoonDrop"
P1=52421
P2=52422
RX_NAME="MoonDropTextRx"
TX_NAME="MoonDropTextTx"
WORK="$TMP/text-$$"
RECV_DIR="$WORK/received"
TX_DIR="$WORK/sender"
RX_PID=""; TX_PID=""

cleanup() {
    for pid in $RX_PID $TX_PID; do
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && kill "$pid" 2>/dev/null || true
    done
    for pid in $RX_PID $TX_PID; do
        [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
    done
}
trap cleanup EXIT

rm -rf "$WORK"
mkdir -p "$RECV_DIR" "$TX_DIR"

# 发送端环境变量里的 \n 会被测试钩子换成真换行
TEXT='第一行 hello\n第二行 with spaces & 符号 😊'
EXPECT="$WORK/expected.txt"
printf '第一行 hello\n第二行 with spaces & 符号 😊' > "$EXPECT"

echo "==> 启动接收端：$RX_NAME 端口 $P1 自动确认"
MACDROP_RECV_DIR="$RECV_DIR" MACDROP_PORT=$P1 MACDROP_NAME="$RX_NAME" MACDROP_ID="text-rx-$$" \
    MACDROP_AUTO_ACCEPT=1 "$BIN" > "$WORK/rx.log" 2>&1 &
RX_PID=$!
sleep 2

if ! kill -0 $RX_PID 2>/dev/null; then
    echo "✗ 接收端启动失败，日志："; cat "$WORK/rx.log"; exit 1
fi
if ! lsof -nP -iTCP:$P1 -sTCP:LISTEN >/dev/null 2>&1; then
    echo "✗ 接收端端口 $P1 未监听，日志："; cat "$WORK/rx.log"; exit 1
fi
echo "✓ 接收端已监听 127.0.0.1:$P1 (pid=$RX_PID)"

echo "==> 启动发送端：$TX_NAME 端口 $P2 发现 $RX_NAME 后自动发一段文字"
MACDROP_RECV_DIR="$TX_DIR" MACDROP_PORT=$P2 MACDROP_NAME="$TX_NAME" MACDROP_ID="text-tx-$$" \
    MACDROP_AUTO_SEND_TEXT="$RX_NAME:$TEXT" \
    "$BIN" > "$WORK/tx.log" 2>&1 &
TX_PID=$!
sleep 2

if ! kill -0 $TX_PID 2>/dev/null; then
    echo "✗ 发送端启动失败，日志："; cat "$WORK/tx.log"; exit 1
fi
echo "✓ 发送端已启动 (pid=$TX_PID)"

echo "==> 等待接收端收到文字 txt（最多 60 秒）"
DEADLINE=$(( $(date +%s) + 60 ))
GOT=""
while [ $(date +%s) -lt $DEADLINE ]; do
    GOT=$(ls -1 "$RECV_DIR" 2>/dev/null | grep '^剪贴板-.*\.txt$' | head -1 || true)
    [ -n "$GOT" ] && break
    sleep 1
done

if [ -z "$GOT" ]; then
    echo "✗ 接收端没收到剪贴板 txt"
    echo "  接收目录："; ls -la "$RECV_DIR" | sed 's/^/    /'
    echo "  接收端日志："; grep "MoonDrop" "$WORK/rx.log" | tail -15 | sed 's/^/    /'
    echo "  发送端日志："; grep "MoonDrop" "$WORK/tx.log" | tail -15 | sed 's/^/    /'
    exit 1
fi
echo "✓ 收到：$GOT"

if ! diff -u "$EXPECT" "$RECV_DIR/$GOT" > "$WORK/diff.txt"; then
    echo "✗ 内容不一致："
    cat "$WORK/diff.txt" | sed 's/^/    /'
    exit 1
fi
echo "✓ 内容一致"

echo
echo "✓ 文字发送端到端测试通过"