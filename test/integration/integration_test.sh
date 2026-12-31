#!/bin/sh
# Copyright (C) 2016-2017, 2019, 2026 Denys Denysov
# SPDX-License-Identifier: GPL-2.0-or-later
# Integration tests: the real cpulimit against real processes. Linux only (reads /proc).
# Usage: BUILD=build sh test/integration/integration_test.sh
#   CPULIMIT_SKIP_TIMING=1   skip the checks that measure CPU shares (emulators, overloaded hosts)

. "$(dirname "$0")/lib.sh"

# ---------------------------------------------------------------- signals, attach mode
for sig in INT TERM HUP QUIT; do
    start_busy
    "$SPAWN" "$BIN" -l 10 -p "$BP" > "$WORK/out.$sig" 2>&1 &
    LP=$!
    track "$LP"
    if saw_stopped "$BP" 5; then ok "SIG$sig: the limiter starts stopping the target"; else bad "SIG$sig: the limiter never stopped the target"; fi
    kill -"$sig" "$LP"
    if wait_for 3 gone "$LP"; then ok "SIG$sig: the limiter exits"; else bad "SIG$sig: the limiter did not exit"; kill -9 "$LP"; fi
    wait "$LP" 2>/dev/null
    rc=$?
    check "SIG$sig: exit status 0" [ "$rc" -eq 0 ]
    # invariant S1: nothing is left stopped by the limiter that just left
    sleep 0.1
    if not_stopped "$BP"; then ok "SIG$sig: target is not left stopped"; else bad "SIG$sig: target left stopped (state $(state "$BP"))"; fi
    kill -9 "$BP"; wait "$BP" 2>/dev/null
done

# ---------------------------------------------------------------- command mode: no orphan, no extra process
"$SPAWN" "$BIN" -l 10 "$BUSY" > "$WORK/cmd.out" 2>&1 &
LP=$!
track "$LP"
wait_for 3 sh -c "[ -n \"\$(cat /proc/$LP/task/$LP/children 2>/dev/null)\" ] || [ -n \"\$(for d in /proc/[0-9]*; do sed -n 's/^.*) . \\([0-9][0-9]*\\) .*/\\1/p' \$d/stat 2>/dev/null; done | grep -x $LP)\" ]"
sleep 0.5
KIDS=$(children_of "$LP")
NKIDS=$(printf '%s\n' "$KIDS" | grep -c .)
check "command mode: cpulimit has exactly one child (the target, no separate limiter)" [ "$NKIDS" -eq 1 ]
TARGET=$(printf '%s\n' "$KIDS" | head -1)
track "$TARGET"
saw_stopped "$TARGET" 5 && ok "command mode: the target is being limited" || bad "command mode: the target was never stopped"
kill -TERM "$LP"
wait_for 3 gone "$LP" && ok "command mode: SIGTERM to the limiter ends it" || bad "command mode: limiter survived SIGTERM"
wait "$LP" 2>/dev/null
RC=$?
check "command mode: SIGTERM to the limiter gives 128+15" [ "$RC" -eq 143 ]
wait_for 3 gone "$TARGET" && ok "command mode: SIGTERM is passed on, the command ends with its limiter" || bad "command mode: the command outlived its limiter"
sleep 0.1
# this is the defect the redesign removes: signalling only the parent used to leave a limiter running
LEFT=$(for d in /proc/[0-9]*; do
    p=${d#/proc/}
    [ "$p" = "$TARGET" ] && continue
    if grep -q "$BIN" "$d/cmdline" 2>/dev/null && [ "$(sed -n 's/^.*) . \([0-9][0-9]*\) .*/\1/p' "$d/stat" 2>/dev/null)" != "" ]; then echo "$p"; fi
done | grep -v "^$$\$" | wc -l)
check "command mode: no limiter process is left behind" [ "$LEFT" -eq 0 ]
if not_stopped "$TARGET"; then ok "command mode: target is not left stopped"; else bad "command mode: target left stopped"; fi
kill -9 "$TARGET" 2>/dev/null

# ---------------------------------------------------------------- exit statuses (command mode)
"$BIN" -l 100 sh -c 'exit 7' > /dev/null 2>&1
check "command exit status 7 is returned" [ $? -eq 7 ]
OUT=$("$BIN" -l 100 sh -c 'kill -9 $$' 2>&1)
RC=$?
check "a command killed by a signal gives 128+N (137)" [ "$RC" -eq 137 ]
case $OUT in *"terminated abnormally"*) ok "killed command: message printed" ;; *) bad "killed command: no 'terminated abnormally' message" "$OUT" ;; esac
"$BIN" -l 100 /nonexistent/program > "$WORK/nx.out" 2>&1
check "a command that does not exist gives 127" [ $? -eq 127 ]
"$BIN" -l 100 "$WORK" > "$WORK/nx.out" 2>&1
check "a command that cannot be run (a directory) gives 126" [ $? -eq 126 ]
: > "$WORK/plain"
"$BIN" -l 100 "$WORK/plain" > "$WORK/nx.out" 2>&1
check "a command that is not executable gives 126" [ $? -eq 126 ]
"$BIN" -l 100 sh -c 'kill -TERM $$' > /dev/null 2>&1
check "a command killed by SIGTERM gives 143" [ $? -eq 143 ]

