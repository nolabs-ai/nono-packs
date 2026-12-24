#!/usr/bin/env bash
# Feed sample hook payloads to claude/bin/nono-hook.sh and check what it reports.
#
# `nono` is a stub that prints in the format of `nono why` 0.84.0, because
# `nono why --self` only answers inside a sandbox.
#
# Usage:
#   scripts/test-claude-hook.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$SCRIPT_DIR/lib/test_helpers.sh"

HOOK="$SCRIPT_DIR/claude/bin/nono-hook.sh"
TMPDIR=$(setup_test_dir)
trap 'cleanup_test_dir "$TMPDIR"' EXIT

mkdir -p "$TMPDIR/bin" "$TMPDIR/work" "$TMPDIR/blocked/dir with space"
touch "$TMPDIR/blocked/file"

export NONO_CAP_FILE="$TMPDIR/cap.json"
echo '{"fs":[],"net_blocked":false}' > "$NONO_CAP_FILE"

export BLOCKED="$TMPDIR/blocked"
cat > "$TMPDIR/bin/nono" <<'STUB'
#!/usr/bin/env bash
if [[ -n "${STUB_ERROR:-}" ]]; then
    echo "nono: $STUB_ERROR" >&2
    exit 1
fi
op=read
while (( $# )); do
    case "$1" in
    --path | --unix-socket) path="$2" ;;
    --op) op="$2" ;;
    esac
    shift
done
if [[ -n "${STUB_ERROR_PATH:-}" && "$path" == "$STUB_ERROR_PATH" ]]; then
    echo "nono: cannot check $path" >&2
    exit 1
fi
case "$op:$path" in
*:*/docker.sock | *:*/protected)
    printf 'DENIED\n  Reason: filesystem_deny\n  Policy: filesystem.deny\n' ;;
write:/etc | write:/etc/* | write:/tmp/nono-hook-test)
    printf 'DENIED\n  Reason: insufficient_access\n  Suggested fix: --write %s\n' "$path" ;;
write:*/readonly.sh | *:// | *:"$BLOCKED"/* | *:"/$BLOCKED"/* | *:*/../blocked/* | *://*)
    printf 'DENIED\n  Reason: path_not_granted\n  Suggested fix: --%s-file %s\n' "$op" "$path" ;;
*) printf 'ALLOWED\n  Reason: granted_path\n' ;;
esac
STUB
chmod +x "$TMPDIR/bin/nono"
export PATH="$TMPDIR/bin:$PATH"

# The Bash payload carries the output in tool_response, a failure in error.
bash_output() {
    jq -n --arg out "$1" --arg cwd "$TMPDIR/work" \
        '{hook_event_name: "PostToolUse", tool_name: "Bash", cwd: $cwd, tool_response: {stdout: $out, stderr: ""}}' |
        "$HOOK" | jq -r '.hookSpecificOutput.additionalContext // empty'
}

write_failure() {
    jq -n --arg path "$1" --arg error "$2" --arg cwd "$TMPDIR/work" \
        '{hook_event_name: "PostToolUseFailure", tool_name: "Write", cwd: $cwd, tool_input: {file_path: $path}, error: $error}' |
        "$HOOK" | jq -r '.hookSpecificOutput | .hookEventName, .additionalContext'
}

expect_empty() {
    local label="$1" output
    shift
    output=$("$@" 2>&1)
    if [[ -z "$output" ]]; then
        _pass "$label"
    else
        _fail "$label" "expected no output, got: $(echo "$output" | head -5)"
    fi
}

expect_output_lacks() {
    local label="$1" pattern="$2" output
    shift 2
    output=$("$@" 2>&1)
    if [[ -n "$output" && "$output" != *"$pattern"* ]]; then
        _pass "$label"
    else
        _fail "$label" "empty output, or '$pattern' found in it"
    fi
}

F="$BLOCKED/file"

echo "reports a denied path"

while IFS= read -r line; do
    expect_output_contains "${line//$TMPDIR/}" "--path $F --op read" bash_output "$line"
