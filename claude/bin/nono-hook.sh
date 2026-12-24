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

DENIAL_LINES=$( {
    echo "$OUTPUT" | grep -iE 'operation not permitted|permission denied'
    echo "$OUTPUT" | grep -E '\b(EPERM|EACCES)\b'
} | sort -u)
if [ -z "$DENIAL_LINES" ]; then
    exit 0
fi
# Prefix of an error printed by a shell, but not by `ssh`.
SHELL_PREFIX='^([^[:space:]]*/)?((ba|z|da|k|fi)?sh|[^[:space:]/]+\.sh)(:[0-9]+)?: '

MAX_LINES=50
SKIPPED_LINES=$(($(echo "$DENIAL_LINES" | wc -l) - MAX_LINES))
# URLs go, since `https://host/x` would leave `//host/x` as a path. unix:// and
# file:// URLs name real paths, so those lose only the scheme.
DENIAL_LINES=$(echo "$DENIAL_LINES" | head -n "$MAX_LINES" | sed -E -e 's#(unix|file)://+#/#g' -e "s#[A-Za-z][A-Za-z0-9+.-]*://[^[:space:]\"'\`]*##g")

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
# fragments:
# 1. `zsh:1: permission denied: <path>`
# 2. `touch: cannot touch '<path>': Permission denied`
# 3. `Operation not permitted: '<path>'` (Python), `..., open '<path>'` (Node)
# 4. `bash: line 1: </path>: Permission denied`, unless it holds two paths
#    (`rename /a /b: permission denied`)
# 5. any quoted path
# 6. bare absolute paths (`dial unix </path>: connect`)
# 7. `cat: <relative path>: Permission denied`, unless it is a plain word that
#    names no file (`kill: 123: Operation not permitted`) and the tool doesn't
#    create files
line_paths() {
    local quote="'" denial='(operation not permitted|permission denied)' line p q
    line=${1//\`/$quote}
    line=${line//‘/$quote}
    line=${line//’/$quote}

    local reversed="$SHELL_PREFIX$denial: ([^'\"]+)\$"
    local quoted="['\"]([^'\"]+)['\"]\\)?: $denial"
    local trailing="$denial(: |, [a-z]+ )['\"]([^'\"]+)['\"]\$"
    local absolute="(^|[[:space:]=(])((~|\\.{0,2})/([^:'\"]|:[^[:space:]'\"])*): $denial"
    local creates='^(touch|mkdir|cp|mv|ln|tee|install): [^[:space:]]+: '
    local relative="^[^[:space:]]+: (line [0-9]+: )?([^:'\"]+): $denial"

    shopt -s nocasematch
    if [[ "$line" =~ $reversed ]]; then
        p=${BASH_REMATCH[6]}
    elif [[ "$line" =~ $quoted ]]; then
        p=${BASH_REMATCH[1]}
    elif [[ "$line" =~ $trailing ]]; then
        p=${BASH_REMATCH[3]}
    elif [[ "$line" =~ $absolute && "${BASH_REMATCH[2]}" != *[[:space:]]/* && "${BASH_REMATCH[2]}" != *[[:space:]]\~/* ]]; then
        p=${BASH_REMATCH[2]}
    else
        p=$(printf '%s\n' "$line" | grep -oE "'(~?/[^']*|[^':]*/[^':]*)'|\"(~?/[^\"]*|[^\":]*/[^\":]*)\"" | sed -E "s/^['\"]//; s/['\"]$//")
        if [ -z "$p" ]; then
            p=$(printf '%s\n' "$line" | grep -oE "(^|[[:space:]=:(,])(~/|/)[^[:space:]:'\",()]+" | sed -E 's/^[[:space:]=:(,]//')
        fi
        if [ -z "$p" ] && [[ "$line" =~ $relative ]]; then
            p=${BASH_REMATCH[2]#unable to create file }
            if [[ "$p" != */* && ! -e "$CWD/$p" && ! "$line" =~ $SHELL_PREFIX && ! "$line" =~ $creates ]]; then
                p=""
            fi
        fi
    fi
    shopt -u nocasematch

    while IFS= read -r q; do
        # `//` starts a code comment.
        [[ -n "$q" && ! "$q" =~ ^//+($|[[:space:]]) ]] && resolve "$q"
    done <<< "$p"
}

MAX_CANDIDATES=8
CANDIDATES=$( {
    [ -n "$TOOL_PATH" ] && printf '%s\n' "$TOOL_PATH"
    while IFS= read -r line; do
        line_paths "$line"
    done <<< "$DENIAL_LINES"
} | awk '!seen[$0]++')
if [ -z "$CANDIDATES" ]; then
    exit 0
fi
SKIPPED=$(($(echo "$CANDIDATES" | wc -l) - MAX_CANDIDATES))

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

# Seatbelt denials are EPERM, so on macOS a shell's "permission denied" for a file
# without an execute bit is a failed attempt to run it.
not_executable() {
    local mode
    [ "$(uname)" = Darwin ] && [ -f "$1" ] || return 1
    echo "$DENIAL_LINES" | grep -F -- "${1##*/}" | grep -qiE "$SHELL_PREFIX.*permission denied" || return 1
    mode=$(stat -L -c '%a' "$1" 2>/dev/null || stat -L -f '%Lp' "$1" 2>/dev/null) || return 1
    [ $((8#$mode & 8#111)) -eq 0 ]
}

# Adds the `nono why` output to WHY when it reports a denial. A failure of
# `nono why` itself goes to WHY_ERROR, since it says nothing about the path.
check_denied() {
    local out
    if ! out=$(nono why --self "$@" 2>/dev/null); then
        WHY_ERROR=${WHY_ERROR:-$(nono why --self "$@" 2>&1 >/dev/null | tail -n 1)}
        return 1
    fi
    out=$(echo "$out" | sed -E 's/\x1b\[[0-9;]*m//g')
    [ "$(echo "$out" | awk 'NF { print $1; exit }')" = "DENIED" ] || return 1
    WHY+="\$ nono why --self $*"$'\n'"$out"$'\n\n'
}

case "$TOOL" in
Read) OPS="read" ;;
Write | Edit) OPS="write" ;;
*) OPS="read write" ;;
esac

WHY=""
WHY_ERROR=""
while IFS= read -r p; do
    denied=""
    for op in $OPS; do
        if [ "$op" = write ] && { ! unix_allows_write "$p" || not_executable "$p"; }; then
            continue
        fi
        check_denied --path "$p" --op "$op" && denied=1
    done
    if [ -z "$denied" ] && echo "$DENIAL_LINES" | grep -F -- "$p" | grep -qiE 'connect|dial unix|socket'; then
        check_denied --unix-socket "$p"
    fi
done < <(echo "$CANDIDATES" | head -n "$MAX_CANDIDATES")

UNCHECKED=""
if [ "$SKIPPED" -gt 0 ]; then
    UNCHECKED="$SKIPPED more paths were not checked"
fi
if [ "$SKIPPED_LINES" -gt 0 ]; then
    UNCHECKED="${UNCHECKED:+$UNCHECKED. }$SKIPPED_LINES more error lines were not read"
fi
if [ -n "$WHY_ERROR" ]; then
    UNCHECKED="${UNCHECKED:+$UNCHECKED. }\`nono why\` failed: $WHY_ERROR"
fi

inject() {
    jq -n --arg event "$EVENT" --arg ctx "$1" '{
      "hookSpecificOutput": {
        "hookEventName": $event,
        "additionalContext": $ctx
      }
    }'
}

if [ -z "$WHY" ]; then
    if [ -z "$UNCHECKED" ]; then
        exit 0
    fi
    inject "[NONO SANDBOX - UNCONFIRMED]

The output mentions a permission denial, and it is unknown whether the nono sandbox caused it. $UNCHECKED

If the denial matters for the task, tell the user it is unconfirmed and why. Do not blame the sandbox without a \`DENIED\` result from \`nono why --self\`."
    exit 0
fi

if [ -n "$UNCHECKED" ]; then
    WHY+="$UNCHECKED"$'\n\n'
fi

if [[ "$WHY" == *"Suggested fix:"* ]]; then
    OPTIONS="present these two options as their NEXT decision point:

   Option A (quick fix): exit and restart with the \`Suggested fix\` flag shown above for the operation that failed, and no broader one. Quote paths that contain spaces. A denial without a \`Suggested fix\` needs Option B:
     nono run <flag> -- claude

   Option B (persistent fix):"
else
    OPTIONS="tell them that no restart flag lifts this denial, so it needs a profile change:

  "
fi

CAPS=$(jq -r '.fs[] | "  " + (.resolved // .path) + " (" + .access + ")"' "$NONO_CAP_FILE" 2>/dev/null)
NET=$(jq -r 'if .net_blocked then "blocked" else "allowed" end' "$NONO_CAP_FILE" 2>/dev/null)

CONTEXT="[NONO SANDBOX - PERMISSION DENIED]

nono confirmed a sandbox denial (not macOS TCC or Unix permissions):

${WHY}Allowed paths:
$CAPS
Network: $NET

Show the user the \`nono why\` output above verbatim, then $OPTIONS draft a nono profile. The profiles/ directory is read-only from inside the sandbox; drafts go to profile-drafts/. Run \`nono profile guide\` for the schema (also without asking). If updating an existing user profile, read ~/.config/nono/profiles/<name>.json, compute the SHA-256 of those exact bytes, write the full proposed profile to ~/.config/nono/profile-drafts/<name>.json, and write the hash to ~/.config/nono/profile-drafts/<name>.base. If ~/.config/nono/profile-drafts does not exist or cannot be written, or \`nono profile promote --help\` is unavailable, do not try to modify profiles directly; tell the user to upgrade nono, then rerun the draft flow. If the current profile is pack-provided or built-in, draft <active>-local extending <active> instead of replacing it. Tell the user:
     Drafted <name>. Run \`nono profile promote <name>\` to review and apply, then start sessions with \`nono run --profile <name> -- claude\`."

inject "$CONTEXT"
