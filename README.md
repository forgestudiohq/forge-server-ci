# forge-server-ci

Builds Windows server packages for [Forge Studio](https://github.com/forgestudiohq)'s
local-server wizard from **community AzerothCore** — no fork. Each run checks
out [azerothcore-wotlk](https://github.com/azerothcore/azerothcore-wotlk) and
the modules listed in [`modules.json`](modules.json), all at pinned revisions,
applies the small build-time patches in `patches/`, compiles on
`windows-latest` with the same steps AzerothCore's own windows CI uses, and
packages the result.

`core_ref` pins the source we build, not the environment we build it in: the
`Configure OS` step is copied from upstream's `windows_build.yml` and has to be
re-synced when the runner image moves under it (last sync 2026-08-05, when
upstream dropped `acore.sh install-deps` because chocolatey's Visual Studio
workload package stopped detecting VS on the image).

## Output

Every run publishes a GitHub release tagged `pack-<date>-<corerev>` with:

- `forge-server-pack-<date>-<corerev>.zip` — worldserver/authserver binaries
  **and the MySQL/OpenSSL runtime they were linked against**, config templates
  (`.dist` only), the client-data extractor tools, and the SQL tree for the
  DBUpdater. Layout documented in
  [`tools/package-server.ps1`](tools/package-server.ps1). The DLLs are resolved
  from the build's own `CMakeCache.txt`, not guessed: a MySQL client of the
  wrong version gets as far as a fatal "does not match the version id used to
  compile", and a missing one makes the server exit before `main()` with an
  empty log. Every run proves the package is not hollow by unzipping it and
  running `worldserver.exe --version`.
- `feed.json` — a `forge-server-feed` document pointing at that zip with its
  SHA-256.

The feed of the **latest** release is always available at the stable URL:

```
https://github.com/forgestudiohq/forge-server-ci/releases/latest/download/feed.json
```

## Modules

AzerothCore modules are C++ compiled **into** `worldserver.exe`, so which ones
a package contains is decided here, at build time. Whether a module actually
*runs* is decided by its own conf, which Forge Studio manages — everything but
mod-ale is meant to be off until someone asks for it.

`modules.json` pins each one to a reviewed revision. A module's SQL is packaged
alongside it under `source/modules/<folder>/data/sql/`, which is where the
worldserver's `UpdateFetcher` looks; without that a module compiles in fine and
then fails at runtime on tables that were never created.

Adding a module: pin it in `modules.json`, and describe it in forge-catalog's
`modules/catalog.json` — including the conf key that is really its on/off
switch. That key cannot be guessed reliably: AutoBalance, for one, ships a
deprecated blank `AutoBalance.enable` and switches on `AutoBalance.Enable.Global`,
and mod-ah-bot has no single switch at all.

## Patches

- `map-extractor-repack-clients.patch` — `map_extractor` refuses to run when
  the client lacks `component.wow-*.txt` (common in repacked 3.3.5a clients).
  The patch downgrades the fatal error to a warning and assumes build 12340.

Patches are kept LF-only and `.gitattributes` marks them `-text`. AzerothCore's
tree is LF-only by its own `.gitattributes`, and a Windows runner checks this
repo out with `core.autocrlf=true`, so a patch converted to CRLF would miss
every context line and fail exactly as if upstream had drifted.

## Running

`Actions → forge-server-package → Run workflow`. `core_ref` defaults to the
last reviewed core revision; `ale_ref` is an override for mod-ale's pinned
revision and is normally left blank. If a patch no longer applies to the chosen
ref, the run fails loudly rather than building something unreviewed.

The build takes hours, so the `checks` workflow answers the cheap questions on
its own in about a minute — do the patches still apply, do the pinned module
revisions still exist upstream, does the packaging script stage module SQL
where the server looks for it. It runs on every push that touches those things
and publishes nothing.
