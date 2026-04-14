<#
.SYNOPSIS
    One-time setup: creates (or updates) the Windows Scheduled Task that runs
    the Keeper Security Audit mailer every Monday morning.

.DESCRIPTION
    The scheduled task simply calls Send-KeeperSecurityAudit.ps1, which reads
    all configuration (including credentials) from the .env file at runtime.

    Before running this script:
      1. Copy .env.example to .env and fill in your values.
      2. Verify the script works interactively:
             .\Send-KeeperSecurityAudit.ps1 -DataSource file -TestMode

    Azure AD App Registration prerequisites (Mail.Send application permission):
      See .env.example or the project README for step-by-step instructions.

.NOTES
    Run once as the user whose session will own the scheduled task.
    No credentials are stored in the task XML — everything comes from .env.
#>

#Requires -Version 5.1

$scriptRoot = $PSScriptRoot
$mainScript = Join-Path $scriptRoot 'Send-KeeperSecurityAudit.ps1'
$envFile    = Join-Path $scriptRoot '.env'
$taskName   = 'Keeper Security Audit Mailer'

# -------------------------------------------------------------------------
#  Pre-flight checks
# -------------------------------------------------------------------------
Write-Host ''
Write-Host '========================================================'
Write-Host '  Keeper Audit Mailer — Task Scheduler Setup'
Write-Host '========================================================'
Write-Host ''

if (-not (Test-Path $envFile)) {
    Write-Warning ".env file not found at: $envFile"
    Write-Host ''
    Write-Host 'Please copy .env.example to .env and fill in your values, then re-run this script.'
    Write-Host "    Copy-Item '$scriptRoot\.env.example' '$envFile'"
    exit 1
}

if (-not (Test-Path $mainScript)) {
    throw "Main script not found: $mainScript"
}

Write-Host "[OK] .env file found: $envFile"
Write-Host "[OK] Main script found: $mainScript"
Write-Host ''

# -------------------------------------------------------------------------
#  Register the scheduled task
# -------------------------------------------------------------------------
Write-Host '=== Registering Scheduled Task ==='
Write-Host ''

# The task calls the main script which self-loads .env at startup.
$psArgs = "-NonInteractive -NoProfile -ExecutionPolicy Bypass -File `"$mainScript`""

$action = New-ScheduledTaskAction `
              -Execute          'powershell.exe' `
              -Argument         $psArgs `
              -WorkingDirectory $scriptRoot

# Every Monday at 7:00 AM; catches up if the machine was offline at trigger time
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday -At '07:00AM'

$settings = New-ScheduledTaskSettingsSet `
                -ExecutionTimeLimit    (New-TimeSpan -Minutes 30) `
                -RestartCount          2 `
                -RestartInterval       (New-TimeSpan -Minutes 5) `
                -StartWhenAvailable `
                -RunOnlyIfNetworkAvailable

$principal = New-ScheduledTaskPrincipal `
                 -UserId    "$env:USERDOMAIN\$env:USERNAME" `
                 -LogonType Interactive `
                 -RunLevel  Highest

if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Host "[INFO] Removed existing task to replace it."
}

Register-ScheduledTask `
    -TaskName    $taskName `
    -Description 'Sends weekly Keeper password security emails via Microsoft Graph API. Config loaded from .env.' `
    -Action      $action `
    -Trigger     $trigger `
    -Settings    $settings `
    -Principal   $principal `
    -Force | Out-Null

Write-Host "[OK] Task registered: '$taskName'"
Write-Host "     Schedule: Every Monday at 7:00 AM"
Write-Host "     Run as:   $env:USERDOMAIN\$env:USERNAME"
Write-Host "     Config:   $envFile"
Write-Host ''

# -------------------------------------------------------------------------
#  Offer a test run
# -------------------------------------------------------------------------
Write-Host 'TIP: To preview emails before the first live run, use the HTML preview tool:'
Write-Host "     .\Export-AuditEmailPreview.ps1"
Write-Host ''
$answer = Read-Host 'Run a live TEST now? (all emails redirected to ADMIN_EMAIL) [Y/N]'
if ($answer -match '^[Yy]') {
    Write-Host ''
    Write-Host '[TEST] Launching in TestMode — all mail goes to ADMIN_EMAIL only...'
    & powershell.exe -NonInteractive -NoProfile -ExecutionPolicy Bypass `
        -File "$mainScript" `
        -DataSource file `
        -TestMode
}

Write-Host ''
Write-Host '[DONE] Setup complete.'
Write-Host ''
