# List benchmark

`sievebench` measures how long Sieve takes to download the filter lists and compile them, using SieveKit's own code (`FilterUpdater`, `FilterPipeline`, `DNSBlocklistBuilder`). It runs on macOS.

The **Benchmark** workflow (`.github/workflows/benchmark.yml`) runs it on every pull request and posts the results as a comment. The comment is updated on each push. Pull requests from forks get the report in the job summary only, because their token can't write comments.

## What it measures

| Stage | What runs |
|---|---|
| Download | `FilterUpdater.download` for each list. All lists are fetched at once, as in the app. |
| Parse + Safari conversion | `FilterPipeline.run` over the content blocker lists, with the text already in memory. |
| DNS blocklist build | `DNSBlocklistBuilder` over the DNS lists. |
| Full update | `FilterUpdater.compile` into an empty container: read the lists, convert them, build the DNS list and write every file. This is what the app runs after a download. |
| WebKit compile | `WKContentRuleListStore` compiling each non-empty shard. This is the work Safari does when a blocker reloads. |
| Peak memory | The process's peak physical footprint after its first full update. |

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
- **Rounds alternate between base and head.** Each side gets 2 rounds of 4 measured iterations, after 1 warm-up iteration per round. WebKit runs once per side. A slow period on the runner then affects both sides.
- **The report compares medians.** A change counts as a regression only if it is at least 10% and at least 20 ms (1 MB for memory). It is marked 🔺. Shared runners are noisy, so rerun the job before acting on a small change. The workflow never fails because of a regression.

The raw JSON results and the report are uploaded as the `list-benchmark` artifact.
