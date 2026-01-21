
<#
.SYNOPSIS
  Removes QuestProbe shard AddOn folders for a coverage and shard size.

.EXAMPLE
  .\Remove-QuestProbeShards.ps1 `
    -BasePath "C:\...\Interface\AddOns" -FromID 1 -ToID 100000 -ShardSize 20000 -WhatIf

.EXAMPLE
  .\Remove-QuestProbeShards.ps1 `
    -BasePath "C:\...\Interface\AddOns" -FromID 1 -ToID 100000 -ShardSize 20000 -Force
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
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

    [switch]$Force
)

function Pad6([int]$n) { return ('{0:D6}' -f $n) }
if ($ToID -lt $FromID) { throw "ToID must be >= FromID." }

$firstStart = [math]::Floor(($FromID - 1) / $ShardSize) * $ShardSize + 1
$lastEnd    = [math]::Floor(($ToID   - 1) / $ShardSize) * $ShardSize + $ShardSize

for ($start = $firstStart; $start -le $lastEnd; $start += $ShardSize) {
    $end = $start + $ShardSize - 1
    $dirName = "$AddOnPrefix$(Pad6 $start)_$(Pad6 $end)"
    $dirPath = Join-Path $BasePath $dirName

    if (Test-Path $dirPath) {
        if ($Force -or $PSCmdlet.ShouldProcess($dirPath, "Remove shard folder")) {
            Remove-Item -Recurse -Force -Path $dirPath
            Write-Host ("Removed {0}" -f $dirName)
        }
    } else {
        Write-Host ("(skip) {0} not found" -f $dirName)
    }
}
