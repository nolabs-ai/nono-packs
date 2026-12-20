#!/usr/bin/env bash
# nono-hook.sh - Claude Code plugin hook for nono sandbox diagnostics
# Version: 2.0.0
#
# Fires on PostToolUseFailure for Read|Write|Edit|Bash and on PostToolUse for
# Bash, since a Bash call that exits 0 can still hide a denial
# (`ls denied | head`, `cmd || true`). Denial phrases also show up in output
# that has nothing to do with the sandbox (git's "Permission denied
# (publickey)", a file that quotes the phrase), so context is injected only for
# paths that `nono why --self` reports as DENIED.
#
# 2.0.0: Confirm every candidate path with `nono why` before injecting context,
# and handle PostToolUse here too, replacing nono-hook-bash.sh.
# 1.4.0: Gate on the failure's own output fields (error, tool_response
# stdout/stderr, tool_result) instead of the whole hook payload.
# 1.3.0: Option B now points at ~/.config/nono/profile-drafts/ + promote
# CLI, since profiles/ is no longer writable from inside the sandbox.

if [ -z "$NONO_CAP_FILE" ] || [ ! -f "$NONO_CAP_FILE" ]; then
    exit 0
fi
if ! command -v jq &> /dev/null || ! command -v nono &> /dev/null; then
    exit 0
fi

INPUT=$(cat)

# tool_input is deliberately excluded: a command whose text mentions a denial
# phrase must not count as a denial.
OUTPUT=$(echo "$INPUT" | jq -r '[(.error // empty), (.tool_response.stdout? // empty), (.tool_response.stderr? // empty), (if (.tool_response // null) | type == "string" then .tool_response else empty end), (if (.tool_result // null) | type == "string" then .tool_result else empty end)] | join("\n")' 2>/dev/null)

DENIAL_LINES=$( {
    echo "$OUTPUT" | grep -iE 'operation not permitted|permission denied'
    echo "$OUTPUT" | grep -E '\b(EPERM|EACCES)\b'
} | sort -u | head -n 50)
if [ -z "$DENIAL_LINES" ]; then
    exit 0
fi

# A tab would collapse empty fields in `read`; the unit separator doesn't.
IFS=$'\x1f' read -r EVENT TOOL TOOL_PATH CWD < <(echo "$INPUT" | jq -r '[.hook_event_name // "PostToolUseFailure", .tool_name // "", .tool_input.file_path // "", .cwd // ""] | join("\u001f")' 2>/dev/null)

resolve() {
    case "$1" in
    \~) printf '%s\n' "$HOME" ;;
    \~/*) printf '%s\n' "$HOME/${1#\~/}" ;;
    /*) printf '%s\n' "$1" ;;
    *) [ -n "$CWD" ] && printf '%s\n' "$CWD/$1" ;;
    esac
}

# Tried in order, first match wins, so a path with spaces isn't also split into
# fragments: `ls: <path>: Operation not permitted` (BSD and GNU tools, shells;
# the tool name has no spaces),
# a quoted path (Python, Node, GNU coreutils), then bare absolute paths
# (`dial unix <path>: connect`). An errno name such as Node's `EPERM:` is not
# a path.
line_paths() {
    local p
    p=$(printf '%s\n' "$1" | sed -nE "s/^[^: ]+: '?([^']+)'?: ([Oo]peration not permitted|[Pp]ermission denied).*/\1/p")
    if [ -n "$p" ] && ! [[ "$p" =~ ^E[A-Z]+$ ]]; then
        resolve "$p"
        return
    fi
    p=$(printf '%s\n' "$1" | grep -oE "'[^']*/[^']*'|\"[^\"]*/[^\"]*\"" | sed -E "s/^['\"]//; s/['\"]$//")
    if [ -z "$p" ]; then
        p=$(printf '%s\n' "$1" | grep -oE '(~|/)[^[:space:]:'"'"'"`,()]+')
    fi
    while IFS= read -r q; do
        [ -n "$q" ] && resolve "$q"
    done <<< "$p"
}

