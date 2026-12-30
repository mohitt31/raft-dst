# Numbers

Every performance number in this repository is listed here with the exact
command that reproduces it, the machine and the build flags. If a number is
not in this file, it has not been measured and must not appear anywhere else.

`bench/reproduce.sh` regenerates all of them.

## Machines

| Name | Hardware | OS | Compiler |
|---|---|---|---|
| mac | Apple M4, 10 cores, 128-byte cache lines, 16 KB pages | macOS 26.5 | Apple Clang 21.0.0 |
| linux | Intel Xeon Gold 6148 @ 2.40 GHz, 2 x 20 cores, no SMT; one whole node of PARAM Shakti (IIT Kharagpur), exclusive | CentOS 7.6, kernel 3.10.0-957 | GCC 13.4.0 (conda-forge), libstdc++ |

Release flags: `-O2 -g -DNDEBUG`. Sanitizers off. Internal DCHECKs off in
release; the safety checker is **on** in every measurement below, because
that is how the fuzzer actually runs.

## Simulator throughput

mac, release, measured 2026-09-18:

    cmake --preset release && cmake --build --preset release
    build/release/bench/sim_bench --seeds 100 --repeats 5 --nodes 5

| Metric | Value |
|---|---|
| simulated cluster-hours per wall-clock minute | 13.6 |
| injected faults per wall-clock second | 382,244 |
| simulator events per wall-clock second | 3,620,273 |

Median of 5 repetitions after a warmup pass. Each repetition does identical
work: 100 seeds, 5 nodes, the fuzzer's chaos profile, 107,415,060 events,
11,341,352 injected faults, 921,507 entries committed, and the same trace
fingerprint `7dcb3c30127ee56a` every time. Two separate runs on a quiet
machine gave 13.6 both times; a run alongside other load gave 14.5, so treat
±1 as the noise floor.

One simulated cluster-hour costs about 4.4 wall seconds here, and the fault
rate is roughly six orders of magnitude above what a real cluster would see.

## Fuzz campaign on the clean engine

mac, release, measured 2026-09-18:

    build/release/tools/raft_fuzz --seeds 1:3000 --keep-going

| Metric | Value |
|---|---|
| seeds | 2,999 |
| failures | 0 |
| entries committed | 23,218,658 |
| client writes acknowledged | 23,193,971 |
| faults injected | 171,478,477 |

An earlier campaign over seeds 300–3000 found one failure, seed 2974, which
turned out to be a false positive in the checker rather than a defect in the
engine (DESIGN.md section 11a). The case is kept in
`tests/regressions/checker-stale-leader-term.repro`.

## Fuzzer effectiveness

How many randomized seeds the fuzzer needs to catch each deliberately
planted bug. Build: `mutants` preset (release flags, planted bugs on,
internal DCHECKs off so the external checker is what gets measured), mac,
measured 2026-09-18 after the checker fix:

    cmake --preset mutants && cmake --build --preset mutants
    for m in 1 2 3 4 5 6; do build/mutants/tools/raft_fuzz --mutation $m --seeds 1:2000; done

| # | Planted bug | Seeds to detect | Reported as |
|---|---|---|---|
| 1 | commit earlier-term entries by counting (Figure 8) | 194 | leader of term 39 is missing committed entry 552 |
| 2 | vote without the up-to-date log check | 1 | leader of term 13 is missing committed entry 147 |
| 3 | a second vote in one term | 2 | vote in term 1 changed from n1 to n4 (after sync) |
| 4 | truncate at prev_index without a conflict | 1 | leader of term 37 is missing committed entry 1147 |
| 5 | follower commit not capped at verified entries | 1,561 | committed a different entry at index 7681 |
| 6 | persist the term but not the vote | 1 | vote in term 1 changed from n1 to none (on restart) |

Bugs 1 and 5 are also caught by targeted scenarios in
`tests/sim/mutants_test.cc`, in well under a millisecond each, which is why
those scenarios exist alongside the random search.

## Cross-platform determinism

The same seeds must produce the same trace everywhere. Measured 2026-09-19:

    build/release/tools/raft_fuzz --seeds 1:30 --fingerprints

| Platform | Compiler | Standard library | Result |
|---|---|---|---|
| macOS 26.5, arm64 | Apple Clang 21.0.0 | libc++ | 29 fingerprints (the range is half-open) |
| Ubuntu 24.04, aarch64 (container) | GCC 13.3.0 | libstdc++ | identical to the above |
| CentOS 7.6, x86-64 (linux, 2026-12-29) | GCC 13.4.0 | libstdc++ | identical to the above |

The x86-64 row is a different architecture, compiler and standard library
from the mac row at once, and all 29 fingerprints match line for line. The
rest of `bench/reproduce.sh` agrees too: `sim_bench` gives the same trace
fingerprint `7dcb3c30127ee56a` over the same 107,415,060 events, the planted
bugs are caught at the same seeds (194, 1, 2, 1, 1,561, 1) with the same
messages, and the 2,999-seed campaign commits the same 23,218,658 entries
with 0 failures.

All tests pass under GCC 13 on Ubuntu 24.04 and on the linux machine
(release 123, asan 124, tsan 124, mutants 125).

On the linux machine the simulator runs at 6.6 simulated cluster-hours per
wall-clock minute (185,337 faults/s), against 13.6 on the mac. Same work,
same fingerprint; the M4 core is simply faster at this.

## Real cluster

