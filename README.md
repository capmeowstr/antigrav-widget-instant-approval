# Anti-Gravity Approval

A small Windows switch for file upload confirmations in the Google Antigravity desktop app. Turn it **ON**, leave the Antigravity chat open, and go back to what you were doing.

## What it approves

The watcher reads filenames and the destination directly from the approval card. It supports single-file and multi-file cards across file types.

| Antigravity subagent | Upload destination |
| --- | --- |
| Tencent 3D Mesh Generator | Tencent Hunyuan 3D Studio, High mode |
| Etsy Draft Stager | Etsy's new-listing editor, including draft media and files |

The watcher acts on matching upload cards in the Antigravity project you configure. It waits while Antigravity is the foreground app. **ON** means the watcher is running, including while it's waiting.

## Setup

You'll need Windows PowerShell 5.1 and the Antigravity desktop app installed in its default per-user location.

1. Download and extract this repository, or clone it with Git.
2. Copy **approval.config.example.json** to **approval.config.json** in the same folder.
3. Open **approval.config.json** and replace `your-project` with the exact project name you see in Antigravity. Leave `projectId` empty unless you want to pin the rule to a specific project UUID.
4. Double-click **Open-Anti-Gravity-Approval.cmd** to open the widget.

### Use the switch

| Button | What happens |
| --- | --- |
| **OFF** | Click to start a 60-minute approval session. |
| **ON** | Click to stop future auto-approvals. |
| **×** | Close the widget. The current approval session continues until you stop it or it expires. |

Leave the target chat selected in Antigravity, then switch to another app. You can drag the widget to a different spot on your screen.

## PowerShell controls

Run these from the folder containing the scripts.

```powershell
# Preview the current card
.\Start-TencentUploadApprover.ps1

# Start or stop the watcher without opening the widget
.\Start-TencentUploadApprover.ps1 -Approve -Background
.\Start-TencentUploadApprover.ps1 -Stop

# Print ON or OFF
.\Show-UploadApprovalStatus.ps1 -Check
```

The background start command prints paths to its activity and error logs. A `Submitted` entry records the files and destination for an approval.

## If a card stays open

- Check that the widget shows **ON** and the configured project's chat is selected.
- Switch focus to another app. The watcher waits while Antigravity is in front.
- Run the preview command with the card visible. It shows whether the watcher can match the card and reach its **Yes** and **Submit** controls.

## Check the scripts

```powershell
.\Start-TencentUploadApprover.ps1 -SelfTest
.\Show-UploadApprovalStatus.ps1 -SelfTest
```

The self-tests use simulated inputs and leave live approvals untouched.