done <<EOF
cat: $F: Operation not permitted
bash: line 1: $F: Operation not permitted
./x.sh: line 3: $F: Permission denied
zsh:1: operation not permitted: $F
Error: open $F: operation not permitted
error: could not lock config file $F: Operation not permitted
error: failed to open \`$F\`: Operation not permitted (os error 1)
touch: cannot touch '$F': Permission denied
find: ‘${F}’: Permission denied
PermissionError: [Errno 1] Operation not permitted: '$F'
Error: EPERM: operation not permitted, open '$F'
rename /ok/a $F: operation not permitted
EOF

expect_output_contains "path with spaces" "--path $BLOCKED/dir with space/x --op read" \
    bash_output "ls: $BLOCKED/dir with space/x: Operation not permitted"

expect_output_contains "quoted path with colons" "--path $BLOCKED/10:00:00.log --op read" \
    bash_output "Error: EPERM: operation not permitted, open '$BLOCKED/10:00:00.log'"
expect_output_contains "unquoted path with colons" "--path $BLOCKED/a:b --op read" \
    bash_output "find: $BLOCKED/a:b: Permission denied"
expect_output_contains "relative path" "--path $TMPDIR/work/../blocked/file --op read" \
    bash_output "cat: ../blocked/file: Permission denied"

while IFS= read -r line; do
    expect_output_contains "${line:0:70}" "/var/run/docker.sock" bash_output "$line"
done <<'EOF'
docker: dial unix /var/run/docker.sock: connect: permission denied
permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock: Get "http://%2Fvar%2Frun%2Fdocker.sock/v1.47/info": dial unix /var/run/docker.sock: connect: permission denied
EOF

expect_output_contains "failure event name is kept" "PostToolUseFailure" \
    write_failure "$F" "EPERM: operation not permitted, open '$F'"

echo "stays quiet"

while IFS= read -r line; do
    expect_empty "$line" bash_output "$line"
done <<'EOF'
git@github.com: Permission denied (publickey).
npm error 403 https://registry.npmjs.org/foo permission denied
Failed to fetch https://example.com/x: Operation not permitted
cat: /ok/file: Permission denied
all good
src/x.ts:44:  // EACCES means denied
return; // permission denied
EOF

from_blocked_cwd() { TMPDIR="$BLOCKED/cwd" bash_output "$1"; }
mkdir -p "$BLOCKED/cwd/work"
expect_empty "a word that is not a path" \
    from_blocked_cwd "kill: 123: Operation not permitted"
expect_empty "ssh connection error" \
    from_blocked_cwd "ssh: connect to host github.com port 22: Operation not permitted"
expect_output_contains "touch of a new relative file" "--path $BLOCKED/cwd/work/newfile --op write" \
    from_blocked_cwd "touch: newfile: Operation not permitted"
expect_output_contains "path starting with two slashes" "--path /$F --op read" \
    bash_output "cat: /$F: Operation not permitted"
expect_output_contains "two quoted paths with colons" "--path $BLOCKED/b:2 --op read" \
    bash_output "EPERM: operation not permitted, rename '/ok/a:1' -> '$BLOCKED/b:2'"
expect_output_contains "new relative file" "--path $BLOCKED/cwd/work/new.txt --op read" \
    from_blocked_cwd "PermissionError: [Errno 1] Operation not permitted: 'new.txt'"
if [[ "$(uname)" == Darwin ]]; then
    touch "$TMPDIR/readonly.sh" "$TMPDIR/work/readonly.sh"
    expect_empty "relative script without the execute bit" \
        bash_output "zsh:1: permission denied: ./readonly.sh"
    expect_empty "script without the execute bit" \
        bash_output "zsh:1: permission denied: $TMPDIR/readonly.sh"
fi

echo "write denials"

expect_output_contains "missing parent folders" "--op write" \
    write_failure "$BLOCKED/new/sub/f.txt" "EPERM: operation not permitted, mkdir '$BLOCKED/new/sub'"
expect_output_contains "folder writable through other bits" "--path /tmp/nono-hook-test --op write" \
    bash_output "touch: /tmp/nono-hook-test: Operation not permitted"
expect_output_contains "failed mkdir reports the write denial" "--write-file $BLOCKED/new" \
    bash_output "mkdir: $BLOCKED/new: Operation not permitted"
if [[ "$(id -u)" != 0 ]]; then
    expect_empty "write that Unix permissions forbid" \
        bash_output "touch: /etc/nono-hook-test: Permission denied"
fi

echo "suggested fix"

expect_output_contains "uses the flag from nono why" "nono run <flag> -- claude" \
    bash_output "cat: $F: Operation not permitted"
expect_output_lacks "never suggests --allow" "--allow" \
    bash_output "cat: $F: Operation not permitted"
expect_output_lacks "no restart command for a protected path" "nono run <flag>" \
    bash_output "cat: /ok/protected: Operation not permitted"

echo "unconfirmed"

export STUB_ERROR="sandbox state path drifted at reload"
expect_output_contains "shows why nono why failed" "$STUB_ERROR" \
    bash_output "cat: $F: Operation not permitted"
unset STUB_ERROR

export STUB_ERROR_PATH="/ok/broken"
expect_output_contains "a failed check next to a denial" "cannot check /ok/broken" \
    bash_output "cat: $F: Operation not permitted"$'\n'"cat: /ok/broken: Operation not permitted"
unset STUB_ERROR_PATH

many=""
for i in 1 2 3 4 5 6 7 8; do many+="cat: /ok/$i: Permission denied"$'\n'; done
expect_output_contains "says when paths were left out" "1 more" \
    bash_output "${many}cat: /ok/9: Permission denied"

many=""
for i in $(seq 60); do many+="cat: /ok/$i: Permission denied"$'\n'; done
expect_output_contains "counts paths past the line limit" "10 more error lines" bash_output "$many"

print_summary