# ---------------------------------------------------------------- the command is told when its limiter is
# SIGHUP and SIGTERM are passed on (stdin is not a terminal here); a command that ignores the
# signal is given two seconds, then left running and not stopped; the limiter reports 128+N
for sig in HUP TERM; do
    "$SPAWN" "$BIN" -l 10 sh -c 'sleep 30 & echo $! > "$0"; wait' "$WORK/fw.pid" > /dev/null 2>&1 &
    FL=$!
    track "$FL"
    wait_for 3 test -s "$WORK/fw.pid"
    FT=$(children_of "$FL" | head -1)
    kill -"$sig" "$FL"
    wait_for 4 gone "$FL" && ok "SIG$sig passed on: the limiter ends" || { bad "SIG$sig passed on: the limiter is still running"; kill -9 "$FL"; }
    wait "$FL" 2>/dev/null
    RC=$?
    if [ "$sig" = HUP ]; then want=129; else want=143; fi
    check "SIG$sig passed on: the limiter exits with 128+N ($want)" [ "$RC" -eq "$want" ]
    wait_for 3 gone "$FT" && ok "SIG$sig passed on: the command ended" || { bad "SIG$sig passed on: the command is still running"; kill -9 "$FT" 2>/dev/null; }
    kill -9 "$(cat "$WORK/fw.pid" 2>/dev/null)" 2>/dev/null
    rm -f "$WORK/fw.pid"
done

# ---------------------------------------------------------------- an ignored signal stays ignored (nohup)
start_busy
"$SPAWN" -i HUP "$BIN" -l 10 -p "$BP" > /dev/null 2>&1 &
LP=$!
track "$LP"
sleep 0.5
kill -HUP "$LP"
sleep 0.5
check "SIGHUP ignored at startup (nohup) keeps the limiter running" alive "$LP"
kill -TERM "$LP"
wait_for 3 gone "$LP" && ok "...and SIGTERM still stops it" || bad "...SIGTERM did not stop it"
kill -9 "$BP"; wait "$BP" 2>/dev/null; wait "$LP" 2>/dev/null

# ---------------------------------------------------------------- SIGPIPE must not kill the limiter
start_busy
# stdout is a pipe whose reader goes away right after the limiter has started (like "cpulimit ... | head")
mkfifo "$WORK/fifo"
( : < "$WORK/fifo" ) &
"$SPAWN" "$BIN" -v -l 20 -p "$BP" > "$WORK/fifo" 2>&1 &
VP=$!
track "$VP"
sleep 2.5                                   # long enough for several lines to be written to the closed pipe
check "closed stdout (SIGPIPE) does not kill the limiter" alive "$VP"
kill -TERM "$VP" 2>/dev/null
wait_for 3 gone "$VP"
wait "$VP" 2>/dev/null
sleep 0.1
if not_stopped "$BP"; then ok "...and the target is not left stopped"; else bad "...target left stopped"; fi
kill -9 "$BP"; wait "$BP" 2>/dev/null

