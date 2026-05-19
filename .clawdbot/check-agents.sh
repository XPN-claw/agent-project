#!/bin/bash
# check-agents.sh — Agent 状态监控（确定性、低 Token 消耗）
# 用法:   ./check-agents.sh              (检查所有 Agent)
# 用法:   ./check-agents.sh --json       (JSON 格式输出，给编排器消费)
#
# 环境变量:
#   MAX_RETRIES     — 最大重试次数 (默认: 3)
#   PROJECT_ROOT    — 项目根目录

set -euo pipefail

PROJECT_ROOT="${PROJECT_ROOT:-/mnt/d/agent-project}"
REGISTRY="${PROJECT_ROOT}/.clawdbot/active-tasks.json"
MAX_RETRIES="${MAX_RETRIES:-3}"

OUTPUT_MODE="human"
if [ "${1:-}" = "--json" ]; then
    OUTPUT_MODE="json"
fi

# ── 辅助函数 ──
check_tmux() {
    # 检查 tmux 会话是否存活
    tmux has-session -t "$1" 2>/dev/null && echo "alive" || echo "dead"
}

check_branch_commits() {
    # 检查分支是否有新 commit（相对于 main）
    local branch="$1"
    cd "$PROJECT_ROOT"
    git fetch origin "$branch" 2>/dev/null || true
    local count
    count=$(git rev-list --count "origin/$branch" 2>/dev/null || echo "0")
    echo "$count"
}

# ── 主逻辑 ──
if [ ! -f "$REGISTRY" ]; then
    if [ "$OUTPUT_MODE" = "json" ]; then
        echo '{"status":"ok","tasks":[],"summary":"No active tasks"}'
    else
        echo "[check-agents] ✅ 无活跃任务"
    fi
    exit 0
fi

cd "$PROJECT_ROOT"

# 用 Python 处理 JSON（比 jq 更可靠）
python3 -c "
import json, os, subprocess, sys, time

registry_path = '$REGISTRY'
max_retries = $MAX_RETRIES
project_root = '$PROJECT_ROOT'
output_mode = '$OUTPUT_MODE'

with open(registry_path) as f:
    tasks = json.load(f)

results = []
actions = []
now = int(time.time() * 1000)

for task in tasks:
    if task.get('status') == 'done':
        continue
    
    tmux_session = task['tmuxSession']
    task_id = task['id']
    branch = task['branch']
    
    # 1. 检查 tmux 会话
    alive = (subprocess.run(['tmux', 'has-session', '-t', tmux_session], 
                            capture_output=True).returncode == 0)
    
    # 2. 检查分支提交数
    try:
        os.chdir(project_root)
        subprocess.run(['git', 'fetch', 'origin', branch], 
                      capture_output=True, timeout=30)
        result = subprocess.run(['git', 'rev-list', '--count', f'origin/{branch}'], 
                               capture_output=True, text=True, timeout=10)
        commit_count = int(result.stdout.strip() or 0)
    except:
        commit_count = -1
    
    status = {
        'id': task_id,
        'agent': task.get('agent', '?'),
        'branch': branch,
        'tmux': 'alive' if alive else 'dead',
        'commits': commit_count,
        'attempt': task.get('attempt', 1),
        'startedAt': task.get('startedAt', 0)
    }
    
    # 3. 判断是否需要重生
    should_respawn = False
    reason = ''
    
    if not alive and commit_count <= 0:
        if task.get('attempt', 1) < max_retries:
            should_respawn = True
            reason = 'tmux_dead_no_commits'
        else:
            status['action'] = 'give_up'
            reason = 'max_retries_reached'
    elif not alive and commit_count > 0:
        # Tmux 死了但有 commit → 可能是完成了
        status['action'] = 'check_results'
        reason = 'tmux_dead_has_commits'
    
    if should_respawn:
        task['attempt'] = task.get('attempt', 1) + 1
        task['status'] = 'running'
        action = {
            'type': 'respawn',
            'taskId': task_id,
            'agent': task['agent'],
            'branch': branch,
            'attempt': task['attempt'],
            'promptFile': task.get('promptFile', ''),
            'reason': reason
        }
        actions.append(action)
        status['action'] = f'respawning (attempt {task[\"attempt\"]}/{max_retries})'
    
    results.append(status)

# 4. 写回更新后的注册表
with open(registry_path, 'w') as f:
    json.dump(tasks, f, ensure_ascii=False, indent=2)

# 5. 输出
if output_mode == 'json':
    output = {
        'status': 'ok',
        'timestamp': now,
        'tasks': results,
        'actions': actions,
        'summary': f'{len(results)} tasks checked, {len(actions)} actions pending'
    }
    print(json.dumps(output, ensure_ascii=False))
else:
    print('=' * 50)
    print(f'  Agent 状态检查 — {time.strftime(\"%Y-%m-%d %H:%M:%S\")}')
    print('=' * 50)
    for r in results:
        tmux_icon = '🟢' if r['tmux'] == 'alive' else '🔴'
        print(f'  {tmux_icon} [{r[\"agent\"]:6s}] {r[\"id\"]:20s}  '
              f'branch={r[\"branch\"]}  commits={r[\"commits\"]}  '
              f'attempt={r[\"attempt\"]}/{max_retries}')
        if 'action' in r:
            print(f'      ⚡ {r[\"action\"]}')
    print('-' * 50)
    print(f'  📊 {len(results)} 个任务 | ⚡ {len(actions)} 个待处理动作')
    print('-' * 50)
" 2>&1
echo "[check-agents] ✅ 检查完成"
