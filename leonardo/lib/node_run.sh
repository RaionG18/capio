#!/usr/bin/env bash
# One experiment, on one node. Launched by run_exp (common.sh) as one srun task
# per node; SLURM_NODEID is this node's rank. All parameters come from the
# environment (exported by run_exp):
#
#   EXP EXP_LOG SYNC ROWS   experiment id, log dir, barrier dir, CSV row dir
#   CONFIG                  fs-lustre | fs-tmp | capio
#   ENGINE                  posix | io_uring
#   PAIRS                   producer/consumer pairs started per node
#   PLACEMENT               local (consumer on the producer's node) |
#                           cross (consumer on the next node: rank+1 mod N)
#   MODE                    seq (all producers, then all consumers) |
#                           conc (consumers start first; streaming, CAPIO only)
#   NFILES FSIZE CHUNK QD   workload of each pair (one_to_one -n -f -c -q)
#   POSFLAG                 "" or "-p" (io_uring: off = -1)
#   DATA_DIR                shared directory: data (fs-lustre) or CAPIO_DIR (capio)
#   CAPIO_CFG CAPIO_TOK CAPIO_PORT WF   CAPIO server config, tokens, port, workflow
#
# Pair g (global id) writes files DIR/g<g>_file_NNNN.dat.
set -u
rank="$SLURM_NODEID"
nnodes="$SLURM_NNODES"
host="$(hostname -s)"
log="$EXP_LOG/node$rank"
mkdir -p "$log"
exec >"$log/node.log" 2>&1
echo "node $rank/$nnodes on $host, $(date -Is)"

# --- barrier over the shared filesystem -----------------------------------------
barrier() { # barrier <name> [timeout_s]
    local name="$1" limit="${2:-600}" start=$SECONDS
    touch "$SYNC/$name.$rank"
    until [ "$(find "$SYNC" -maxdepth 1 -name "$name.*" | wc -l)" -ge "$nnodes" ]; do
        if [ $((SECONDS - start)) -ge "$limit" ]; then
            echo "barrier $name: timeout after ${limit}s"
            return 1
        fi
        sleep 0.5 # gentle on the Lustre metadata server
    done
}
fail() { # fail <reason>: tell the others, then leave
    echo "FAIL: $1"
    echo "$host: $1" >>"$SYNC/failed"
    stop_server
    declare -F pack_capio_logs >/dev/null && pack_capio_logs
    exit 1
}

# --- CAPIO server (stop) -------------------------------------------------------
server_pid=""
stop_server() {
    [ -z "$server_pid" ] && return
    [ -n "$sampler_pid" ] && kill "$sampler_pid" 2>/dev/null
    sampler_pid=""
    kill -TERM "$server_pid" 2>/dev/null
    for _ in $(seq 100); do kill -0 "$server_pid" 2>/dev/null || break; sleep 0.1; done
    kill -KILL "$server_pid" 2>/dev/null
    wait "$server_pid" 2>/dev/null
    server_pid=""
    rm -f /dev/shm/"$WF"* /dev/shm/sem."$WF"* 2>/dev/null
}

# --- CAPIO server resource use --------------------------------------------------
# Every second: the server's CPU time, resident memory (heap: CAPIO keeps file
# data there) and shared memory, and this workflow's /dev/shm objects. At the
# end, one row per node in $ROWS/../servers/ (collected into servers.csv).
sampler_pid=""
sample_server() { # sample_server <pid> <csv>
    local pid="$1" out="$2" tck t0 now ut st rss shm dev
    tck=$(getconf CLK_TCK)
    t0=$(date +%s.%N)
    echo "t_s,cpu_s,rss_kb,shmem_kb,devshm_kb" >"$out"
    while [ -r "/proc/$pid/stat" ]; do
        read -r ut st < <(awk '{print $14, $15}' "/proc/$pid/stat" 2>/dev/null) || break
        rss=$(awk '/^VmRSS:/{print $2}' "/proc/$pid/status" 2>/dev/null)
        shm=$(awk '/^RssShmem:/{print $2}' "/proc/$pid/status" 2>/dev/null)
        dev=$(du -ck /dev/shm/"$WF"* 2>/dev/null | tail -1 | cut -f1)
        now=$(date +%s.%N)
        echo "$(awk -v a="$now" -v b="$t0" 'BEGIN{printf "%.1f", a-b}'),$(awk -v u="${ut:-0}" -v s="${st:-0}" -v t="$tck" 'BEGIN{printf "%.2f", (u+s)/t}'),${rss:-0},${shm:-0},${dev:-0}" >>"$out"
        sleep 1
    done
}
server_report() { # one CSV row with the server's totals, taken before it stops
    [ -n "$server_pid" ] && [ -r "/proc/$server_pid/stat" ] || return 0
    local tck ut st hwm usage="$log/server_usage.csv"
    tck=$(getconf CLK_TCK)
    read -r ut st < <(awk '{print $14, $15}' "/proc/$server_pid/stat")
    hwm=$(awk '/^VmHWM:/{print $2}' "/proc/$server_pid/status")
    mkdir -p "$ROWS/../servers"
    awk -F, -v r="$rank" -v h="$host" -v u="$ut" -v s="$st" -v t="$tck" -v hwm="$hwm" '
        NR > 1 { if ($3 > rss) rss = $3; if ($4 > shm) shm = $4; if ($5 > dev) dev = $5 }
        END { printf "%s,%s,%.2f,%.2f,%d,%d,%d,%d\n", r, h, u/t, s/t, hwm, rss, shm, dev }' \
        "$usage" >"$ROWS/../servers/node$rank.csv"
}

