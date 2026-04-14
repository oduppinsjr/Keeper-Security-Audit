<#
.SYNOPSIS
    Generates static HTML preview files for all email templates and opens
    them in your default browser — no emails are sent.

.DESCRIPTION
    Dot-sources Send-KeeperSecurityAudit.ps1 to load all HTML-building
    functions, then writes the following files to the script directory:

      preview-user-{domain}.html     — personal staff reminder, one per domain
                                       (or for a single -User if specified)
      preview-admin-{domain}.html    — org summary, one per unique domain in data

    Use this to verify layout and content before running the live mailer.

.PARAMETER User
    Email address of the user whose data is used for the staff email preview.
    If omitted, the lowest-scoring user PER DOMAIN is previewed.

.PARAMETER Domain
    Only preview emails for this specific domain (e.g. "secondary.com").
    Applies to both staff and admin previews.

.PARAMETER DataFile
    Path to the JSON snapshot to load. Defaults to security-data.json.

.PARAMETER NoBrowser
    Write the HTML files but do not auto-open them in the browser.

.EXAMPLE
    # Preview one staff email + one admin summary per domain, open all in browser
    .\Export-AuditEmailPreview.ps1

.EXAMPLE
    # Preview only emails for a specific domain
    .\Export-AuditEmailPreview.ps1 -Domain secondary.com

.EXAMPLE
    # Preview a specific user's email
    .\Export-AuditEmailPreview.ps1 -User someone@secondary.com

.EXAMPLE
    # Generate files without opening the browser
    .\Export-AuditEmailPreview.ps1 -NoBrowser
#>

#Requires -Version 5.1

param(
    [string]$User,
    [string]$Domain,
    [string]$DataFile  = "$PSScriptRoot\security-data.json",
    [switch]$NoBrowser
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$mainScript = Join-Path $PSScriptRoot 'Send-KeeperSecurityAudit.ps1'

if (-not (Test-Path $mainScript)) {
    throw "Cannot find Send-KeeperSecurityAudit.ps1 at: $mainScript"
}
if (-not (Test-Path $DataFile)) {
    throw "Data file not found: $DataFile`nRun 'keeper security-audit-report --format=json > security-data.json' to create it."
}

Write-Host ''
Write-Host '============================================================'
Write-Host '  Keeper Security Audit — Email Preview Generator'
Write-Host "  $(Get-Date -Format 'dddd, MMMM d, yyyy h:mm tt')"
Write-Host '============================================================'
Write-Host ''

# Dot-source the main script to load all functions without running Main.
Write-Host '[INFO] Loading email template functions...'
. $mainScript -DataSource file -DataFile $DataFile
Write-Host '[INFO] Functions loaded.'
Write-Host ''

# Load data
$previewDir = Join-Path $PSScriptRoot 'previews'
New-Item -ItemType Directory -Force -Path $previewDir | Out-Null

Write-Host "[INFO] Reading data from: $DataFile"
$allUsers = Get-Content $DataFile -Raw | ConvertFrom-Json
Write-Host "[INFO] Loaded $($allUsers.Count) user records."
Write-Host ''

# Apply domain filter if requested
if ($Domain) {
    $allUsers = @($allUsers | Where-Object { ($_.email -split '@')[1] -ieq $Domain })
    if ($allUsers.Count -eq 0) {
        Write-Warning "No users found for domain '$Domain'."
        exit 1
    }
    Write-Host "[INFO] Filtered to domain '$Domain': $($allUsers.Count) users"
    Write-Host ''
}

# -------------------------------------------------------------------------
#  Staff email previews — one per domain (or one for a specific user)
# -------------------------------------------------------------------------
Write-Host '--- Staff Email Previews ---'

$generatedFiles = [System.Collections.Generic.List[string]]::new()

if ($User) {
    # Single specified user
    $previewUser = $allUsers | Where-Object { $_.email -ieq $User }
    if (-not $previewUser) {
        Write-Warning "User '$User' not found. Available addresses:"
        $allUsers | ForEach-Object { Write-Host "  $($_.email)" }
        exit 1
    }
    $usersToPreview = @($previewUser)
}
else {
    # One random user per domain (gives a more representative preview)
    $usersToPreview = $allUsers |
        Group-Object { ($_.email -split '@')[1].ToLower() } |
        ForEach-Object { $_.Group | Get-Random }
}

$fallbackFrom  = if ($env:FROM_ADDRESS)  { $env:FROM_ADDRESS }  else { 'security@example.com' }
$fallbackAdmin = if ($env:ADMIN_EMAIL)   { $env:ADMIN_EMAIL }   else { 'security@example.com' }

foreach ($u in $usersToPreview) {
    $uDomain  = ($u.email -split '@')[1].ToLower()
    $safeName = $uDomain -replace '[^a-z0-9]', '-'
    $outPath  = Join-Path $previewDir "preview-user-$safeName.html"

    Write-Host "  $($u.name) ($($u.email)) — Score: $($u.securityScore)"
    $brand       = Get-BrandConfig -Email $u.email `
                                  -FallbackFromAddress $fallbackFrom `
                                  -FallbackAdminEmail  $fallbackAdmin
    $domainUsers = @($allUsers | Where-Object { ($_.email -split '@')[1] -ieq $uDomain })
    $html        = New-UserEmailBody -User $u -Brand $brand -DomainUsers $domainUsers
    Set-Content -Path $outPath -Value $html -Encoding UTF8
    Write-Host "  Brand: $($brand.OrgName)  From: $($brand.FromAddress)  Support: $($brand.SupportEmail)"
    Write-Host "  Saved: $outPath"
    $generatedFiles.Add($outPath)
}

Write-Host ''

# -------------------------------------------------------------------------
#  Admin summary previews — one per unique domain in the data
# -------------------------------------------------------------------------
Write-Host '--- Admin Summary Previews ---'

$domainGroups = $allUsers |
    Group-Object { ($_.email -split '@')[1].ToLower() } |
    Sort-Object Name

foreach ($group in $domainGroups) {
    $grpDomain   = $group.Name
    $domainUsers = @($group.Group)
    $safeName    = $grpDomain -replace '[^a-z0-9]', '-'
    $outPath     = Join-Path $previewDir "preview-admin-$safeName.html"

    $brand = Get-BrandConfig -Email "admin@$grpDomain" `
                             -FallbackFromAddress $fallbackFrom `
                             -FallbackAdminEmail  $fallbackAdmin
    Write-Host "  Domain: $grpDomain ($($domainUsers.Count) users) — $($brand.OrgName)"
    Write-Host "  From: $($brand.FromAddress)  Support: $($brand.SupportEmail)  Admin report → $($brand.AdminEmail)"

    $html = New-AdminEmailBody -AllUsers $domainUsers -Brand $brand
    Set-Content -Path $outPath -Value $html -Encoding UTF8
    Write-Host "  Saved: $outPath"
    $generatedFiles.Add($outPath)
}

# -------------------------------------------------------------------------
#  Open in browser
# -------------------------------------------------------------------------
if (-not $NoBrowser) {
    Write-Host ''
    Write-Host '[OPEN] Opening preview files in default browser...'
    foreach ($f in $generatedFiles) {
        Start-Process $f
        Start-Sleep -Milliseconds 400
    }
}

Write-Host ''
Write-Host '[DONE] Preview files ready:'
foreach ($f in $generatedFiles) { Write-Host "       $f" }
Write-Host ''
Write-Host 'These files are saved to the previews/ folder and are listed in .gitignore.'
Write-Host ''
