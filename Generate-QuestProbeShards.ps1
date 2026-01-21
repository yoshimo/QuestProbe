
<#
.SYNOPSIS
  Generates QuestProbe shard AddOn folders (.toc + Shard.lua) for a configurable shard size.

.EXAMPLE
  .\Generate-QuestProbeShards.ps1 -BasePath 'F:\Spiele\World of Warcraft Public Test\_retail_\Interface\AddOns' -FromID 1 -ToID 200000 -ShardSize 20000

#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$BasePath,

    [Parameter(Mandatory = $true)]
    [ValidateRange(1, 10000000)]
    [int]$FromID,

    [Parameter(Mandatory = $true)]
    [ValidateRange(1, 10000000)]
    [int]$ToID,

    [ValidateRange(1000, 200000)]
    [int]$ShardSize = 20000,

    [string]$AddOnPrefix = "QuestProbe_Shard_",
    [string]$SVPrefix    = "QuestProbeDB_",

    # TOC metadata
    [string]$Interface = "120000",
    [string]$Version   = "1.14.6-sharded-full",
    [string]$Author    = "You",

    [switch]$Overwrite
)

function Pad6([int]$n) { '{0:D6}' -f $n }

# --- Normalize BasePath: trim quotes/spaces, drop trailing backslash for safety ---
$BasePath = $BasePath.Trim().Trim("'`"")
if ($BasePath.EndsWith('\')) { $BasePath = $BasePath.Substring(0, $BasePath.Length - 1) }

# --- Validate BasePath exists ---
if (-not (Test-Path -LiteralPath $BasePath)) {
    throw "BasePath '$BasePath' does not exist. Please pass a valid ...\Interface\AddOns path."
}

Write-Host ("Using BasePath: {0}" -f $BasePath) -ForegroundColor Cyan

# --- Validate range ---
if ($ToID -lt $FromID) { throw "ToID ($ToID) must be >= FromID ($FromID)." }

# Normalize shard boundaries to cover entire requested range
$firstStart = [math]::Floor(($FromID - 1) / $ShardSize) * $ShardSize + 1
$lastEnd    = [math]::Floor(($ToID   - 1) / $ShardSize) * $ShardSize + $ShardSize

Write-Host ("ShardSize={0}; Coverage={1}..{2}; FirstStart={3}; LastEnd={4}" -f $ShardSize, $FromID, $ToID, $firstStart, $lastEnd)

$createdFolders = 0
$writtenFiles   = 0
$skippedFiles   = 0

for ($start = $firstStart; $start -le $lastEnd; $start += $ShardSize) {
    $end  = $start + $ShardSize - 1
    $from6 = Pad6 $start
    $to6   = Pad6 $end

    $addonName = "$AddOnPrefix$from6" + "_" + "$to6"
    $svName    = "$SVPrefix$from6" + "_" + "$to6"


$dir     = Join-Path -Path $BasePath -ChildPath $addonName
$tocPath = Join-Path -Path $dir -ChildPath "$addonName.toc"
$luaPath = Join-Path -Path $dir -ChildPath "Shard.lua"


    Write-Verbose ("DIR  : {0}" -f $dir)
    Write-Verbose ("TOC  : {0}" -f $tocPath)
    Write-Verbose ("LUA  : {0}" -f $luaPath)

    if (-not (Test-Path -LiteralPath $dir)) {
        if ($PSCmdlet.ShouldProcess($dir, "Create shard folder")) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $createdFolders++
        }
    }

    $toc = @"
## Interface: $Interface
## Title: QuestProbe Shard $from6-$to6
## Notes: SavedVariables for quests $start..$end
## Author: $Author
## Version: $Version
## LoadOnDemand: 1
## SavedVariables: $svName
## X-QuestProbe-Range: $start-$end

Shard.lua
"@

    $lua = @"
$svName = $svName or { quests = {} }
$($svName).quests = $($svName).quests or {}
"@

    $writeToc = $true
    $writeLua = $true
    if ((Test-Path -LiteralPath $tocPath) -and -not $Overwrite) { $writeToc = $false }
    if ((Test-Path -LiteralPath $luaPath) -and -not $Overwrite) { $writeLua = $false }

    if ($writeToc) {
        if ($PSCmdlet.ShouldProcess($tocPath, "Write .toc")) {
            Set-Content -Path $tocPath -Value $toc -Encoding UTF8
            if (-not (Test-Path -LiteralPath $tocPath)) {
                throw "Failed to write .toc at '$tocPath'. Check permissions."
            }
            $writtenFiles++
        }
    } else { $skippedFiles++ }

    if ($writeLua) {
        if ($PSCmdlet.ShouldProcess($luaPath, "Write Shard.lua")) {
            Set-Content -Path $luaPath -Value $lua -Encoding UTF8
            if (-not (Test-Path -LiteralPath $luaPath)) {
                throw "Failed to write Shard.lua at '$luaPath'. Check permissions."
            }
            $writtenFiles++
        }
    } else { $skippedFiles++ }

    Write-Host ("Prepared shard {0}-{1}: {2}" -f $start, $end, $addonName)
}

Write-Host ("Done. Folders created={0}, files written={1}, files skipped={2}" -f $createdFolders, $writtenFiles, $skippedFiles) -ForegroundColor Green
Write-Host "Tip: In-game, run /qprobe shardlist to see loaded shards and record counts."