# --- data directory -----------------------------------------------------------
case "$CONFIG" in
fs-lustre | capio) dir="$DATA_DIR" ;;
fs-tmp)
    dir="${TMPDIR:-/tmp}/capio_bench_${SLURM_JOB_ID}_$EXP"
    mkdir -p "$dir"
    ;;
*) fail "unknown CONFIG $CONFIG" ;;
esac

# --- CAPIO server (start) ------------------------------------------------------
# CAPIO's internal logs (only with a log build, see jobs/40_capio_logs.slurm):
# server and clients of this node write under CALF_ROOT/node<rank>, packed into
# the experiment's log directory when the node is done.
if [ "$CONFIG" = capio ] && [ -n "${CALF_ROOT:-}" ]; then
    export CALF_LOG_DIR="$CALF_ROOT/node$rank"
    mkdir -p "$CALF_LOG_DIR"
fi
pack_capio_logs() {
    [ -n "${CALF_LOG_DIR:-}" ] && [ -d "$CALF_LOG_DIR" ] || return 0
    tar -czf "$log/capio_logs.tar.gz" -C "$CALF_ROOT" "node$rank" && rm -rf "$CALF_LOG_DIR"
}

# Server-to-server traffic over InfiniBand: the hostname resolves to the 1 Gb/s
# management network (brmgt); <host>-interconnect-1 is the node's ib0 address.
if [ "$CONFIG" = capio ]; then
    ib_host="$host${LEO_IB_SUFFIX--interconnect-1.leonardo.local}"
    if getent hosts "$ib_host" >/dev/null; then
        export CAPIO_MTCL_ADVERTISE_HOST="$ib_host"
        echo "CAPIO servers connect over $ib_host ($(getent hosts "$ib_host" | cut -d' ' -f1))"
    else
        echo "WARNING: $ib_host does not resolve; CAPIO servers use the hostname's network"
    fi
fi

if [ "$CONFIG" = capio ]; then
    # Another job on this node may hold the port: peers would then reach its server.
    if command -v ss >/dev/null && [ -n "$(ss -Hltn "sport = :$CAPIO_PORT")" ]; then
        fail "TCP port $CAPIO_PORT is already in use on $host"
    fi
    # Like CAPIO's multinode integration test: the server runs in CAPIO_DIR on a
    # shared filesystem. MTCL over TCP, servers found through token files on Lustre.
    (cd "$dir" && CAPIO_DIR="$dir" CAPIO_WORKFLOW_NAME="$WF" exec "$CAPIO_SERVER" \
        -o capiocl.config_path="$CAPIO_CFG" -o capio.root="$dir" \
        -o capio.backend.selected=mtcl -o capio.backend.config.mtcl.protocol=TCP \
        -o capio.backend.config.mtcl.port="$CAPIO_PORT" \
        -o capio.backend.config.mtcl.poll_interval_us=100000 \
        -o capio.discovery.selected=fs \
        -o capio.discovery.config.fs.token_directory="$CAPIO_TOK") >"$log/server.log" 2>&1 &
    server_pid=$!
    started=0
    for _ in $(seq 600); do
        grep -q "successfully started" "$log/server.log" && { started=1; break; }
        kill -0 "$server_pid" 2>/dev/null || break
        sleep 0.1
    done
    [ "$started" = 1 ] || fail "CAPIO server did not start"
    # Full mesh: every server logs one "Connected to" line per peer.
    connected=0
    for _ in $(seq 1200); do
        [ "$(grep -c "Connected to" "$log/server.log")" -ge $((nnodes - 1)) ] && { connected=1; break; }
        sleep 0.1
    done
    [ "$connected" = 1 ] || fail "CAPIO servers did not connect ($(grep -c "Connected to" "$log/server.log")/$((nnodes - 1)))"
    echo "server up and connected, $(date -Is)"
    sample_server "$server_pid" "$log/server_usage.csv" &
    sampler_pid=$!
