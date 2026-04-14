<#
.SYNOPSIS
    Sends weekly Keeper Security Audit emails to staff and an admin summary.

.DESCRIPTION
    Reads Keeper Security Audit data (live from the Keeper CLI or from a local
    JSON file), then:
      - Emails each staff member whose security score is below the threshold
        a personalized, HTML-formatted password health report.
      - Emails the admin address a full organization-wide summary table.

.PARAMETER DataSource
    "live"  - Pull data by running: keeper security-audit-report --format=json
    "file"  - Read from the path specified by -DataFile

.PARAMETER DataFile
    Path to the JSON snapshot file (default: security-data.json next to this script).

.PARAMETER TenantId
    Azure AD Tenant ID (GUID). Found in Azure Portal > Azure Active Directory > Overview.

.PARAMETER ClientId
    Application (client) ID of the Azure AD App Registration that has
    Mail.Send application permission granted and admin-consented.

.PARAMETER ClientSecret
    Client secret for the App Registration, supplied as a SecureString.
    Use Register-WeeklyAuditTask.ps1 to store this securely for scheduled runs.

.PARAMETER FromAddress
    The mailbox the emails are sent FROM. The App Registration must have
    Mail.Send permission over this mailbox (application permission, not delegated).

.PARAMETER AdminEmail
    Address that receives the organization-wide summary report.

.PARAMETER ScoreThreshold
    Users with a security score strictly below this value receive a personal
    reminder email. Default: 80

.PARAMETER TestMode
    When set, every email (staff + admin) is redirected to AdminEmail so you
    can review formatting before a live run.

.EXAMPLE
    # Interactive run — will prompt for TenantId, ClientId, ClientSecret
    .\Send-KeeperSecurityAudit.ps1 -DataSource live

.EXAMPLE
    # Use snapshot file, test without sending to real users
    .\Send-KeeperSecurityAudit.ps1 -DataSource file -TestMode

.EXAMPLE
    # Non-interactive (Task Scheduler) using stored config
    $cfg    = Get-Content "$PSScriptRoot\graph-config.json" | ConvertFrom-Json
    $secret = $cfg.ClientSecretEncrypted | ConvertTo-SecureString
    .\Send-KeeperSecurityAudit.ps1 -DataSource live `
        -TenantId $cfg.TenantId -ClientId $cfg.ClientId -ClientSecret $secret
#>

#Requires -Version 5.1

param(
    [ValidateSet('live', 'file')]
    [string]$DataSource = 'live',

    [string]$DataFile = "$PSScriptRoot\security-data.json",

    # Graph API credentials — resolved from .env if not passed explicitly
    # (.env keys: GRAPH_TENANT_ID, GRAPH_CLIENT_ID, GRAPH_CLIENT_SECRET)
    [string]$TenantId,
    [string]$ClientId,
    [Security.SecureString]$ClientSecret,

    # Email settings — resolved from .env if not passed explicitly
    # (.env keys: FROM_ADDRESS, ADMIN_EMAIL)
    [string]$FromAddress,
    [string]$AdminEmail,

    # Score threshold — resolved from .env SCORE_THRESHOLD if left at 0
    [int]$ScoreThreshold = 0,

    # Limit run to one specific user email (for testing a single report).
    # Automatically implies -TestMode so the email is redirected to AdminEmail.
    # (.env key: TEST_USER)
    [string]$TestUser,

    [switch]$TestMode
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
#  Helpers
# ---------------------------------------------------------------------------

function Resolve-KeeperCmd {
    <# Returns the keeper command info, or throws with a helpful message. #>
    $cmd = Get-Command keeper -ErrorAction SilentlyContinue
    if (-not $cmd) {
        throw "Keeper CLI ('keeper') not found on PATH. Install Keeper Commander and ensure 'keeper' is accessible."
    }
    Write-Host "  [CLI] Found keeper at: $($cmd.Source)"
    return $cmd
}

function Invoke-KeeperCommand {
    <#
      Runs a keeper CLI command as a child process with a timeout.
      Returns a hashtable with ExitCode, Stdout, Stderr, TimedOut.
    #>
    param(
        [object]$KeeperCmd,
        [string[]]$Arguments,
        [int]$TimeoutSec = 30
    )

    $stdoutFile = Join-Path $env:TEMP "keeper_cmd_stdout_$([guid]::NewGuid().ToString('N').Substring(0,8)).txt"
    $stderrFile = Join-Path $env:TEMP "keeper_cmd_stderr_$([guid]::NewGuid().ToString('N').Substring(0,8)).txt"

    $argStr = $Arguments -join ' '
    Write-Host "  [CLI] Executing: keeper $argStr"
    Write-Host "  [CLI] Timeout: ${TimeoutSec}s"

    $proc = Start-Process -FilePath $KeeperCmd.Source `
                -ArgumentList $Arguments `
                -NoNewWindow -PassThru `
                -RedirectStandardOutput $stdoutFile `
                -RedirectStandardError  $stderrFile

    $exited = $proc.WaitForExit($TimeoutSec * 1000)

    if (-not $exited) {
        $proc.Kill()
        $proc.WaitForExit(5000)
    }

    $stdout = if (Test-Path $stdoutFile) { Get-Content $stdoutFile -Raw } else { '' }
    $stderr = if (Test-Path $stderrFile) { Get-Content $stderrFile -Raw } else { '' }

    Remove-Item $stdoutFile -ErrorAction SilentlyContinue
    Remove-Item $stderrFile -ErrorAction SilentlyContinue

    # .bat wrappers can leave ExitCode as $null; normalise to [int]
    $code = if ($exited -and $null -ne $proc.ExitCode) { [int]$proc.ExitCode } elseif ($exited) { 0 } else { -1 }

    return @{
        ExitCode = $code
        Stdout   = $stdout
        Stderr   = $stderr
        TimedOut = -not $exited
    }
}

function Test-KeeperSession {
    <#
      Verifies that the Keeper Commander CLI has an active (persistent) session.
      Runs 'keeper login-status' with a short timeout and inspects the output.
      Returns $true if logged in, or throws with actionable instructions.
    #>
    param([object]$KeeperCmd)

    Write-Host '[KEEPER] Checking session status...'

    $result = Invoke-KeeperCommand -KeeperCmd $KeeperCmd `
                  -Arguments @('login-status') `
                  -TimeoutSec 30

    $combined = "$($result.Stdout)`n$($result.Stderr)".Trim()

    if ($result.TimedOut) {
        Write-Host '  [KEEPER] login-status timed out (30s).' -ForegroundColor Yellow
        Write-Host '  [KEEPER] This usually means Keeper is prompting for interactive login.' -ForegroundColor Yellow
        Show-KeeperLoginInstructions
        throw 'Keeper session is not active. See instructions above.'
    }

    Write-Host "  [KEEPER] login-status exit code: $($result.ExitCode)"
    if ($combined) {
        $combined -split "`n" | ForEach-Object { Write-Host "  [KEEPER] $_" }
    }

    $loggedIn = ($combined -match 'Logged\s+in' -or
                 $combined -match 'Successfully\s+authenticated' -or
                 $combined -match 'Persistent\s+Login')

    $notLoggedIn = ($combined -match 'Not\s+logged\s+in' -or
                    $combined -match 'Session\s+expired' -or
                    $combined -match 'Login\s+required' -or
                    $result.ExitCode -ne 0)

    if ($notLoggedIn -and -not $loggedIn) {
        Write-Host '' -ForegroundColor Red
        Write-Host '  [KEEPER] Session is NOT active.' -ForegroundColor Red
        Show-KeeperLoginInstructions
        throw 'Keeper session is not active. See instructions above.'
    }

    if (-not $loggedIn) {
        Write-Host '  [KEEPER] Could not confirm login status from output.' -ForegroundColor Yellow
        Write-Host '  [KEEPER] Proceeding cautiously - the report command will fail with details if not logged in.' -ForegroundColor Yellow
    }
    else {
        Write-Host '  [KEEPER] Session is active.' -ForegroundColor Green
    }

    return $true
}

