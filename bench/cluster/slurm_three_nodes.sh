#!/bin/bash
# Three raftd on three machines and a client on a fourth, over each network the
# machines share, inside a Slurm allocation of four whole nodes:
#
#   sbatch -N 4 --ntasks-per-node=1 --exclusive -t 00:45:00 bench/cluster/slurm_three_nodes.sh
#
# Build the release preset first, on a shared filesystem all four nodes see.
# Interfaces default to "eth0 ib0"; set RAFTDST_IFACES to change them. Each raftd
# is pinned to the first CPU Slurm gives its step, and its WAL goes to /tmp on
# its own node. Per interface: commit latency at 2000/s and 5000/s for 60 s, then
# 20 leader kills under 500/s. load_gen starts first and the kill comes 4 s
# later, because starting a Slurm step takes about a second and a kill before
# the load is running measures nothing.
set -uo pipefail
TMPDIR=${TMPDIR:-/tmp}
cd "$(dirname "$0")/../.."
B=$PWD/build/release
NODES=($(scontrol show hostnames $SLURM_JOB_NODELIST)); echo "nodes: ${NODES[*]}"
CLIENT=${NODES[3]}
on() { local n=$1; shift; srun --overlap -N1 -n1 -c1 -w "$n" "$@"; }
addr_of() {  # IPv4 of interface $2 on node $1 (no `ip` on PATH there; ask the kernel directly)
  on "$1" /usr/bin/python3 -c "import socket,fcntl,struct,sys; s=socket.socket(); print(socket.inet_ntoa(fcntl.ioctl(s.fileno(),0x8915,struct.pack('256s',sys.argv[1].encode()))[20:24]))" "$2"
}
for n in "${NODES[@]}"; do on $n bash -c 'echo "$(hostname): $(grep -m1 "model name" /proc/cpuinfo | cut -d: -f2)"'; done

start_node() {  # index, peers
  local i=$1 peers=$2
  srun --overlap -N1 -n1 -c4 -w ${NODES[$i]} bash -c \
    "c=\$(taskset -cp \$\$ | cut -d: -f2 | tr -d ' ' | cut -d, -f1 | cut -d- -f1); echo n$i pinned cpu \$c >> /tmp/raftnet-n$i.log; taskset -c \$c $B/tools/raftd --id $i --peers $peers --wal /tmp/raftnet-${SLURM_JOB_ID}-n$i.wal >> /tmp/raftnet-n$i.log 2>&1" &
}
kill_node() { on ${NODES[$1]} pkill -u $USER -x raftd; }

for IF in ${RAFTDST_IFACES:-eth0 ib0}; do
  echo; echo "################ network $IF"
  ips=(); for i in 0 1 2; do ips+=($(addr_of ${NODES[$i]} $IF)); done
  PEERS="${ips[0]}:7401,${ips[1]}:7402,${ips[2]}:7403"; echo "peers $PEERS"
  echo "client $CLIENT -> ${ips[0]}: $(on $CLIENT bash -c "ping -c 20 -i 0.2 -q ${ips[0]} 2>/dev/null | tail -1")"
  for i in 0 1 2; do on ${NODES[$i]} rm -f /tmp/raftnet-${SLURM_JOB_ID}-n$i.wal; start_node $i $PEERS; done
  sleep 4
  for r in 2000 5000; do
    echo; echo "=== $IF commit latency at $r/s for 60s"
    on $CLIENT $B/bench/cluster/load_gen --peers $PEERS --rate $r --seconds 60 --warmup 10 --conns 32
  done
  t1=$(date +%s.%N); on $CLIENT true; t2=$(date +%s.%N); echo "srun step launch on $CLIENT: $(awk -v a=$t1 -v b=$t2 'BEGIN{printf "%.2f", b-a}') s"
  echo; echo "=== $IF failover: kill the leader under load"; echo "kill,gap_ms"
  for k in $(seq 1 20); do
    leader=-1
    for i in 0 1 2; do
      out=$(on $CLIENT $B/tools/raft_client --host ${ips[$i]} --port $((7401 + i)) get __probe__ 2>/dev/null) && rc=0 || rc=$?
      if [[ $rc -eq 0 || "$out" == "(not found)" ]]; then leader=$i; break; fi
    done
    [ $leader -lt 0 ] && { echo "no leader; aborting"; break; }
    # load_gen starts first; the kill comes 4 s later, well after its srun step is up (launch time is
    # measured above), and load_gen runs 10 s, so the gap always falls inside its window.
    t0=$(date +%s.%N)
    on $CLIENT $B/bench/cluster/load_gen --peers $PEERS --rate 500 --seconds 10 --warmup 0 --conns 16 > $TMPDIR/lg.$IF.$k 2>&1 & lp=$!
    sleep 4; tk=$(date +%s.%N); kill_node $leader
    wait $lp
    gap=$(awk '/longest_gap_between_commits_ms/ {print $2}' $TMPDIR/lg.$IF.$k)
    echo "$k,$gap,leader=n$leader,kill_at=$(awk -v a=$t0 -v b=$tk 'BEGIN{printf "%.1f", b-a}')s"
    start_node $leader $PEERS; sleep 3
  done
  for i in 0 1 2; do kill_node $i; done; sleep 2
done
for i in 0 1 2; do echo "--- raftd log n$i"; on ${NODES[$i]} bash -c "grep -c pinned /tmp/raftnet-n$i.log; tail -2 /tmp/raftnet-n$i.log"; done
echo DONE
