# BlockerCore

The lowest layer: **pure, deterministic Swift with no network I/O and no system dependencies**.
Used (through BlockerPlatform/BlockerKit) by apps, network extensions and, in the future, Safari extensions.
Owner: `core-engineer` agent.

## Contents
| File | Role |
|---|---|
| `DomainName.swift` | Name normalization (lowercase, no trailing dot; rejects IPs and dot-less names) |
| `BlocklistParser.swift` | List parsing: hosts files, one domain per line, AdBlock/AdGuard syntax for DNS, `@@` exceptions |
| `CompactDomainSet.swift` | Sorted, compact domain set; `DSET` v1 binary format; memory mapping |
| `Schedule.swift` | Weekly time windows, including windows that cross midnight |
| `DomainFilter.swift` | Decision: allowlist > custom rules > lists (with per-list exceptions and schedules) |
| `UDPPacket.swift` | IPv4/IPv6 + UDP packets: parsing, reply, serialization with checksums |
| `TCPSegment.swift` | IPv4/IPv6 + TCP header parsing, **only** to answer with an RST (the tunnel does not implement TCP) |
| `DNSQuery.swift` | First question of a DNS query, EDNS UDP size; block, error and truncated (TC) responses |
| `DNSResponse.swift` | Read-only DNS response parsing (rcode, TC, answers with compressed names); `DNSRecord`, type and rcode names |
| `Bytes.swift` | Big-endian helpers, Internet checksum, shared IP wrapping/pseudo-header checksum (internal); `IPPacket` protocol sniffing (public) |

## Public API (contract towards the upper layers)
- `DomainName.normalize(_:) -> String?`
- `BlocklistParser.parse(_:) -> ParsedBlocklist` (`blocked`, `allowed`, `skippedLines`)
- `CompactDomainSet`: `init(domains:)`, `init(data:) throws`, `init(contentsOf:) throws`,
  `matchesDomainOrParent(_:)`, `containsExactly(_:)`, `count`, `serializedData`, `write(to:)`, `.empty`
- `Schedule(weekdays:startMinute:endMinute:)`, `isActive(at:calendar:)`
- `DomainFilter(allowed:customBlocked:sources:calendar:)`, `decide(_:at:) -> FilterDecision`,
  `totalDomains`, `.empty`; `FilterSource(id:domains:exceptions:schedule:)`;
  `FilterDecision` (`allow`, `allowlisted`, `block(BlockReason)`); `BlockReason.identifier`
- `UDPPacket`: `init?(parsing:)`, `reply(with:)`, `serialized()`
- `IPPacket.ipProtocol(of:) -> UInt8?` (IPv4 protocol / IPv6 next header), `IPPacket.tcp`, `IPPacket.udp`
- `TCPSegment`: `init?(parsing:)`, `version`, `source`, `destination`, `sourcePort`, `destinationPort`,
  `sequenceNumber`, `acknowledgmentNumber`, `flags: TCPSegment.Flags` (`fin`, `syn`, `rst`, `psh`, `ack`),
  `payloadLength`, `resetReply() -> [UInt8]?`
- `DNSQuery`: `init?(payload:)`, `name`, `type`, `ednsUDPPayloadSize: Int?`, `maxUDPResponseSize`,
  `blockedResponse(mode:)`, `errorResponse(rcode:)`, `truncatedResponse()`
- `DNSResponse(payload:maximumAnswers:)`: `id`, `responseCode`, `isTruncated`, `answers: [DNSRecord]`;
  `DNSResponse.ipv6String(_:)`; `DNSRecord(name:type:ttl:value:)` (Codable)
- `BlockResponseMode` (`nullIP`, `nxdomain`), `DNSRecordType` (constants and `name(_:)`), `DNSResponseCode.name(_:)`

## Invariants
- Imports **Foundation only**. The only I/O allowed is reading/writing the `DSET` file
  (`CompactDomainSet`), because the format belongs to this layer.
- The `DSET` format is shared between the app (which writes it) and the extension (which reads
  it): any change requires **bumping the version** and either keeping support for the previous
  one or forcing the lists to be recompiled.
- `matchesDomainOrParent` works on **already normalized** names; `DomainFilter.decide` normalizes.
- Performance: the decision is on the extension's hot path (every DNS query).
  Reference on a Mac: ~1 µs per decision with the AdGuard list (194k domains).
- Parsers must never crash on malformed input: they return `nil` or skip.
- `DNSQuery(payload:)` accepts any message with a valid header and first question; the EDNS walk
  over the remaining sections is lenient (a malformed tail only makes `ednsUDPPayloadSize` nil).
- TCP is parsed **only in order to reset it** (`resetReply()`, RFC 9293 §3.10.7.1): no state, no
  payload handling, no DNS over TCP. A segment with RST is never answered.
- Synthetic DNS responses (blocked, error, truncated) echo ID and question, copy opcode and RD,
  set RA, and never include an OPT record.

## Tests
```bash
swift test --filter BlockerCoreTests
# Run against the real AdGuard list (prints counts and timings)
ADGUARD_FILE=/path/to/filter.txt swift test -c release --filter realAdGuardList
```