# ---------------------------------------------------------------- one limiter per target
start_busy
"$SPAWN" "$BIN" -l 20 -p "$BP" > /dev/null 2>&1 &
L1=$!
track "$L1"
sleep 0.7
OUT=$("$BIN" -l 20 -p "$BP" 2>&1)
RC=$?
check "a second limiter on the same target is refused (exit 1)" [ "$RC" -eq 1 ]
case $OUT in *"already being limited"*) ok "...with an explanation" ;; *) bad "...no explanation" "$OUT" ;; esac
"$SPAWN" "$BIN" --no-lock -l 20 -p "$BP" > /dev/null 2>&1 &
L2=$!
track "$L2"
sleep 0.7
check "--no-lock lets a second limiter run" alive "$L2"
kill -TERM "$L2"; wait_for 3 gone "$L2"; wait "$L2" 2>/dev/null
kill -TERM "$L1"; wait_for 3 gone "$L1"; wait "$L1" 2>/dev/null
"$SPAWN" "$BIN" -l 20 -p "$BP" > /dev/null 2>&1 &
L3=$!
track "$L3"
sleep 0.7
check "after the first limiter left, a new one is accepted (no stale lock)" alive "$L3"
kill -9 "$L3"; wait "$L3" 2>/dev/null          # crash: no cleanup runs
kill -CONT "$BP"
"$SPAWN" "$BIN" -l 20 -p "$BP" > /dev/null 2>&1 &
L4=$!
track "$L4"
sleep 0.7
check "after a limiter was killed with SIGKILL, a new one is accepted" alive "$L4"
kill -TERM "$L4"; wait_for 3 gone "$L4"; wait "$L4" 2>/dev/null
kill -9 "$BP"; wait "$BP" 2>/dev/null

# ---------------------------------------------------------------- by name (-e), and never matching itself
cp "$BUSY" "$WORK/cl_target_$$"
"$SPAWN" "$WORK/cl_target_$$" > /dev/null 2>&1 &
BP=$!
track "$BP"
"$SPAWN" "$BIN" -l 10 -e "cl_target_$$" > /dev/null 2>&1 &
LP=$!
track "$LP"
# under qemu-user emulation /proc/PID/cmdline starts with the emulator: nothing can match by name
first_word=$(tr '\0' '\n' < "/proc/$BP/cmdline" 2>/dev/null | head -n 1)
if [ -r "/proc/$BP/cmdline" ] && [ "$first_word" != "$WORK/cl_target_$$" ]; then
    printf 'skip  -e by name (cmdline starts with "%s": emulated process)\n' "$first_word"
else
    saw_stopped "$BP" 6 && ok "-e: the process is found by name and limited" || bad "-e: the process was not limited"
fi
kill -TERM "$LP"; wait_for 3 gone "$LP"; wait "$LP" 2>/dev/null
kill -9 "$BP"; wait "$BP" 2>/dev/null

# a very long program path (two 200-character directory and file names): command mode and -e by path
LONGD="$WORK/$(printf 'd%.0s' $(seq 1 200))"
LONGN=$(printf 'x%.0s' $(seq 1 200))
mkdir -p "$LONGD" && cp "$BUSY" "$LONGD/$LONGN" && TRUE_BIN=/bin/true; [ -x "$TRUE_BIN" ] || TRUE_BIN=/usr/bin/true
if [ -x "$TRUE_BIN" ]; then
    cp "$TRUE_BIN" "$LONGD/t$LONGN"
    "$BIN" -l 100 "$LONGD/t$LONGN" > /dev/null 2>&1
    check "a 400-character command path runs in command mode" [ $? -eq 0 ]
