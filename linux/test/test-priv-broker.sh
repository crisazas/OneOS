#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# OneOS Linux: behavioral integration test for Knox-KDP-safe privilege & FUSE3 broker
# (oneos-privd + oneos-privc). Compiles natively with gcc (or falls back to
# aarch64-linux-gnu-gcc + qemu-aarch64-static) and exercises real IPC, SCM_RIGHTS,
# sudo/pkexec/fusermount3 dispatch, env preservation, exit codes, and signal forwarding.
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP=$(mktemp -d)
DAEMON_PID=""
cleanup() {
    [ -n "$DAEMON_PID" ] && kill "$DAEMON_PID" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

RUNNER=""
if command -v gcc >/dev/null 2>&1 && \
   gcc -O2 -Wall -Wextra -Werror "$ROOT/linux/common/oneos-privd.c" -o "$TMP/oneos-privd" 2>/dev/null && \
   gcc -O2 -Wall -Wextra -Werror "$ROOT/linux/common/oneos-privc.c" -o "$TMP/oneos-privc" 2>/dev/null; then
    echo "== built native oneos-privd & oneos-privc (gcc -Werror)"
elif command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-aarch64-static >/dev/null 2>&1; then
    aarch64-linux-gnu-gcc -O2 -Wall -Wextra -Werror "$ROOT/linux/common/oneos-privd.c" -o "$TMP/oneos-privd"
    aarch64-linux-gnu-gcc -O2 -Wall -Wextra -Werror "$ROOT/linux/common/oneos-privc.c" -o "$TMP/oneos-privc"
    RUNNER="qemu-aarch64-static -L /usr/aarch64-linux-gnu"
    echo "== built aarch64 oneos-privd & oneos-privc (tested via qemu-aarch64-static)"
else
    echo "FAIL: need gcc (with libc6-dev) or aarch64-linux-gnu-gcc + qemu-aarch64-static" >&2
    exit 1
fi

# Create multi-call symlinks just like the runtime bind-mounts
for name in sudo pkexec passwd fusermount3 fusermount; do
    ln -s "$TMP/oneos-privc" "$TMP/$name"
done

run_tool() {
    tool=$1; shift
    if [ -n "$RUNNER" ]; then
        $RUNNER "$TMP/oneos-privc" "$tool" "$@"
    else
        "$TMP/$tool" "$@"
    fi
}

SOCK="$TMP/privd.sock"
export ONEOS_PRIVD_SOCK="$SOCK"
export ONEOS_PRIVD_FORCE=1

if [ -n "$RUNNER" ]; then
    $RUNNER "$TMP/oneos-privd" --socket "$SOCK" --allow-self > "$TMP/privd.log" 2>&1 &
else
    "$TMP/oneos-privd" --socket "$SOCK" --allow-self > "$TMP/privd.log" 2>&1 &
fi
DAEMON_PID=$!

n=0
while [ "$n" -lt 30 ] && [ ! -S "$SOCK" ]; do
    sleep 0.1
    n=$((n + 1))
done
[ -S "$SOCK" ] || { echo "FAIL: oneos-privd did not create $SOCK" >&2; cat "$TMP/privd.log" >&2; exit 1; }

FAIL=0
ok()   { echo "  OK: $1"; }
fail() { echo "FAIL: $1" >&2; FAIL=1; }

# 1. sudo -v (OP_PING)
if run_tool sudo -v; then ok "sudo -v (OP_PING)"; else fail "sudo -v"; fi

# 2. sudo stdout round-trip via SCM_RIGHTS
out=$(run_tool sudo echo "hello-from-broker")
[ "$out" = "hello-from-broker" ] && ok "sudo stdout round-trip" || fail "sudo stdout (got '$out')"

# 3. sudo exact exit-code propagation
set +e
run_tool sudo sh -c 'exit 42'
rc=$?
set -e
[ "$rc" -eq 42 ] && ok "sudo exit-code propagation (42)" || fail "sudo exit-code (got $rc)"

# 4. sudo -E env preservation
out=$(ONEOS_TEST_ENV=keepme run_tool sudo -E sh -c 'printf "%s" "$ONEOS_TEST_ENV"')
[ "$out" = "keepme" ] && ok "sudo -E preserves caller env" || fail "sudo -E env (got '$out')"

# 5. sudo inline VAR=VAL assignment
out=$(run_tool sudo ONEOS_INLINE=ok42 sh -c 'printf "%s" "$ONEOS_INLINE"')
[ "$out" = "ok42" ] && ok "sudo inline VAR=VAL assignment" || fail "sudo inline VAR=VAL (got '$out')"

# 6. sudo stdin pipe via SCM_RIGHTS
out=$(printf 'pipe-data-123' | run_tool sudo cat)
[ "$out" = "pipe-data-123" ] && ok "sudo stdin pipe over SCM_RIGHTS" || fail "sudo stdin pipe (got '$out')"

# 7. sudo CWD preservation
mkdir -p "$TMP/sub/dir"
out=$(cd "$TMP/sub/dir" && run_tool sudo pwd)
[ "$out" = "$TMP/sub/dir" ] && ok "sudo preserves CWD" || fail "sudo CWD (got '$out')"

# 8. pkexec dispatch
out=$(run_tool pkexec sh -c 'echo pkexec-ok')
[ "$out" = "pkexec-ok" ] && ok "pkexec execution via broker" || fail "pkexec (got '$out')"

# 9. fusermount3 -V version reporting
out=$(run_tool fusermount3 -V)
case "$out" in
    *fusermount3\ version:*) ok "fusermount3 -V ($out)" ;;
    *) fail "fusermount3 -V (got '$out')" ;;
esac

# 10. fusermount3 without _FUSE_COMMFD fails cleanly
if run_tool fusermount3 "$TMP/sub" >/dev/null 2>&1; then
    fail "fusermount3 without _FUSE_COMMFD should fail"
else
    ok "fusermount3 rejects missing _FUSE_COMMFD"
fi

# 11. fusermount3 -u rejects non-FUSE system paths (/etc)
if run_tool fusermount3 -u /etc >/dev/null 2>&1; then
    fail "fusermount3 -u /etc should be rejected"
else
    ok "fusermount3 -u rejects non-FUSE system mount (/etc)"
fi

# 12. Signal forwarding (SIGTERM terminates remote child promptly and returns 128+15=143)
t0=$(date +%s)
if [ -n "$RUNNER" ]; then
    $RUNNER "$TMP/oneos-privc" sudo sleep 15 >/dev/null 2>&1 &
else
    "$TMP/sudo" sleep 15 >/dev/null 2>&1 &
fi
spid=$!
sleep 0.4
kill -TERM "$spid" 2>/dev/null || true
set +e
wait "$spid" 2>/dev/null
sig_rc=$?
set -e
t1=$(date +%s)
elapsed=$((t1 - t0))
if [ "$elapsed" -lt 6 ] && [ "$sig_rc" -eq 143 ]; then
    ok "SIGTERM forwarded promptly to remote child (${elapsed}s, rc=$sig_rc)"
else
    fail "SIGTERM forwarding (elapsed=${elapsed}s, rc=$sig_rc)"
fi

[ "$FAIL" -eq 0 ] || exit 1
echo "== All Knox-KDP-safe privilege & FUSE3 broker tests PASSED"
