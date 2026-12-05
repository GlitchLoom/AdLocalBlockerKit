# Updating blocklists from their sources

Lists are downloaded **from the device directly from the original source** (no backend of ours).
To avoid overloading the maintainers' servers, which are often run by volunteers, every update
uses **conditional HTTP requests**: if the list has not changed, the server answers without
sending it again.

## How it works

### 1. First download
A normal request:
```
GET /AdGuardSDNSFilter/Filters/filter.txt
User-Agent: <AppName>/<version> (iOS; +<project page URL>)
```
From the `200 OK` response we store, together with the compiled list, two headers (when present):
- `ETag` – identifier of the file version, e.g. `"5f3c-1a2b3c"`
- `Last-Modified` – date of the last change, e.g. `Wed, 26 Nov 2026 18:11:22 GMT`

### 2. Subsequent updates
We send the stored values back:
```
GET /AdGuardSDNSFilter/Filters/filter.txt
If-None-Match: "5f3c-1a2b3c"
If-Modified-Since: Wed, 26 Nov 2026 18:11:22 GMT
User-Agent: <AppName>/<version> (iOS; +<project page URL>)
```
The server answers:
- **`304 Not Modified`** → the list has not changed. No body is downloaded
  (a few bytes instead of megabytes). We only update the last-checked date.
- **`200 OK`** → new list: we validate it, compile it and store the new `ETag`/`Last-Modified`.

When the server provides both, `If-None-Match` (ETag) takes precedence; sending both is correct
and covers servers that support only one of them.

## Courtesy rules towards the sources
| Rule | Value |
|---|---|
| Maximum check frequency per list | once every 24 hours (automatic update) |
| Manual update ("Update now") | allowed, but always with a conditional request |
| Errors (5xx, timeout, no network) | retry with growing delays: 1 h, 4 h, 24 h |
| `429 Too Many Requests` / `Retry-After` | honor the delay given by the server |
| User-Agent | always identifiable, with a link to the project so maintainers can reach us |
| Parallel downloads | one at a time |

If the server sends neither `ETag` nor `Last-Modified`, only the frequency limit applies
(at most once a day).

## Update safety
A new list **does not replace** the one in use until it passes these checks:
1. **HTTPS** only.
2. Maximum size (e.g. 50 MB) to avoid abnormal downloads.
3. Parsing must produce a plausible number of domains: if it collapses compared to the previous
   version (e.g. –90%) or is zero, the update is discarded and reported. This protects against
   HTML error pages served with `200 OK` and truncated files.
4. Compilation into a temporary file, then an **atomic** replacement.
5. The previous version stays available as a fallback.
6. Only after the replacement does the app notify the extension ("reload").

## Data stored per list
| Field | Purpose |
|---|---|
| `etag` | `ETag` value of the last `200` response |
| `lastModified` | `Last-Modified` value of the last `200` response |
| `lastChecked` | last successful request (including `304`) |
| `lastUpdated` | last time the content actually changed |
| `nextAllowedCheck` | for the frequency limit, backoff after errors and `Retry-After` |
| `domainCount` | for the plausibility check in step 3 |

## iOS implementation notes
- `URLSession` with `URLRequest.cachePolicy = .reloadIgnoringLocalCacheData`:
  we handle `If-None-Match`/`If-Modified-Since` ourselves, without relying on the system cache.
- A `304` response arrives as `HTTPURLResponse.statusCode == 304` with an empty body.
- Background updates via `BGAppRefreshTask`: iOS decides when to run them, so "every 24 hours"
  is a maximum, not a guarantee. The app also updates on launch if the check is due.
- Downloads happen in the **app**, not in the network extension (limited memory).
- To be implemented in BlockerStorage (`ListDownloader`, 0.2), with tests simulating `200`, `304`, `429`
  responses and errors.

## References
- RFC 9110 – HTTP Semantics: `ETag`, `Last-Modified`, `If-None-Match`, `If-Modified-Since`
- RFC 9111 – HTTP Caching
- RFC 6585 – `429 Too Many Requests`
