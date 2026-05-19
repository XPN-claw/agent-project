#!/bin/bash
# run-agent.sh — 在隔离 Worktree 中启动编码 Agent
# 用法: ./run-agent.sh <task-id> <agent-type> <branch> <prompt-file>
# 示例: ./run-agent.sh feat-login codex feat/user-login prompts/login.txt
#
# 环境变量:
#   PROJECT_ROOT  — 主仓库路径 (默认: /mnt/d/agent-project)
#   CODEX_PATH    — Codex CLI 可执行文件路径 (Windows .exe)
#   CLAUDE_PATH   — Claude Code CLI 路径 (可选)

set -euo pipefail

TASK_ID="${1:?Usage: $0 <task-id> <agent-type> <branch> <prompt-file>}"
AGENT_TYPE="${2:?}"
BRANCH="${3:?}"
PROMPT_FILE="${4:?}"

PROJECT_ROOT="${PROJECT_ROOT:-/mnt/d/agent-project}"
WORKTREE_ROOT="${PROJECT_ROOT}/../worktrees"
WORKTREE_PATH="${WORKTREE_ROOT}/${TASK_ID}"
TMUX_SESSION="agent-${TASK_ID}"
TASK_REGISTRY="${PROJECT_ROOT}/.clawdbot/active-tasks.json"

# 色 ✨
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log()  { echo -e "${GREEN}[run-agent]${NC} $*"; }
warn() { echo -e "${YELLOW}[run-agent]${NC} $*"; }
err()  { echo -e "${RED}[run-agent]${NC} $*"; }

# ── 0. 读取 Prompt
if [ ! -f "$PROMPT_FILE" ]; then
    err "Prompt 文件不存在: $PROMPT_FILE"
    exit 1
fi
PROMPT=$(cat "$PROMPT_FILE")
log "任务: ${TASK_ID} | Agent: ${AGENT_TYPE} | 分支: ${BRANCH}"

# ── 1. 创建 Worktree
cd "$PROJECT_ROOT"
git fetch origin 2>/dev/null || true
mkdir -p "$WORKTREE_ROOT"
if [ -d "$WORKTREE_PATH" ]; then
    warn "Worktree 已存在，跳过创建: ${WORKTREE_PATH}"
else
    git worktree add "$WORKTREE_PATH" -b "$BRANCH" origin/main 2>/dev/null || \
    git worktree add "$WORKTREE_PATH" -b "$BRANCH"
    log "Worktree 创建: ${WORKTREE_PATH}"
fi

# ── 2. 安装依赖 (如果有 package.json)
if [ -f "${WORKTREE_PATH}/package.json" ]; then
    cd "$WORKTREE_PATH"
    npm install --silent 2>/dev/null || true
    log "依赖已安装"
fi

# ── 3. 启动 tmux 会话
tmux kill-session -t "$TMUX_SESSION" 2>/dev/null || true

case "$AGENT_TYPE" in
    codex)
        CODEX_PATH="${CODEX_PATH:-codex}"
        # codex 在 Windows 上，通过 cmd.exe 调用
        log "启动 Codex Agent -> tmux:${TMUX_SESSION}"
        tmux new-session -d -s "$TMUX_SESSION" -c "$WORKTREE_PATH"
        # 发送 prompt 到 tmux 会话
        tmux send-keys -t "$TMUX_SESSION" "cd ${WORKTREE_PATH}" Enter
        tmux send-keys -t "$TMUX_SESSION" "echo ${PROMPT} | ${CODEX_PATH} --dangerously-bypass-approvals-and-sandbox" Enter
        ;;
    claude)
        CLAUDE_PATH="${CLAUDE_PATH:-claude}"
        log "启动 Claude Code Agent -> tmux:${TMUX_SESSION}"
        tmux new-session -d -s "$TMUX_SESSION" -c "$WORKTREE_PATH"
        tmux send-keys -t "$TMUX_SESSION" "cd ${WORKTREE_PATH}" Enter
        tmux send-keys -t "$TMUX_SESSION" "${CLAUDE_PATH} --dangerously-skip-permissions -p \"${PROMPT}\"" Enter
        ;;
    *)
        err "未知 Agent 类型: ${AGENT_TYPE} (支持: codex, claude)"
        exit 1
        ;;
esac

log "Agent 已启动: tmux attach -t ${TMUX_SESSION}"

# ── 4. 注册任务
TIMESTAMP=$(date +%s%3N)
TMP_JSON=$(mktemp)
python3 -c "
import json, sys, os
registry_path = '${TASK_REGISTRY}'
task = {
    'id': '${TASK_ID}',
    'tmuxSession': '${TMUX_SESSION}',
    'agent': '${AGENT_TYPE}',
    'branch': '${BRANCH}',
    'worktree': str('${WORKTREE_PATH}'),
    'startedAt': ${TIMESTAMP},
    'status': 'running',
    'attempt': 1,
    'promptFile': str('${PROMPT_FILE}'),
    'notifyOnComplete': True
}
if os.path.exists(registry_path):
    with open(registry_path) as f:
        try:
            tasks = json.load(f)
        except:
            tasks = []
else:
    tasks = []
# 用新任务替换同 ID 的旧任务或追加
tasks = [t for t in tasks if t.get('id') != task['id']]
tasks.append(task)
with open(registry_path, 'w') as f:
    json.dump(tasks, f, ensure_ascii=False, indent=2)
print('Task registered')
" 2>&1

log "✅ Agent ${TASK_ID} 启动完成"
