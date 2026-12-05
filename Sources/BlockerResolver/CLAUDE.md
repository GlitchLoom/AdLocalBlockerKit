# BlockerResolver

**Upstream DNS forwarding**: sends the queries the filter lets through to the resolvers the app
configured (primary first, optional fallbacks) and returns the answers. Depends only on `BlockerCore`; used by `BlockerPlatform`
(`DNSTunnelCore`). May import Foundation, Network, Darwin and `os` (signposts and logging only).
No UI code, no NetworkExtension: it is built and tested on macOS. Not a product: apps never see it.
Owner: `platform-engineer` agent.

Upstream forwarding is the most complex part of the tunnel (shared sockets and id matching, fix 1
in `docs/tunnel-performance.md`, done; retransmission, first part of fix 3, done; failover to an
upstream list, second part of fix 3, done). It lives in
its own target so its logic can be tested through a fake transport, with no sockets.

## Contents
| File | Role |
|---|---|
| `DatagramTransport.swift` | `DatagramTransport` (a UDP flow to the resolver: start, send, receive handler, state/viability/better-path handlers, cancel), `DatagramTransportState`, `DatagramTransportFactory` |
| `NWDatagramTransport.swift` | `NWDatagramTransport` (one UDP `NWConnection`, receive loop from `.ready`) and `NWDatagramTransportFactory` (the default factory) |
| `UpstreamTransportOptions.swift` | `UpstreamTransportOptions`: pool size and rotation (after N queries / T seconds), retransmission options, with documented defaults |
| `RetransmissionOptions.swift` | `RetransmissionOptions`: on/off, `minRTO` / `initialRTO` / `maxRTO`, retransmissions per query, budget |
| `RTTEstimator.swift` | `RTTEstimator`: pure RFC 6298 SRTT/RTTVAR, Karn's rule, RTO with backoff and clamping |
| `UDPUpstreamResolver.swift` | UDP forwarding to **one** host over a pool of shared transports: id rewriting, answer validation, rotation, replacement on network changes, retransmission with budget, timeout (per resolver or per query), TCP retry of truncated answers (direct `NWConnection`), in-flight limit, `cancelAll()`, counters |
| `FailoverPolicy.swift` | `FailoverOptions` (threshold, probe interval, retry on the fallback) and `FailoverPolicy`: pure rule for the active upstream, leaving it, probing and returning to the primary |
| `UpstreamSet.swift` | `UpstreamSet`: the configured upstreams with failover; one lazily created `UDPUpstreamResolver` per host, routing, probes, retry on the fallback, aggregated counters. What `DNSTunnelCore` uses |

