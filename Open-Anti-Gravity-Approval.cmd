@echo off
start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File "%~dp0Show-UploadApprovalStatus.ps1"
