# Antigravity Review Notifier

A Windows notification and review widget for monitoring pending confirmation cards in the Google Antigravity desktop app.

> **Security notice:** Automatic UI clicking and submission have been removed. This utility **never** selects options or clicks **Submit**. Use Antigravity's native permissions UI to review and explicitly approve uploads, SQL operations, commands, and unknown prompts.

## What it does

- Watches open Antigravity windows and reports pending confirmation cards with **project name**, **operation type** (`Upload`, `Destructive SQL`, `Confirmation`, or `Unknown (Ambiguous)`), and a **sanitized context summary**.
- Preserves destructive SQL safeguards (`DROP`, `DELETE`, `TRUNCATE`, `UPDATE` without `WHERE`) and flags uploads and unknown/ambiguous controls for explicit human review.
- Redacts sensitive prompt text, query strings, and raw SQL from logs and status snapshots.
- Provides a visible **Pause / Resume** control to mute notifications without closing the widget.

## Setup

Requires Windows PowerShell 5.1 and the Antigravity desktop app installed in its default per-user location.

1. Clone this repository into a permanent folder.
2. Optionally copy `approval.config.example.json` to `approval.config.json` (gitignored) to adjust `pollIntervalSeconds`, `maxMinutes`, or `notifyOnPending`. Security invariants (`autoSubmit: false`, `requireHumanApproval: true`, `redactLogs: true`) are always enforced.
3. Double-click **Open-Anti-Gravity-Approval.cmd** to open the floating widget.

### Widget controls

| Button | What happens |
| --- | --- |
| **Watch / Stop** | Starts or stops the notify-only background watcher (up to 60 minutes). |
| **Pause / Resume** | Pauses or resumes pending-prompt notifications while keeping the watcher active. |
| **×** | Closes the widget window. |

## PowerShell controls

Run from the repository folder:

```powershell
# Preview pending cards without submitting anything
.\Start-TencentUploadApprover.ps1

# Start, pause, resume, or stop the notify-only watcher
.\Start-TencentUploadApprover.ps1 -Watch -Background
.\Start-TencentUploadApprover.ps1 -Pause
.\Start-TencentUploadApprover.ps1 -Resume
.\Start-TencentUploadApprover.ps1 -Stop

# Print WATCHING, PAUSED, OFF, or UNAVAILABLE
.\Show-UploadApprovalStatus.ps1 -Check
```

## Self-tests

```powershell
.\Start-TencentUploadApprover.ps1 -SelfTest
.\Show-UploadApprovalStatus.ps1 -SelfTest
```

The self-tests simulate ambiguous controls, multiple windows, uploads, destructive SQL prompts, log redaction, and paused operation, and assert that zero automatic submissions occur.