function Show-KeeperLoginInstructions {
    <#
      Prints step-by-step instructions for restoring a Keeper persistent session.
    #>
    $keeperEmail = $env:KEEPER_EMAIL
    $loginLine = if ($keeperEmail) { "    login $keeperEmail" } else { '    login your@email.com' }

    Write-Host ''
    Write-Host '  ============================================================' -ForegroundColor Cyan
    Write-Host '   KEEPER SESSION EXPIRED - Follow these steps to re-login:' -ForegroundColor Cyan
    Write-Host '  ============================================================' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '  1. Open a terminal and start the Keeper Commander shell:' -ForegroundColor White
    Write-Host '       keeper shell' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  2. Log in with your credentials:' -ForegroundColor White
    Write-Host "       $loginLine" -ForegroundColor Yellow
    Write-Host '     (Complete any MFA/SSO prompts that appear)' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  3. Enable persistent login for automated runs:' -ForegroundColor White
    Write-Host '       this-device register' -ForegroundColor Yellow
    Write-Host '       this-device persistent-login on' -ForegroundColor Yellow
    Write-Host '       this-device ip-auto-approve on' -ForegroundColor Yellow
    Write-Host '       this-device timeout 30d' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  4. If 2FA is enforced, disable repeated prompts:' -ForegroundColor White
    Write-Host '       this-device 2fa_expiration forever' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  5. Exit with QUIT (not "logout" - logout kills the session!):' -ForegroundColor White
    Write-Host '       quit' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  6. Verify it worked:' -ForegroundColor White
    Write-Host '       keeper login-status' -ForegroundColor Yellow
    Write-Host '     Should print "Logged in" without prompting.' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  TIP: Run Restore-KeeperSession.ps1 to be guided through this.' -ForegroundColor DarkGray
    Write-Host '  NOTE: Session persists for 30 days. Re-run these steps monthly.' -ForegroundColor DarkGray
    Write-Host '  ============================================================' -ForegroundColor Cyan
    Write-Host ''
}

function Get-SecurityData {
    if ($DataSource -eq 'live') {
        Write-Host '[INFO] Pulling live data from Keeper CLI...'

        $keeperCmd = Resolve-KeeperCmd

        $null = Test-KeeperSession -KeeperCmd $keeperCmd

        Write-Host ''
        Write-Host '[INFO] Running security-audit-report...'

        $timeoutSec = 120
        $result = Invoke-KeeperCommand -KeeperCmd $keeperCmd `
                      -Arguments @('security-audit-report','--format=json') `
                      -TimeoutSec $timeoutSec

        if ($result.TimedOut) {
            Write-Host "  [CLI] WARNING: Keeper CLI did not finish within ${timeoutSec}s - killed." -ForegroundColor Yellow
            if ($result.Stderr.Trim()) {
                Write-Host "  [CLI] stderr:" -ForegroundColor DarkYellow
                $result.Stderr.Trim() -split "`n" | ForEach-Object { Write-Host "        $_" -ForegroundColor DarkYellow }
            }
            if ($result.Stdout.Trim()) {
                $preview = $result.Stdout.Substring(0, [Math]::Min(500, $result.Stdout.Length))
                Write-Host "  [CLI] stdout (first 500 chars):" -ForegroundColor DarkYellow
                Write-Host "        $preview" -ForegroundColor DarkYellow
            }
            throw "Keeper CLI timed out after ${timeoutSec}s. Your session may have expired. Run 'keeper shell' and log in again."
        }

        Write-Host "  [CLI] Process exited with code: $($result.ExitCode)"

        if ($result.Stderr.Trim()) {
            Write-Host "  [CLI] stderr output:" -ForegroundColor DarkYellow
            $result.Stderr.Trim() -split "`n" | ForEach-Object { Write-Host "        $_" -ForegroundColor DarkYellow }
        }

        $raw = $result.Stdout
        if ($raw.Trim()) {
            Write-Host "  [CLI] Received $($raw.Length) bytes of stdout."
        }
        else {
            Write-Host "  [CLI] stdout was empty." -ForegroundColor DarkYellow
        }

        # Try to extract JSON first. keeper.bat can report an unreliable exit
        # code even when the command succeeds and returns valid data.
        $jsonStart = if ($raw) { $raw.IndexOf('[') } else { -1 }
        $jsonEnd   = if ($raw) { $raw.LastIndexOf(']') } else { -1 }

        if ($jsonStart -ge 0 -and $jsonEnd -gt $jsonStart) {
            $jsonText = $raw.Substring($jsonStart, $jsonEnd - $jsonStart + 1)
            try {
                $parsed = $jsonText | ConvertFrom-Json
                Write-Host "  [CLI] Parsed $(@($parsed).Count) user records from JSON." -ForegroundColor Green
                if ($result.ExitCode -ne 0) {
                    Write-Host "  [CLI] Note: exit code was $($result.ExitCode) but valid JSON was returned - proceeding." -ForegroundColor DarkYellow
                }
                return $parsed
            }
            catch {
                Write-Host "  [CLI] Found JSON-like text but it failed to parse: $_" -ForegroundColor DarkYellow
            }
        }

        # If we reach here, there was no usable JSON in the output.
        Write-Host '' -ForegroundColor Red
        Write-Host '  [CLI] *** security-audit-report FAILED ***' -ForegroundColor Red
        Write-Host "  [CLI] Exit code: $($result.ExitCode)" -ForegroundColor Red
        if ($raw.Trim()) {
            Write-Host '  [CLI] Full stdout:' -ForegroundColor DarkYellow
            $raw.Trim() -split "`n" | ForEach-Object { Write-Host "        $_" -ForegroundColor DarkYellow }
        }
        Write-Host ''
        Write-Host '  Common causes:' -ForegroundColor White
        Write-Host '    - Advanced Reporting & Alerts Module (ARAM) not enabled for your enterprise' -ForegroundColor White
        Write-Host '    - Your account does not have admin privileges for this command' -ForegroundColor White
        Write-Host '    - Keeper Commander needs updating (pip install --upgrade keepercommander)' -ForegroundColor White
        Write-Host ''
        Write-Host '  Try running this manually to see the full error:' -ForegroundColor White
        Write-Host '    keeper shell' -ForegroundColor Yellow
        Write-Host '    security-audit-report --format=json' -ForegroundColor Yellow
        Write-Host ''
        throw "Keeper CLI did not return valid JSON data. See output above for details."
    }
    else {
        Write-Host "[INFO] Reading data from file: $DataFile"
        if (-not (Test-Path $DataFile)) {
            throw "Data file not found: $DataFile"
        }
        $parsed = Get-Content $DataFile -Raw | ConvertFrom-Json
        Write-Host "  [FILE] Loaded $(@($parsed).Count) user records."
        return $parsed
    }
}

function Get-ScoreColor ([int]$Score) {
    if ($Score -lt 50) { return '#dc2626' }   # red
    if ($Score -lt 65) { return '#ea580c' }   # orange
    if ($Score -lt 80) { return '#d97706' }   # amber
    return '#16a34a'                           # green
}

function Get-ScoreLabel ([int]$Score) {
    if ($Score -lt 50) { return 'Critical — Immediate Attention Needed' }
    if ($Score -lt 65) { return 'Poor — Significant Improvements Required' }
    if ($Score -lt 80) { return 'Fair — Improvements Needed' }
    return 'Good'
}

function Get-SafeCount ([object]$Value) {
    # The Keeper report occasionally returns -1 for counts; treat as 0.
    $n = [int]$Value
    return [Math]::Max($n, 0)
}

