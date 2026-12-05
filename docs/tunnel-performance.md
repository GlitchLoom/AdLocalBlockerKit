# Tunnel performance, threading and coverage

Status: **implemented on the Mac, device verification pending** (steps 1–14 of "Order"; see
"Results" and "Verifying on the device"). Covers the code on branch `fix/tunnel-reliability` (commit `4cdcc96`).
Scope: **the SDK only**. Host apps are out of scope: they decide which options to turn on.
Measurements were taken on a Mac (8 cores, Wi-Fi, upstream 1.1.1.1). They show trends; the
numbers must be confirmed on an iPhone (see "Verifying on the device"). The benchmarks used
are not in the repository yet: making them reproducible is the first implementation step.

Design principle: the SDK is a toolkit. Every network or coverage behavior that changes what
is sent where, or what the user is protected from, is an **option with a documented default**
(see "Options and defaults"). The SDK never contacts a resolver the integrating app did not
configure.

## Summary

- The filter itself is cheap: **1.3 µs per query** in release builds with the AdGuard list
  (194k domains). CPU time is not the problem.
- Problems appear only when **many queries arrive at once**, as when a heavy page opens:
  Safari asks A + AAAA + HTTPS for every host at the same moment.
  - **Today:** for a burst of 150 queries, the median latency rises from ~30 ms to ~500 ms
    and 10–13 % of the queries get no answer.
  - **Cause:** one `NWConnection` is created per query. Our queue is not the cause: dispatching
    the 150 queries takes it only 6.6 ms.
- A lost query is never retried by the tunnel. The client retries after about 1 s, so every
  loss adds a visible pause of at least 1 s. There is only one resolver: if a Wi-Fi network
  blocks it, no query works.
- The client's own retransmissions arrive as new, identical queries and are forwarded again,
  so a slow upstream doubles the number of queries in flight exactly during a burst.
- The event log is rewritten on every flush (7–14 ms every 3 s on the DNS queue), because with
  query details 3000 lines no longer fit in 1 MB.
- **Coverage:** some traffic never reaches the filter, or passes it unchecked. The largest gap
  is trackers hidden behind a first-party CNAME, which we resolve but do not check (see
  "Coverage: what the filter does not see").
- **Threads:** the extension's logic runs on **one serial queue**, so at most one thread at a
  time. That is enough. A thread (or a core) per query would make things worse, not better
  (see "Threading analysis").

## How a query flows

Before this work (commit `4cdcc96`):

```
App socket ──▶ system resolver (mDNSResponder) ──▶ fake DNS 198.18.0.2 / fd00:ad10:ca1::2
                                                        │ routed into the tunnel
NEPacketTunnelFlow.readPackets (system queue) ──▶ DNSTunnelCore.handle(packets:)
                                                        │ queue.async
                                     ┌── serial queue "adblocker.dns-tunnel-core" ──┐
                                     │ parse IP/UDP → DNSQuery → DomainFilter.decide │
                                     │   blocked  → synthetic answer → writePackets  │
                                     │   TCP:53   → RST            → writePackets    │
                                     │   forward  → UDPUpstreamResolver.resolve      │
                                     │               new NWConnection per query ─────┼──▶ 1.1.1.1:53
                                     │   response → size check → writePackets ◀──────┼── (TCP retry if TC)
                                     │ every 3 s: status.json + events.jsonl         │
                                     └───────────────────────────────────────────────┘
```

Now:

```
NEPacketTunnelFlow.readPackets ──▶ DNSTunnelCore.handle(packets:)
   ┌── DNS queue "adblocker.dns-tunnel-core" (.userInitiated) ─────────────────────────┐
   │ parse → decide (allowlist > custom > built-in sets > lists)                        │
   │   blocked / TCP RST → collected, one writePackets per batch                        │
   │   forward → retransmission of a pending query? coalesced, not sent again           │
   │           → UpstreamSet (active upstream; failover after 3 failures, probe)        │
   │               → UDPUpstreamResolver: pool of 4 shared sockets, random id,          │──▶ upstreams
   │                 validation (id + question), RTT-based retransmission, TCP retry    │◀── configured by the app
   │   answer → CNAME uncloaking → size check → writePackets (client id restored)       │
   │ flush every 3 s (±1 s): snapshot only ─────────┐                                   │
   └────────────────────────────────────────────────┼───────────────────────────────────┘
   I/O queue "adblocker.dns-tunnel-io" (.utility) ◀─┘ status.json, events.jsonl (trim by size)
   reload queue "adblocker.dns-tunnel-reload" (.utility): config + lists, then swapped on the DNS queue
```

