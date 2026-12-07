#!/usr/bin/env bash
# Two CAPIO "nodes" on one machine, for reproducing multi-node problems without
# the cluster. Each node runs in its own user/mount/UTS/PID namespace (its own
# hostname, /etc/hosts and private /dev/shm); --kill-child guarantees nothing
# outlives the run.
#
#   repro.sh ENGINE MODE [-p]        ENGINE: io_uring | posix   MODE: seq | conc
#
# Environment:
#   B        CAPIO build dir (default: build-test next to this repo)
#   O        one_to_one binary
#   RUN      run directory (default: ${TMPDIR:-/tmp}/capio_local2_$USER)
#   ATAGS    "producer-tags consumer-tags" of node A (default "g0 -"); each is a
#            comma-separated list, one process per tag
#   BTAGS    same for node B (default "- g0"): A produces g0, B consumes it
#            (cross both ways: ATAGS="g0 g1" BTAGS="g1 g0"; four pairs per node:
#            ATAGS="a0,a1,a2,a3 b0,b1,b2,b3" BTAGS="b0,b1,b2,b3 a0,a1,a2,a3")
#   NF FS CH files, file size, chunk (one_to_one -n -f -c)
#   TMO      seconds before a client is killed (default 40)
#   GDB=1    run the servers under gdb and print backtraces if one crashes
#   SRVWRAP  command prefix for the servers (e.g. strace)
#   WRAP     command prefix for the clients
set -u
S=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$S/../../.." && pwd)
export S B=${B:-$REPO/build-test} O=${O:-$REPO/examples/io_uring/build/one_to_one}
export ENGINE=$1 MODE=$2 POS=${3:-} R=${RUN:-${TMPDIR:-/tmp}/capio_local2_$USER}
# Disk guard: /tmp and /dev/shm may be RAM; refuse to run when low.
for m in /tmp /dev/shm /; do
    free_kb=$(df -Pk "$m" | awk 'NR==2{print $4}')
    [ "$free_kb" -lt 2097152 ] && { echo "ABORT: less than 2 GB free on $m"; exit 9; }
done
rm -rf "$R"; mkdir -p "$R/capio_dir" "$R/tok" "$R/logs" "$R/sync"
printf '127.0.0.1 localhost nodeA nodeB\n' >"$R/hosts"
cat >"$R/cfg.json" <<J
{"name":"rep","IO_Graph":[{"name":"producer","input_stream":[],"output_stream":["*file_*.dat"],"streaming":[{"name":["*file_*.dat"],"committed":"on_close","mode":"no_update"}]},{"name":"consumer","input_stream":["*file_*.dat"],"output_stream":[]}]}
J
unshare -Urm --uts --pid --fork --kill-child bash "$S/node.sh" nodeA 7701 ${ATAGS:-g0 -} & a=$!
unshare -Urm --uts --pid --fork --kill-child bash "$S/node.sh" nodeB 7702 ${BTAGS:-- g0} & b=$!
( sleep $(( ${TMO:-40} + 20 )); kill -9 $a $b 2>/dev/null ) >/dev/null 2>&1 & w=$!
wait $a $b; kill $w 2>/dev/null
# sweep: nothing of this run may outlive it (servers hold RAM in /dev/shm and the ports)
for pat in "$R/cfg.json" "$R/capio_dir"; do pkill -9 -f -- "$pat" 2>/dev/null; done
rm -rf "$R"/capio_dir/*.dat "$R"/capio_dir/capio_logs # data of this run; logs stay