fi
"$SPAWN" "$LONGD/$LONGN" > /dev/null 2>&1 &
BP=$!
track "$BP"
"$SPAWN" "$BIN" -l 10 -e "$LONGD/$LONGN" > /dev/null 2>&1 &
LP=$!
track "$LP"
first_word=$(tr '\0' '\n' < "/proc/$BP/cmdline" 2>/dev/null | head -n 1)
if [ -r "/proc/$BP/cmdline" ] && [ "$first_word" != "$LONGD/$LONGN" ]; then
    printf 'skip  -e by a long path (cmdline starts with another program: emulated process)\n'
else
    saw_stopped "$BP" 6 && ok "-e: a 400-character path is matched and the process limited" || bad "-e: a 400-character path was not matched"
fi
kill -TERM "$LP"; wait_for 3 gone "$LP"; wait "$LP" 2>/dev/null
kill -9 "$BP"; wait "$BP" 2>/dev/null

cp "$BIN" "$WORK/cl_self_$$"
OUT=$("$WORK/cl_self_$$" -l 10 -z -e "cl_self_" 2>&1)
RC=$?
case $OUT in
*"No process found"*) ok "-e never matches cpulimit itself" ;;
*) bad "-e matched itself or failed (rc $RC)" "$OUT" ;;
esac

# ---------------------------------------------------------------- daemon
start_busy
PF=$WORK/d.pid
timeout_run() { # timeout_run SECONDS command...: kill the command if it takes longer
    t=$1
    shift
    "$@" &
    cp=$!
    n=$((t * 20))
    while [ "$n" -gt 0 ] && alive "$cp"; do sleep 0.05; n=$((n - 1)); done
    if alive "$cp"; then kill -9 "$cp"; wait "$cp" 2>/dev/null; return 124; fi
    wait "$cp"
}
timeout_run 5 "$SPAWN" "$BIN" -d -P "$PF" -l 20 -p "$BP" > "$WORK/d.out" 2>&1
check "daemon: the command returns 0 once the daemon is up" [ $? -eq 0 ]
DP=$(cat "$PF" 2>/dev/null)
check "daemon: the pid file holds a live pid" sh -c "[ -n '$DP' ] && kill -0 '$DP'"
track "$DP"
check "daemon: it has no controlling terminal" [ "$(sed 's/^.*) //' /proc/$DP/stat | awk '{print $5}')" = "0" ]
check "daemon: stdin/stdout/stderr are /dev/null" sh -c "[ \"\$(readlink /proc/$DP/fd/0)\" = /dev/null ] && [ \"\$(readlink /proc/$DP/fd/1)\" = /dev/null ] && [ \"\$(readlink /proc/$DP/fd/2)\" = /dev/null ]"
check "daemon: working directory is /" [ "$(readlink "/proc/$DP/cwd")" = "/" ]
check "daemon: it is not a child of the test shell" [ "$(sed 's/^.*) . \([0-9]*\) .*/\1/p' "/proc/$DP/stat" | head -1)" != "$$" ]
saw_stopped "$BP" 5 && ok "daemon: it limits the target" || bad "daemon: the target was never stopped"
OUT=$("$BIN" -d -P "$PF" -l 20 -p "$BP" 2>&1)
RC=$?
check "daemon: a second daemon with a live pid file is refused" [ "$RC" -eq 1 ]
case $OUT in *"File exists"*) ok "...with the reason" ;; *) bad "...no reason given" "$OUT" ;; esac
kill -TERM "$DP"
wait_for 3 gone "$DP" && ok "daemon: SIGTERM stops it" || bad "daemon: SIGTERM did not stop it"
sleep 0.1
check "daemon: it removes its pid file on exit" [ ! -e "$PF" ]
if not_stopped "$BP"; then ok "daemon: the target is not left stopped"; else bad "daemon: target left stopped"; fi
printf '999999\n' > "$PF"
timeout_run 5 "$SPAWN" "$BIN" -d -P "$PF" -l 20 -p "$BP" > /dev/null 2>&1
check "daemon: a stale pid file (dead pid) is replaced" [ $? -eq 0 ]
DP=$(cat "$PF"); track "$DP"
check "daemon: ...by the new pid" [ "$DP" != "999999" ]
kill -TERM "$DP"; wait_for 3 gone "$DP"
(cd "$WORK" && timeout_run 5 "$SPAWN" "$BIN" -d -P rel.pid -l 20 -p "$BP" > /dev/null 2>&1)
check "daemon: a relative pid file lands where the user ran the command" [ -s "$WORK/rel.pid" ]
DP=$(cat "$WORK/rel.pid" 2>/dev/null); track "$DP"
kill -TERM "$DP"; wait_for 3 gone "$DP"
kill -9 "$BP"; wait "$BP" 2>/dev/null