CANDIDATES=$( {
    [ -n "$TOOL_PATH" ] && printf '%s\n' "$TOOL_PATH"
    while IFS= read -r line; do
        line_paths "$line"
    done <<< "$DENIAL_LINES"
} | awk '!seen[$0]++' | head -n 8)

# Unix permissions decide only when the file belongs to someone else or lacks
# the owner write bit; otherwise a write the sandbox denied is the cause.
unix_allows_write() {
    local target="$1" meta
    [ -e "$target" ] || target=$(dirname "$target")
    # GNU first: GNU `stat -f` means file-system status and prints it anyway.
    meta=$(stat -c '%u %a' "$target" 2>/dev/null || stat -f '%u %Lp' "$target" 2>/dev/null) || return 1
    [ "${meta%% *}" = "$(id -u)" ] && [ $((8#${meta##* } & 8#200)) -ne 0 ]
}

why_denied() {
    local out
    out=$(nono why --self "$@" 2>/dev/null | sed -E 's/\x1b\[[0-9;]*m//g')
    [ "$(echo "$out" | awk 'NF { print $1; exit }')" = "DENIED" ] || return 1
    printf '$ nono why --self %s\n%s\n' "$*" "$out"
}

case "$TOOL" in
Read) OPS="read" ;;
Write | Edit) OPS="write" ;;
*) OPS="read write" ;;
esac

WHY=""
FIRST_BLOCKED=""
while IFS= read -r p; do
    [ -z "$p" ] && continue
    result=""
    for op in $OPS; do
        if [ "$op" = write ] && ! unix_allows_write "$p"; then
            continue
        fi
        if result=$(why_denied --path "$p" --op "$op"); then
            break
        fi
        result=""
    done
    if [ -z "$result" ] && echo "$DENIAL_LINES" | grep -F -- "$p" | grep -qiE 'connect|dial unix|socket'; then
        result=$(why_denied --unix-socket "$p") || result=""
    fi
    if [ -n "$result" ]; then
        WHY+="${result}"$'\n\n'
        FIRST_BLOCKED=${FIRST_BLOCKED:-$p}
    fi
done <<< "$CANDIDATES"

if [ -z "$WHY" ]; then
    exit 0
fi

CAPS=$(jq -r '.fs[] | "  " + (.resolved // .path) + " (" + .access + ")"' "$NONO_CAP_FILE" 2>/dev/null)
NET=$(jq -r 'if .net_blocked then "blocked" else "allowed" end' "$NONO_CAP_FILE" 2>/dev/null)

CONTEXT="[NONO SANDBOX - PERMISSION DENIED]

nono confirmed a sandbox denial (not macOS TCC or Unix permissions):

${WHY}Allowed paths:
$CAPS
Network: $NET

Show the user the \`nono why\` output above verbatim, then present these two options as their NEXT decision point:

   Option A (quick fix): exit and restart with the path allowed:
     nono run --allow $(printf '%q' "$FIRST_BLOCKED") -- claude

   Option B (persistent fix): draft a nono profile. The profiles/ directory is read-only from inside the sandbox; drafts go to profile-drafts/. Run \`nono profile guide\` for the schema (also without asking). If updating an existing user profile, read ~/.config/nono/profiles/<name>.json, compute the SHA-256 of those exact bytes, write the full proposed profile to ~/.config/nono/profile-drafts/<name>.json, and write the hash to ~/.config/nono/profile-drafts/<name>.base. If ~/.config/nono/profile-drafts does not exist or cannot be written, or \`nono profile promote --help\` is unavailable, do not try to modify profiles directly; tell the user to upgrade nono, then rerun the draft flow. If the current profile is pack-provided or built-in, draft <active>-local extending <active> instead of replacing it. Tell the user:
     Drafted <name>. Run \`nono profile promote <name>\` to review and apply, then start sessions with \`nono run --profile <name> -- claude\`."

jq -n --arg event "$EVENT" --arg ctx "$CONTEXT" '{
  "hookSpecificOutput": {
    "hookEventName": $event,
    "additionalContext": $ctx
  }
}'
