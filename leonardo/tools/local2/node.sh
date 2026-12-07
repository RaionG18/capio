#!/usr/bin/env bash
# One fake node (run by repro.sh inside unshare -Urm --uts --pid):
#   node.sh NAME PORT PTAGS CTAGS   producers of PTAGS and consumers of CTAGS
#                                   (comma-separated lists; "-" = none)
set -u
NAME=$1 PORT=$2 PTAG=$3 CTAG=$4
hostname "$NAME"; mount -t tmpfs tmpfs /dev/shm; mount --bind "$R/hosts" /etc/hosts
log=$R/logs/$NAME; mkdir -p "$log"
(cd "$R/capio_dir" && CAPIO_DIR=$R/capio_dir CAPIO_WORKFLOW_NAME=rep exec ${SRVWRAP:-} ${GDB:+gdb -q -batch -ex run -ex "thread apply all bt" -ex kill --args} "$B/capio/server/capio_server" -o capiocl.config_path="$R/cfg.json" -o capio.root="$R/capio_dir" -o capio.backend.selected=mtcl -o capio.backend.config.mtcl.protocol=TCP -o capio.backend.config.mtcl.port="$PORT" -o capio.backend.config.mtcl.poll_interval_us=100000 -o capio.discovery.selected=fs -o capio.discovery.config.fs.token_directory="$R/tok") >"$log/server.log" 2>&1 &
sp=$!
for i in $(seq 100); do grep -q "Connected to" "$log/server.log" && break; sleep 0.1; done
grep -q "Connected to" "$log/server.log" || echo "$NAME: not connected"
barrier() { touch "$R/sync/$1.$NAME"; until [ -e "$R/sync/$1.nodeA" ] && [ -e "$R/sync/$1.nodeB" ]; do sleep 0.05; done; }
run() { local tag=$2
    CAPIO_DIR=$R/capio_dir CAPIO_WORKFLOW_NAME=rep CAPIO_APP_NAME=$1 INTERCEPT_ALL_OBJS=1 LD_PRELOAD=$B/capio/posix/libcapio_posix.so ${WRAP:-} timeout -s KILL "${TMO:-40}" "$O" -r $1 -n ${NF:-2} -f ${FS:-1048576} -c ${CH:-262144} -q 32 $POS -e $ENGINE -d "$R/capio_dir" -t ${tag}_ >"$log/$1.$tag.out" 2>&1
    echo "$NAME $1 $tag rc=$? $(tail -1 "$log/$1.$tag.out" | cut -c1-60)"; }
runall() { local role=$1 tags=$2 p=(); [ "$tags" = - ] && return; for t in ${tags//,/ }; do run $role $t & p+=($!); done; wait "${p[@]}"; }
now() { date +%s.%N; }
barrier up
if [ "$MODE" = conc ]; then
    runall consumer "$CTAG" & c=$!
    sleep 1; barrier go
    t0=$(now); runall producer "$PTAG"; t1=$(now); wait $c; t2=$(now)
    echo "$NAME TIMING conc producers=$(echo "$t1-$t0" | bc)s makespan=$(echo "$t2-$t0" | bc)s"
else
    barrier go
    t0=$(now); runall producer "$PTAG"; t1=$(now)
    barrier prod
    t2=$(now); runall consumer "$CTAG"; t3=$(now)
    echo "$NAME TIMING seq producers=$(echo "$t1-$t0" | bc)s consumers=$(echo "$t3-$t2" | bc)s makespan=$(echo "$t1-$t0+$t3-$t2" | bc)s"
fi
barrier done
kill -0 $sp 2>/dev/null && echo "$NAME server alive at end" || echo "$NAME server DEAD at end"
kill $sp 2>/dev/null; sleep 1; kill -9 $sp 2>/dev/null; wait $sp 2>/dev/null
