# List benchmark

`sievebench` measures how long Sieve takes to download the filter lists and compile them, using SieveKit's own code (`FilterUpdater`, `FilterPipeline`, `DNSBlocklistBuilder`). It runs on macOS.

The **Benchmark** workflow (`.github/workflows/benchmark.yml`) runs it on every pull request and posts the results as a comment. The comment is updated on each push. Pull requests from forks get the report in the job summary only, because their token can't write comments.

## What it measures

| Stage | What runs |
|---|---|
| Download | `FilterUpdater.download` for each list. All lists are fetched at once, as in the app. Lists you name with `--lists` are downloaded even if the catalog disables them. |
| Parse + Safari conversion | `FilterPipeline.run` over the content blocker lists, with the text already in memory. |
| DNS blocklist build | `DNSBlocklistBuilder` over the DNS lists. |
| Update, empty container | `FilterUpdater.compile` into a container with no previous outputs, as on first launch: read the lists, convert them, build the DNS list and write every file. |
| Refresh, no list changed | `FilterUpdater.compile` again on that container with the same lists, as in a routine refresh. Everything is reconverted, but no output changes, so nothing is published. No load ledger is passed, because the app only consults it for shards that changed. |
| WebKit compile | `WKContentRuleListStore` compiling each non-empty shard. This is the work Safari does when a blocker reloads. |
| Peak memory | The benchmark process's peak physical footprint across every stage except WebKit. |

It also records output counts: input lines, Safari rules per shard, advanced rules, DNS domains and unsupported rules. A change in these counts means the change affects conversion output, not just speed.

## Running it locally

Always build with `-c release`. Debug builds are several times slower, so their timings don't represent the app.

```sh
cd Benchmarks
swift build -c release
B=.build/release/sievebench

$B download --root /tmp/sieve-lists --out /tmp/download.json   # default lists; --lists all|ID,ID
$B compile --root /tmp/sieve-lists --out /tmp/after.json        # --iterations 5 --warmup 1 --webkit-iterations 1
$B report --head /tmp/after.json --download /tmp/download.json
```

To compare two revisions, run `compile` on each with the same `--root`, then pass both results to `report`:

```sh
$B report --base /tmp/before.json --head /tmp/after.json
```

`--base` and `--head` each take several files. Their samples are merged.

With the default lists, WebKit takes one to three minutes per compile. Pass `--webkit-iterations 0` to skip it.

## How the workflow compares base and head

- **The harness comes from the PR.** This directory is a separate package that depends on `../Packages/SieveKit` by path. The workflow copies the PR's `Benchmarks/` into a checkout of the base branch, so both sides run the same harness against their own SieveKit. If the PR changes a SieveKit API that the harness uses, the base build fails and only the PR is measured. The report says so.
- **Both sides use the same lists.** The lists are downloaded once and shared, so publisher updates between runs don't skew the comparison.
  - Each result records a fingerprint of the list contents it measured. The report shows no changes if base and head fingerprints differ.
  - If a list targets a shard the base branch doesn't have, the base side fails rather than skipping that list, and only the PR is reported.
  - Lists that failed to download are named at the top of the report.
- **Rounds alternate between base and head.** Each side gets 2 rounds of 4 measured iterations, after 1 warm-up iteration per round. The second round runs the sides in the opposite order, so a slow period on the runner affects both sides.
- **WebKit runs once per side**, base first, each time with a new, empty rule list store. Its change is labelled "(1 run)" and is never flagged, because a single pair in a fixed order only shows a direction.
- **The report compares means.** Each side's cell shows the mean ± one standard deviation of its runs, and the change is between the means. A single slow run moves the mean, and shows up as a larger σ. A timing change counts as a regression only if it is at least 10%, at least 20 ms, and significant in Welch's t-test on the two sides' runs (p < 0.05; `--alpha` changes it). Each change shows its p-value. Peak memory is one value per side, so it has no test: it is flagged at 10% and 1 MB. A regression is marked 🔺. Shared runners are noisy, so rerun the job before acting on a small change. The workflow never fails because of a regression.
- **It also shows the p99 change.** p99 is the 99th percentile of the runs, interpolated. With 8 runs per side it is close to the slowest run, so it shows how bad slow runs got and is never flagged.

The raw JSON results and the report are uploaded as the `list-benchmark` artifact.

## DNS query handling

Run `dns` against a download root containing DNS lists, such as `adguard-dns`.

```sh
$B dns --root /tmp/sieve-lists --out /tmp/dns-baseline.json
$B dns --root /tmp/sieve-lists --real-upstream https://cloudflare-dns.com/dns-query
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