linux, release, measured 2026-12-29 and 2026-12-30. **Three `raftd`
processes on one host over loopback**, pinned to cores 2, 3 and 4. This is a
single-host measurement, not a network one.

    RAFTDST_CLUSTER_HOSTS=local bench/cluster/run_all.sh

Offered load 2,000 writes/s for 60 s after a 10 s warmup, 32 connections,
32-byte values. Latency is from when each write was due, so queueing counts.

### WAL on tmpfs: the consensus path without storage

The compute nodes boot diskless: `/` and `/tmp` are tmpfs and the local SSD
is not mounted. A WAL there makes `fdatasync` nearly free, so these rows
measure the replication round trip and the poll loop, not a disk.

| Node | committed | lost | p50 | p99 | p99.9 | max |
|---|---|---|---|---|---|---|
| cn204 | 120,000 | 0 | 122 us | 127 us | 132 us | 4,803 us |
| cn323 | 120,000 | 0 | 202 us | 217 us | 224 us | 6,395 us |

Two nodes of the same model, same binary, differ by about 1.65x. Both are
listed because there is no reason to prefer either.

Failover, 20 leader kills under 500 writes/s (`bench/cluster/failover.sh`),
longest gap the client saw between commits: **median 200 ms**, 168 ms to
286 ms. That sits inside the 150-300 ms election timeout, which is what
it should be.

### Three machines over the network

linux, measured 2026-12-30. Three `raftd` on three separate nodes, the client
on a fourth, over each of the two networks the nodes share. WAL on each node's
tmpfs, as in the table above, so this adds the network and nothing else.

    sbatch -N 4 --ntasks-per-node=1 --exclusive -t 00:45:00 bench/cluster/slurm_three_nodes.sh

**Four whole nodes, exclusive to the job** (cn132, cn164, cn234, cn236):

| network | offered | committed | lost | p50 | p99 | p99.9 |
|---|---|---|---|---|---|---|
| Ethernet, 1 GbE | 2,000/s | 120,000 | 0 | 216 us | 225 us | 233 us |
| Ethernet, 1 GbE | 5,000/s | 300,001 | 0 | 214 us | 223 us | 227 us |
| InfiniBand (IPoIB) | 2,000/s | 120,000 | 0 | 135 us | 140 us | 149 us |
| InfiniBand (IPoIB) | 5,000/s | 300,000 | 0 | 135 us | 139 us | 143 us |

5,000/s costs nothing over 2,000/s on either network, so neither run is near
saturation. InfiniBand takes about 80 us (37%) off every commit, which is two
network round trips (client to leader, leader to a follower) getting cheaper.

Failover across machines, 20 leader kills per network under 500 writes/s:

| network | median | min | max |
|---|---|---|---|
| Ethernet | 226 ms | 161 ms | 321 ms |
| InfiniBand | 225 ms | 161 ms | 280 ms |

Both sit inside the 150-300 ms election timeout plus a round trip. Over a real
network the failover gap is set by the timeout, not by the network.

The same script also ran twice on the cluster's `shared` partition (8 cores per
node, other users' jobs possibly on the same nodes). p50 and p99 came out
within 20 us of the table above (Ethernet 218-222 / 233-242 us, InfiniBand
138-141 / 151-157 us), and failover medians were 223 and 233 ms. p99.9 did not
repeat there (819 against 2,512 us on one row), while on exclusive nodes it
stays within 10 us of p99. So that spread came from the neighbours, not the code.

A first version of the script killed the leader one second after starting the
load. Starting a Slurm step takes 1.4 s here, so the kill landed before the
load began, and the "gap" came out at 8 ms. The script now starts the load first
and kills 4 s later. The 8 ms runs are discarded.

### WAL on Lustre: a real durable write, and what it does to elections

The same three processes with the WAL on the cluster's Lustre filesystem
(over InfiniBand), so every `fdatasync` is a durable write to a network
filesystem. The 2,000/s row is `run_all.sh` with `RAFTDST_DATA` on Lustre; the
lower rates are `load_gen` against the same three processes, one minute each:

    build/release/bench/cluster/load_gen --peers 127.0.0.1:7401,127.0.0.1:7402,127.0.0.1:7403 \
      --rate R --seconds 60 --warmup 10 --conns 32

| offered | achieved | committed | not_leader | lost | p50 | p99 | p99.9 |
|---|---|---|---|---|---|---|---|
| 100/s | 85/s | 5,121 | 791 | 110 | 1.24 ms | 733 ms | 952 ms |
| 250/s | 228/s | 13,667 | 1,258 | 222 | 1.23 ms | 2.33 s | 2.53 s |
| 500/s | 479/s | 28,739 | 1,101 | 181 | 1.22 ms | 1.09 s | 1.46 s |
| 1,000/s | | | | | saturated | | |
| 2,000/s | | | | | saturated | | |

Failover with the Lustre WAL: median 694 ms, worst 9.4 s.

The median is one Lustre sync per batch. The tail is not queueing: even at
100/s one write in fifty is lost to a leader change. The sync runs on the
node's only poll loop, so a sync that stalls past the 150 ms minimum election
timeout also stops heartbeats, and the followers start an election against a
leader that is alive. "Lost" means the client was told its write was lost in
a leader change. No acknowledged write disappeared, and safety is the
checker's job in the simulator, where it passed.

Two items on the left-out list in DESIGN.md are exactly what this shows a
need for: a separate fsync thread, so heartbeats keep flowing while the WAL
syncs, and pre-vote with CheckQuorum, so a slow but alive leader stops
causing term bumps.
