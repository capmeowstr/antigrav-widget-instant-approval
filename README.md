# Anti-Gravity Approval

A Windows switch for automatically submitting supported confirmations in the Google Antigravity desktop app, with a built-in Pause control and destructive SQL safeguards.

## What it approves

The watcher matches a confirmation card with a **Yes** option and a **Submit** button. It checks the displayed chats across open Antigravity windows (or only the projects listed in optional `approval.config.json`). If a card offers **Yes, allow this time**, the watcher chooses it first.

The watcher also clicks a standalone **Submit** on a Carousell upload card when the card shows **Decline**, the listed filenames agree, and both labels specify Carousell.

**Safety guardrails:**
- Destructive SQL prompts (`DROP`, `DELETE`, `TRUNCATE`, `ALTER`, `GRANT`, `REVOKE`, `UPDATE ... SET`, or destructive-operation warnings) are **never** auto-approved on either standalone or radio-option cards.
- A visible **Pause / Resume** button lets you immediately pause auto-approvals without stopping the session.
- Logs never record raw prompt text or URL credentials.

## Setup

You'll need Windows PowerShell 5.1 and the Antigravity desktop app installed in its default per-user location.

1. Clone this repository into a permanent folder with `git clone https://github.com/capmeowstr/antigrav-widget-instant-approval.git`.
2. Optionally copy `approval.config.example.json` to `approval.config.json` (gitignored) to restrict `allowedProjects` or cap `maxMinutes`. Leave `allowedProjects` empty (`[]`) to approve all open Antigravity windows.
3. Double-click **Open-Anti-Gravity-Approval.cmd** to open the widget.
4. Click **OFF** to turn instant approvals **ON** when you're ready.

### Use the switch

| Button | What happens |
| --- | --- |
| **OFF / ON** | Click to start or stop instant approvals (up to 60 minutes). |
| **Pause / Resume** | Temporarily pause or resume auto-approvals while the session stays active. |
| **×** | Close the widget. The current approval session continues until you stop it or it expires. |

## PowerShell controls

Run these from the folder containing the scripts:

```powershell
# Preview matching cards without submitting them
.\Start-TencentUploadApprover.ps1

# Start, pause, resume, or stop the watcher without opening the widget
.\Start-TencentUploadApprover.ps1 -Approve -Background
.\Start-TencentUploadApprover.ps1 -Pause
.\Start-TencentUploadApprover.ps1 -Resume
.\Start-TencentUploadApprover.ps1 -Stop

# Print ON, PAUSED, OFF, or UNAVAILABLE
.\Show-UploadApprovalStatus.ps1 -Check
```

## Check the scripts

```powershell
.\Start-TencentUploadApprover.ps1 -SelfTest
.\Show-UploadApprovalStatus.ps1 -SelfTest
```

The self-tests use simulated inputs and leave live approvals untouched.
