# package-server.ps1 - build a Forge Studio server package (zip) from a local
# AzerothCore build tree. The SAME layout is produced by the GitHub Actions
# workflow (forge-studio\ci\forge-server-package.yml) so the Server Setup wizard
# installs either interchangeably.
#
# Package layout (zip root mirrors the AC Windows Release convention -
# worldserver runs with the install root as cwd):
#   manifest.json                    package identity + layout marker
#   worldserver.exe / authserver.exe / *.dll
#   configs\*.conf.dist              templates only - NEVER live .conf files
#   configs\modules\*.conf.dist
#   lua_scripts\extensions\...       Eluna runtime extensions (no user scripts)
#   source\data\sql\base|updates|custom   consumed by the worldserver DBUpdater
#                                    (SourceDirectory points at source\)
#   source\modules\<folder>\data\sql\db-*  the same, for each shipped module
#
# Usage:
#   powershell -File tools\package-server.ps1
#   powershell -File tools\package-server.ps1 -CoreRoot C:\Azerothcore -OutDir D:\packs

param(
    [string]$CoreRoot = "C:\Azerothcore",
    [string]$BuildDir = "",
    [string]$OutDir   = "",
    [string]$Name     = "AzerothCore + Eluna (Forge)"
)

$ErrorActionPreference = "Stop"

if ($BuildDir -eq "") { $BuildDir = Join-Path $CoreRoot "build\bin\Release" }
$repoRoot = Split-Path -Parent $PSScriptRoot
if ($OutDir -eq "") { $OutDir = Join-Path $repoRoot "forge-studio\server-packages" }

foreach ($req in @(
    (Join-Path $BuildDir "worldserver.exe"),
    (Join-Path $BuildDir "authserver.exe"),
    (Join-Path $BuildDir "configs\worldserver.conf.dist"),
    (Join-Path $BuildDir "configs\authserver.conf.dist"),
    (Join-Path $CoreRoot "data\sql\base\db_world")
)) {
    if (-not (Test-Path $req)) { throw "missing required input: $req" }
}

$rev = ""
try { $rev = (git -C $CoreRoot rev-parse --short HEAD 2>$null) } catch {}
if ($null -eq $rev) { $rev = "" }
$rev = "$rev".Trim()
$stamp = Get-Date -Format "yyyyMMdd"
$revTag = if ($rev -ne "") { $rev } else { "local" }
$zipName = "forge-server-pack-$stamp-$revTag.zip"

