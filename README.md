# forge-server-ci

Builds Windows server packages for [Forge Studio](https://github.com/zaganzg)'s
local-server wizard from **community AzerothCore** — no fork. Each run checks
out [azerothcore-wotlk](https://github.com/azerothcore/azerothcore-wotlk) and
[mod-ale](https://github.com/azerothcore/mod-ale) at pinned revisions, applies
the small build-time patches in `patches/`, compiles on `windows-latest` with
the same steps AzerothCore's own windows CI uses, and packages the result.

`core_ref` pins the source we build, not the environment we build it in: the
`Configure OS` step is copied from upstream's `windows_build.yml` and has to be
re-synced when the runner image moves under it (last sync 2026-08-05, when
upstream dropped `acore.sh install-deps` because chocolatey's Visual Studio
workload package stopped detecting VS on the image).

## Output

Every run publishes a GitHub release tagged `pack-<date>-<corerev>` with:

- `forge-server-pack-<date>-<corerev>.zip` — worldserver/authserver binaries,
  config templates (`.dist` only), the client-data extractor tools, and the
  SQL tree for the DBUpdater. Layout documented in
  [`tools/package-server.ps1`](tools/package-server.ps1).
- `feed.json` — a `forge-server-feed` document pointing at that zip with its
  SHA-256.

The feed of the **latest** release is always available at the stable URL:

```
https://github.com/zaganzg/forge-server-ci/releases/latest/download/feed.json
```

## Patches

- `map-extractor-repack-clients.patch` — `map_extractor` refuses to run when
  the client lacks `component.wow-*.txt` (common in repacked 3.3.5a clients).
  The patch downgrades the fatal error to a warning and assumes build 12340.

Patches are kept LF-only and `.gitattributes` marks them `-text`. AzerothCore's
tree is LF-only by its own `.gitattributes`, and a Windows runner checks this
repo out with `core.autocrlf=true`, so a patch converted to CRLF would miss
every context line and fail exactly as if upstream had drifted.

## Running

`Actions → forge-server-package → Run workflow`. The `core_ref` / `ale_ref`
inputs default to the last reviewed revisions; pass different refs to build
newer ones. If a patch no longer applies to the chosen ref, the run fails
loudly rather than building something unreviewed.

The build takes hours, so `patch-check` answers "do the patches still apply?"
on its own in about a minute — it runs on every push that touches `patches/`
and can be dispatched against any `core_ref`. It publishes nothing.
