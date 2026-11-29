#!/usr/bin/env bash
#
# compact-restore.sh — after a context compaction, point the main agent back
# at the rules and at the user's decisions.
#
# ## Trigger point
#
# SessionStart. Acts only when the hook input says `source: compact` (auto or
# manual compaction); every other start is a no-op. The summary that replaces
# the conversation keeps what happened, not SKILL.md, the main-agent prompt or
# decisions.md: a session observed over two days was compacted six times and
# never read the two prompts in full again, so what the user had decided
# mid-task survived only as far as the summary happened to carry it.
#
# ## Outputs
#
# stdout (added to the model's context by the host): one line per unfinished
# task of this session, naming the files to read again. Silent when the session
# has armed no task, or all of its tasks are finished.
#
# ## Failure behavior
#
# Fail open: any missing input, pointer or parser exits 0 with no output.

set -u
[ "${ZYZ_HOOKS_DISABLE:-0}" = "1" ] && exit 0

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh" 2>/dev/null || exit 0

zyz_json_ok || exit 0
ZYZ_HOOK_INPUT="$(cat 2>/dev/null || true)"
[ -n "$ZYZ_HOOK_INPUT" ] || exit 0
[ "$(zyz_get source)" = "compact" ] || exit 0
# A subagent's or teammate's own compaction is not the main agent's.
[ -z "$(zyz_get agent_id)" ] || exit 0

base="$(zyz_get cwd)"
[ -n "$base" ] || base="${CLAUDE_PROJECT_DIR:-${CODEX_PROJECT_DIR:-$PWD}}"
roots="$(zyz_task_roots "$base")"
[ -n "$roots" ] || exit 0

skill="$(cd "$SCRIPT_DIR/../../skills/execute-task" 2>/dev/null && pwd)"
[ -n "$skill" ] || exit 0

while IFS= read -r root; do
    [ -n "$root" ] && [ -f "$root/status.md" ] || continue
    zyz_task_is_done "$root" && continue
    files="${skill}/SKILL.md、${skill}/prompts/main-agent.md、${root}/status.md"
    [ -f "$root/decisions.md" ] && files="${files}、${root}/decisions.md"
    printf '[zyz-worker] 上下文刚被压缩。本会话的 execute-task 任务 %s 还没结束：继续之前重新读这几个文件：%s 。压缩后的摘要里没有这些规则，也不保证带着用户在任务中途定下的做法。\n' \
        "$(basename "$root")" "$files"
done <<ZYZ_ROOTS
$roots
ZYZ_ROOTS
exit 0
