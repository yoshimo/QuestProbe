
<#
.SYNOPSIS
  Verifies QuestProbe shard AddOns exist for a coverage and shard size,
  and checks the .toc and Shard.lua presence.

.EXAMPLE
  .\Check-QuestProbeShards.ps1 `
    -BasePath "C:\...\Interface\AddOns" -FromID 1 -ToID 300000 -ShardSize 20000
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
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
    [string]$SVPrefix    = "QuestProbeDB_"
)

function Pad6([int]$n) { return ('{0:D6}' -f $n) }
if ($ToID -lt $FromID) { throw "ToID must be >= FromID." }

$firstStart = [math]::Floor(($FromID - 1) / $ShardSize) * $ShardSize + 1
$lastEnd    = [math]::Floor(($ToID   - 1) / $ShardSize) * $ShardSize + $ShardSize

$report = @()

for ($start = $firstStart; $start -le $lastEnd; $start += $ShardSize) {
    $end = $start + $ShardSize - 1
    $from6 = Pad6 $start
    $to6   = Pad6 $end

    $addonName = "$AddOnPrefix$from6`_$to6"
    $svName    = "$SVPrefix$from6`_$to6"
    $dir       = Join-Path $BasePath $addonName
    $tocPath   = Join-Path $dir "$addonName.toc"
    $luaPath   = Join-Path $dir "Shard.lua"

    $existsDir = Test-Path $dir
    $existsToc = Test-Path $tocPath
    $existsLua = Test-Path $luaPath

    $status = if ($existsDir -and $existsToc -and $existsLua) { "OK" } else { "MISSING" }

    $report += [pscustomobject]@{
        Range          = "{0}-{1}" -f $start, $end
        AddOnFolder    = $addonName
        SVName         = $svName
        FolderExists   = $existsDir
        TocExists      = $existsToc
        LuaExists      = $existsLua
        Status         = $status
    }
}

# Output a simple table and a summary
$report | Sort-Object Range | Format-Table -AutoSize
$missing = $report | Where-Object { $_.Status -ne "OK" }
if ($missing.Count -gt 0) {
    Write-Host ""
    Write-Host "Missing or incomplete shards:" -ForegroundColor Yellow
    $missing | ForEach-Object {
        Write-Host (" - {0} (SV: {1})  Folder={2} Toc={3} Lua={4}" -f $_.AddOnFolder, $_.SVName, $_.FolderExists, $_.TocExists, $_.LuaExists)
    }
    exit 2
} else {
    Write-Host ""
    Write-Host "All required shards are present." -ForegroundColor Green
}