## Measurements

| Scenario | Median latency | No answer within 4 s |
|---|---|---|
| One host at a time (3 queries) | 7 ms (30 ms cold) | 0 |
| 20 hosts / 60 queries, one connection per query | 57–85 ms, tail > 1.1 s | 7–25 % |
| 50 hosts / 150 queries, one connection per query | **470–580 ms** | 11–13 % |
| 50 hosts / 150 queries, one shared UDP socket | **26–32 ms** | 3–10 % |
| 100 hosts / 300 queries, one shared UDP socket | 49–63 ms | ~10–20 % |

| Cost | Value |
|---|---|
| Parse and decide one query (AdGuard list, release) | 1.26 µs (12.8 µs in debug) |
| Serial-queue time to dispatch 150 forwarded queries (parse, decide, create and start 150 connections) | 6.6 ms |
| Size of one event with details | ~400 bytes → 3000 kept lines = 1160 KB, above the 1 MB limit |
| `appendEvents` when trimming every time | 7 ms (release), 14 ms (debug), every 3 s |
| App `recentEvents(limit: 1000)` on the main actor | ~16–36 ms every 2 s |
| Threads in the test process during a 150-query burst | no growth (9 → 9) |

Method (first, ad-hoc run): test-only benchmarks against the real `DNSTunnelCore` and `UDPUpstreamResolver`, plus a
plain `NWConnection` shared socket for comparison. Losses that also happen with a single socket
come from the network and the resolver (UDP loss, slow authoritative servers). The tunnel
cannot avoid them, but it can recover from them faster (fix 3).

### Baseline (reproducible)

Recorded with `BlockerBenchmarkTests` at the start of the work (Mac, release build,
`BENCHMARKS=1 swift test -c release --filter BlockerBenchmarkTests`; add `NETWORK_TESTS=1` for
the real upstream). Every later step is compared with these rows.