# ---------------------------------------------------------------- how well the limit holds
measure() { # measure LIMIT SECONDS [busy args] -> prints the share of one CPU used, in percent
    lim=$1; secs=$2; shift 2
    "$SPAWN" "$BUSY" "$@" > /dev/null 2>&1 &
    mp=$!
    track "$mp"
    "$SPAWN" "$BIN" -l "$lim" -p "$mp" > /dev/null 2>&1 &
    ml=$!
    track "$ml"
    sleep 1.5
    t0=$(ticks "$mp"); w0=$(date +%s.%N 2>/dev/null || date +%s)
    sleep "$secs"
    t1=$(ticks "$mp"); w1=$(date +%s.%N 2>/dev/null || date +%s)
    kill -TERM "$ml"; wait_for 3 gone "$ml"; wait "$ml" 2>/dev/null
    kill -9 "$mp"; wait "$mp" 2>/dev/null
    awk -v a="$t0" -v b="$t1" -v x="$w0" -v y="$w1" 'BEGIN { printf "%.0f", (b - a) / 100 / (y - x) * 100 }'
}

test_first_chunk() {
    # At 3% of a one-second chunk, the first stop is due after
    # 30 ms. Missing it gives the target a full second.
    start_busy
    "$SPAWN" "$BIN" -l 3 -c 1000000 -p "$BP" > /dev/null 2>&1 &
    LP=$!
    track "$LP"

    if saw_stopped "$BP" 5; then
        used=$(ticks "$BP")
        check "first chunk: target used $used ticks before stopping" \
            [ "$used" -lt "$((hz / 2))" ]
    else
        bad "first chunk: target was never stopped"
    fi

    kill -TERM "$LP"
    wait "$LP" 2>/dev/null
    kill -9 "$BP"
    wait "$BP" 2>/dev/null
}

if [ -n "$CPULIMIT_SKIP_TIMING" ]; then
    echo "skip  limit accuracy (CPULIMIT_SKIP_TIMING set)"
else
    hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
    test_first_chunk

    for lim in 30 70; do
        got=$(measure "$lim" 6)
        lo=$((lim - 12)); hi=$((lim + 12))
        if [ "$hz" = "100" ] && [ "$got" -ge "$lo" ] && [ "$got" -le "$hi" ]; then ok "limit $lim% holds: measured ${got}%"; else bad "limit $lim%: measured ${got}% (accepted $lo-$hi%, clock ticks $hz/s)"; fi
    done
    got=$(measure 50 6 2)      # two threads inside one process: the limit applies to the process as a whole
    if [ "$got" -ge 38 ] && [ "$got" -le 62 ]; then ok "limit 50% holds for a 2-thread process: measured ${got}%"; else bad "limit 50% with 2 threads: measured ${got}%"; fi
    got=$(measure 0 4)
    if [ "$got" -le 8 ]; then ok "limit 0% (almost) stops the target: measured ${got}%"; else bad "limit 0%: measured ${got}%"; fi
fi

summary
