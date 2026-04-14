<#
.SYNOPSIS
    Guided setup for Keeper Commander persistent login.

.DESCRIPTION
    Walks you through logging in to Keeper Commander and enabling
    persistent login so the weekly audit script can run unattended.

    Run this whenever your Keeper session expires (typically every 30 days)
    or after first installing Keeper Commander.

.NOTES
    This script does NOT store your master password or SSO token.
    It uses Keeper's built-in persistent-login feature which stores an
    encrypted device key in ~/.keeper/config.json.

    IMPORTANT: Do not use "logout" inside the Keeper shell -- always use "quit".
    "logout" revokes the persistent session and breaks automated runs.
#>

#Requires -Version 5.1

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
#  Load .env for KEEPER_EMAIL if available
# ---------------------------------------------------------------------------
$envPath = Join-Path $PSScriptRoot '.env'
$keeperEmail = ''
if (Test-Path $envPath) {
    foreach ($line in (Get-Content $envPath)) {
        if ($line -match '^\s*KEEPER_EMAIL\s*=\s*(.+)') {
            $keeperEmail = $Matches[1].Trim().Trim('"').Trim("'")
            break
        }
    }
}

# ---------------------------------------------------------------------------
#  Check Keeper CLI is installed
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host '  Keeper Commander - Persistent Login Setup' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host ''

$keeperCmd = Get-Command keeper -ErrorAction SilentlyContinue
if (-not $keeperCmd) {
    Write-Host '[ERROR] Keeper CLI ("keeper") is not on your PATH.' -ForegroundColor Red
    Write-Host ''
    Write-Host '  Install Keeper Commander:' -ForegroundColor White
    Write-Host '    pip install keepercommander' -ForegroundColor Yellow
    Write-Host '    -- or --' -ForegroundColor DarkGray
    Write-Host '    Download from: https://docs.keeper.io/en/keeperpam/commander-cli/commander-installation-setup' -ForegroundColor Yellow
    Write-Host ''
    exit 1
}

Write-Host "[OK] Found keeper at: $($keeperCmd.Source)" -ForegroundColor Green
Write-Host ''

# ---------------------------------------------------------------------------
#  Check current session status
# ---------------------------------------------------------------------------
Write-Host '[STEP 1] Checking current session status...' -ForegroundColor White
Write-Host ''

$stdoutFile = Join-Path $env:TEMP 'keeper_restore_stdout.txt'
$stderrFile = Join-Path $env:TEMP 'keeper_restore_stderr.txt'

$proc = Start-Process -FilePath $keeperCmd.Source `
            -ArgumentList 'login-status' `
            -NoNewWindow -PassThru `
            -RedirectStandardOutput $stdoutFile `
            -RedirectStandardError  $stderrFile

$exited = $proc.WaitForExit(15000)
if (-not $exited) { $proc.Kill(); $proc.WaitForExit(3000) }

$stdout = if (Test-Path $stdoutFile) { Get-Content $stdoutFile -Raw } else { '' }
$stderr = if (Test-Path $stderrFile) { Get-Content $stderrFile -Raw } else { '' }
Remove-Item $stdoutFile -ErrorAction SilentlyContinue
Remove-Item $stderrFile -ErrorAction SilentlyContinue

$combined = "$stdout`n$stderr".Trim()
if ($combined) {
    Write-Host "  Current status: $combined" -ForegroundColor DarkGray
}

$alreadyLoggedIn = ($combined -match 'Logged\s+in' -or
                    $combined -match 'Successfully\s+authenticated' -or
                    $combined -match 'Persistent\s+Login')

if ($alreadyLoggedIn) {
    Write-Host ''
    Write-Host '  Your Keeper session is already active!' -ForegroundColor Green
    Write-Host '  The audit script should work. If you still want to reconfigure' -ForegroundColor Green
    Write-Host '  persistent login settings, continue below.' -ForegroundColor Green
    Write-Host ''

    $continue = Read-Host '  Continue with persistent login setup anyway? (y/N)'
    if ($continue -notmatch '^[Yy]') {
        Write-Host ''
        Write-Host '[DONE] Session is active - no changes made.' -ForegroundColor Green
        Write-Host ''
        exit 0
    }
}