fi

# --- one producer or consumer -------------------------------------------------------
run_proc() { # run_proc <producer|consumer> <pair id>
    local role="$1" g="$2" out="$log/${1}_g$2.out"
    local -a prefix=()
    if [ "$CONFIG" = capio ]; then
        prefix=(env CAPIO_DIR="$dir" CAPIO_WORKFLOW_NAME="$WF" CAPIO_APP_NAME="$role"
            INTERCEPT_ALL_OBJS=1 LD_PRELOAD="$CAPIO_LIB")
    fi
    local t0 t1 rc
    t0=$(date +%s.%N)
    # GNU time measures the program itself (it runs before env/LD_PRELOAD): user and
    # system CPU seconds and peak resident memory.
    local tf="$log/${role}_g$g.time"
    timeout -s KILL "${PROC_TIMEOUT:-900}" /usr/bin/time -o "$tf" -f "%U %S %M" \
        "${prefix[@]}" "$ONE_TO_ONE" -r "$role" -n "$NFILES" \
        -f "$FSIZE" -c "$CHUNK" -q "$QD" $POSFLAG -e "$ENGINE" -d "$dir" -t "g${g}_" >"$out" 2>&1
    rc=$?
    t1=$(date +%s.%N)
    local metrics secs bytes mbps verified
    metrics=$(grep -m1 '^engine=' "$out")
    secs=$(sed -n 's/.* secs=\([^ ]*\).*/\1/p' <<<"$metrics")
    bytes=$(sed -n 's/.* bytes=\([^ ]*\).*/\1/p' <<<"$metrics")
    mbps=$(sed -n 's/.* MBps=\([^ ]*\).*/\1/p' <<<"$metrics")
    verified=$(sed -n 's/^verified \([0-9]*\)\/.*/\1/p' "$out")
    [ "$role" = producer ] && verified=""
    local cpu_u="" cpu_s="" maxrss=""
    [ -s "$tf" ] && read -r cpu_u cpu_s maxrss < <(tail -1 "$tf")
    echo "$role,$g,$host,$rank,$t0,$t1,${secs:-},${bytes:-},${mbps:-},${verified:-},$rc,${cpu_u:-},${cpu_s:-},${maxrss:-}" \
        >"$ROWS/${role}_g$g.csv"
    return "$rc"
}

# Pairs whose producer / consumer runs on this node.
producers=()
consumers=()
for ((k = 0; k < PAIRS; k++)); do
    producers+=($((rank * PAIRS + k)))
    if [ "$PLACEMENT" = cross ]; then
        consumers+=($((((rank - 1 + nnodes) % nnodes) * PAIRS + k)))
    else
        consumers+=($((rank * PAIRS + k)))
    fi
done
echo "producers: ${producers[*]}  consumers: ${consumers[*]}"

run_all() { # run_all <role> <ids...>: concurrently, wait for all
    local role="$1" pids=() ok=0
    shift
    for g in "$@"; do run_proc "$role" "$g" & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p" || ok=1; done
    return "$ok"
}

barrier ready || fail "barrier ready"
status=0
if [ "$MODE" = seq ]; then
    run_all producer "${producers[@]}" || status=1
    barrier produced || fail "barrier produced"
    run_all consumer "${consumers[@]}" || status=1
else
    cpids=()
    for g in "${consumers[@]}"; do run_proc consumer "$g" & cpids+=($!); done
    sleep 1 # the consumers are waiting for files that do not exist yet
    barrier consumers_started || fail "barrier consumers_started"
    run_all producer "${producers[@]}" || status=1
    for p in "${cpids[@]}"; do wait "$p" || status=1; done
fi
barrier done || status=1

if [ "$CONFIG" = capio ]; then
    # CAPIO keeps the files in memory: none may reach the real filesystem.
    ondisk=$(find "$dir" -maxdepth 1 -name 'g*_file_*.dat' 2>/dev/null | wc -l)
    echo "CAPIO files on the real filesystem: $ondisk"
    [ "$rank" = 0 ] && echo "$ondisk" >"$EXP_LOG/files_on_disk"
    barrier checked 60 || true
fi
server_report
stop_server
pack_capio_logs
[ "$CONFIG" = fs-tmp ] && rm -rf "$dir"
echo "node $rank done, status $status, $(date -Is)"
exit "$status"
