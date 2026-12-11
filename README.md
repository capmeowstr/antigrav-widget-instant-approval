# Anti-Gravity Approval

A Windows switch for automatically submitting supported confirmations in the Google Antigravity desktop app.

## What it approves

The watcher matches a confirmation card with a **Yes** option and a **Submit** button. It checks the displayed chats across open Antigravity windows in any project, including when another app is in front. If a card offers **Yes, allow this time**, the watcher chooses it first.

The watcher also clicks a standalone **Submit** on a Carousell upload card when the card shows **Decline**, the listed filenames agree, and both labels specify Carousell. Destructive SQL prompts with **Decline** and **Submit** require manual review.

Open a chat so Antigravity displays its pending cards. The watcher uses the controls Antigravity exposes to Windows accessibility.

## Setup

You'll need Windows PowerShell 5.1 and the Antigravity desktop app installed in its default per-user location.

1. Clone this repository into a permanent folder with `git clone https://github.com/capmeowstr/antigrav-widget-instant-approval.git`.
2. Double-click **Open-Anti-Gravity-Approval.cmd** to open the widget. For desktop access, create a shortcut to that file.
3. Click **OFF** to turn automatic approvals **ON** when you're ready.

To update an existing installation, turn the widget **OFF**, close it, and run `git pull --ff-only` in the checkout. Then reopen the widget from the same shortcut.

### Use the switch

| Button | What happens |
| --- | --- |
| **OFF** | Click to start approving supported cards for 60 minutes. |
| **ON** | Click to stop future auto-approvals. |
| **×** | Close the widget. The current approval session continues until you stop it or it expires. |

You can drag the widget to a different spot on your screen.

## PowerShell controls

Run these from the folder containing the scripts.

```powershell
# Preview matching cards without submitting them
.\Start-TencentUploadApprover.ps1

# Start or stop the watcher without opening the widget
.\Start-TencentUploadApprover.ps1 -Approve -Background
.\Start-TencentUploadApprover.ps1 -Stop

# Print ON or OFF
.\Show-UploadApprovalStatus.ps1 -Check
```

The background start command prints paths to its activity and error logs. Each `Submitted confirmation` entry records one submission.

## If a card stays open

- Check that the widget shows **ON** and that Antigravity is displaying the chat with the pending card.
- Run the preview command with the card visible to see whether the watcher can identify its controls.

## Check the scripts

```powershell
.\Start-TencentUploadApprover.ps1 -SelfTest
.\Show-UploadApprovalStatus.ps1 -SelfTest
```

The self-tests use simulated inputs and leave live approvals untouched.