Local fake resolver on 127.0.0.1 (no network loss, so only the tunnel's own cost shows):

| Burst | `DNSTunnelCore`, one connection per query | Plain shared socket |
|---|---|---|
| 3 queries (warm) | 0.6 ms | 0.4 ms |
| 60 queries | 38 ms | 0.7 ms |
| 150 queries | **253 ms**, 22 SERVFAIL (cap 128) | **1.6 ms** |
| 300 queries | 249 ms, 172 SERVFAIL (cap 128) | 3.2 ms |

Even on loopback, the 128 connections answer together after ~250 ms while the serial queue is
idle after 2 ms: the delay is the connection setup inside Network.framework (fix 1). The first
burst of a process is ~870 ms (cold start) and is measured separately.

Real upstream 1.1.1.1 over Wi-Fi (median / p90, unanswered within 4 s):

| Burst | One connection per query | Plain shared socket |
|---|---|---|
| 60 queries | 114 ms / 1185 ms, 8 % | 18 ms / 29 ms, 8 % |
| 150 queries | 321 ms / 1220 ms, 13 % + 22 SERVFAIL | 33 ms / 1113 ms, 5 % |
| 300 queries | 328 ms / 1145 ms, 4 % + 172 SERVFAIL | 49 ms / 1090 ms, 26 % |

The ~1.1 s tails appear with both designs: they come from the resolver and the network
(uncached names, HTTPS records, NXDOMAIN for made-up names), which is what fix 3 addresses. The
26 % loss of 300 queries on one socket suggests rate limiting by the resolver: the socket pool of
fix 1 and fix 3 must be checked against it.

| Cost | Baseline |
|---|---|
| Parse and decide one query (194k-domain synthetic list) | 1.45 µs release, 15.8 µs debug |
| Serial-queue time to dispatch 150 forwarded queries | 2.4 ms (cap raised to 1024 for the measure) |
| Size of one event with details | ~475 bytes; after a trim the file is still 1382 KB, so every flush trims |
| `appendEvents` below the limit / when trimming | 0.4 ms / 7.6 ms release (15.8 ms debug) |
| `recentEvents(limit: 1000)` | 14 ms release, 23 ms debug |
| Process threads during a 150-query burst | no growth |

## Proposed fixes

### 1. One shared UDP socket per resolver

**Problem.** `UDPUpstreamResolver` opens one `NWConnection` per query. For each one,
Network.framework evaluates the path and creates a flow. In a burst these setups queue up
inside the framework: our queue is free after 6.6 ms, yet the answers arrive hundreds of
milliseconds later. More queries stay in flight longer, so more of them time out, and the
128 cap is reached sooner.

**Why it matters.** A web page opens dozens of hosts within a second. A delay of 0.5 s on DNS
is a delay of 0.5 s before each connection starts, and it is visible.

**Change.**
- One long-lived UDP `NWConnection` per upstream resolver. Queries are matched to answers by
  transaction id.
- **Id rewriting:** each forwarded query gets a fresh random 16-bit id from the tunnel. Different
  clients can use the same id, so client ids cannot be used directly. The client's id is put
  back in the answer.
- **Validation:** an answer is accepted only if its id is pending *and* its question (name, type,
  class) matches the query. Anything else is dropped. This keeps protection against spoofed
  answers close to the per-query design, which had a random source port for every query.
- **Several sockets:** keep a small pool (for example 4 sockets) and replace a socket after N
  queries or T seconds, so the source port changes. Together with the random id this keeps
  forged answers hard to guess.
- **Network changes:** recreate the sockets on `.failed`, on `viabilityUpdateHandler(false)`
  and on `betterPathUpdateHandler(true)`. Wi-Fi ↔ cellular switches would otherwise leave a
  socket bound to the old interface. Re-send the pending queries on the new socket.
- **Keep unchanged:** the TCP retry for truncated answers (a short-lived TCP connection is fine,
  it is rare), the `Response` and error types, and `cancelAll()`.

**Risks.** Matching ids is new logic: a bug would deliver answers to the wrong client. It needs
tests with colliding client ids, out-of-order answers, duplicate answers and answers to
cancelled queries.

**Done when.** The 150-query burst has a median below 50 ms on the Mac. No answer is delivered
to a different query. Existing tests stay green.

### 2. Coalesce client retransmissions

**Problem.** When an answer is late, the system resolver retransmits the same query (same
source address and port, same id, same question) after about 1 s. `DNSTunnelCore` treats it as a
new query and forwards it again. Under load this doubles the queries in flight, fills the cap
sooner and sends duplicate traffic to the resolver.

**Change.** Keep the pending queries keyed by (client address and port, client id, question).
A retransmission of a pending query is not forwarded again: it is counted
(`clientRetransmissions`) and the answer, when it arrives, is written to the client once.
Different clients that happen to use the same id stay separate.

**Done when.** Three copies of a pending query produce one upstream query and one answer.

### 3. Fast retry and resolver failover

**Problem.** When the upstream drops a packet, the tunnel waits silently until its 4 s timeout.
Meanwhile the client retransmits after about 1 s, and that becomes a pause of at least 1 s on
the page. With a single resolver, a network that blocks it (some hotel, office and school
Wi-Fi) breaks all name resolution.

**Change.**
- **Retransmit:** resend a query that has had no answer after
  `max(300 ms, 2 × smoothed RTT)`, at most twice, within the same overall deadline.
- **Failover:** allow a list of upstreams instead of a single one. Use the next one when the
  current one misses several queries in a row, and switch back after a successful probe.
  - **No fallback by default.** The list contains only the resolvers the integrating app
    configured (typically from the user's choice); with one entry, nothing is sent anywhere
    else. This keeps the rule "networking only to the user-chosen upstream DNS".
  - Suggesting pairs from the same provider (1.1.1.1 / 1.0.0.1, 9.9.9.9 / 149.112.112.112) is
    a documentation example for apps, not an SDK default.
- **Answer at the deadline:** an option, `.silence` (today's behavior, the client retries) or
  `.servfail` (apps fail fast). Default `.silence` until measured on a device: a SERVFAIL can be
  cached by the system resolver as a negative answer, and turn a transient loss into a failed
  resource.
- **Configuration:** `FilterConfiguration` gains an upstream list, read leniently: an old file
  with the single `upstreamDNS` string reads as a list of one. `upstreamDNS` and
  `setUpstreamDNS(_:)` keep working.

**Done when.**
- A simulated 20 % packet loss (a fake server that drops answers) keeps the p90 latency under
  1 s.
- With two configured upstreams, an unreachable first one moves traffic to the second within a
  few queries. With one configured upstream, no other address is ever contacted.

### 4. Raise the in-flight cap (after fix 1)

**Problem.** Above 128 pending queries the client immediately gets SERVFAIL, and Safari then
fails that resource. With one connection per query this already happens with 50 hosts, because
queries stay pending for a long time.

**Change.** With fix 1 a pending query costs no socket, only about 1 KB of memory (the query,
the client address, a closure). Raise the default to 512 (~0.5 MB at most). Keep it overridable
through `maxInFlightQueries`. Do not raise it before fix 1, because each pending query still
holds a socket today.

### 5. Trim the event log by size, off the DNS queue

**Problem.** Trimming keeps the last 3000 lines. With details an event is ~400 bytes, so 3000
lines are 1.16 MB, still above the 1 MB threshold. Every flush (every 3 s) therefore reads and
rewrites the whole file on the same serial queue that answers DNS (7–14 ms). It also writes to
storage continuously, which costs battery.

**Change.**
- **Trim by size:** when the file exceeds 1 MB, keep the newest ~512 KB (cut at a line
  boundary). A trim then happens about once every 500 KB of new events, not on every flush.
- **I/O off the DNS queue:** move all App Group writes (status and events) to a separate serial
  queue with `.utility` QoS. The DNS queue only hands over a snapshot. A slow disk can no longer
  delay answers.
- **Reader side** (`BlockerClient.refresh()`, in BlockerKit): stop decoding 1000 events on the
  main actor every 2 s (16–36 ms, which drops frames).
  - Read and decode off the main actor.
  - Read only the bytes added since the last read, through a cursor (offset plus file
    identity). A trim or `clearEvents()` replaces the file atomically, so the cursor must
    detect a new file (inode change, or a size smaller than the offset) and read from the
    start.
  - Publish the result on the main actor.

### Order

Each step lands as its own commit with tests and is checked on an iPhone before the next one.

1. Reproducible benchmarks and shared test support (fake DNS server with loss, delay, wrong
   ids, duplicates).
2. Visibility counters (M2, C7).
3. Queue QoS and timer leeway (T3, T5).
4. Event log by size, I/O off the DNS queue, incremental reader (fix 5, T1, T7).
5. Reload off the DNS queue, batched writes (T2, T4).
6. `BlockerResolver` module, move only (see "Modules").
7. Shared UDP sockets (fix 1).
8. Coalesce client retransmissions (fix 2).
9. In-flight cap 512 (fix 4).
10. Fast retry and answer at the deadline (fix 3, first part).
11. Upstream list and failover (fix 3, second part).
12. CNAME uncloaking (M1).
13. Coverage options (M3, M4, M5).
14. Optional: `BlockerStorage` module.

## Modules

The SDK is built from small targets with one-way dependencies. The work above adds:

| Target | Depends on | Why | Contents |
|---|---|---|---|
| **BlockerResolver** | BlockerCore; imports Network | Upstream forwarding becomes the most complex part (socket pool, id matching, retransmission, failover). Isolated, it can be tested with a fake transport and no sockets | `DatagramTransport` protocol and its `NWConnection` implementation, socket pool, pending table with id rewriting, RTT estimator, failover policy, TCP retry |
| **BlockerTestSupport** (tests only) | BlockerCore, Network | The fake DNS server and packet builders are private to one test file today and are needed by several targets | Fake DNS server with configurable loss, delay, wrong ids or questions, duplicates, silence |
| **BlockerBenchmarkTests** (tests only) | the targets above | The numbers in this document must be reproducible | Bursts of 60/150/300 queries, decision cost, flush cost; run only with `BENCHMARKS=1` |
| *optional* **BlockerStorage** | BlockerCore | Separates App Group I/O from the tunnel logic | `SharedContainer`, models, event log, configuration editing |

The coverage logic (CNAME chain, built-in domain sets) is pure and goes in BlockerCore. New
dependency chain: BlockerKit / BlockerTunnel → BlockerPlatform → BlockerResolver → BlockerCore.

## Options and defaults

Every choice that changes what is sent where, or what the user is protected from, is set by the
integrating app (usually from the user's choice) and stored in `FilterConfiguration`:

| Option | API (`BlockerClient`) | Default | Why this default |
|---|---|---|---|
| Upstream list (primary, then fallbacks) | `setUpstreams(_:)`, `setUpstreamDNS(_:)` | only the configured primary | No traffic to resolvers the app did not choose |
| Answer at the deadline | `setDeadlineResponse(_:)` | `.silence` | Today's behavior; `.servfail` only after device measurements |
| CNAME uncloaking (M1) | `setCNAMEUncloaking(_:)` | on | Uses data already received, sends nothing new |
| Firefox canary (M3) | `setBuiltInSet(.firefoxCanary, enabled:)` | on | One rule, no cost, harmless |
| Known DoH resolvers (M4) | `setBuiltInSet(.dohResolvers, enabled:)` | off | Can break apps that require their own DNS |
| Private Relay block (M5) | `setBuiltInSet(.privateRelay, enabled:)` | off | Removes a privacy protection: the user's choice |

Engineering knobs, with defaults in code:

| Knob | Where | Default |
|---|---|---|
| In-flight cap | `BlockerPacketTunnelProvider.maxInFlightQueries` | 512 (~1 KB each, no socket) |
| Socket pool, rotation | `UpstreamTransportOptions` | 4 sockets, rotate after 1000 queries or 60 s |
| Retransmission | `RetransmissionOptions` | on; RTO `max(2·SRTT, SRTT+4·RTTVAR)` in 300 ms–2 s, initial 500 ms, at most 2, at most 32 queries retransmitting |
| Failover | `FailoverOptions` | switch after 3 consecutive failures; probe `. NS` to the primary at most every 30 s |
| Event log | `SharedContainer` | trim above 1 MB to the newest ~512 KB |

## Results

Same Mac and benchmarks as "Baseline (reproducible)", release build, at the end of step 14:

| Scenario | Baseline | Now |
|---|---|---|
| Burst 150 queries, local fake resolver | 253 ms median, 22 SERVFAIL | **2.2 ms**, 0 SERVFAIL |
| Burst 300 queries, local fake resolver | 249 ms, 172 SERVFAIL | **3.7 ms**, 0 SERVFAIL |
| Burst 150 queries, 1.1.1.1 (median / p90) | 321 / 1220 ms, 13 % unanswered + 22 SERVFAIL | **30 / 46 ms**, 0 % |
| Burst 300 queries, 1.1.1.1 | 328 / 1145 ms, 4 % + 172 SERVFAIL | **66 / 357 ms**, 0 % (92 retransmitted) |
| 20 % packet loss, 150 queries | — | p90 322 ms, 0.4 % unanswered (17 % without retransmission) |
| Serial-queue time to dispatch 150 queries | 2.4 ms | 0.7 ms |
| Event log append when trimming | 7.6 ms, on every flush | 1.5 ms, about every 512 KB |
| Refresh of the event log in the app | 14 ms on the main actor | 0.5 ms incremental, off the main actor |
| Reload of a 194k list, time on the DNS queue | 0.2 ms | 0.015 ms |
| Decision per query (194k list + canary) | 1.45 µs | 1.52 µs |
| CNAME uncloaking per answer (chain of 3) | — | 4.3 µs |
| Failover, primary refusing / silent | — | traffic on the fallback after 0.2 s / 4.1 s |

At 300 queries the single shared socket used as reference still loses ~15 % against 1.1.1.1: the
resolver limits bursts from one address, and retransmission recovers them.

## Public API changes (for apps)

All additive, except one source change:
- `BlockerClient`: `refreshNow() async`, `setUpstreams(_:)`, `setDeadlineResponse(_:)`,
  `setCNAMEUncloaking(_:)`, `setBuiltInSet(_:enabled:)`.
- Types: `DeadlineResponse`, `BuiltInDomainSet` (BlockerCore), `ReservedListIDError`,
  `DNSQuestion`/`DNSMessage` (BlockerCore).
- `FilterConfiguration`: `upstreams`, `deadlineResponse`, `cnameUncloaking`, `blockFirefoxCanary`,
  `blockKnownDoHResolvers`, `blockPrivateRelay` (all read leniently; `upstreamDNS` still written
  for older extensions).
- `TunnelStatus`: `unparsedQueries`, `clientRetransmissions`, `upstreamMismatchedAnswers`,
  `upstreamRetransmissions`, `blockedViaCNAME`, `activeUpstream`, `upstreamFailovers`,
  `stoppedAt`, `previousSessionStartedAt`, `previousSessionEndedAt`, `previousSessionEndedCleanly`.
- `QueryEvent`: `unparsed`, `cnameTarget`; `upstream` is now the resolver that answered.
- Behavior: `refresh()` returns before the data is published (use `refreshNow()` to wait);
  client retransmissions are coalesced and counted in `totalQueries` but not in `forwarded`;
  queries blocked via CNAME count in `blocked`, not in `forwarded`; unparsed queries are logged
  with an empty domain.
- **Source change:** `FilterConfiguration.upsertList(_:)` now `throws` (`ReservedListIDError` for
  ids starting with `builtin.`).

## Follow-ups

- **Faster failover from a silent primary:** queries already sent to it fail at their deadline
  (~4 s, 410 of 1000 in the benchmark). Re-sending the pending ones to the fallback when the
  switch happens would remove that pause, at the cost of sending those names to a second
  resolver earlier.
- **DNS over TCP from clients** is still reset, not served.
- M6 (routing public resolver IPs into the tunnel) only if the counters show C4 matters.
- `.servfail` at the deadline: decide the default after the lossy-network test.

## Threading analysis

### Inventory

| Where | Execution context | Work |
|---|---|---|
| Extension | System thread of `NEPacketTunnelFlow.readPackets` | Receives batches of packets, hands them over with `queue.async` |
| Extension | **Serial queue `adblocker.dns-tunnel-core`** (GCD) | Everything else: parsing, decisions, synthetic answers, starting upstream queries, their completions, timeouts, status and event flush, reload, stop |
| Extension | Network.framework internals | Path evaluation, socket I/O. Callbacks are delivered on our serial queue |
| Extension | Provider callbacks (system) | `startTunnel`, `stopTunnel` (`queue.sync`), `handleAppMessage` (`queue.async`) |
| App | Main actor | `BlockerClient`, `TunnelController`, refresh timer, App Group reads in `refresh()` |
| App | `Task.detached(priority: .userInitiated)` | List compilation (`ListCompiler.compile`, `synthetic`) |

### How many threads

- **Our own logic:** one thread at a time. A serial GCD queue is not a dedicated thread: GCD
  lends it a worker thread while there is work and takes it back when the queue is idle.
- **Whole extension process:** a handful of threads, all managed by the system (main thread,
  packet-flow thread, GCD workers, Network.framework). In the benchmark the process went from
  9 threads before a 150-query burst to 9 at the peak and 5 afterwards. No thread is created
  per query or per connection.
- **Concurrency without threads:** up to 128 queries are in flight *at the same time* on that
  single thread. Waiting for the network costs no CPU: the queue starts a query, moves on, and
  handles the answer when it arrives. This is asynchronous I/O, the model used by event-driven
  network daemons, mDNSResponder included.

### CPU budget

| Load | Serial-queue time |
|---|---|
| Decision for one query | 1.26 µs |
| 150-query burst, today | 6.6 ms. Mostly the creation of 150 connections (~40 µs each); decisions are 0.2 ms |
| 1000 queries per second (far above a phone's normal rate) | ~5 % of one core today, below 1 % with fix 1 |

The queue is idle almost all the time. A busy phone sends a few to a few dozen queries per
second.

### A thread, or a core, per query?

**No.** It would not help, and it would cost more:

1. **The work is I/O-bound.** Of the ~30 ms a query takes, about 1 µs is our CPU and the rest is
   waiting for the network. More threads do not make the network answer sooner. Parallelism
   speeds up only the 1 µs part.
2. **Threads cost memory, and the extension has a strict memory limit** (jetsam, undocumented,
   a few tens of MB). Each thread reserves a 512 KB stack and uses at least tens of KB of
   resident memory and kernel structures. A burst of 300 queries would mean 300 threads.
3. **GCD has a limit.** Blocking work spread over a concurrent queue makes GCD create up to
   ~64 threads ("thread explosion"), then it stalls. Scheduling and context switches would
   cost more than the 1 µs of work they parallelize.
4. **Shared state needs locks.** The filter, counters, event buffer, pending table and
   resolvers are touched only from one queue today, so no lock is needed. Parallel processing
   would add locks or atomics on the hot path, and with them the risk of data races.
5. **iOS decides about cores anyway.** An extension does not get dedicated cores: the scheduler
   moves it between efficiency and performance cores based on QoS and load.

Parallelism is useful only for **CPU-bound** work, which the SDK does in a few places:
- **List compilation** in the app: parsing 200k+ lines (already off the main actor). It could be
  split by chunks with `concurrentPerform`, and the gain is measurable only with very large
  lists.
- **Encryption, if DNS over HTTPS/TLS is added:** Network.framework already runs TLS on its own
  threads.
- **Future heavier rules** (regexes, lookalike detection): to be measured when they exist.

### What can be improved in the threading

| # | Improvement | Why | Effort |
|---|---|---|---|
| T1 | App Group I/O on a separate `.utility` queue (status, events) | Disk latency never delays DNS answers (fix 5) | Small |
| T2 | Build the new filter off the DNS queue on reload, then swap it in one step | Reload reads JSON and maps lists while queries wait. Fast today (mmap), but it grows with the number of lists | Small |
| T3 | Explicit QoS: `DispatchQueue(label:qos: .userInitiated)` for the DNS queue | The queue currently has unspecified QoS. DNS sits in front of every connection the user waits for, so it should not be scheduled like background work | Trivial |
| T4 | Write replies in batches: collect the answers of one `handle(packets:)` pass and call `writePackets` once | Fewer calls into the tunnel for blocked bursts | Small |
| T5 | Timer leeway on the 3 s flush timer (`schedule(…, leeway: .seconds(1))`) | Lets the system group wake-ups, which saves energy | Trivial |
| T6 | Avoid the `Data` → `[UInt8]` copy per packet | Minor allocation saving on the hot path | Medium |
| T7 | BlockerKit: `refresh()` off the main actor, incremental read of the event log | Removes 16–36 ms main-thread stalls every 2 s (fix 5) | Small |
| T8 | Adopt Swift 6 strict concurrency for BlockerPlatform (`Sendable` checking instead of `@unchecked Sendable`) | The compiler checks the "only on the queue" rule that today depends on discipline and `dispatchPrecondition` | Medium, later |

Not recommended: a concurrent queue, one thread per query, an actor per query, or splitting
the filter across threads.

## Coverage: what the filter does not see

A DNS filter decides only on names that the system resolver sends to it. This section lists
what escapes that path or passes it unchecked. It is based on the code at `4cdcc96` and on how
iOS works; how often each case happens on real phones has **not** been measured yet.

### Gaps

| # | Gap | Why it escapes | Risk |
|---|---|---|---|
| C1 | **CNAME cloaking** | `DomainFilter.decide` checks only the queried name. If `metrics.site.example` is an alias of a tracker (`site.eulerian.net`), the answer passes. The CNAME chain is parsed (`DNSResponse`), but only for the query log | **High**: the standard way to defeat DNS filters, used by large publishers |
| C2 | **Encrypted DNS outside the system resolver** | (a) Apps or SDKs that resolve names themselves over HTTPS or TLS never use the system resolver, so their queries never enter the tunnel (some apps and ad SDKs). On iOS, browsers use WebKit and the system resolver, so unlike desktop and Android, Firefox and Chrome do not run their own DoH. (b) System-wide encrypted DNS set by a configuration profile or a DNS app (`NEDNSSettingsManager`): how it interacts with our tunnel's DNS settings is **not verified** | High for the apps that do it; (b) unknown until tested on a device |
| C3 | **iCloud Private Relay / "Limit IP Address Tracking"** | Safari and Mail traffic, DNS included, goes through Apple's relay. Can be on for one network and off for another | Medium: one switch in Settings. A possible cause of "works on cellular, not on Wi-Fi" |
| C4 | **Hard-coded IPs and resolvers** | Only the fake DNS addresses are routed into the tunnel. An app that connects to an IP literal or queries its own resolver (for example `8.8.8.8:53`) goes straight to the network | Medium-low: rare in ordinary apps, more common in aggressive SDKs and malware |
| C5 | **Tunnel gaps** | While the tunnel is down, the system uses the network's resolver: after a network change, an extension restart, or a crash (including jetsam). On Demand reconnects, but not instantly. Another active VPN (for example a corporate one) disables the filter completely, because iOS runs only one | Low but real |
| C6 | **Cached answers** | Names resolved before the filter starts stay valid in the system cache until their TTL expires | Low, clears itself within minutes |
| C7 | **Unparsable queries** | `DNSRequestProcessor` forwards a query it cannot parse unchanged (fail-open, so we do not break resolution). `DNSTunnelCore` counts it in `totalQueries` and `forwarded` like any other, but has no dedicated counter and never logs it, because the domain is `nil`. We cannot tell how often it happens | Low, but invisible |
| C8 | **Several questions in one query** | Only the first question is decided. In practice clients send one question | Very low |

These are out of reach by design, as the README already says: ads served from the same domain
as the content (for example YouTube) and the content of HTTPS requests (URLs, paths, bodies).

### Mitigations

| # | Mitigation | Covers | Notes |
|---|---|---|---|
| M1 | **CNAME uncloaking:** check every name of the answer's CNAME chain with `DomainFilter.decide`. If one is blocked, return the block answer to the client and log "blocked via CNAME → target" | C1 | Highest value. A few µs per answer; the parser already exists. Allowlist rules must apply to the queried name too, so the user can still unblock a site |
| M2 | **Visibility counters:** count and log unparsable queries and client retransmissions; record tunnel start and stop times so apps can show the gaps; expose what an app needs to detect Private Relay | C3, C5, C7 | Makes the gaps measurable before deciding further work |
| M3 | **Firefox canary domain:** answer NXDOMAIN to `use-application-dns.net` | C2 (Firefox outside iOS WebKit) | Firefox's documented signal to turn its own DoH off. On iOS it has almost no effect (WebKit), but it costs one rule, so it is kept as an option, on by default |
| M4 | **Optional list of known DoH resolvers** (`dns.google`, `cloudflare-dns.com`, …) | C2 | Forces apps back to the system resolver. Opt-in: it can break apps that require their own DNS |
| M5 | **Optional Private Relay block:** NXDOMAIN for `mask.icloud.com` and `mask-h2.icloud.com` | C3 | The method Apple documents for networks. It removes a privacy protection from the user, so it must be an explicit user choice, **never on by default** |
| M6 | **Route the IPs of well-known public resolvers into the tunnel** and answer their port-53 queries ourselves | C4 (in part) | Breaks DoH to those same IPs (port 443 would also enter the tunnel and be dropped). Later, if M2 shows it is needed |

Suggested order: M2 → M1 → M3–M5 as options (see "Options and defaults"). M6 only if the
counters from M2 show the gap matters.

## Verifying on the device

Everything above was measured on a Mac; the real tunnel runs only on an iPhone. One pass through
this list, Wi-Fi and cellular, with the host app showing `extensionStatus` and the query log.

1. **Baseline vs now:** open 5 heavy news sites with the tunnel off, then on; compare load times.
   `overloadedQueries`, `upstreamFailures`, `upstreamMismatchedAnswers` must stay near 0;
   `upstreamRetransmissions` and `clientRetransmissions` low.
2. **Instruments** (os_signpost instrument, subsystem `ADLocalBlockerKit`, PacketTunnel process):
   `handle` intervals short, `flush` and `reload-apply` in the µs–sub-ms range; Energy Log shows
   the 3 s flush timer coalesced.
3. **Network switch:** start a page load on Wi-Fi, walk to cellular; toggle airplane mode. No query
   hangs; sockets are replaced (`.waiting` pauses, then resumes).
4. **Lossy network:** Network Link Conditioner with packet loss; compare `.silence` and
   `.servfail` (broken resources, repeated failures cached by iOS).
5. **Failover:** configure an unreachable primary plus a fallback: browsing works,
   `activeUpstream` shows the fallback; restore it: back to the primary within ~30 s of browsing.
   With one upstream only, capture traffic (rvictl / pcap) and check nothing goes elsewhere.
6. **Sessions:** stop from the app → `stoppedAt` set and `previousSessionEndedCleanly == true` at
   the next start; kill the extension from the debugger → `false`.
7. **Event log:** long session with the log open: smooth scrolling, `events.jsonl` under 1 MB.
8. **Coverage:** sites known for CNAME cloaking with a list containing the tracker → events with
   `cnameTarget`, `blockedViaCNAME` grows; Firefox gets NXDOMAIN for the canary; Private Relay on,
   with `.privateRelay` off/on (Safari warns that Private Relay is unavailable, its queries appear
   in the log); a DoH configuration profile installed, with `.dohResolvers` off/on.
9. **Memory:** `peakMemoryFootprintBytes` during heavy browsing, compared with the baseline.