function Get-BrandConfig {
    <#
      Resolves per-domain branding (header gradient, button color, logo, org name,
      and admin summary recipient) by matching an email domain against .env variables.

      .env key pattern:  {DOMAIN_KEY}_{SETTING}
        DOMAIN_KEY = domain with dots replaced by underscores, uppercased
          yourdomain.com  → YOURDOMAIN_COM
          secondary.com   → SECONDARY_COM

      Supported settings (all optional; fall back to DEFAULT_* then built-in defaults):
        YOURDOMAIN_COM_HEADER_FROM   Hex color — gradient start          (default #1e293b)
        YOURDOMAIN_COM_HEADER_TO     Hex color — gradient end            (default #334155)
        YOURDOMAIN_COM_BUTTON        Hex color — CTA / accent            (default #3b82f6)
        YOURDOMAIN_COM_LOGO          Logo path relative to script root   (e.g. img/yourdomain-logo.png)
        YOURDOMAIN_COM_ORG_NAME      Display name in header & footer
        YOURDOMAIN_COM_FROM_ADDRESS  Mailbox used as the email sender    (needs Mail.Send in Azure)
        YOURDOMAIN_COM_SUPPORT_EMAIL Contact address shown in user email footers
        YOURDOMAIN_COM_ADMIN_EMAIL   Where the domain's summary report is sent
    #>
    param(
        [string]$Email,
        # Fallbacks used when no domain-specific key is configured.
        # Pass the resolved script-level parameters here.
        [string]$FallbackFromAddress  = '',
        [string]$FallbackAdminEmail   = ''
    )

    $domain    = if ($Email -match '@(.+)$') { $Matches[1].ToLower() } else { '' }
    $domainKey = ($domain -replace '\.', '_').ToUpper()

    function Resolve-BrandVar ([string]$Setting) {
        $v = [System.Environment]::GetEnvironmentVariable("${domainKey}_${Setting}", 'Process')
        if ($v) { return $v }
        return [System.Environment]::GetEnvironmentVariable("DEFAULT_${Setting}", 'Process')
    }

    $headerFrom     = Resolve-BrandVar 'HEADER_FROM'
    $headerTo       = Resolve-BrandVar 'HEADER_TO'
    $button         = Resolve-BrandVar 'BUTTON'
    $logoFile       = Resolve-BrandVar 'LOGO'
    $orgName        = Resolve-BrandVar 'ORG_NAME'
    $fromAddress    = Resolve-BrandVar 'FROM_ADDRESS'
    $supportEmail   = Resolve-BrandVar 'SUPPORT_EMAIL'
    $adminEmail     = Resolve-BrandVar 'ADMIN_EMAIL'
    $tableHeaderBg  = Resolve-BrandVar 'TABLE_HEADER_BG'

    if (-not $headerFrom)    { $headerFrom    = '#0f2d6b' }
    if (-not $headerTo)      { $headerTo      = '#1d4ed8' }
    if (-not $button)        { $button        = '#1d4ed8' }
    if (-not $orgName)       { $orgName       = 'Your Organization' }
    if (-not $fromAddress)   { $fromAddress   = $FallbackFromAddress }
    if (-not $adminEmail)    { $adminEmail    = $FallbackAdminEmail }
    if (-not $supportEmail)  { $supportEmail  = if ($adminEmail) { $adminEmail } else { $fromAddress } }
    # Table header defaults to the gradient start color so it feels on-brand without extra config
    if (-not $tableHeaderBg) { $tableHeaderBg = $headerFrom }

    # Convert logo to inline base64 so the image is self-contained in every email
    # and works in both Outlook/browser without needing external image hosting.
    # Outlook ignores CSS max-width/max-height on <img>, so we read the actual pixel
    # dimensions and write explicit width/height HTML attributes that Outlook always honors.
    $logoHtml = ''
    if ($logoFile) {
        $logoPath = Join-Path $PSScriptRoot $logoFile
        if (Test-Path $logoPath) {
            $ext  = [System.IO.Path]::GetExtension($logoPath).TrimStart('.').ToLower()
            $mime = switch ($ext) {
                'png'  { 'image/png' }
                'jpg'  { 'image/jpeg' }
                'jpeg' { 'image/jpeg' }
                'gif'  { 'image/gif' }
                'svg'  { 'image/svg+xml' }
                default { 'image/png' }
            }
            $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($logoPath))

            # Determine display dimensions — constrain to 200 x 48 preserving aspect ratio.
            # Explicit width/height attributes are the only reliable way to size images in Outlook.
            $dispW = 160   # safe fallback if we can't read dimensions
            $dispH = 40
            try {
                Add-Type -AssemblyName System.Drawing -ErrorAction Stop
                $img   = [System.Drawing.Image]::FromFile($logoPath)
                $natW  = $img.Width
                $natH  = $img.Height
                $img.Dispose()
                $maxW  = 200; $maxH = 48
                $scale = [Math]::Min($maxW / $natW, $maxH / $natH)
                if ($scale -gt 1) { $scale = 1.0 }   # never upscale
                $dispW = [int]($natW * $scale)
                $dispH = [int]($natH * $scale)
            }
            catch {
                Write-Warning "[BRAND] Could not read logo dimensions, using defaults ($dispW x $dispH)."
            }

            $logoHtml = "<img src=`"data:$mime;base64,$b64`" alt=`"$orgName`" width=`"$dispW`" height=`"$dispH`" style=`"width:${dispW}px;height:${dispH}px;display:block;margin:0 auto 14px`">"
        }
        else {
            Write-Warning "[BRAND] Logo file not found (skipping): $logoPath"
        }
    }

    return @{
        Domain         = $domain
        HeaderGradient = "linear-gradient(135deg,$headerFrom 0%,$headerTo 100%)"
        HeaderBg       = $headerFrom   # solid fallback / VML gradient start color
        HeaderTo       = $headerTo     # VML gradient end color
        ButtonColor    = $button
        LogoHtml       = $logoHtml
        OrgName        = $orgName
        FromAddress    = $fromAddress
        SupportEmail   = $supportEmail
        AdminEmail     = $adminEmail
        TableHeaderBg  = $tableHeaderBg
    }
}

function Get-UserPhoto {
    <#
      Fetches a user's M365 profile photo via Graph API and returns it as an
      inline base64 data URI (data:image/jpeg;base64,...).
      Returns an empty string if the user has no photo, the permission is not
      granted, or no Graph token is available (e.g. in preview mode).

      Requires the Azure AD App Registration to have one of these app permissions
      granted and admin-consented:
        - ProfilePhoto.Read.All   (preferred — least-privilege)
        - User.Read.All

      Results are cached in $script:PhotoCache for the lifetime of the script run
      so each mailbox is fetched at most once regardless of how many emails
      reference the same top-performer.
    #>
    param([string]$Email)

    if (-not $script:GraphToken) { return '' }

    if ($script:PhotoCache.ContainsKey($Email)) { return $script:PhotoCache[$Email] }

    $uri     = "https://graph.microsoft.com/v1.0/users/$Email/photo/`$value"
    $headers = @{ Authorization = "Bearer $script:GraphToken" }

    try {
        $response = Invoke-WebRequest -Method Get -Uri $uri -Headers $headers `
                        -UseBasicParsing -ErrorAction Stop
        $b64    = [Convert]::ToBase64String($response.Content)
        $result = "data:image/jpeg;base64,$b64"
    }
    catch {
        $result = ''
    }

    $script:PhotoCache[$Email] = $result
    return $result
}

function Import-DotEnv {
    <#
      Reads a .env file and loads each KEY=VALUE pair into the current
      process environment so scripts can reference $env:KEY.
      Lines starting with # and blank lines are ignored.
      Values may optionally be wrapped in single or double quotes.
    #>
    param([string]$Path = (Join-Path $PSScriptRoot '.env'))

    if (-not (Test-Path $Path)) {
        Write-Host "[ENV] No .env file found - using explicit parameters and defaults."
        return
    }

    $lineNum = 0
    foreach ($line in (Get-Content $Path)) {
        $lineNum++
        if ($line -match '^\s*$' -or $line -match '^\s*#') { continue }
        if ($line -notmatch '=') {
            Write-Warning "[ENV] Skipping line $lineNum (no '=' separator): $line"
            continue
        }
        $key, $val = $line -split '=', 2
        $key = $key.Trim()
        $val = $val.Trim().Trim('"').Trim("'")
        if ($key) { [System.Environment]::SetEnvironmentVariable($key, $val, 'Process') }
    }
    Write-Host "[ENV] Loaded .env from: $Path"
}

# ---------------------------------------------------------------------------
#  Individual staff email body
# ---------------------------------------------------------------------------

function New-UserEmailBody {
    param(
        [PSCustomObject]$User,
        [hashtable]$Brand = @{ HeaderGradient = 'linear-gradient(135deg,#1e293b 0%,#334155 100%)'; HeaderBg = '#1e293b'; HeaderTo = '#334155'; ButtonColor = '#3b82f6'; LogoHtml = ''; OrgName = 'Your Organization' },
        # All users in this domain — used to build the Top Performers showcase.
        # Pass an empty array to suppress the section.
        [PSCustomObject[]]$DomainUsers = @()
    )

    $firstName   = ($User.name -split ' ')[0]
    $score       = [int]$User.securityScore
    $scoreColor  = Get-ScoreColor $score
    $scoreLabel  = Get-ScoreLabel $score
    $barWidth    = $score   # percentage

    $weak   = Get-SafeCount $User.weak
    $fair   = Get-SafeCount $User.fair
    $medium = Get-SafeCount $User.medium
    $strong = Get-SafeCount $User.strong
    $reused = Get-SafeCount $User.reused
    $total  = $weak + $fair + $medium + $strong

    # Compose contextual blocks — table-based for Outlook compatibility.
    # Spacer rows (height attr on <td>) give reliable gap between blocks in all Outlook versions.
    $reusedBlock = ''
    if ($reused -gt 0) {
        $reusedBlock = @"
<table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0"><tr><td bgcolor="#ffffff" style="background-color:#ffffff;padding:0 0 14px 0">
  <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#fff1f2" style="background-color:#fff1f2;border-left:4px solid #be123c;border-radius:9px">
  <tr><td style="padding:14px 16px;border-radius:9px">
    <p style="color:#be123c;margin:0 0 6px;padding:0;font-size:15px;font-weight:700;font-family:'Segoe UI',Arial,sans-serif">&#9888; Reused Passwords Detected: $reused</p>
    <p style="color:#3f0d1f;font-size:14px;margin:0;padding:0;line-height:1.6;font-family:'Segoe UI',Arial,sans-serif">You currently have <strong>$reused reused password(s)</strong> across multiple sites. Reusing passwords is one of the most common ways accounts get compromised &mdash; when a single site suffers a data breach, attackers immediately try that same password everywhere else. Each account should have its own unique, randomly generated password. Keeper makes this easy with its built-in password generator.</p>
  </td></tr>
  </table>
</td></tr></table>
"@
    }

    $weakFairBlock = ''
    if (($weak + $fair) -gt 0) {
        $weakFairBlock = @"
<table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0"><tr><td bgcolor="#ffffff" style="background-color:#ffffff;padding:0 0 14px 0">
  <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#fff1f2" style="background-color:#fff1f2;border-left:4px solid #be123c;border-radius:9px">
  <tr><td style="padding:14px 16px;border-radius:9px">
    <p style="color:#be123c;margin:0 0 6px;padding:0;font-size:15px;font-weight:700;font-family:'Segoe UI',Arial,sans-serif">&#128274; Weak or Fair Passwords: $($weak + $fair)</p>
    <p style="color:#3f0d1f;font-size:14px;margin:0;padding:0;line-height:1.6;font-family:'Segoe UI',Arial,sans-serif">Weak and fair passwords can be cracked in seconds by modern brute-force tools. We recommend using Keeper&rsquo;s built-in password generator to replace these with strong, random passwords of at least 16 characters. Your Keeper vault remembers them for you &mdash; you only need to remember one master password.</p>
  </td></tr>
  </table>
</td></tr></table>
"@
    }

    $praiseBlock = ''
    if ($strong -gt 0) {
        $praiseBlock = @"
<table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0"><tr><td bgcolor="#ffffff" style="background-color:#ffffff;padding:0 0 14px 0">
  <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f0fdf4" style="background-color:#f0fdf4;border-left:4px solid #16a34a;border-radius:9px">
  <tr><td style="padding:14px 16px;border-radius:9px">
    <p style="color:#166534;margin:0 0 6px;padding:0;font-size:15px;font-weight:700;font-family:'Segoe UI',Arial,sans-serif">&#127881; Great Work on Your Strong Passwords!</p>
    <p style="color:#14532d;font-size:14px;margin:0;padding:0;line-height:1.6;font-family:'Segoe UI',Arial,sans-serif">You have <strong>$strong strong password(s)</strong> in your vault &mdash; keep it up! Strong passwords are the foundation of good security hygiene. $(if ($strong -eq $total -and $total -gt 0) { "Your entire vault is made up of strong passwords. You&rsquo;re almost there &mdash; focus on reducing any reused entries to reach a perfect score." })</p>
  </td></tr>
  </table>
</td></tr></table>
"@
    }

    $emptyVaultBlock = ''
    if ($total -eq 0) {
        $emptyVaultBlock = @"
<table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0"><tr><td bgcolor="#ffffff" style="background-color:#ffffff;padding:0 0 14px 0">
  <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#fff1f2" style="background-color:#fff1f2;border-left:4px solid #be123c;border-radius:9px">
  <tr><td style="padding:14px 16px;border-radius:9px">
    <p style="color:#be123c;margin:0 0 6px;padding:0;font-size:15px;font-weight:700;font-family:'Segoe UI',Arial,sans-serif">&#128274; Your Keeper Vault Appears Empty</p>
    <p style="color:#3f0d1f;font-size:14px;margin:0;padding:0;line-height:1.6;font-family:'Segoe UI',Arial,sans-serif">It looks like you haven&rsquo;t added any passwords to your Keeper vault yet. Your security score is low because Keeper has no data to evaluate. Please log in to Keeper and begin adding your work and personal-work accounts. This protects you <em>and</em> your organization from credential-based attacks.</p>
  </td></tr>
  </table>
</td></tr></table>
"@
    }

    $scoreIntro = switch ($true) {
        ($score -lt 50) { "Your score is <strong style='color:$scoreColor'>$score / 100</strong> which indicates your vault needs urgent attention." }
        ($score -lt 65) { "Your score is <strong style='color:$scoreColor'>$score / 100</strong> &mdash; there are several things you can do right now to improve it." }
        default         { "Your score is <strong style='color:$scoreColor'>$score / 100</strong> &mdash; you&rsquo;re making progress, but a few more improvements will get you over the line." }
    }

    # ---------------------------------------------------------------------------
    #  Top Performers showcase
    #  Only shown when at least one person in the domain has a score >= 80.
    #  Shows up to 4 highest-scoring colleagues to motivate improvement.
    # ---------------------------------------------------------------------------
    $topPerformersBlock = ''

    if ($DomainUsers.Count -gt 0) {
        $topScorers = @($DomainUsers |
            Where-Object  { [int]$_.securityScore -ge 80 } |
            Sort-Object   { [int]$_.securityScore } -Descending |
            Select-Object -First 4)

        if ($topScorers.Count -gt 0) {

            # Avatar color palette — assigned consistently per person via name hash
            $avatarPalette = @('#2563eb','#7c3aed','#db2777','#059669','#d97706','#0891b2','#dc2626','#0d9488')

            $cards = foreach ($p in $topScorers) {
                $pScore    = [int]$p.securityScore
                $pFirst    = ($p.name -split '\s+')[0]
                $initials  = (($p.name -split '\s+') | ForEach-Object { if ($_.Length -gt 0) { $_[0].ToString().ToUpper() } }) -join ''
                $initials  = $initials.Substring(0, [Math]::Min(2, $initials.Length))

                $hash = 0
                foreach ($ch in $p.name.ToCharArray()) { $hash = ($hash * 31 + [int][char]$ch) % $avatarPalette.Count }
                $avatarBg = $avatarPalette[$hash]

                $photoUri  = Get-UserPhoto -Email $p.email
                $photoCell = if ($photoUri) {
                    "<img src=`"$photoUri`" alt=`"$pFirst`" width=`"56`" height=`"56`" style=`"width:56px;height:56px;border-radius:50%;display:block;margin:0 auto`">"
                } else {
                    # Initials avatar — square in Outlook, rounded in modern clients
                    "<table role=`"presentation`" border=`"0`" cellspacing=`"0`" cellpadding=`"0`" align=`"center`" style=`"margin:0 auto`"><tr><td width=`"56`" height=`"56`" bgcolor=`"$avatarBg`" align=`"center`" valign=`"middle`" style=`"background-color:$avatarBg;border-radius:50%;text-align:center;color:#ffffff;font-size:20px;font-weight:800;font-family:'Segoe UI',Arial,sans-serif`">$initials</td></tr></table>"
                }
                $pBarFill   = [Math]::Max(0, [Math]::Min(100, $pScore))
                $pBarEmpty  = 100 - $pBarFill

@"
          <td width="24%" valign="top" style="padding:0 4px">
            <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f0fdf4" style="background-color:#f0fdf4;border:1px solid #bbf7d0;border-radius:10px">
            <tr><td align="center" style="padding:14px 8px 12px;text-align:center;border-radius:10px">
              $photoCell
              <p style="margin:6px 0 2px;padding:0;font-size:12px;font-weight:700;color:#1e293b;font-family:'Segoe UI',Arial,sans-serif">$pFirst</p>
              <p style="margin:0 0 6px;padding:0;font-size:20px;font-weight:800;color:#16a34a;line-height:1.1;font-family:'Segoe UI',Arial,sans-serif">$pScore<span style="font-size:10px;color:#94a3b8;font-weight:400">/100</span></p>
              <table role="presentation" width="80%" border="0" cellspacing="0" cellpadding="0" align="center" bgcolor="#d1fae5" style="background-color:#d1fae5;margin:0 auto">
              <tr>
                <td width="${pBarFill}%" height="4" bgcolor="#16a34a" style="background-color:#16a34a;font-size:0;line-height:0">&nbsp;</td>
                <td width="${pBarEmpty}%" height="4" bgcolor="#d1fae5" style="background-color:#d1fae5;font-size:0;line-height:0">&nbsp;</td>
              </tr>
              </table>
            </td></tr>
            </table>
          </td>
"@
            }

            # Pad to 4 columns so the table stays balanced
            $padCells = ('<td style="width:25%"></td>' * (4 - $topScorers.Count))
            $cardRows = ($cards -join '') + $padCells

            $topPerformersBlock = @"
<table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" style="border-top:2px solid #e2e8f0;margin-top:8px">
<tr><td style="padding-top:22px">
  <p style="margin:0 0 14px;padding:0;font-size:13px;font-weight:700;text-transform:uppercase;letter-spacing:.07em;color:#475569;font-family:'Segoe UI',Arial,sans-serif">&#127942; Top Performers &mdash; $($Brand.OrgName)</p>
  <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0"><tr>$cardRows</tr></table>
  <p style="font-size:12px;color:#64748b;text-align:center;margin:12px 0 0;padding:0;line-height:1.6;font-family:'Segoe UI',Arial,sans-serif">These team members are leading by example with a score of 80 or above.<br>A little effort goes a long way &mdash; you could be featured here next week!</p>
</td></tr>
</table>
"@
        }
    }

    return @"