# ---------------------------------------------------------------------------
#  Guide through interactive login
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '[STEP 2] Interactive Keeper login' -ForegroundColor White
Write-Host ''
Write-Host '  You need to log in inside the Keeper Commander shell.' -ForegroundColor White
Write-Host '  This script will open the shell for you.' -ForegroundColor White
Write-Host ''
Write-Host '  Once inside the "My Vault>" prompt, run these commands:' -ForegroundColor White
Write-Host ''

if ($keeperEmail) {
    Write-Host "    login $keeperEmail" -ForegroundColor Yellow
}
else {
    Write-Host '    login your@email.com' -ForegroundColor Yellow
}
Write-Host '    (Complete any password, MFA, or SSO prompts)' -ForegroundColor DarkGray
Write-Host ''
Write-Host '  Then enable persistent login:' -ForegroundColor White
Write-Host ''
Write-Host '    this-device register' -ForegroundColor Yellow
Write-Host '    this-device persistent-login on' -ForegroundColor Yellow
Write-Host '    this-device ip-auto-approve on' -ForegroundColor Yellow
Write-Host '    this-device timeout 30d' -ForegroundColor Yellow
Write-Host ''
Write-Host '  If your account has 2FA enforced:' -ForegroundColor White
Write-Host ''
Write-Host '    this-device 2fa_expiration forever' -ForegroundColor Yellow
Write-Host ''
Write-Host '  Then exit the shell (IMPORTANT - use "quit", NOT "logout"):' -ForegroundColor White
Write-Host ''
Write-Host '    quit' -ForegroundColor Yellow
Write-Host ''
Write-Host '  WARNING: "logout" will REVOKE the persistent session!' -ForegroundColor Red
Write-Host ''

$ready = Read-Host '  Press Enter to open Keeper Commander shell (or Q to quit)'
if ($ready -match '^[Qq]') {
    Write-Host ''
    Write-Host '[ABORTED] No changes made.' -ForegroundColor Yellow
    exit 0
}

# Launch Keeper shell interactively
Write-Host ''
Write-Host '  Opening Keeper Commander shell...' -ForegroundColor Cyan
Write-Host '  (Follow the steps above, then type "quit" when done)' -ForegroundColor Cyan
Write-Host ''

& $keeperCmd.Source shell

# ---------------------------------------------------------------------------
#  Verify session after user returns
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '[STEP 3] Verifying session...' -ForegroundColor White
Write-Host ''

$proc = Start-Process -FilePath $keeperCmd.Source `
            -ArgumentList 'login-status' `
            -NoNewWindow -PassThru `
            -RedirectStandardOutput $stdoutFile `
            -RedirectStandardError  $stderrFile

$exited = $proc.WaitForExit(15000)
if (-not $exited) { $proc.Kill(); $proc.WaitForExit(3000) }

$stdout = if (Test-Path $stdoutFile) { Get-Content $stdoutFile -Raw } else { '' }
$stderr = if (Test-Path $stderrFile) { Get-Content $stderrFile -Raw } else { '' }
Remove-Item $stdoutFile -ErrorAction SilentlyContinue
Remove-Item $stderrFile -ErrorAction SilentlyContinue

$combined = "$stdout`n$stderr".Trim()
if ($combined) {
    Write-Host "  Status: $combined"
}

$nowLoggedIn = ($combined -match 'Logged\s+in' -or
                $combined -match 'Successfully\s+authenticated' -or
                $combined -match 'Persistent\s+Login')

if ($nowLoggedIn) {
    Write-Host ''
    Write-Host '  SUCCESS! Keeper persistent login is active.' -ForegroundColor Green
    Write-Host '  The audit script will now run without prompting for login.' -ForegroundColor Green
    Write-Host ''
    Write-Host '  Session will expire in ~30 days. Run this script again' -ForegroundColor DarkGray
    Write-Host '  when it expires, or set a monthly reminder.' -ForegroundColor DarkGray
}
else {
    Write-Host ''
    Write-Host '  WARNING: Could not confirm an active session.' -ForegroundColor Yellow
    Write-Host '  Try running manually:  keeper login-status' -ForegroundColor Yellow
    Write-Host '  If it says "Not logged in", repeat the steps above.' -ForegroundColor Yellow
}

Write-Host ''
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host '[DONE]' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host ''
