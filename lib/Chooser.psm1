#Requires -Version 7.0

# Chooser: an external command that says which accounts and models may review a repository, for example the one of an
# agent dispatcher. When budget.json names one, it replaces the kit's own models, plan limits and allocations.
# It prints a JSON array, the best account first: account, harness, provider, model, effort, free, reason, resets_at (Unix time).

Import-Module (Join-Path $PSScriptRoot 'Limits.psm1')

function Get-ChooserSize {
    param([Parameter(Mandatory)] [string] $Level)

    if ($Level -eq 'low') { return 'small' }
    if ($Level -eq 'medium') { return 'medium' }
    return 'large'
}

function ConvertFrom-ChooserReply {
    <#
    .SYNOPSIS
        The decision of a chooser reply: go with a model, wait until a reset, or stop. Pure.
        A row that does not fit is an error: a guess could start a model that the rules do not permit.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()] [string] $Text, [datetime] $Now = (Get-Date))

    if (-not $Text.TrimStart().StartsWith('[')) { throw 'the chooser printed no JSON array' }
    $rows = @($Text | ConvertFrom-Json -ErrorAction Stop)
    foreach ($r in $rows) {
        if ($r.harness -ne 'pi' -or $r.free -isnot [bool] -or "$($r.provider)" -notmatch '^[\w.-]+$' -or "$($r.model)" -notmatch '^[\w.:/-]+$' -or
            ($null -ne $r.resets_at -and (($r.resets_at -isnot [long] -and $r.resets_at -isnot [double]) -or $r.resets_at -lt 0 -or $r.resets_at -gt 1e11)) -or
            ($r.effort -and $r.effort -notin 'low', 'medium', 'high', 'xhigh', 'max')) { throw "the chooser printed a row that is not usable: $($r | ConvertTo-Json -Compress)" }
    }
    # pi has one login for each provider, so the kit could not start the account that the chooser means.
    $twice = @($rows | Group-Object { $_.provider } | Where-Object Count -gt 1)
    if ($twice) { throw "the chooser printed more than one pi account of $($twice[0].Name); the kit cannot select a login" }
    $decide = { param($action, $reason, $until, $row)
        [pscustomobject]@{ Action = $action; Reason = $reason; WaitUntil = $until; Kind = 'chooser'
            Account = $row.account; Model = $(if ($row) { "$($row.provider)/$($row.model)" }); Thinking = $row.effort } }

    if (-not $rows.Count) { return & $decide 'stop' 'the chooser permits no pi account for this repository' $null $null }
    $first = $rows | Where-Object free | Select-Object -First 1
    if ($first) { return & $decide 'go' "$($first.account) is free" $null $first }

    $why = @($rows | ForEach-Object { "$($_.account): $($_.reason)" }) -join '; '
    # Without a reset time the usage was not readable, so a later try can succeed.
    $until = @($rows | ForEach-Object { if ($_.resets_at) { [DateTimeOffset]::FromUnixTimeSeconds([long] $_.resets_at).LocalDateTime.AddMinutes(2) } else { $Now.AddMinutes(10) } }) | Sort-Object | Select-Object -First 1
    # A weekly reset is too far away for a run that sleeps.
    if (($until - $Now).TotalHours -gt 5.1) { return & $decide 'stop' $why $null $rows[0] }
    return & $decide 'wait' $why $until $rows[0]
}

function Get-ChooserPick {
    <#
    .SYNOPSIS
        Asks the chooser once. Throws when the command fails: the kit never falls back to another model.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string[]] $Command, [Parameter(Mandatory)] [string] $Repo, [Parameter(Mandatory)] [string] $Level, [string] $Builder)

    $a = @($Command | Select-Object -Skip 1) + @('--repo', $Repo, '--size', (Get-ChooserSize $Level), '--harness', 'pi')
    if ($Builder) { $a += @('--builder', $Builder) }
    $file = $Command[0]
    $global:LASTEXITCODE = 0  # a PowerShell script without `exit` does not set it
    $all = @(& $file @a 2>&1)
    $code = $LASTEXITCODE
    $err = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) -join ' '
    if ($code -ne 0) { throw "the chooser failed (exit code $code): $err" }
    return ConvertFrom-ChooserReply -Text (@($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n")
}

function Wait-ChooserGate {
    <#
    .SYNOPSIS
        Wait-LimitGate for a model that the chooser selects. The run caps and quiet windows of the kit stay in force.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Budget, [Parameter(Mandatory)] [string] $Repo, [Parameter(Mandatory)] [string] $Level, [string] $Builder,
        [string] $Run, [datetime] $RunStarted = (Get-Date), [switch] $Wait, [scriptblock] $Log = { param($m) Write-Host $m }
    )

    # A plan reading of zero leaves only the run caps and the quiet windows to decide.
    $unused = [pscustomobject]@{ Known = $true; Week = 0; FiveH = 0; LimitReached = $false }
    while ($true) {
        $d = Get-GateDecision -Usage $unused -Budget $Budget -RunSpend $(if ($Run) { Get-LedgerSpend -Run $Run }) -RunStarted $RunStarted
        if ($d.Action -eq 'go') { $d = Get-ChooserPick -Command $Budget.chooser -Repo $Repo -Level $Level -Builder $Builder }
        if ($d.Action -ne 'wait' -or -not $Wait) { return $d }

        if (Test-Path -LiteralPath (Join-Path (Get-KitHome) 'STOP')) { return [pscustomobject]@{ Action = 'stop'; Reason = 'STOP file found'; WaitUntil = $null } }
        & $Log "budget: $($d.Reason); sleeping"
        Start-Sleep -Seconds ([Math]::Max(60, [Math]::Min(900, [int] ($d.WaitUntil - (Get-Date)).TotalSeconds)))
    }
}

function Get-PlannedModel {
    <#
    .SYNOPSIS
        The models for the plan line. The gate asks the chooser again before each role, because usage changes.
    #>
    [CmdletBinding()]
    param([string] $Model, [string] $RefuteModel, [Parameter(Mandatory)] [hashtable] $Budget, [Parameter(Mandatory)] [string] $Repo, [Parameter(Mandatory)] [string] $Level, [switch] $NoFinder, [switch] $NoRefute)

    if ($Budget.chooser) {
        $a = @{ Command = $Budget.chooser; Repo = $Repo; Level = $Level }
        $text = { param($p) if ($p.Action -eq 'go') { $p.Model } else { "no model now ($($p.Reason))" } }
        $builder = if ($Model) { Get-ProviderOf $Model } else { $null }
        if (-not $Model -and -not $NoFinder) { $p = Get-ChooserPick @a; $Model = & $text $p; $builder = Get-ProviderOf $p.Model }
        if (-not $RefuteModel -and -not $NoRefute) { $RefuteModel = & $text (Get-ChooserPick @a -Builder $builder) }
    }
    return [pscustomobject]@{
        Finder = $(if ($Model) { $Model } else { 'pi default model' }); Refute = $(if ($RefuteModel) { $RefuteModel } else { 'pi default model' })
    }
}

Export-ModuleMember -Function Get-ChooserSize, ConvertFrom-ChooserReply, Get-ChooserPick, Wait-ChooserGate, Get-PlannedModel