## Public API (internal to the SDK)
- `UDPUpstreamResolver(host:port:timeout:maxInFlight:retriesTruncatedOverTCP:queue:transportFactory:transportOptions:)`
  (`transportFactory` defaults to `NWDatagramTransportFactory()`, `transportOptions` to
  `UpstreamTransportOptions()`): `resolve(_:completion:)`
  (→ `Result<UDPUpstreamResolver.Response, Error>`), `resolve(_:timeout:completion:)` (a per-query
  deadline, `nil` = the resolver's; used for retries on a fallback), `cancelAll()`, `inFlightCount`, `host`,
  `maxInFlight` (clamped to 1 ... `UDPUpstreamResolver.maxInFlightLimit` = 32768),
  `retriesTruncatedOverTCP`, `transportOptions`; `Response(message:tcpRetry:)`;
  `ResolverError` (`timeout`, `emptyResponse` (no longer produced for UDP), `invalidHost`,
  `overloaded`, `cancelled`).
- Counters (read on the queue, cumulative for the resolver's life): `droppedAnswers` (datagrams
  rejected by validation; `DNSTunnelCore` reports them as `TunnelStatus.upstreamMismatchedAnswers`),
  `rotatedTransports`, `replacedTransports`, `retransmittedQueries` (queries sent again at least
  once; reported as `TunnelStatus.upstreamRetransmissions`), `retransmissionsSent` (retransmitted
  datagrams). Internal for tests: `openTransportCount`, `maxMovesAfterFailure`, `rttEstimator`,
  `retransmittingQueryCount`, `queriesWaitingForRetransmissionBudget`.
- `UpstreamTransportOptions(poolSize:rotationQueryCount:rotationInterval:retransmission:)`,
  `Equatable`, `Sendable`:
  | Option | Default | Why |
  |---|---|---|
  | `poolSize` | 4 (`defaultPoolSize`) | Spreads queries over a few source ports; one socket already answers a 300-query burst in a few ms, more only cost file descriptors |
  | `rotationQueryCount` | 1000 (`defaultRotationQueryCount`) | Bounds how many answers an attacker can aim at one (port, id space) |
  | `rotationInterval` | 60 s (`defaultRotationInterval`) | Same, in time; on a phone this is usually what triggers rotation |
  | `retransmission` | `RetransmissionOptions()` | See below |
  Values are clamped (`poolSize`, `rotationQueryCount` ≥ 1; `rotationInterval` ≤ 0 rotates before
  every query). `DNSTunnelCore` takes them through its internal initializer
  (`upstreamTransportOptions:`); they are not in BlockerKit's public API yet.
- `RetransmissionOptions(isEnabled:minRTO:initialRTO:maxRTO:maxRetransmits:maxRetransmittingQueries:)`,
  `RetransmissionOptions.disabled`, `Equatable`, `Sendable`:
  | Option | Default | Why |
  |---|---|---|
  | `isEnabled` | true | Sends only to the configured resolver (doc, "Options and defaults") |
  | `minRTO` | 300 ms | The doc's `max(300 ms, …)`; cached answers take 10–50 ms, so a lower floor would race answers that are only slow (floor of the option: 10 ms) |
  | `initialRTO` | 500 ms | Before any sample: below the ~1 s after which the client retries (a later retransmission would be useless, the client's copy is coalesced), above most uncached lookups; replaced by the measured value at the first answer |
  | `maxRTO` | 2 s | Half the 4 s deadline; also caps the backoff |
  | `maxRetransmits` | 2 | The doc's "at most twice" (clamped to 0 ... 5) |
  | `maxRetransmittingQueries` | 32 | Budget, see below (≥ 1) |
- `RTTEstimator(minRTO:initialRTO:maxRTO:)` / `RTTEstimator(options:)`: `addSample(_:retransmitted:)`,
  `rto`, `rto(backoff:)`, `smoothedRTT`, `rttVariance`, `sampleCount`; `alpha` 1/8, `beta` 1/4.
- `UpstreamSet(hosts:port:timeout:maxInFlight:retriesTruncatedOverTCP:queue:transportFactory:transportOptions:failoverOptions:)`:
  `resolve(_:completion:)` (completion `(host: String?, Result<UDPUpstreamResolver.Response, Error>)`:
  the host that answered, or the one the query was last sent to for a failure; nil only without
  hosts), `cancelAll()`, `hosts`, `activeHost`, `failovers`, `inFlightCount` (client queries,
  probes excluded), `maxInFlight` (clamped to 1 ... 32767), `failoverOptions`, `probesSent`,
  `retriedOnFallback`; summed over the created resolvers: `droppedAnswers`, `retransmittedQueries`,
  `retransmissionsSent`, `rotatedTransports`, `replacedTransports`. Internal for tests: `policy`,
  `resolverIfCreated(for:)`, `createdResolverCount`, `probeQuery`. With no hosts every query fails
  with `.invalidHost` (host nil).
- `FailoverOptions(failureThreshold:probeInterval:retriesOnFallback:)`, `Equatable`, `Sendable`:
  | Option | Default | Why |
  |---|---|---|
  | `failureThreshold` | 3 (`defaultFailureThreshold`) | One failed query is already 3 lost datagrams (2 retransmissions) but can be one dead name the resolver lets time out; 3 in a row with no answer in between is an unreachable resolver. A page opens many queries at once, so 3 come within the first burst (≥ 1) |
  | `probeInterval` | 30 s (`defaultProbeInterval`) | Blocking networks stay blocking for minutes; returning within ~30 s of recovery is enough and costs one tiny query per interval (≥ 0) |
  | `retriesOnFallback` | true | Saves fast failures (ICMP unreachable, refused) at no privacy cost: only configured upstreams |
- `FailoverPolicy(upstreamCount:options:)` (pure, `Equatable`): `recordSuccess(of:at:)`,
  `recordFailure(of:sentAt:at:) -> Bool` (true = switched), `shouldProbe(at:)` (marks the probe in
  flight), `recordProbe(succeeded:at:)`, `probeCancelled()`; `activeIndex`, `consecutiveFailures`,
  `failovers`, `isProbing`. Times are seconds on a monotonic clock.
- `DatagramTransport`: `stateUpdateHandler` (`DatagramTransportState`: `preparing`, `ready`,
  `waiting(Error)`, `failed(Error)`), `receiveHandler` (`Result<[UInt8], Error>`, one datagram each),
  `viabilityUpdateHandler`, `betterPathUpdateHandler`, `start(queue:)`, `send(_:completion:)`,
  `cancel()`.
- `DatagramTransportFactory.makeTransport(host:port:)`; `NWDatagramTransport(host:port:)`,
  `NWDatagramTransportFactory()`.

## Design (fix 1 of `docs/tunnel-performance.md`)
- **Pool**: up to `poolSize` long-lived transports, created lazily (an unused resolver opens no
  socket) and used round-robin. Each keeps its receive loop running for its whole life. A query
  assigned to a transport that is not `.ready` yet is sent when it becomes ready.
- **Id rewriting**: every query goes out with a fresh random 16-bit id
  (`SystemRandomNumberGenerator`), redrawn until it is not used by another pending query of the
  resolver (the cap keeps at least half the id space free, so about one draw). The completion
  always receives the client's original id (`DNSMessage.withTransactionID`). A message shorter
  than a DNS header is sent unchanged and can never be matched: it times out.
- **Validation**: a datagram completes a query only if `DNSMessage.isResponse`, its id maps to a
  pending query **sent on that same transport**, and `DNSMessage.firstQuestion(answer) ==
  firstQuestion(query)` (name ASCII-case-insensitive, type, class). Everything else is dropped and
  counted in `droppedAnswers`: wrong id or question, answer on another transport, non-response,
  empty or garbage datagram, duplicates after the first match, answers after a timeout or
  `cancelAll()`.
- **Rotation**: before a transport takes a query, it is retired if it has carried
  `rotationQueryCount` queries or is older than `rotationInterval`; a new one takes its place in
  the pool. The retired one takes no new query, keeps receiving until its pending queries finish
  (answer, timeout, failure or cancel), then is cancelled (at once if nothing is pending). No query
  is lost or moved by rotation.
- **Network changes**: `.failed` after the transport was ready, `viabilityUpdateHandler(false)`
  and `betterPathUpdateHandler(true)` replace the transport (a pool one in place, a draining one by
  a new draining one) and re-send its pending queries on the replacement with the **same** wire
  ids; validation stays correct because the request now points to the new transport and the old
  one is cancelled. With nothing pending the pool position is just emptied (no socket opened until
  the next query). After a `.failed`, a query may move at most `maxMovesAfterFailure` (2) times,
  then fails with the transport's error, so a broken resolver cannot loop.
- **Failures that are not retried**: `.failed` before the transport was ever ready (for example
  an unresolvable host name) and receive errors (for example ICMP port unreachable) fail that
  transport's pending queries with the error (as the per-query design did) and discard it; send
  errors fail only their query.
- **`.waiting` on UDP**: only pauses sending on that transport until it reports `.ready` again;
  it is not replaced. A waiting `NWConnection` recovers by itself when a path appears, and
  interface switches are already covered by the viability and better-path events; replacing on
  `.waiting` would churn sockets while offline. Queries assigned to a waiting transport time out
  if it never recovers.
- **TCP retry**: a truncated UDP answer that passed validation is retried over a short-lived TCP
  `NWConnection` with the **rewritten** id (client ids never leave the tunnel); the TCP answer must
  match id and question, else the truncated UDP answer is returned. Both carry the client id. The
  query keeps its wire id reserved during the retry, so late UDP copies are still dropped.
- **Security note**: the per-query design relied on a random source port per query. With shared
  sockets, a forged answer must guess the random 16-bit id of a pending query, hit one of
  `poolSize` source ports (which change every `rotationInterval` / `rotationQueryCount`), and
  carry the right question: close to the per-query protection. Id and port are the only entropy;
  DNSSEC validation is out of scope.

## Retransmission (first part of fix 3)
- **RTT** (`RTTEstimator`, one per resolver): RFC 6298 smoothing; samples are the time from the
  last send to a valid UDP answer, **only for queries answered without retransmission** (Karn's
  rule: the answer cannot be attributed to one send). A re-send after a transport replacement is
  not ambiguous (the old transport is cancelled), so it restarts the measure without excluding it.
- **RTO** = `max(2·SRTT, SRTT + 4·RTTVAR)` clamped to `minRTO ... maxRTO` (`initialRTO` before the
  first sample). `2·SRTT` is the doc's rule and keeps the timer above the mean when latency is
  steady (RTTVAR decays to ~0, and the RFC term alone would fire at the mean); `SRTT + 4·RTTVAR`
  grows when latency is spread (cache hits mixed with recursive lookups) and avoids resending
  queries the resolver is still working on. The second retransmission waits twice the RTO
  (exponential backoff, capped by `maxRTO`). Defaults on a fast resolver: 300 ms, then 600 ms.
- **Cold start**: the queries of the first burst are armed with `initialRTO`; when the first
  sample arrives, the queries not retransmitted yet are re-armed with the measured RTO counted
  from their send (once per resolver), so a lossy first burst does not wait 500 ms.
- **Same transport, same wire id.** A retransmission is the same datagram on the same transport.
  UDP loss towards a resolver happens on the path or at the resolver (rate limits are per source
  address), not per source port, and all pool sockets share the path; a broken socket is already
  replaced on failure / non-viable / better path. Staying on one transport keeps the validation
  rule unchanged (one id, one transport), does not widen the forged-answer window to a second
  port, and leaves rotation and draining untouched. Any valid answer completes the query once;
  the answer to the other copy is dropped as a duplicate (`droppedAnswers`).
- **Deadline**: unchanged (`timeout`, 4 s in the tunnel), retransmissions included. A
  retransmission is sent only if it leaves at least `minRTO` before the deadline (an answer could
  hardly arrive in less). None while the query waits for `.ready`, while its transport is
  `.waiting` (looked at again one RTO later), during a TCP retry, after completion or
  `cancelAll()`.
- **Budget**: at most `maxRetransmittingQueries` (32) queries in retransmission at once. A query
  takes a place at its first retransmission and keeps it until it completes (answer, deadline,
  failure, cancel); its second retransmission needs no new place. A query due while the budget is
  full waits in a FIFO (each pending query at most once, so ≤ `maxInFlight`) and is retransmitted
  when a place frees, if still pending and not too close to its deadline. It works like a
  congestion window: answers free places, so a resolver that answers retransmissions gets them
  at its own pace, while one that drops everything gets at most 32 × 3 datagrams per deadline
  instead of 2 × the burst. `cancelAll()` empties the queue before cancelling, so freed places
  trigger nothing.
- Measured (release, Mac, `BlockerBenchmarkTests`): 150 queries against a fake resolver dropping
  20 %: p90 6 ms with 17 % unanswered without retransmission → p90 ~320 ms with 0.4 % unanswered
  with it. 300 queries against 1.1.1.1 (where ~20 % of a burst used to be lost): 0 % unanswered,
  p90 ~335 ms, 35–55 queries retransmitted.

## Failover (second part of fix 3)
- **Privacy rule (decided by the user, non-negotiable)**: only the hosts the app configured
  (`FilterConfiguration.upstreams`) are ever contacted. There is **no default fallback** in the
  SDK. With one configured upstream the set never switches, never probes and creates no transport
  for any other host (tested through the transport factory). Same-provider pairs (1.1.1.1 /
  1.0.0.1, 9.9.9.9 / 149.112.112.112) are documentation examples for apps, never defaults.
- **Lazy**: one `UDPUpstreamResolver` per host, created at its first query (or probe), so a
  fallback that is never needed opens no socket; a resolver itself opens sockets lazily too.
- **Routing**: new queries go to the active upstream (the primary at first). Queries already
  pending finish where they were sent (nothing is moved on a switch); their late outcomes do not
  count for the new active one.
- **Leaving** (`FailoverPolicy`): `failureThreshold` (3) consecutive failures of the active
  upstream switch to the next one, wrapping around (with two upstreams a failing fallback hands
  back to the primary). A failure is a non-cancelled, non-overloaded error: deadline reached after
  the retransmissions, or a transport error. Any valid answer from the active upstream resets the
  count, and a failure counts only if that upstream gave no answer since the failed query was
  sent: in a burst, answers arrive first and the failures of a few slow names all arrive together
  at the deadline, which "consecutive by completion" alone would mistake for an outage. Never on
  a single loss (the resolver's retransmissions handle that). `failovers` counts these switches.
- **Probing and returning**: while a fallback is active, the first query arriving
  `probeInterval` (30 s) after the switch, or after the last failed probe, also sends one probe to
  the primary: `. IN NS` (17 bytes, RD set, no EDNS). Chosen over re-sending a real query because
  it carries nothing about the user's browsing (a real query would reach a second resolver), every
  resolver answers it from cache, and the user's query still goes to the fallback, so a dead
  primary never delays it. It goes only to the configured primary, through its resolver (same
  validation, retransmissions and deadline). Any valid answer (any rcode: the resolver is
  reachable) makes the primary active again; a failure waits another interval. One probe at a
  time; no timer, so an idle tunnel sends nothing. With three or more upstreams only the primary
  is probed. Returning is not counted in `failovers`.
- **Retry on the fallback** (`retriesOnFallback`, on): a query that failed on an upstream that is
  no longer active (the failure that triggered the switch included) is sent once to the active
  one with the time left before its original deadline (`resolve(_:timeout:)`), if at least
  `minRTO` (300 ms) is left. The client's deadline is never extended. A silent resolver fails
  queries at the deadline, so they have nothing left; this rescues fast failures (ICMP port
  unreachable, refused), typical of networks that reject a resolver. The completion then reports
  the fallback's host.
- **Threading**: same as the resolver: everything on the caller's serial queue, completions
  always asynchronous and exactly once; `cancelAll()` cancels every created resolver (their
  queries complete with `.cancelled` synchronously) and the probe.
- Measured (release, Mac, `failover/core/…` benchmark, waves of 10 queries every 100 ms, 4 s
  deadline): see `BlockerBenchmarkTests`. A silent primary moves the traffic at the first 3
  deadlines (~4.1 s), after which ≥ 95 % of every wave is answered by the fallback; an
  unreachable primary (refused) moves it in ~0.6 s. Queries pending on the primary when it
  switches still fail at their deadline (they are not moved): a possible later improvement.

## Invariants
- **One serial queue**: every resolver and transport call is made on the caller's serial queue
  (the queue passed to the resolver, which hands it to `start(queue:)`), and every handler and
  completion runs on it. No locks; `dispatchPrecondition` guards `resolve`/`cancelAll`.
- `resolve` completes exactly once, always asynchronously (even for `invalidHost`/`overloaded`).
  After `cancelAll()` every pending query has completed with `.cancelled` (synchronously) and every
  transport (pool and draining) is cancelled; the resolver stays usable (new transports are opened
  lazily). `.cancelled` is not a resolver failure.
- A transport delivers nothing after `cancel()`. The resolver clears all its handlers before
  cancelling. Transport handlers capture the resolver **weakly**, so a resolver with nothing
  pending is released when its owner drops it, and its `deinit` cancels the transports (each
  pending query's timeout holds the resolver strongly until it fires). `DNSTunnelCore` calls
  `cancelAll()` on resolvers it releases, so their sockets close at once.
- Queries in flight are capped (`maxInFlight`); beyond it `.overloaded` without touching the pool.
- No unbounded growth: pending queries ≤ `maxInFlight`, transports ≤ `poolSize` + draining ones
  (each holds at least one pending query, so ≤ `maxInFlight`), budget queue ≤ `maxInFlight`, at
  most one live retransmission timer per pending query (older ones are ignored by generation),
  retransmissions ≤ `maxRetransmits` per query.
- Errors from Network.framework are passed through unchanged (`DNSTunnelCore` logs their
  description).
- **Network**: only to the configured resolvers (`hosts`, `port`), over UDP and, for truncated
  answers, TCP; probes only to the configured primary. Nothing else, and no fallback of the SDK's
  own.
- No unbounded growth in the set: one resolver per configured host at most, pending client
  queries ≤ `maxInFlight` (each resolver gets `maxInFlight + 1`, room for the probe), at most one
  probe in flight, one retry per query.

## Tests
```bash
swift test --filter BlockerResolverTests
NETWORK_TESTS=1 swift test --filter resolvesThroughRealUpstream
```
- `TransportSeamTests`: the resolver through `FakeDatagramTransport` / `FakeDatagramTransportFactory`
  (in `BlockerTestSupport`): answer, ready gating, duplicates, timeout, failed state, send/receive
  errors, empty datagram, overload and `cancelAll()`. No sockets.
- `RTTEstimatorTests`: first sample, smoothing, steady RTT (2·SRTT), Karn's rule, invalid samples,
  clamping and backoff, option clamping and defaults.
- `RetransmissionTests` (fake transports): retransmission after the RTO with the same bytes, answer
  to the retransmission accepted once and the other copy dropped, no sample (Karn), at most 2
  then timeout at the full deadline, no retransmission too close to the deadline, disabled,
  sample from an answer without retransmission, re-arm after the first sample, nothing while
  `.waiting`, budget (only budget-many in retransmission, freed places go to waiting queries in
  order, `cancelAll()`), waiting queries keep their deadline. `RetransmissionFakeServerTests`
  (real sockets): 100 queries with 20 % seeded loss → p90 < 1 s and ≥ 97 answered; same without
  retransmission; every second datagram lost → ≥ 80 answered, median < 1 s.
- `SharedTransportTests` (fake transports): same client id from several clients, out-of-order
  answers, rejection of wrong id / question / transport / non-responses, duplicates and late
  answers, random non-colliding wire ids, rotation by count and by time, replacement on
  `.failed` / non-viable / better path with re-send, the failure cap, `.waiting`, `cancelAll()`
  with draining transports, release of an idle resolver. `SharedSocketFakeServerTests`: 100
  concurrent queries with one client id over real sockets.
- `FailoverPolicyTests` (pure): defaults and clamping, K consecutive failures switch and one does
  not, a success resets the count, failures of queries sent before a later answer do not count,
  failures of a non-active upstream are ignored, a single upstream never switches nor probes,
  probe timing / one at a time / success returns to the primary / failure waits another interval,
  wrap-around with three upstreams.
- `UpstreamSetTests` (fake transports with per-host answers): a healthy primary never creates the
  fallback, a silent primary moves traffic within K queries (hosts reported per query), a probe
  brings traffic back (and is `. NS`), a failed probe keeps the fallback, **a single silent
  upstream never contacts another host** (factory hosts), fast failures retried on the fallback
  (and not when disabled), pending queries finish where they were sent, `cancelAll()` cancels
  queries on every resolver and the probe, overload and no hosts, summed counters.
- `UpstreamResolverReliabilityTests` and `FakeDNSServerBehaviorTests`: real sockets against
  `FakeDNSServer` on 127.0.0.1 (TCP retry with the client id restored, in-flight limit, loss,
  delay, duplicates; wrong ids and wrong questions are now dropped and the query times out).