<!DOCTYPE html>
<html lang="en">
<head>
  <meta http-equiv="Content-Type" content="text/html; charset=utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>Password Security Report</title>
</head>
<body style="margin:0;padding:0;background-color:#f1f5f9;font-family:'Segoe UI',Arial,sans-serif" bgcolor="#f1f5f9">

<!-- Outer wrapper forces centering in all Outlook versions -->
<table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f1f5f9" style="background-color:#f1f5f9">
<tr><td align="center" style="padding:28px 10px">

  <!-- Main 620 px email shell -->
  <table role="presentation" width="620" border="0" cellspacing="0" cellpadding="0" bgcolor="#ffffff" style="max-width:620px;background-color:#ffffff;border-radius:14px;overflow:hidden">

    <!-- ═══ HEADER ═══ -->
    <tr><td bgcolor="$($Brand.HeaderBg)" align="center" style="background-color:$($Brand.HeaderBg);background:$($Brand.HeaderGradient);padding:36px 40px 28px;text-align:center;border-radius:14px 14px 0 0">
      $($Brand.LogoHtml)
      <p style="color:#ffffff;margin:0 0 8px;padding:0;font-size:21px;font-weight:700;letter-spacing:.01em;font-family:'Segoe UI',Arial,sans-serif">&#128274; Weekly Password Security Report</p>
      <p style="color:#ffffff;margin:0;padding:0;font-size:13px;font-family:'Segoe UI',Arial,sans-serif">$($Brand.OrgName) &mdash; Keeper Security Audit &mdash; Week of $(Get-Date -Format 'MMMM d, yyyy')</p>
    </td></tr>

    <!-- ═══ BODY ═══ -->
    <tr><td style="padding:32px 40px">

      <p style="font-size:16px;color:#1e293b;margin:0 0 20px;line-height:1.5;font-family:'Segoe UI',Arial,sans-serif">Hi <strong>$firstName</strong>,</p>
      <p style="font-size:16px;color:#1e293b;margin:0 0 20px;line-height:1.5;font-family:'Segoe UI',Arial,sans-serif">
        As part of our ongoing commitment to keeping $($Brand.OrgName) secure, we run a weekly review of password
        health across our Keeper vaults. $scoreIntro
      </p>

      <!-- Score Card -->
      <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f8fafc" style="background-color:#f8fafc;border-radius:12px;margin-bottom:24px">
      <tr><td align="center" style="padding:22px 24px;text-align:center;border-radius:12px">
        <p style="font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:.09em;color:#64748b;margin:0 0 8px;padding:0;font-family:'Segoe UI',Arial,sans-serif">Your Security Score</p>
        <p style="font-size:58px;font-weight:800;line-height:1;color:$scoreColor;margin:0;padding:0;font-family:'Segoe UI',Arial,sans-serif">$score<span style="font-size:20px;font-weight:400;color:#94a3b8">/100</span></p>
        <!-- Score progress bar -->
        <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#e2e8f0" style="background-color:#e2e8f0;margin:14px 0 8px">
        <tr>
          <td width="$($barWidth)%" height="10" bgcolor="$scoreColor" style="background-color:$scoreColor;font-size:0;line-height:0">&nbsp;</td>
          <td width="$($([Math]::Max(0, 100 - $barWidth)))%" height="10" bgcolor="#e2e8f0" style="background-color:#e2e8f0;font-size:0;line-height:0">&nbsp;</td>
        </tr>
        </table>
        <p style="font-size:14px;font-weight:600;color:$scoreColor;margin:0;padding:0;font-family:'Segoe UI',Arial,sans-serif">$scoreLabel</p>
      </td></tr>
      </table>

      <!-- Password Strength Breakdown -->
      <p style="font-size:13px;font-weight:700;text-transform:uppercase;letter-spacing:.07em;color:#475569;margin:0 0 10px;padding:0;font-family:'Segoe UI',Arial,sans-serif">Password Strength Breakdown &mdash; $total passwords in your vault</p>
      <!-- Row 1: Weak + Fair -->
      <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#ffffff" style="background-color:#ffffff">
        <tr>
          <td width="49%" valign="top" bgcolor="#ffffff" style="background-color:#ffffff">
            <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#fef2f2" style="background-color:#fef2f2;border-left:4px solid #dc2626;border-radius:8px">
            <tr><td style="padding:12px 14px;border-radius:8px">
              <p style="margin:0 0 3px;padding:0;font-size:10px;font-weight:700;text-transform:uppercase;letter-spacing:.07em;color:#dc2626;font-family:'Segoe UI',Arial,sans-serif">Weak</p>
              <p style="margin:0 0 2px;padding:0;font-size:28px;font-weight:800;color:#1e293b;line-height:1.1;font-family:'Segoe UI',Arial,sans-serif">$weak</p>
              <p style="margin:0;padding:0;font-size:11px;color:#64748b;font-family:'Segoe UI',Arial,sans-serif">Easily cracked</p>
            </td></tr>
            </table>
          </td>
          <td width="2%" bgcolor="#ffffff" style="background-color:#ffffff;font-size:0;line-height:0">&nbsp;</td>
          <td width="49%" valign="top" bgcolor="#ffffff" style="background-color:#ffffff">
            <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#fff7ed" style="background-color:#fff7ed;border-left:4px solid #ea580c;border-radius:8px">
            <tr><td style="padding:12px 14px;border-radius:8px">
              <p style="margin:0 0 3px;padding:0;font-size:10px;font-weight:700;text-transform:uppercase;letter-spacing:.07em;color:#ea580c;font-family:'Segoe UI',Arial,sans-serif">Fair</p>
              <p style="margin:0 0 2px;padding:0;font-size:28px;font-weight:800;color:#1e293b;line-height:1.1;font-family:'Segoe UI',Arial,sans-serif">$fair</p>
              <p style="margin:0;padding:0;font-size:11px;color:#64748b;font-family:'Segoe UI',Arial,sans-serif">Below standard</p>
            </td></tr>
            </table>
          </td>
        </tr>
        <!-- Spacer between rows -->
        <tr><td colspan="3" bgcolor="#ffffff" style="background-color:#ffffff;font-size:0;line-height:0" height="10">&nbsp;</td></tr>
        <tr>
          <td width="49%" valign="top" bgcolor="#ffffff" style="background-color:#ffffff">
            <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#fefce8" style="background-color:#fefce8;border-left:4px solid #d97706;border-radius:8px">
            <tr><td style="padding:12px 14px;border-radius:8px">
              <p style="margin:0 0 3px;padding:0;font-size:10px;font-weight:700;text-transform:uppercase;letter-spacing:.07em;color:#d97706;font-family:'Segoe UI',Arial,sans-serif">Medium</p>
              <p style="margin:0 0 2px;padding:0;font-size:28px;font-weight:800;color:#1e293b;line-height:1.1;font-family:'Segoe UI',Arial,sans-serif">$medium</p>
              <p style="margin:0;padding:0;font-size:11px;color:#64748b;font-family:'Segoe UI',Arial,sans-serif">Getting there</p>
            </td></tr>
            </table>
          </td>
          <td width="2%" bgcolor="#ffffff" style="background-color:#ffffff;font-size:0;line-height:0">&nbsp;</td>
          <td width="49%" valign="top" bgcolor="#ffffff" style="background-color:#ffffff">
            <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f0fdf4" style="background-color:#f0fdf4;border-left:4px solid #16a34a;border-radius:8px">
            <tr><td style="padding:12px 14px;border-radius:8px">
              <p style="margin:0 0 3px;padding:0;font-size:10px;font-weight:700;text-transform:uppercase;letter-spacing:.07em;color:#16a34a;font-family:'Segoe UI',Arial,sans-serif">Strong</p>
              <p style="margin:0 0 2px;padding:0;font-size:28px;font-weight:800;color:#1e293b;line-height:1.1;font-family:'Segoe UI',Arial,sans-serif">$strong</p>
              <p style="margin:0;padding:0;font-size:11px;color:#64748b;font-family:'Segoe UI',Arial,sans-serif">Great work!</p>
            </td></tr>
            </table>
          </td>
        </tr>
      </table>

      <!-- Spacer above alert blocks -->
      <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0"><tr><td bgcolor="#ffffff" style="background-color:#ffffff;font-size:0;line-height:0" height="16">&nbsp;</td></tr></table>

      $emptyVaultBlock
      $reusedBlock
      $weakFairBlock
      $praiseBlock

      <!-- Tips -->
      <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#eff6ff" style="background-color:#eff6ff;border-radius:9px;margin-bottom:26px">
      <tr><td style="padding:18px 20px;border-radius:9px">
        <h3 style="color:#1d4ed8;margin:0 0 10px;font-size:15px;font-weight:700;font-family:'Segoe UI',Arial,sans-serif">&#128161; Quick Tips to Boost Your Score</h3>
        <ul style="margin:0;padding-left:20px;color:#1e3a5f;font-size:14px;line-height:1.9;font-family:'Segoe UI',Arial,sans-serif">
          <li>Use Keeper&rsquo;s built-in <strong>Password Generator</strong> to create strong, unique passwords instantly.</li>
          <li>Replace any <strong>reused passwords</strong> first &mdash; they pose the highest risk.</li>
          <li>Aim for passwords that are at least <strong>16 characters</strong> with mixed case, numbers, and symbols.</li>
          <li>Store <em>all</em> your work credentials in Keeper so your entire vault is protected and auditable.</li>
          <li>Target a score of <strong>80 or above</strong> &mdash; once you hit that mark, these weekly reminders stop.</li>
        </ul>
      </td></tr>
      </table>

      <!-- CTA Button -->
      <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" style="margin:26px 0 6px">
      <tr><td align="center">
        <table role="presentation" border="0" cellspacing="0" cellpadding="0">
        <tr><td bgcolor="$($Brand.ButtonColor)" align="center" style="background-color:$($Brand.ButtonColor);border-radius:8px;padding:13px 36px">
          <a href="https://keepersecurity.com/vault" style="color:#ffffff;font-family:'Segoe UI',Arial,sans-serif;font-size:15px;font-weight:700;letter-spacing:.01em;text-decoration:none">Open My Keeper Vault &rarr;</a>
        </td></tr>
        </table>
      </td></tr>
      </table>

      $topPerformersBlock

    </td></tr>

    <!-- ═══ FOOTER ═══ -->
    <tr><td bgcolor="#f8fafc" style="background-color:#f8fafc;padding:22px 40px;text-align:center;border-top:1px solid #e2e8f0;border-radius:0 0 14px 14px">
      <p style="color:#94a3b8;font-size:12px;margin:4px 0;line-height:1.6;font-family:'Segoe UI',Arial,sans-serif">This report was generated automatically by the $($Brand.OrgName) IT Security team.</p>
      <p style="color:#94a3b8;font-size:12px;margin:4px 0;line-height:1.6;font-family:'Segoe UI',Arial,sans-serif">Questions? Contact us at <a href="mailto:$($Brand.SupportEmail)" style="color:#64748b;text-decoration:none">$($Brand.SupportEmail)</a></p>
      <p style="margin-top:10px;font-size:11px;color:#cbd5e1;font-family:'Segoe UI',Arial,sans-serif">
        You are receiving this email because your Keeper Security Score is below $ScoreThreshold.<br>
        Once your score reaches $ScoreThreshold, these weekly reminders will stop automatically.
      </p>
    </td></tr>

  </table><!-- /main 620px shell -->

