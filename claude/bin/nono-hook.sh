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
# stdout/stderr, tool_result) instead of the whole hook payload, so a
# tool_input command that merely mentions a denial phrase no longer
# triggers the hook when the actual failure is unrelated.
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

DENIAL='([Oo]peration not permitted|[Pp]ermission denied)'

# Web URLs go, since `https://host/x` would leave `//host/x` as a path, and every
# quote style becomes a plain quote.
DENIAL_LINES=$( {
    echo "$OUTPUT" | grep -iE 'operation not permitted|permission denied'
    echo "$OUTPUT" | grep -E '\b(EPERM|EACCES)\b'
} | sort -u | head -n 50 | sed -E -e 's#(unix|file)://+#/#g' -e "s#[a-z]+://[^[:space:]\"'\`]*##g" -e "s/(\`|‘|’)/'/g")
if [ -z "$DENIAL_LINES" ]; then
    exit 0
fi

# A tab would collapse empty fields in `read`; the unit separator doesn't.
IFS=$'\x1f' read -r EVENT TOOL TOOL_PATH CWD < <(echo "$INPUT" | jq -r '[.hook_event_name // "PostToolUseFailure", .tool_name // "", .tool_input.file_path // "", .cwd // ""] | join("\u001f")' 2>/dev/null)

# Tried in order, first match wins, so a path with spaces isn't also split into
# fragments: a path right before or (zsh) after the denial phrase, quoted paths,
# then any bare path (`dial unix <path>: connect`).
line_paths() {
    local p path='((~|\.{0,2})/[^:'"'"'"]*)'
    p=$(echo "$1" | sed -nE -e "s#^(.*[[:space:]])?$path: $DENIAL.*#\\2#p" -e "s#^[^[:space:]]+: $DENIAL: $path\$#\\2#p")
    if [ -z "$p" ]; then
        p=$(echo "$1" | grep -oE "'[^']*/[^']*'|\"[^\"]*/[^\"]*\"" | sed -E "s/^.(.*).$/\\1/")
    fi
    if [ -z "$p" ]; then
        p=$(echo "$1" | grep -oE "(^|[[:space:]=(])(~|\.{0,2})/[^[:space:]'\",()]+" | sed -E -e 's/^[[:space:]=(]//' -e 's/:$//')
    fi
    echo "$p"
}

# `//` starts a code comment.
resolve() {
    case "$1" in
    "" | // | "// "*) ;;
    \~/*) echo "$HOME/${1#\~/}" ;;
    /*) echo "$1" ;;
    *) echo "$CWD/$1" ;;
    esac
}

CANDIDATES=$( {
    echo "$TOOL_PATH"
    while IFS= read -r line; do
        line_paths "$line"
    done <<< "$DENIAL_LINES"
} | while IFS= read -r p; do resolve "$p"; done | awk '!seen[$0]++' | head -n 8)

# `test -w` would reflect the sandbox's own denial, so this reads the mode bits. A
# path that doesn't exist yet is created in its nearest existing ancestor.
unix_allows_write() {
    local target="$1" meta uid gid mode
    while [ ! -e "$target" ] && [ "$target" != / ]; do
        target=$(dirname "$target")
    done
    # GNU first: GNU `stat -f` means file-system status and prints it anyway.
    meta=$(stat -L -c '%u %g %a' "$target" 2>/dev/null || stat -L -f '%u %g %Lp' "$target" 2>/dev/null) || return 1
    read -r uid gid mode <<< "$meta"

    if [ "$(id -u)" = 0 ]; then
        return 0
    elif [ "$uid" = "$(id -u)" ]; then
        [ $((8#$mode & 8#200)) -ne 0 ]
    elif [[ " $(id -G) " == *" $gid "* ]]; then
        [ $((8#$mode & 8#020)) -ne 0 ]
    else
        [ $((8#$mode & 8#002)) -ne 0 ]
    fi
}

case "$TOOL" in
Read) OPS="read" ;;
Write | Edit) OPS="write" ;;
*) OPS="read write" ;;
esac

WHY=""
WHY_ERROR=""
while IFS= read -r p; do
    [ -z "$p" ] && continue
    for op in $OPS; do
        if [ "$op" = write ] && ! unix_allows_write "$p"; then
            continue
        fi
        if ! out=$(nono why --self --path "$p" --op "$op" 2>&1); then
            WHY_ERROR=$out
        elif echo "$out" | grep -q '^[^ ]*DENIED'; then
            WHY+="\$ nono why --self --path $p --op $op"$'\n'"$out"$'\n\n'
        fi
    done
done <<< "$CANDIDATES"

if [ -n "$WHY" ]; then
    CAPS=$(jq -r '.fs[] | "  " + (.resolved // .path) + " (" + .access + ")"' "$NONO_CAP_FILE" 2>/dev/null)
    NET=$(jq -r 'if .net_blocked then "blocked" else "allowed" end' "$NONO_CAP_FILE" 2>/dev/null)

    CONTEXT="[NONO SANDBOX - PERMISSION DENIED]

nono confirmed a sandbox denial (not macOS TCC or Unix permissions):

${WHY}Allowed paths:
$CAPS
Network: $NET

Show the user the \`nono why\` output above verbatim, then present these two options as their NEXT decision point:

   Option A (quick fix, only if there is a \`Suggested fix\` above): exit and restart with the suggested flag for the operation that failed:
     nono run <suggested flag> -- claude

   Option B (persistent fix): draft a nono profile. The profiles/ directory is read-only from inside the sandbox; drafts go to profile-drafts/. Run \`nono profile guide\` for the schema (also without asking). If updating an existing user profile, read ~/.config/nono/profiles/<name>.json, compute the SHA-256 of those exact bytes, write the full proposed profile to ~/.config/nono/profile-drafts/<name>.json, and write the hash to ~/.config/nono/profile-drafts/<name>.base. If ~/.config/nono/profile-drafts does not exist or cannot be written, or \`nono profile promote --help\` is unavailable, do not try to modify profiles directly; tell the user to upgrade nono, then rerun the draft flow. If the current profile is pack-provided or built-in, draft <active>-local extending <active> instead of replacing it. Tell the user:
     Drafted <name>. Run \`nono profile promote <name>\` to review and apply, then start sessions with \`nono run --profile <name> -- claude\`."
elif [ -n "$WHY_ERROR" ]; then
    CONTEXT="[NONO SANDBOX - UNCONFIRMED] A permission failure could not be checked, so do not present it as a sandbox denial. \`nono why --self\` failed: $WHY_ERROR"
else
    exit 0
fi

jq -n --arg event "$EVENT" --arg ctx "$CONTEXT" '{
  "hookSpecificOutput": {
    "hookEventName": $event,
    "additionalContext": $ctx
  }
}'
