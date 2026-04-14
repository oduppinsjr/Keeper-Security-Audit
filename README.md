# Keeper Security Audit Mailer

Automates weekly Keeper Security password-health reminder emails to staff members and branded per-domain admin summary reports, delivered via Microsoft Graph API (no SMTP relay required).

---

## Features

- **Individual staff emails** — personalized score, password-strength breakdown, reused-password warnings, and a "Top Performers" showcase with M365 profile photos
- **Per-domain admin summaries** — one branded org-wide report per domain, sent to the domain's configured admin address
- **Full per-domain branding** — header gradient, button color, logo, display name, from/support/admin addresses, all configurable per domain in `.env`
- **M365 profile photos** — top performers display real Office 365 headshots (with an initials fallback) via Microsoft Graph API
- **HTML email previews** — visually verify every template before a single email is sent
- **Windows Task Scheduler integration** — one-command weekly automation setup
- **`.env`-based configuration** — no credentials in source code; `.env` is git-ignored

---

## Prerequisites

| Requirement | Notes |
|---|---|
| Windows PowerShell 5.1+ | Built in to Windows 10/11 |
| [Keeper Commander CLI](https://docs.keeper.io/en/keeperpam/commander-cli) | Must be installed with persistent login enabled (see below) |
| Azure AD App Registration | Required for Graph API email sending and (optional) profile photos |
| Microsoft 365 mailbox | The `FROM_ADDRESS` mailbox must have `Mail.Send` delegated to the App Registration |

---

## Quick Start

```powershell
# 1. Clone or download the repository
# 2. Copy the example environment file
Copy-Item .env.example .env

# 3. Open .env and fill in your Azure AD credentials and email addresses
#    (see Configuration section below)

# 4. (Optional) Drop logo files in img/ — see img/README.md

# 5. Preview every email template without sending anything
.\Export-AuditEmailPreview.ps1

# 6. Test a single user report (redirected to your admin inbox)
.\Send-KeeperSecurityAudit.ps1 -DataSource file -TestMode

# 7. Set up the weekly scheduled task
.\Register-WeeklyAuditTask.ps1
```

---

## Configuration

All configuration lives in the `.env` file (copied from `.env.example`). It is loaded automatically at runtime and is never committed to source control.

### Microsoft Graph API

```env
GRAPH_TENANT_ID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
GRAPH_CLIENT_ID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
GRAPH_CLIENT_SECRET=your-client-secret-value-here
```

### Global email and audit settings

```env
FROM_ADDRESS=security@yourdomain.com
ADMIN_EMAIL=it@yourdomain.com
SCORE_THRESHOLD=80
DATA_SOURCE=live
```

### Per-domain branding

The key naming convention for domain-specific settings is:

```
{DOMAIN_KEY}_{SETTING}
```

`DOMAIN_KEY` is derived by replacing every `.` in the domain with `_` and uppercasing:

| Domain | Key prefix |
|---|---|
| `yourdomain.com` | `YOURDOMAIN_COM` |
| `secondary.com` | `SECONDARY_COM` |
| `sub.example.org` | `SUB_EXAMPLE_ORG` |

Each domain block supports these settings:

| Setting suffix | Purpose |
|---|---|
| `_HEADER_FROM` | Left colour of the email header gradient (hex) |
| `_HEADER_TO` | Right colour of the email header gradient (hex) |
| `_BUTTON` | CTA / accent button colour (hex) |
| `_LOGO` | Logo file path relative to the script root (e.g. `img/logo.png`) |
| `_ORG_NAME` | Display name used in email headers and footers |
| `_FROM_ADDRESS` | Mailbox the email is sent from (must have `Mail.Send` in Azure) |
| `_SUPPORT_EMAIL` | Contact address shown in individual user email footers |
| `_ADMIN_EMAIL` | Where the domain's weekly summary report is delivered |
| `_TABLE_HEADER_BG` | Background colour of the summary table header row (hex) |

Prefix these with `DEFAULT_` to set fallback values for any domain that does not have its own block.

```env
# Example — yourdomain.com
YOURDOMAIN_COM_HEADER_FROM=#1a1a2e
YOURDOMAIN_COM_HEADER_TO=#16213e
YOURDOMAIN_COM_BUTTON=#0f3460
YOURDOMAIN_COM_LOGO=img/yourdomain-logo.png
YOURDOMAIN_COM_ORG_NAME=Your Organization
YOURDOMAIN_COM_FROM_ADDRESS=security@yourdomain.com
YOURDOMAIN_COM_SUPPORT_EMAIL=security@yourdomain.com
YOURDOMAIN_COM_ADMIN_EMAIL=it@yourdomain.com
YOURDOMAIN_COM_TABLE_HEADER_BG=#1a1a2e
```

### Test mode

```env
# Run only this user's report, redirected to ADMIN_EMAIL (leave blank for production)
TEST_USER=your.email@yourdomain.com
```

---

## Keeper Commander — Persistent Login Setup

The audit script calls the Keeper Commander CLI to pull live security data. Because the CLI is non-interactive when run by a scheduled task (or by `Start-Process`), you **must** enable persistent login so Keeper authenticates automatically without prompting.

### First-time setup (or after session expiry)

The easiest way is to run the guided helper:

```powershell
.\Restore-KeeperSession.ps1
```

Or do it manually:

```powershell
# 1. Open the Keeper Commander shell
keeper shell

# 2. Log in (complete any password / MFA / SSO prompts)
login your@email.com

# 3. Enable persistent login
this-device register
this-device persistent-login on
this-device ip-auto-approve on
this-device timeout 30d

# 4. If 2FA is enforced on your account
this-device 2fa_expiration forever

# 5. Exit — IMPORTANT: use "quit", NOT "logout"
#    "logout" revokes the persistent session!
quit

# 6. Verify (should print "Logged in" without prompting)
keeper login-status
```

### How it works

- Keeper stores an encrypted device key in `~/.keeper/config.json` (or `C:\Users\<you>\.keeper\config.json` on Windows).
- The session persists for the configured timeout (30 days by default).
- **Do not** copy `config.json` to another machine — using it on two devices revokes both sessions.
- When the session expires (every ~30 days), re-run `Restore-KeeperSession.ps1`.

### Optionally set KEEPER_EMAIL in `.env`

```env
KEEPER_EMAIL=your@email.com
```

This is only used for diagnostic messages — when the script detects an expired session, it shows you the exact `login` command to run with your email pre-filled.

---

## Azure AD App Registration Setup

1. In the [Azure Portal](https://portal.azure.com), navigate to **Microsoft Entra ID → App registrations → New registration**.
2. Give it a name (e.g. `Keeper Audit Mailer`) and register.
3. Note the **Application (client) ID** and **Directory (tenant) ID** — these go in `.env`.
4. Go to **Certificates & secrets → New client secret**, copy the value immediately — this is your `GRAPH_CLIENT_SECRET`.
5. Go to **API permissions → Add a permission → Microsoft Graph → Application permissions** and add:
   - `Mail.Send` — required for sending emails
   - `User.Read.All` *(or)* `ProfilePhoto.Read.All` — optional, for top-performer profile photos
6. Click **Grant admin consent** for your tenant.

> **Note:** Every `FROM_ADDRESS` mailbox (including per-domain ones) must have `Mail.Send` access granted to this App Registration.

---

## Previewing Emails

```powershell
# Generate previews for all domains in security-data.json
.\Export-AuditEmailPreview.ps1

# Preview a specific domain only
.\Export-AuditEmailPreview.ps1 -Domain yourdomain.com

# Preview a specific user (staff email only)
.\Export-AuditEmailPreview.ps1 -User someone@yourdomain.com

# Generate files without opening the browser
.\Export-AuditEmailPreview.ps1 -NoBrowser
```

Preview files are written to `previews/` and are git-ignored. They show exactly what each recipient (and each admin) would receive, using real data from `security-data.json`.

---

## Scheduling

`Register-WeeklyAuditTask.ps1` creates a Windows Scheduled Task that runs `Send-KeeperSecurityAudit.ps1` every Monday at 7:00 AM under your current user account.

```powershell
.\Register-WeeklyAuditTask.ps1
```

The task reads all configuration from `.env` at runtime — no credentials are stored in the task XML.

---

## Running Manually

```powershell
# Pull live data from Keeper CLI and send all emails
.\Send-KeeperSecurityAudit.ps1 -DataSource live

# Use a local JSON snapshot (great for testing without Keeper access)
.\Send-KeeperSecurityAudit.ps1 -DataSource file

# Test mode — all emails redirected to ADMIN_EMAIL, no staff receives anything
.\Send-KeeperSecurityAudit.ps1 -DataSource file -TestMode

# Test a single user (email redirected to ADMIN_EMAIL)
.\Send-KeeperSecurityAudit.ps1 -DataSource file -TestUser someone@yourdomain.com
```

---

## Exporting Keeper Audit Data

To create or refresh the local `security-data.json` snapshot:

```bash
keeper security-audit-report --format=json > security-data.json
```

> `security-data.json` is git-ignored because it contains real user email addresses and scores.

---

## File Structure

```
Keeper/
├── Send-KeeperSecurityAudit.ps1   # Main mailer script
├── Export-AuditEmailPreview.ps1   # HTML preview generator (no emails sent)
├── Register-WeeklyAuditTask.ps1   # One-time Task Scheduler setup
├── Restore-KeeperSession.ps1     # Guided Keeper persistent login setup
├── .env.example                   # Configuration template (safe to commit)
├── .env                           # Your live config — git-ignored, never commit
├── .gitignore
├── README.md
├── img/
│   └── README.md                  # Logo file instructions
└── previews/                      # Generated HTML previews — git-ignored
```

---

## Security Notes

- `.env` is git-ignored. **Never commit it.**
- `security-data.json` is git-ignored. **Never commit it.**
- All image assets in `img/` are git-ignored (except `img/README.md`). **Add your own logos locally.**
- The App Registration uses application permissions with admin consent — rotate the client secret before it expires and update `.env`.
