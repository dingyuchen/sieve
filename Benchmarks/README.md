# DNS list benchmark

`sievebench` runs on macOS. It times downloads with `FilterUpdater.download` and measures how long `DNSBlocklistBuilder` takes to parse the downloaded lists and serialize the DNS blocklist. The report includes the process's peak physical footprint, blocked domain count, and binary size.

`sievebench queries` times how the packet tunnel handles DNS queries. See [Query handling](#query-handling).

The Benchmark workflow runs on every pull request and updates the report comment on each push. Fork pull requests get the report in the job summary.

## Run locally

Use a release build for representative timings.

```sh
cd Benchmarks
swift build -c release
B=.build/release/sievebench

$B download --root /tmp/sieve-lists --out /tmp/download.json
$B compile --root /tmp/sieve-lists --out /tmp/after.json
$B report --head /tmp/after.json --download /tmp/download.json
```

The download command fetches all ten catalog defaults concurrently. Use `--lists all` for the full catalog or `--lists ID,ID` to select lists by ID. The compile command defaults to `--iterations 5 --warmup 1`.

To compare two revisions, run `compile` on both with the same `--root`, then run:

```sh
$B report --base /tmp/before.json --head /tmp/after.json
```

Both arguments accept multiple files and combine their timing samples.

## How CI compares revisions

- The workflow copies the PR's harness into the base checkout and builds it against the base version of SieveKit. If that build fails, both benchmarks show head results only. If a base benchmark fails at runtime, only that benchmark falls back to head results.
- The head downloads the default lists once and shares the files with the base. Failed downloads are listed in the report. A fingerprint covers the bytes of each successfully downloaded list, and changes between revisions are shown only when the fingerprints match.
- Each benchmark runs two rounds per side. The first round runs base then head, and the second reverses the order to reduce runner drift. Each blocklist round has four measured builds and one warm-up build.
- The report compares mean build times with standard deviations and shows the interpolated p99. A time regression must be at least 10% and 20 ms, with Welch's t-test p < 0.05. Peak memory changes are flagged at 10% and 1 MiB. The workflow reports regressions without failing the job.
- Each query round uses the defaults: 200,000 packets, five measured local iterations after one warm-up, a 25 ms simulated upstream RTT, and a 60-second TTL (one second for the expiry stage). CI leaves `--real-upstream` unset.
- The query comparison merges local iteration samples across rounds for the mixed, blocked and forwarded traces. It flags a local regression at 10% and 20 ns/query or more, with Welch's t-test p < 0.05. It also compares p50 and p95 across pooled replay samples and the mean upstream sends per round for each simulated stage. Those comparisons are informational because the fixed fake RTT dominates replay latency.

The raw JSON results and Markdown report are uploaded as the `list-benchmark` artifact.

## Query handling

CI runs `queries` against the same downloaded lists used for the blocklist benchmark. To run it locally, pass a root filled by `download`. It builds the blocklist from those lists, then replays a query trace through the tunnel's DNS handler.

```sh
$B queries --root /tmp/sieve-lists --out /tmp/queries.json
$B queries --root /tmp/sieve-lists --real-upstream https://cloudflare-dns.com/dns-query
```

- The local stage runs a seeded trace of 200,000 packets through the tunnel's shared DNS handler with synchronous canned upstream replies. It reports ns/query for the mixed, blocked-only and forwarded-only traces over five measured iterations after one warm-up. Forwarded names are served from the response cache after their first occurrence. Use `--queries`, `--iterations` and `--warmup` to change those counts.
- The simulated stage replays up to 5,000 queries from the same trace in bursts of eight spaced 2 ms apart. It measures time from handling the packet to producing the reply, with a fixed fake upstream delay (25 ms by default, configurable with `--rtt-ms`). Canned A and AAAA answers and HTTPS NODATA responses use a 60-second TTL by default. Set `--ttl-s` to change it.
- `simulated-cold` sends 2,000 unique forwarded queries.
- `simulated-expired` sends 2,000 forwarded queries across about 6.5 seconds with a one-second upstream TTL. Each name recurs about 1.3 seconds after its last attempt, modeling lookups after the OS cache expires.
- `simulated-burst` sends 666 groups of three identical questions from different source ports. Each group arrives together to exercise in-flight coalescing.
- The optional real stage uses the same burst pattern as `simulated` with live DNS-over-HTTPS. It replays 300 queries by default, configurable with `--real-queries`, then replays them again with the same handler and upstream session. Each pass reports separately.
- `real-cold` runs the selected transports in order for each of five rounds (set with `--real-rounds`). Each round uses a fresh session and handler. It measures the first answer on its own, then sends the remaining names in bursts. All 150 queries use distinct non-blocked names. The first query starts 100 ms after transport setup for every variant to model tunnel startup. Use `--real-warm-lead-ms` to set the startup lead for both variants, or pass `0` to send the first query immediately.
- The default `--transport baseline,warm` compares the production DoH transport with and without a warmup query. The summary shows negotiated protocols, connection reuse and handshakes from URLSession metrics.

The summary goes to stderr. JSON contains every measured local iteration and replay latency sample, with upstream send and failure counts. Use `--out FILE` to save it, or omit the option to write it to stdout.

Pass the query JSON to `report` alongside the compile results with `--queries-head FILE...` and optionally `--queries-base FILE...`. Use `--queries-note TEXT` to explain a missing base comparison.