</td></tr>
</table><!-- /outer wrapper -->

</body>
</html>
"@
}

# ---------------------------------------------------------------------------
#  Admin summary email body
# ---------------------------------------------------------------------------

function New-AdminEmailBody {
    param(
        [PSCustomObject[]]$AllUsers,
        [hashtable]$Brand = @{ HeaderGradient = 'linear-gradient(135deg,#1e293b 0%,#334155 100%)'; HeaderBg = '#1e293b'; HeaderTo = '#334155'; ButtonColor = '#3b82f6'; LogoHtml = ''; OrgName = 'Your Organization'; TableHeaderBg = '#334155' }
    )

    $runDate      = Get-Date -Format 'MMMM d, yyyy'
    $totalUsers   = @($AllUsers).Count
    $belowThresh  = @($AllUsers | Where-Object { [int]$_.securityScore -lt $ScoreThreshold }).Count
    $avgScore     = [Math]::Round(($AllUsers | Measure-Object -Property securityScore -Average).Average, 1)
    $criticalCount= @($AllUsers | Where-Object { [int]$_.securityScore -lt 50 }).Count

    # Sort worst first
    $sorted = @($AllUsers | Sort-Object { [int]$_.securityScore })

    $rows = foreach ($u in $sorted) {
        $score  = [int]$u.securityScore
        $color  = Get-ScoreColor $score
        $weak   = Get-SafeCount $u.weak
        $fair   = Get-SafeCount $u.fair
        $medium = Get-SafeCount $u.medium
        $strong = Get-SafeCount $u.strong
        $reused = Get-SafeCount $u.reused
        $total  = $weak + $fair + $medium + $strong

        $rowBg = if ($score -lt 50) { '#fff1f2' } elseif ($score -lt 65) { '#fff7ed' } elseif ($score -lt 80) { '#fefce8' } else { '#f0fdf4' }

        @"
        <tr style="background:$rowBg">
          <td style="padding:10px 14px;font-weight:600;color:#1e293b">$($u.name)</td>
          <td style="padding:10px 14px;color:#475569;font-size:13px">$($u.email)</td>
          <td style="padding:10px 14px;text-align:center;font-weight:800;font-size:16px;color:$color">$score</td>
          <td style="padding:10px 14px;text-align:center;color:#dc2626;font-weight:$(if($weak -gt 0){'700'}else{'400'})">$weak</td>
          <td style="padding:10px 14px;text-align:center;color:#ea580c;font-weight:$(if($fair -gt 0){'700'}else{'400'})">$fair</td>
          <td style="padding:10px 14px;text-align:center;color:#d97706">$medium</td>
          <td style="padding:10px 14px;text-align:center;color:#16a34a;font-weight:600">$strong</td>
          <td style="padding:10px 14px;text-align:center;color:#be123c;font-weight:$(if($reused -gt 0){'700'}else{'400'})">$reused</td>
          <td style="padding:10px 14px;text-align:center;color:#475569">$total</td>
        </tr>
"@
    }

    $tableRows = $rows -join ''

    return @"
<!DOCTYPE html>
<html lang="en">
<head>
  <meta http-equiv="Content-Type" content="text/html; charset=utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>Keeper Security Audit - Admin Summary</title>
</head>
<body style="margin:0;padding:0;background-color:#f1f5f9;font-family:'Segoe UI',Arial,sans-serif" bgcolor="#f1f5f9">

<!-- Outer wrapper forces centering in all Outlook versions -->
<table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f1f5f9" style="background-color:#f1f5f9">
<tr><td align="center" style="padding:28px 10px">

  <!-- Main 900 px email shell -->
  <table role="presentation" width="900" border="0" cellspacing="0" cellpadding="0" bgcolor="#ffffff" style="max-width:900px;background-color:#ffffff;border-radius:14px;overflow:hidden">

    <!-- ═══ HEADER ═══ -->
    <tr><td bgcolor="$($Brand.HeaderBg)" align="center" style="background-color:$($Brand.HeaderBg);background:$($Brand.HeaderGradient);padding:36px 40px 28px;text-align:center;border-radius:14px 14px 0 0">
      $($Brand.LogoHtml)
      <p style="color:#ffffff;margin:0 0 8px;padding:0;font-size:22px;font-weight:700;font-family:'Segoe UI',Arial,sans-serif">&#128274; Keeper Security Audit - Organization Summary</p>
      <p style="color:#ffffff;margin:0;padding:0;font-size:13px;font-family:'Segoe UI',Arial,sans-serif">$($Brand.OrgName) &mdash; Weekly Report &mdash; $runDate</p>
    </td></tr>

    <!-- ═══ BODY ═══ -->
    <tr><td style="padding:32px 40px">

      <!-- Summary Stats (4 equal-width stat cells — each in its own bordered table for Outlook) -->
      <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" style="margin-bottom:32px">
      <tr>
        <td width="23%" valign="top">
          <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f8fafc" style="background-color:#f8fafc;border-radius:10px">
          <tr><td align="center" style="padding:20px 16px;text-align:center">
            <p style="margin:0 0 4px;padding:0;font-size:36px;font-weight:800;line-height:1;color:$($Brand.ButtonColor);font-family:'Segoe UI',Arial,sans-serif">$totalUsers</p>
            <p style="margin:0;padding:0;font-size:12px;color:#64748b;font-weight:600;text-transform:uppercase;letter-spacing:.06em;font-family:'Segoe UI',Arial,sans-serif">Total Users</p>
          </td></tr>
          </table>
        </td>
        <td width="2%" bgcolor="#ffffff" style="background-color:#ffffff;font-size:0;line-height:0">&nbsp;</td>
        <td width="23%" valign="top">
          <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f8fafc" style="background-color:#f8fafc;border-radius:10px">
          <tr><td align="center" style="padding:20px 16px;text-align:center">
            <p style="margin:0 0 4px;padding:0;font-size:36px;font-weight:800;line-height:1;color:#dc2626;font-family:'Segoe UI',Arial,sans-serif">$belowThresh</p>
            <p style="margin:0;padding:0;font-size:12px;color:#64748b;font-weight:600;text-transform:uppercase;letter-spacing:.06em;font-family:'Segoe UI',Arial,sans-serif">Below Score $ScoreThreshold</p>
          </td></tr>
          </table>
        </td>
        <td width="2%" bgcolor="#ffffff" style="background-color:#ffffff;font-size:0;line-height:0">&nbsp;</td>
        <td width="23%" valign="top">
          <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f8fafc" style="background-color:#f8fafc;border-radius:10px">
          <tr><td align="center" style="padding:20px 16px;text-align:center">
            <p style="margin:0 0 4px;padding:0;font-size:36px;font-weight:800;line-height:1;color:#d97706;font-family:'Segoe UI',Arial,sans-serif">$avgScore</p>
            <p style="margin:0;padding:0;font-size:12px;color:#64748b;font-weight:600;text-transform:uppercase;letter-spacing:.06em;font-family:'Segoe UI',Arial,sans-serif">Avg Security Score</p>
          </td></tr>
          </table>
        </td>
        <td width="2%" bgcolor="#ffffff" style="background-color:#ffffff;font-size:0;line-height:0">&nbsp;</td>
        <td width="23%" valign="top">
          <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" bgcolor="#f8fafc" style="background-color:#f8fafc;border-radius:10px">
          <tr><td align="center" style="padding:20px 16px;text-align:center">
            <p style="margin:0 0 4px;padding:0;font-size:36px;font-weight:800;line-height:1;color:#be123c;font-family:'Segoe UI',Arial,sans-serif">$criticalCount</p>
            <p style="margin:0;padding:0;font-size:12px;color:#64748b;font-weight:600;text-transform:uppercase;letter-spacing:.06em;font-family:'Segoe UI',Arial,sans-serif">Critical (Score &lt; 50)</p>
          </td></tr>
          </table>
        </td>
      </tr>
      </table>

      <div style="font-size:13px;font-weight:700;text-transform:uppercase;letter-spacing:.07em;color:#475569;margin:0 0 14px;font-family:'Segoe UI',Arial,sans-serif">All Users - Sorted by Security Score (Lowest First)</div>

      <!-- Data Table -->
      <table role="presentation" width="100%" border="0" cellspacing="0" cellpadding="0" style="border-collapse:collapse;font-size:14px">
        <thead>
          <tr>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:left;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Name</th>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:left;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Email</th>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:center;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Score</th>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:center;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Weak</th>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:center;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Fair</th>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:center;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Medium</th>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:center;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Strong</th>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:center;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Reused</th>
            <th bgcolor="$($Brand.TableHeaderBg)" style="background-color:$($Brand.TableHeaderBg);padding:11px 14px;color:#ffffff;font-weight:600;font-size:12px;text-align:center;text-transform:uppercase;letter-spacing:.05em;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">Total</th>
          </tr>
        </thead>
        <tbody>
          $tableRows
        </tbody>
      </table>

      <!-- Legend -->
      <table role="presentation" border="0" cellspacing="0" cellpadding="0" style="margin-top:20px">
      <tr>
        <td style="padding-right:18px;font-size:12px;color:#475569;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">
          <table role="presentation" border="0" cellspacing="0" cellpadding="0" style="display:inline-table"><tr>
            <td width="12" height="12" bgcolor="#fecdd3" style="background-color:#fecdd3;font-size:0;line-height:0">&nbsp;</td>
            <td style="padding-left:4px;font-size:12px;color:#475569;font-family:'Segoe UI',Arial,sans-serif"> Critical (&lt;50)</td>
          </tr></table>
        </td>
        <td style="padding-right:18px;font-size:12px;color:#475569;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">
          <table role="presentation" border="0" cellspacing="0" cellpadding="0" style="display:inline-table"><tr>
            <td width="12" height="12" bgcolor="#fed7aa" style="background-color:#fed7aa;font-size:0;line-height:0">&nbsp;</td>
            <td style="padding-left:4px;font-size:12px;color:#475569;font-family:'Segoe UI',Arial,sans-serif"> Poor (50-64)</td>
          </tr></table>
        </td>
        <td style="padding-right:18px;font-size:12px;color:#475569;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">
          <table role="presentation" border="0" cellspacing="0" cellpadding="0" style="display:inline-table"><tr>
            <td width="12" height="12" bgcolor="#fef08a" style="background-color:#fef08a;font-size:0;line-height:0">&nbsp;</td>
            <td style="padding-left:4px;font-size:12px;color:#475569;font-family:'Segoe UI',Arial,sans-serif"> Fair (65-79)</td>
          </tr></table>
        </td>
        <td style="font-size:12px;color:#475569;white-space:nowrap;font-family:'Segoe UI',Arial,sans-serif">
          <table role="presentation" border="0" cellspacing="0" cellpadding="0" style="display:inline-table"><tr>
            <td width="12" height="12" bgcolor="#bbf7d0" style="background-color:#bbf7d0;font-size:0;line-height:0">&nbsp;</td>
            <td style="padding-left:4px;font-size:12px;color:#475569;font-family:'Segoe UI',Arial,sans-serif"> Good (80+)</td>
          </tr></table>
        </td>
      </tr>
      </table>

    </td></tr>

    <!-- ═══ FOOTER ═══ -->
    <tr><td bgcolor="#f8fafc" style="background-color:#f8fafc;padding:22px 40px;text-align:center;border-top:1px solid #e2e8f0;border-radius:0 0 14px 14px">
      <p style="color:#94a3b8;font-size:12px;margin:4px 0;font-family:'Segoe UI',Arial,sans-serif">Generated automatically by your IT Security team &mdash; Keeper Security Audit Script.</p>
      <p style="color:#94a3b8;font-size:12px;margin:4px 0;font-family:'Segoe UI',Arial,sans-serif">Individual reminder emails were sent to <strong>$belowThresh</strong> user(s) with a score below $ScoreThreshold.</p>
    </td></tr>

  </table><!-- /main 900px shell -->

</td></tr>
</table><!-- /outer wrapper -->

</body>
</html>
"@
}

