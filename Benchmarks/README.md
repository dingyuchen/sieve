# DNS list benchmark

`sievebench` runs on macOS. It times downloads with `FilterUpdater.download` and measures how long `DNSBlocklistBuilder` takes to parse the downloaded lists and serialize the DNS blocklist. The report includes the process's peak physical footprint, blocked domain count, and binary size.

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

- The workflow copies the PR's harness into the base checkout. It uses the DNS builder API available in both versions of SieveKit. If the base build or run fails, the report shows the head results and links to the run.
- The head downloads the default lists once and shares the files with the base. Failed downloads are listed in the report. A fingerprint covers the bytes of each successfully downloaded list, and changes between revisions are shown only when the fingerprints match.
- Each side gets two rounds of four measured builds and one warm-up build per round. The second round reverses base and head order to reduce runner drift.
- The report compares mean build times with standard deviations and shows the interpolated p99. A time regression must be at least 10% and 20 ms, with Welch's t-test p < 0.05. Peak memory changes are flagged at 10% and 1 MiB. The workflow reports regressions without failing the job.

The raw JSON results and Markdown report are uploaded as the `list-benchmark` artifact.
