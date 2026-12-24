#!/usr/bin/env bash
# Feed sample tool results to claude/bin/nono-hook.sh and check what it reports.
#
# `nono` is a stub in the format of `nono why` 0.84.0, because `nono why --self`
# only answers inside a sandbox.
#
# Usage:
#   scripts/test-claude-hook.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$SCRIPT_DIR/lib/test_helpers.sh"

TMPDIR=$(setup_test_dir)
trap 'cleanup_test_dir "$TMPDIR"' EXIT

export NONO_CAP_FILE="$TMPDIR/cap.json"
echo '{"fs":[],"net_blocked":false}' > "$NONO_CAP_FILE"

mkdir "$TMPDIR/bin" "$TMPDIR/blocked"
cat > "$TMPDIR/bin/nono" <<'STUB'
#!/usr/bin/env bash
# Called as: nono why --self --path <path> --op <op>
case "$6:$4" in
*/broken) echo "nono: sandbox state path drifted" >&2; exit 1 ;;
*/blocked/* | */docker.sock | *://* | write:/etc/* | write:/tmp/nono-hook-test)
    printf 'DENIED\n  Reason: path_not_granted\n  Suggested fix: --%s-file %s\n' "$6" "$4" ;;
*) printf 'ALLOWED\n  Reason: granted_path\n' ;;
esac
STUB
chmod +x "$TMPDIR/bin/nono"
export PATH="$TMPDIR/bin:$PATH"

hook() {
    jq -n --arg out "$1" --arg cwd "$TMPDIR/work" \
        '{hook_event_name: "PostToolUse", tool_name: "Bash", cwd: $cwd, tool_response: {stdout: $out}}' |
        "$SCRIPT_DIR/claude/bin/nono-hook.sh"
}

expect_reported() {
    expect_output_contains "$2" "nono why --self --path $1" hook "$2"
}

expect_quiet() {
    if [[ -z "$(hook "$1")" ]]; then
        _pass "$1"
    else
        _fail "$1" "expected no output"
    fi
}

F="$TMPDIR/blocked/my file"

echo "reports denied paths"

expect_reported "$F --op read" "cat: $F: Operation not permitted"
expect_reported "$F --op read" "bash: line 1: $F: Permission denied"
expect_reported "$F --op read" "zsh:1: operation not permitted: $F"
expect_reported "$F --op read" "Error: open $F: operation not permitted"
expect_reported "$F --op read" "touch: cannot touch '$F': Permission denied"
expect_reported "$F --op read" "find: ‘${F}’: Permission denied"
expect_reported "$F --op read" "error: failed to open \`$F\`: Operation not permitted (os error 1)"
expect_reported "$F --op read" "Error: EPERM: operation not permitted, open '$F'"
expect_reported "$TMPDIR/blocked/a:b --op read" "find: $TMPDIR/blocked/a:b: Permission denied"
expect_reported "$TMPDIR/work/../blocked/x --op read" "cat: ../blocked/x: Permission denied"
expect_reported "/var/run/docker.sock" \
    'permission denied at unix:///var/run/docker.sock: Get "http://%2Fvar%2Frun%2Fdocker.sock/info": dial unix /var/run/docker.sock: connect: permission denied'
expect_reported "$TMPDIR/blocked/new/sub --op write" "mkdir: $TMPDIR/blocked/new/sub: Operation not permitted"
expect_reported "/tmp/nono-hook-test --op write" "touch: /tmp/nono-hook-test: Operation not permitted"
expect_output_contains "says when nono why fails" "UNCONFIRMED" hook "cat: /ok/broken: Permission denied"

echo "stays quiet"

expect_quiet "git@github.com: Permission denied (publickey)."
expect_quiet "npm error 403 https://registry.npmjs.org/foo permission denied"
expect_quiet "cat: /ok/file: Permission denied"
expect_quiet "return; // permission denied"
if [[ "$(id -u)" != 0 ]]; then
    expect_quiet "touch: /etc/nono-hook-test: Permission denied"
fi

print_summary
