#!/usr/bin/env bash
# 延迟重启 dsh web 后端。
#
# 为什么延迟：本脚本由 dsh web 自身的会话触发，立即重启会打断那条最终消息的投递。
# 为什么必须脱离：脚本的父进程就是 dsh web；只有 nohup + 重定向 + 后台化，才能在
#                 父进程被杀之后继续把新实例拉起来。启动方式见本文件末尾注释。
#
# 用法：nohup bash restart-web.sh [延迟秒数] >/dev/null 2>&1 &   （然后 disown）
#
# 日志：~/.dsh/dsh-web.log
set -uo pipefail

# 自我脱离：必须在新会话/新进程组里跑，否则杀掉旧宿主时会被同一进程组连带清掉。
# 注意：不能直接 exec python3 后调 os.setsid()——在交互式终端（job control）或独立进程组执行器里，
# 当前进程本身就是进程组长（PID == PGID），直接 os.setsid() 会报 EPERM 并在打开日志前静默退出。
# 用双 fork + setsid + 重定向标准流到 /dev/null，保证任意调用姿势下都能立即脱离且不阻塞调用方管道。
if [ "${DSH_RESTART_DETACHED:-}" != "1" ]; then
  export DSH_RESTART_DETACHED=1
  echo "scheduled dsh web restart in ${1:-20}s -> ${DSH_LOG:-$HOME/.dsh/dsh-web.log}"
  python3 -c '
import os, sys
if os.fork() > 0:
    raise SystemExit(0)
os.setsid()
if os.fork() > 0:
    raise SystemExit(0)
devnull = os.open(os.devnull, os.O_RDWR)
for fd in (0, 1, 2):
    os.dup2(devnull, fd)
if devnull > 2:
    os.close(devnull)
os.execv("/bin/bash", ["/bin/bash"] + sys.argv[1:])
' "$0" "$@"
  exit 0
fi

DELAY="${1:-20}"
LOG="${DSH_LOG:-$HOME/.dsh/dsh-web.log}"
if [ -n "${DSH_NODE_BIN:-}" ]; then
  NODE_BIN="$DSH_NODE_BIN"
elif command -v dsh >/dev/null 2>&1; then
  NODE_BIN="$(dirname "$(command -v dsh)")"
else
  NODE_BIN="$(ls -1d "$HOME"/.nvm/versions/node/*/bin/dsh 2>/dev/null | sort -V | tail -1 | xargs dirname)"
fi
WORKDIR="${DSH_WORKDIR:-}"
PORT="${DSH_PORT:-3080}"

exec >> "$LOG" 2>&1

sleep "$DELAY"

echo ""
echo "======== dsh web restart $(date '+%F %T') (after ${DELAY}s delay) ========"

OLD="$(lsof -nP -iTCP:$PORT -sTCP:LISTEN -t 2>/dev/null | head -1)"
echo "old pid: ${OLD:-none}"
# Preserve the running Host's workspace when the caller does not override it.
if [ -z "$WORKDIR" ] && [ -n "${OLD:-}" ]; then
  WORKDIR="$(lsof -a -p "$OLD" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
fi
WORKDIR="${WORKDIR:-$PWD}"

if [ -n "${OLD:-}" ]; then
  kill "$OLD" 2>/dev/null || true
  for _ in $(seq 1 60); do kill -0 "$OLD" 2>/dev/null || break; sleep 0.25; done
  if kill -0 "$OLD" 2>/dev/null; then
    echo "graceful stop timed out; sending SIGKILL"
    kill -9 "$OLD" 2>/dev/null || true
    sleep 1
  fi
fi

# 等端口彻底释放
for _ in $(seq 1 60); do
  lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1 || break
  sleep 0.25
done

cd "$WORKDIR" || { echo "FAIL: cannot cd $WORKDIR"; exit 1; }
export PATH="$NODE_BIN:$PATH"
export HOME="${HOME:-$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f6)}"

# 清理从 IDE/Agent 执行器继承的本机代理变量（如 127.0.0.1:7890），
# 否则请求公司网关 bifrost.advai.net 会走外部代理出口 IP 被 nginx 403 拦截。
if [ "${DSH_KEEP_PROXY:-0}" != "1" ]; then
  unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
else
  export NO_PROXY="${NO_PROXY:+${NO_PROXY},}.advai.net,.advance.ai"
  export no_proxy="${no_proxy:+${no_proxy},}.advai.net,.advance.ai"
fi

echo "starting: node $NODE_BIN/dsh web   (cwd=$WORKDIR)"
nohup node "$NODE_BIN/dsh" web >> "$LOG" 2>&1 &
NEW=$!
echo "new pid: $NEW"

for i in $(seq 1 180); do
  if lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
    echo "OK: listening on 127.0.0.1:$PORT after $((i / 2))s; version=$(node "$NODE_BIN/dsh" --version 2>/dev/null)"
    exit 0
  fi
  if ! kill -0 "$NEW" 2>/dev/null; then
    echo "FAIL: new process exited before binding $PORT — see log above"
    exit 1
  fi
  sleep 0.5
done

echo "FAIL: port $PORT not listening after 90s (process still alive?)"
exit 1
