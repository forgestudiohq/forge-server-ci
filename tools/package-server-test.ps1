# Self-test for the module half of package-server.ps1.
#
# The rest of the packaging needs a built core, but the module scan is pure
# filesystem work and it is the part that is easy to get quietly wrong: if the
# SQL lands anywhere other than source\modules\<folder>\data\sql\db-*, the
# DBUpdater simply never sees it and the module fails at runtime on tables
# that were never created. So this runs the block over a synthetic core tree
# and asserts the staged layout, and over a real checkout if one is present.
#
#   powershell -File tools\package-server-test.ps1

$ErrorActionPreference = "Stop"

# Same block as package-server.ps1 — kept in step by this test's assertions.
function Get-ModuleStage($CoreRoot, $stage) {
    $modules = @()
    $modRoot = Join-Path $CoreRoot "modules"
    if (Test-Path $modRoot) {
        foreach ($dir in (Get-ChildItem $modRoot -Directory | Sort-Object Name)) {
            $confs = @()
            $confDir = Join-Path $dir.FullName "conf"
            if (Test-Path $confDir) {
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
        }
    }
    return ,$modules
}

$script:fails = 0
function Check($name, $cond) {
    if ($cond) { Write-Host "  ok   $name" }
    else { Write-Host "  FAIL $name"; $script:fails++ }
}

$root  = Join-Path $env:TEMP ("fs-pack-test-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$core  = Join-Path $root "core"
$stage = Join-Path $root "stage"
New-Item -ItemType Directory -Force $stage | Out-Null

try {
    # A module with a conf and SQL in all three databases.
    New-Item -ItemType Directory -Force "$core\modules\mod-transmog\conf" | Out-Null
    Set-Content "$core\modules\mod-transmog\conf\transmog.conf.dist" "Transmogrification.Enable = 1`n"
    Set-Content "$core\modules\mod-transmog\conf\conf.sh.dist" "not a config`n"
    foreach ($db in @("db-world", "db-characters", "db-auth")) {
        New-Item -ItemType Directory -Force "$core\modules\mod-transmog\data\sql\$db" | Out-Null
        Set-Content "$core\modules\mod-transmog\data\sql\$db\create.sql" "SELECT 1;`n"
    }
    # A module with a conf and no SQL at all.
    New-Item -ItemType Directory -Force "$core\modules\mod-autobalance\conf" | Out-Null
    Set-Content "$core\modules\mod-autobalance\conf\AutoBalance.conf.dist" "AutoBalance.enable = 1`n"
    # A module with neither.
    New-Item -ItemType Directory -Force "$core\modules\mod-weird\src" | Out-Null

    $mods = Get-ModuleStage $core $stage

    Write-Host "synthetic core tree:"
    Check "every module directory is listed" ($mods.Count -eq 3)
    Check "listed in folder order" ((($mods | ForEach-Object { $_.folder }) -join ',') -eq 'mod-autobalance,mod-transmog,mod-weird')

    $tm = $mods | Where-Object { $_.folder -eq 'mod-transmog' }
    Check "conf stem read from *.conf.dist" (($tm.configs -join ',') -eq 'transmog')
    Check "conf.sh.dist is not a config" ($tm.configs -notcontains 'conf.sh')
    Check "module with SQL is marked" ($tm.hasSql -eq $true)

    $ab = $mods | Where-Object { $_.folder -eq 'mod-autobalance' }
    Check "capitalised conf stem kept verbatim" (($ab.configs -join ',') -eq 'AutoBalance')
    Check "module without SQL is marked" ($ab.hasSql -eq $false)

    $wd = $mods | Where-Object { $_.folder -eq 'mod-weird' }
    Check "module without a conf is still listed" ($null -ne $wd)
    Check "module without a conf has no configs" ($wd.configs.Count -eq 0)

    # The layout UpdateFetcher walks: <SourceDirectory>/modules/<folder>/data/sql/db-*
    Check "SQL staged under source\modules\<folder>\data\sql\db-world" `
        (Test-Path "$stage\source\modules\mod-transmog\data\sql\db-world\create.sql")
    Check "db-characters staged too" `
        (Test-Path "$stage\source\modules\mod-transmog\data\sql\db-characters\create.sql")
    Check "no staged folder for a module without SQL" `
        (-not (Test-Path "$stage\source\modules\mod-autobalance"))

    Write-Host "manifest serialization:"
    $manifest = [ordered]@{ format = 1; kind = "forge-server-package"; modules = $mods }
    $back = $manifest | ConvertTo-Json -Depth 5 | ConvertFrom-Json
    Check "modules survive the round trip" ($back.modules.Count -eq 3)
    Check "configs stay an array" ($back.modules[1].configs -is [array])
    $shallow = $manifest | ConvertTo-Json -Depth 2 | ConvertFrom-Json
    Check "the default depth would have flattened configs to a scalar" `
        ($shallow.modules[1].configs -isnot [array])

    # A real checkout, when the machine has one (skipped on CI).
    if (Test-Path 'C:\Azerothcore\modules') {
        $stage2 = Join-Path $root "stage2"
        New-Item -ItemType Directory -Force $stage2 | Out-Null
        $real = Get-ModuleStage 'C:\Azerothcore' $stage2
        Write-Host "real checkout at C:\Azerothcore:"
        Check "at least one module found" ($real.Count -ge 1)
        foreach ($m in $real) {
            Check "$($m.folder) pinned to a revision" ($m.rev -match '^[0-9a-f]{40}$')
            Write-Host ("       {0}: configs={1} sql={2}" -f $m.folder,
                $(if ($m.configs.Count) { $m.configs -join ',' } else { 'none' }),
                $(if ($m.hasSql) { 'yes' } else { 'none' }))
        }
    }
} finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:fails -gt 0) { Write-Host "$script:fails check(s) FAILED"; exit 1 }
Write-Host "all checks passed"