$stage = Join-Path $env:TEMP ("fs-server-pack-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force $stage | Out-Null

try {
    Write-Host "staging to $stage"

    # --- binaries (root exes + dlls only; logs/data dirs stay out). The
    # extractor tools go under tools\ instead of the root - the wizard's
    # "Extract from client" pulls them from there. ---
    $toolExes = @("map_extractor.exe", "vmap4_extractor.exe", "vmap4_assembler.exe", "mmaps_generator.exe", "dbimport.exe")
    Get-ChildItem $BuildDir -File | Where-Object { $_.Extension -in ".exe", ".dll" -and $_.Name -notin $toolExes } |
        Copy-Item -Destination $stage

    # --- extractor tools (tools\) - optional but strongly recommended: without
    # them the package cannot extract dbc/maps/vmaps/mmaps from a client ---
    $toolsDst = Join-Path $stage "tools"
    $shipped = @()
    foreach ($t in @("map_extractor.exe", "vmap4_extractor.exe", "vmap4_assembler.exe", "mmaps_generator.exe")) {
        $src = Join-Path $BuildDir $t
        if (Test-Path $src) {
            if (-not (Test-Path $toolsDst)) { New-Item -ItemType Directory -Force $toolsDst | Out-Null }
            Copy-Item $src -Destination $toolsDst
            $shipped += $t
        }
    }
    if ($shipped.Count -gt 0) {
        # mmaps_generator refuses to run without its yaml config
        $yaml = Join-Path $CoreRoot "src\tools\mmaps_generator\mmaps-config.yaml"
        if (Test-Path $yaml) { Copy-Item $yaml -Destination $toolsDst }
        # the tools link against the same runtime DLLs as the servers
        Get-ChildItem $BuildDir -File -Filter "*.dll" | Copy-Item -Destination $toolsDst
        Write-Host "tools: $($shipped -join ', ')"
    } else {
        Write-Host "WARNING: no extractor tools in $BuildDir (build the core with -DTOOLS_BUILD=maps-only) - packaging without tools\"
    }

    # --- config templates (.dist only - live .conf may hold passwords) ---
    $cfgDst = Join-Path $stage "configs"
    New-Item -ItemType Directory -Force $cfgDst | Out-Null
    Get-ChildItem (Join-Path $BuildDir "configs") -File -Filter "*.dist" |
        Copy-Item -Destination $cfgDst
    $modSrc = Join-Path $BuildDir "configs\modules"
    if (Test-Path $modSrc) {
        $modDst = Join-Path $cfgDst "modules"
        New-Item -ItemType Directory -Force $modDst | Out-Null
        Get-ChildItem $modSrc -File -Filter "*.dist" | Copy-Item -Destination $modDst
    }

    # --- Eluna runtime extensions (user lua_scripts are private - not shipped) ---
    $extSrc = Join-Path $BuildDir "lua_scripts\extensions"
    if (Test-Path $extSrc) {
        Copy-Item $extSrc -Destination (Join-Path $stage "lua_scripts\extensions") -Recurse
    } else {
        New-Item -ItemType Directory -Force (Join-Path $stage "lua_scripts") | Out-Null
    }

    # --- SQL tree for the DBUpdater (SourceDirectory = <install>\source) ---
    foreach ($sub in @("base", "updates", "custom")) {
        $src = Join-Path $CoreRoot "data\sql\$sub"
        if (Test-Path $src) {
            Copy-Item $src -Destination (Join-Path $stage "source\data\sql\$sub") -Recurse
        }
    }

    # --- module SQL. A module's tables do NOT live in data\sql: UpdateFetcher
    # looks them up at <SourceDirectory>\modules\<folder>\data\sql\db-*, where
    # <folder> is the module's directory name (that is what cmake bakes into
    # AC_MODULES_LIST). Ship a module without this and it compiles in fine and
    # then fails at runtime on tables that were never created. ---
    $modules = @()
    $modRoot = Join-Path $CoreRoot "modules"
    if (Test-Path $modRoot) {
        foreach ($dir in (Get-ChildItem $modRoot -Directory | Sort-Object Name)) {
            $confs = @()
            $confDir = Join-Path $dir.FullName "conf"
            if (Test-Path $confDir) {
                # Same glob cmake uses — a module's conf.sh.dist is not a config.
                $confs = @(Get-ChildItem $confDir -File -Filter "*.conf.dist" |
                    ForEach-Object { $_.Name -replace '\.conf\.dist$', '' })
            }
            $sqlSrc = Join-Path $dir.FullName "data\sql"
            $hasSql = Test-Path $sqlSrc
            if ($hasSql) {
                $sqlDst = Join-Path $stage "source\modules\$($dir.Name)\data\sql"
                New-Item -ItemType Directory -Force (Split-Path -Parent $sqlDst) | Out-Null
                Copy-Item $sqlSrc -Destination $sqlDst -Recurse
            }
            $rev = ""
            try { $rev = "$(git -C $dir.FullName rev-parse HEAD 2>$null)".Trim() } catch {}
            $modules += [ordered]@{
                folder  = $dir.Name
                configs = $confs
                rev     = $rev
                hasSql  = [bool]$hasSql
            }
            Write-Host ("module: {0} (configs: {1}; sql: {2})" -f $dir.Name,
                $(if ($confs.Count) { $confs -join ', ' } else { 'none' }),
                $(if ($hasSql) { 'yes' } else { 'none' }))
        }
    }

    # --- manifest ---
    $manifest = [ordered]@{
        format  = 1
        kind    = "forge-server-package"
        name    = $Name
        coreRev = $revTag
        built   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        # What went in, with each module pinned to the revision it was built
        # from — this is what the module catalog is checked against.
        modules = $modules
    }
    $manifestPath = Join-Path $stage "manifest.json"
    # -Depth: the default of 2 flattens modules[].configs into type names.
    [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding $false))

    # --- zip (System.IO.Compression - Compress-Archive chokes on 1800 files).
    # Entry names are forced to forward slashes: .NET Framework's
    # CreateFromDirectory writes backslash entry names, which the Rust zip
    # reader (and any non-Windows unzip) treats as literal characters. ---
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $zipPath = Join-Path $OutDir $zipName
    if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::Open($zipPath, "Create")
    try {
        $stageFull = (Get-Item $stage).FullName
        Get-ChildItem $stage -Recurse -File | ForEach-Object {
            $rel = $_.FullName.Substring($stageFull.Length + 1).Replace("\", "/")
            [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip, $_.FullName, $rel, [System.IO.Compression.CompressionLevel]::Optimal)
        }
    } finally {
        $zip.Dispose()
    }

    $files = (Get-ChildItem $stage -Recurse -File | Measure-Object).Count
    $mb = [math]::Round((Get-Item $zipPath).Length / 1MB, 1)
    Write-Host "package: $zipPath"
    Write-Host "         $files files, $mb MB, core rev $revTag"
} finally {
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
}