# ---------------------------------------------------------------------------
#  Microsoft Graph API — email sending layer
# ---------------------------------------------------------------------------

function Get-GraphAccessToken {
    <#
      Obtains a bearer token from Azure AD using the client-credentials flow.
      Requires an App Registration with Mail.Send *application* permission
      that has been admin-consented in your tenant.
    #>
    param(
        [string]$TenantId,
        [string]$ClientId,
        [Security.SecureString]$ClientSecret
    )

    # Decrypt the SecureString to a plain string in-memory only
    $bstr        = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ClientSecret)
    $plainSecret = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)

    $tokenUri = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $ClientId
        client_secret = $plainSecret
        scope         = 'https://graph.microsoft.com/.default'
    }

    try {
        $response = Invoke-RestMethod -Method Post -Uri $tokenUri `
                        -ContentType 'application/x-www-form-urlencoded' `
                        -Body $body
        return $response.access_token
    }
    catch {
        throw "Graph token request failed: $_"
    }
    finally {
        # Zero out the plain-text secret immediately
        $plainSecret = $null
    }
}

function ConvertTo-CidAttachments {
    <#
      Scans an HTML body for data: URIs in src attributes, replaces each with a
      cid: reference, and returns the modified HTML plus an array of inline
      attachment hashtables ready for the Graph API.

      Exchange Online strips data: URIs from HTML emails for security, so this
      conversion is required for logos and profile photos to render.
    #>
    param([string]$Html)

    $attachments = [System.Collections.ArrayList]::new()
    $extMap      = @{ 'image/png' = '.png'; 'image/jpeg' = '.jpg'; 'image/gif' = '.gif'; 'image/svg+xml' = '.svg' }
    $pattern     = 'src="data:(image/[^;]+);base64,([^"]+)"'

    # Find all data: URI matches, then replace from last to first so string
    # positions remain valid as we substitute shorter cid: references.
    $matches = [regex]::Matches($Html, $pattern)

    $result = $Html
    for ($i = $matches.Count - 1; $i -ge 0; $i--) {
        $m     = $matches[$i]
        $idx   = $i + 1
        $mime  = $m.Groups[1].Value
        $b64   = $m.Groups[2].Value
        $cid   = "inline-img-$idx-$([guid]::NewGuid().ToString('N').Substring(0,6))"
        $ext   = if ($extMap.ContainsKey($mime)) { $extMap[$mime] } else { '.png' }

        $null = $attachments.Add(@{
            '@odata.type' = '#microsoft.graph.fileAttachment'
            name          = "image-$idx$ext"
            contentType   = $mime
            contentBytes  = $b64
            contentId     = $cid
            isInline      = $true
        })

        $replacement = "src=`"cid:$cid`""
        $result = $result.Substring(0, $m.Index) + $replacement + $result.Substring($m.Index + $m.Length)
    }

    return @{
        Html        = $result
        Attachments = @($attachments)
    }
}

function Send-SecurityEmail {
    <#
      Sends a single HTML email via the Graph API sendMail endpoint.
      Uses the module-level $script:GraphToken acquired once in Main.

      Automatically converts any data: URIs in the HTML body to CID inline
      attachments so images render reliably in Outlook / Exchange Online.

      -From must be a mailbox that has Mail.Send permission granted to the
      Azure AD App Registration (application permission, admin-consented).
      Each domain's FROM_ADDRESS mailbox must have this permission individually.
    #>
    param(
        [string]$To,
        [string]$Subject,
        [string]$Body,
        [string]$From = $FromAddress
    )

    $recipient = if ($TestMode) { $AdminEmail } else { $To }

    # Convert data: URIs to CID inline attachments for Exchange compatibility
    $cidResult  = ConvertTo-CidAttachments -Html $Body
    $bodyHtml   = $cidResult.Html
    $inlineImgs = $cidResult.Attachments

    $message = @{
        subject = $Subject
        body    = @{
            contentType = 'HTML'
            content     = $bodyHtml
        }
        toRecipients = @(
            @{ emailAddress = @{ address = $recipient } }
        )
    }

    if ($inlineImgs.Count -gt 0) {
        $message['attachments'] = $inlineImgs
        Write-Host "    [IMG] $($inlineImgs.Count) inline image(s) attached via CID"
    }

    $payload = @{
        message         = $message
        saveToSentItems = $false
    } | ConvertTo-Json -Depth 6

    # PS 5.1 ConvertTo-Json escapes <, >, & as \u003c / \u003e / \u0026.
    $payload = $payload `
        -replace '\\u003c', '<' `
        -replace '\\u003e', '>' `
        -replace '\\u0026', '&'

    $headers = @{
        Authorization  = "Bearer $script:GraphToken"
        'Content-Type' = 'application/json; charset=utf-8'
    }

    $uri = "https://graph.microsoft.com/v1.0/users/$From/sendMail"

    try {
        Invoke-RestMethod -Method Post -Uri $uri -Headers $headers `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null
        Write-Host "  [SENT] $recipient  (from: $From)"
    }
    catch {
        $errMsg = $_.ErrorDetails.Message | ConvertFrom-Json -ErrorAction SilentlyContinue
        $detail = if ($errMsg.error.message) { $errMsg.error.message } else { $_ }
        Write-Warning "  [FAILED] $recipient - $detail"
    }
}

# ---------------------------------------------------------------------------
#  Initialization — runs on both direct invocation AND dot-source loading
# ---------------------------------------------------------------------------

Import-DotEnv

# Photo cache — populated lazily by Get-UserPhoto; one fetch per mailbox per run
$script:PhotoCache  = @{}
# Graph bearer token — set in Main after auth; $null here so Get-UserPhoto
# gracefully skips photo fetching when the script is dot-sourced (preview mode).
$script:GraphToken  = $null

# Resolve any parameter that was left at its unset/zero default from .env,
# then fall back to a hardcoded default.  Explicit -Param values always win.
if (-not $TenantId)    { $TenantId    = $env:GRAPH_TENANT_ID }
if (-not $ClientId)    { $ClientId    = $env:GRAPH_CLIENT_ID }
if (-not $ClientSecret -and $env:GRAPH_CLIENT_SECRET) {
    $ClientSecret = ConvertTo-SecureString $env:GRAPH_CLIENT_SECRET -AsPlainText -Force
}
if (-not $FromAddress) { $FromAddress = if ($env:FROM_ADDRESS) { $env:FROM_ADDRESS } else { 'security@example.com' } }
if (-not $AdminEmail)  { $AdminEmail  = if ($env:ADMIN_EMAIL)  { $env:ADMIN_EMAIL }  else { 'security@example.com' } }
if ($ScoreThreshold -eq 0) {
    $ScoreThreshold = if ($env:SCORE_THRESHOLD) { [int]$env:SCORE_THRESHOLD } else { 80 }
}
if (-not $TestUser -and $env:TEST_USER) { $TestUser = $env:TEST_USER }

# TestUser always implies TestMode
if ($TestUser) { $TestMode = $true }

# ---------------------------------------------------------------------------
#  Main — only runs on direct invocation, skipped when dot-sourced
# ---------------------------------------------------------------------------

if ($MyInvocation.InvocationName -ne '.') {

    Write-Host ''
    Write-Host '============================================================'
    Write-Host '  Keeper Security Audit Mailer'
    Write-Host "  $(Get-Date -Format 'dddd, MMMM d, yyyy h:mm tt')"
    if ($TestMode) {
        $modeLabel = if ($TestUser) { "TEST USER: $TestUser" } else { 'TEST MODE' }
        Write-Host "  *** $modeLabel - mail redirected to $AdminEmail ***" -ForegroundColor Yellow
    }
    Write-Host '============================================================'
    Write-Host ''

    # Prompt for any Graph credential still missing after .env resolution
    if (-not $TenantId)  { $TenantId  = Read-Host '[AUTH] Azure AD Tenant ID' }
    if (-not $ClientId)  { $ClientId  = Read-Host '[AUTH] App Registration Client ID' }
    if (-not $ClientSecret) {
        $ClientSecret = Read-Host '[AUTH] Client Secret' -AsSecureString
    }

    # Acquire a Graph bearer token once — reused for every email in this run
    Write-Host '[AUTH] Requesting Microsoft Graph access token...'
    $script:GraphToken = Get-GraphAccessToken -TenantId $TenantId -ClientId $ClientId -ClientSecret $ClientSecret
    Write-Host '[AUTH] Token acquired.'
    Write-Host ''

    # Load audit data
    $allUsers = Get-SecurityData
    Write-Host "[INFO] Loaded $($allUsers.Count) user records."
    Write-Host ''

    # Determine which users receive a personal email
    if ($TestUser) {
        $staffToNotify = @($allUsers | Where-Object { $_.email -ieq $TestUser })
        if ($staffToNotify.Count -eq 0) {
            Write-Warning "TestUser '$TestUser' was not found in the data. Available addresses:"
            $allUsers | ForEach-Object { Write-Host "  $($_.email)" }
            exit 1
        }
        Write-Host "[INFO] TestUser mode - processing 1 user: $TestUser"
    }
    else {
        $staffToNotify = @($allUsers | Where-Object { [int]$_.securityScore -lt $ScoreThreshold })
        Write-Host "[INFO] Users below score threshold ($ScoreThreshold): $($staffToNotify.Count)"
    }
    Write-Host ''

    # --- Individual staff emails ---
    foreach ($user in $staffToNotify) {
        $score      = [int]$user.securityScore
        $userDomain = ($user.email -split '@')[1]
        Write-Host "  Processing: $($user.name) ($($user.email)) - Score: $score"

        $brand       = Get-BrandConfig -Email $user.email `
                                       -FallbackFromAddress $FromAddress `
                                       -FallbackAdminEmail  $AdminEmail
        $domainUsers = @($allUsers | Where-Object { ($_.email -split '@')[1] -ieq $userDomain })
        $html        = New-UserEmailBody -User $user -Brand $brand -DomainUsers $domainUsers
        Send-SecurityEmail `
            -To      $user.email `
            -From    $brand.FromAddress `
            -Subject "[Password Security] Your Score: $score/100 - Action Needed" `
            -Body    $html
    }

    Write-Host ''

    # --- Per-domain admin summaries (skip if TestUser set to avoid noise) ---
    if (-not $TestUser) {
        Write-Host '[INFO] Sending per-domain admin summary reports...'

        # Group every user by their email domain, then send one branded summary per domain.
        # Each summary is filtered to only that domain's users and branded accordingly.
        $domainGroups = $allUsers |
            Group-Object { ($_.email -split '@')[1].ToLower() } |
            Sort-Object Name

        foreach ($group in $domainGroups) {
            $domain      = $group.Name
            $domainUsers = @($group.Group)
            $brand       = Get-BrandConfig -Email "admin@$domain" `
                                           -FallbackFromAddress $FromAddress `
                                           -FallbackAdminEmail  $AdminEmail
            $recipient   = $brand.AdminEmail

            if (-not $recipient) {
                $domainKey = ($domain -replace '\.', '_').ToUpper()
                Write-Warning "  [SKIP] $domain - no admin email configured. Set ${domainKey}_ADMIN_EMAIL or DEFAULT_ADMIN_EMAIL in .env."
                continue
            }

            Write-Host "  Domain: $domain ($($domainUsers.Count) users) -> $recipient  (from: $($brand.FromAddress))"
            $domainHtml = New-AdminEmailBody -AllUsers $domainUsers -Brand $brand
            Send-SecurityEmail `
                -To      $recipient `
                -From    $brand.FromAddress `
                -Subject "Keeper Security Audit - $($brand.OrgName) Summary ($(Get-Date -Format 'MMM d, yyyy'))" `
                -Body    $domainHtml
        }
        Write-Host ''
    }

    Write-Host '[DONE] All emails processed.'
    Write-Host ''

} # end direct-invocation block
