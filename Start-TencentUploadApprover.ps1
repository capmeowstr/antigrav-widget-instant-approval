[CmdletBinding()]
param(
    [string[]] $FileName = @(),
    [ValidateRange(1, 60)]
    [int] $Minutes = 60,
    [Alias('Approve')]
    [switch] $Watch,
    [switch] $Background,
    [switch] $Pause,
    [switch] $Resume,
    [switch] $Stop,
    [string] $ConfigPath = '',
    [switch] $SelfTest
)

$ErrorActionPreference = 'Stop'
$mutexName = 'Local\TencentUploadApprover'
$stopEventName = 'Local\TencentUploadApproverStop'
$pauseEventName = 'Local\TencentUploadApproverPaused'
$statusFilePath = Join-Path ([System.IO.Path]::GetTempPath()) 'antigravity-review-status.json'

function Set-NamedSignal([string] $Name, [bool] $Signaled) {
    $handle = $null
    if ([System.Threading.EventWaitHandle]::TryOpenExisting($Name, [ref] $handle)) {
        try {
            if ($Signaled) { [void] $handle.Set() }
            else { [void] $handle.Reset() }
            return $true
        } finally {
            $handle.Dispose()
        }
    }
    return $false
}

if ($Pause) {
    if ($Watch -or $Background -or $Resume -or $Stop -or $SelfTest -or $FileName.Count) {
        throw 'Use -Pause by itself.'
    }
    if (-not (Set-NamedSignal $pauseEventName $true)) {
        throw 'No active review watcher is running.'
    }
    return
}

if ($Resume) {
    if ($Watch -or $Background -or $Pause -or $Stop -or $SelfTest -or $FileName.Count) {
        throw 'Use -Resume by itself.'
    }
    if (-not (Set-NamedSignal $pauseEventName $false)) {
        throw 'No active review watcher is running.'
    }
    return
}

if ($Stop) {
    if ($Watch -or $Background -or $Pause -or $Resume -or $SelfTest -or $FileName.Count) {
        throw 'Use -Stop by itself.'
    }
    if (Set-NamedSignal $stopEventName $true) {
        return
    }

    $scriptArgument = '(?i)(?:^|\s)-File\s+"' + [regex]::Escape($PSCommandPath) + '"(?=\s|$)'
    $currentSession = (Get-Process -Id $PID).SessionId
    Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe' OR Name = 'powershell.exe'" |
        Where-Object {
            $_.SessionId -eq $currentSession -and $_.CommandLine -match $scriptArgument -and
            $_.CommandLine -match '(?i)\s-(?:Watch|Approve)(?:\s|$)'
        } | ForEach-Object { Stop-Process -Id $_.ProcessId -ErrorAction Stop }
    return
}

$manualFilePattern = '\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z'
$optionPattern = [regex] '\A(?<group>ask-opt-.+)-(?:[1-9][0-9]*|__write_in__)\z'
$yesPattern = '(?i)\A\s*(?:[0-9]+[.)]?\s+)?yes\b'
$submitNames = @('Submit', ('Submit ' + [char]0x21B5), ('Submit' + [char]0x21B5))
$submitPattern = '\ASubmit(?:\s*' + [char]0x21B5 + ')?\z'
$sqlDangerPattern = '(?i)\b(?:DROP|DELETE|TRUNCATE|ALTER|GRANT|REVOKE)\b|\bUPDATE\b.*\bWITHOUT\s+WHERE\b|destructive\s+operations'

function Get-ReviewConfig([string] $Path) {
    $defaults = [pscustomobject]@{
        Mode                 = 'notify_only'
        AutoSubmit           = $false
        RequireHumanApproval = $true
        PollIntervalSeconds  = 2
        MaxMinutes           = 60
        RedactLogs           = $true
        NotifyOnPending      = $true
    }
    $resolved = if ($Path) { $Path } else { Join-Path $PSScriptRoot 'approval.config.json' }
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        return $defaults
    }
    $raw = Get-Content -LiteralPath $resolved -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($raw.pollIntervalSeconds -and [int]$raw.pollIntervalSeconds -ge 1 -and [int]$raw.pollIntervalSeconds -le 60) {
        $defaults.PollIntervalSeconds = [int]$raw.pollIntervalSeconds
    }
    if ($raw.maxMinutes -and [int]$raw.maxMinutes -ge 1 -and [int]$raw.maxMinutes -le 60) {
        $defaults.MaxMinutes = [int]$raw.maxMinutes
    }
    if ($null -ne $raw.notifyOnPending) {
        $defaults.NotifyOnPending = [bool]$raw.notifyOnPending
    }
    # Security invariants: automatic submission is permanently disabled and log redaction is enforced.
    $defaults.Mode = 'notify_only'
    $defaults.AutoSubmit = $false
    $defaults.RequireHumanApproval = $true
    $defaults.RedactLogs = $true
    return $defaults
}

function Get-SanitizedProjectName([string] $WindowTitle) {
    if ([string]::IsNullOrWhiteSpace($WindowTitle)) { return 'Unknown project' }
    $clean = ($WindowTitle -replace '[\r\n\t]+', ' ').Trim()
    # Strip trailing app branding (e.g. "my-repo - Antigravity")
    $clean = $clean -replace '\s*[-\u2013\u2014|]\s*(?:Google\s+)?Antigravity.*$', ''
    $clean = $clean.Trim()
    if (-not $clean) { return 'Antigravity' }
    if ($clean.Length -gt 64) { $clean = $clean.Substring(0, 61) + '...' }
    return $clean
}

function Get-SanitizedHost([string] $Text) {
    $m = [regex]::Match($Text, 'https?://([^/\s?"''<>]+)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($m.Success) { return $m.Groups[1].Value.ToLowerInvariant() }
    return ''
}

function Get-RequestedUploadFiles([string[]] $Labels) {
    $fileToken = '"([^<>:"/\\|?*\x00-\x1f]+)"'
    $questions = @($Labels | Where-Object {
        $_ -cmatch ('\AAllow upload ' + $fileToken + '(?:, ' + $fileToken + ')* to https?://\S+\?\z')
    } | Select-Object -Unique)
    if ($questions.Count -ne 1) { return @() }

    $files = @([regex]::Matches($questions[0], $fileToken) | ForEach-Object { $_.Groups[1].Value })
    $label = if ($files.Count -eq 1) { 'File' } else { 'Files' }
    $prefix = '{0}: {1} To: ' -f $label, ($files -join ', ')
    if ($Labels | Where-Object { $_.StartsWith($prefix, [StringComparison]::Ordinal) }) { return $files }
    return @()
}

function New-PendingReviewCard {
    param(
        [string] $Key,
        [string] $Project,
        [string] $Operation,
        [string] $Context,
        [string[]] $Files = @(),
        [string] $Group = '',
        [bool] $IsAmbiguous = $false
    )
    [pscustomobject]@{
        Key                   = $Key
        Project               = $Project
        Operation             = $Operation
        Context               = $Context
        Files                 = @($Files)
        Group                 = $Group
        IsAmbiguous           = $IsAmbiguous
        RequiresHumanApproval = $true
        AutoSubmitAllowed     = $false
        Status                = 'PendingHumanReview'
    }
}

function Inspect-CardControls($Items, [string] $Group, [string] $Project = 'Unknown project', [string] $WindowKey = '0') {
    $visible = @($Items | Where-Object { -not $_.Current.IsOffscreen })
    $options = @($Items | Where-Object { $_.Current.ControlType -eq $type::RadioButton -and
        $optionPattern.IsMatch($_.Current.AutomationId) })
    $otherOptions = @($options | Where-Object {
        $optionPattern.Match($_.Current.AutomationId).Groups['group'].Value -cne $Group
    })
    if ($otherOptions.Count) {
        return @{
            IsBoundary = $true
            Card = (New-PendingReviewCard -Key "$WindowKey/$Group/ambiguous-group" -Project $Project `
                -Operation 'Unknown (Ambiguous)' -Context 'Multiple confirmation groups detected; review manually in Antigravity' `
                -Group $Group -IsAmbiguous $true)
        }
    }

    $yesOptions = @($options | Where-Object { $_.Current.IsEnabled -and
        -not $_.Current.IsOffscreen -and $_.Current.Name -match $yesPattern })
    $buttons = @($visible | Where-Object { $_.Current.ControlType -eq $type::Button })
    $submit = @($buttons | Where-Object { $_.Current.Name -cmatch $submitPattern })
    if ($yesOptions.Count -eq 0 -or $submit.Count -eq 0) { return }
    if ($submit.Count -gt 1) {
        return @{
            IsBoundary = $true
            Card = (New-PendingReviewCard -Key "$WindowKey/$Group/ambiguous-submit" -Project $Project `
                -Operation 'Unknown (Ambiguous)' -Context 'Multiple Submit controls detected; review manually in Antigravity' `
                -Group $Group -IsAmbiguous $true)
        }
    }

    if ($options.Count -lt 2 -and -not ($buttons | Where-Object { $_.Current.Name -ceq 'Skip' })) { return }

    $labels = @($visible | Where-Object { $_.Current.ControlType -eq $type::Text } |
        ForEach-Object { ($_.Current.Name -replace '\s*[\r\n]+\s*', ' ').Trim() } |
        Where-Object { $_ })

    $joined = $labels -join ' '
    if ($joined -match $sqlDangerPattern) {
        return @{
            Card = (New-PendingReviewCard -Key "$WindowKey/$Group" -Project $Project `
                -Operation 'Destructive SQL' -Context 'SQL safeguard triggered; manual review required (prompt text redacted)' `
                -Group $Group)
        }
    }

    $files = @(Get-RequestedUploadFiles $labels)
    if ($files.Count) {
        $destHost = Get-SanitizedHost $joined
        $hostText = if ($destHost) { " to $destHost" } else { '' }
        $ctx = "Upload $($files.Count) file(s)$hostText ($($files -join ', ')) - human approval required"
        return @{
            Card = (New-PendingReviewCard -Key "$WindowKey/$Group" -Project $Project `
                -Operation 'Upload' -Context $ctx -Files $files -Group $Group)
        }
    }

    # Never log raw prompt labels; report only sanitized control metadata.
    $ctx = "Confirmation card ($($options.Count) options) - review in Antigravity native permissions"
    return @{
        Card = (New-PendingReviewCard -Key "$WindowKey/$Group" -Project $Project `
            -Operation 'Confirmation' -Context $ctx -Group $Group)
    }
}

function Inspect-StandaloneCard($Items, [string] $Project = 'Unknown project', [string] $WindowKey = '0') {
    $visible = @($Items | Where-Object { -not $_.Current.IsOffscreen })
    $buttons = @($visible | Where-Object { $_.Current.ControlType -eq $type::Button })
    $submit = @($buttons | Where-Object { $_.Current.Name -cmatch $submitPattern })
    $decline = @($buttons | Where-Object { $_.Current.Name -ceq 'Decline' })
    if ($submit.Count -gt 1 -or $decline.Count -gt 1 -or
        ($visible | Where-Object { $_.Current.ControlType -eq $type::RadioButton })) {
        return @{
            IsBoundary = $true
            Card = (New-PendingReviewCard -Key "$WindowKey/standalone/ambiguous" -Project $Project `
                -Operation 'Unknown (Ambiguous)' -Context 'Ambiguous standalone controls; review manually in Antigravity' `
                -IsAmbiguous $true)
        }
    }
    if ($buttons.Count -ne 2 -or $submit.Count -ne 1 -or $decline.Count -ne 1 -or
        -not $submit[0].Current.IsEnabled -or -not $decline[0].Current.IsEnabled) { return }

    $labels = @($visible | Where-Object { $_.Current.ControlType -eq $type::Text } |
        ForEach-Object { ($_.Current.Name -replace '\s*[\r\n]+\s*', ' ').Trim() } |
        Where-Object { $_ -and $_ -cne 'Decline' -and $_ -cnotmatch $submitPattern } |
        Select-Object -Unique)

    $joined = $labels -join ' '
    if ($joined -match $sqlDangerPattern) {
        return @{
            Card = (New-PendingReviewCard -Key "$WindowKey/standalone/sql" -Project $Project `
                -Operation 'Destructive SQL' -Context 'Destructive SQL safeguard active; manual review required (query redacted)')
        }
    }

    $files = @(Get-RequestedUploadFiles $labels)
    if ($files.Count) {
        $destHost = Get-SanitizedHost $joined
        $hostText = if ($destHost) { " to $destHost" } else { '' }
        $ctx = "Upload $($files.Count) file(s)$hostText ($($files -join ', ')) - explicit human approval required"
        return @{
            Card = (New-PendingReviewCard -Key "$WindowKey/standalone/upload/$($files -join ',')" -Project $Project `
                -Operation 'Upload' -Context $ctx -Files $files)
        }
    }

    return @{
        Card = (New-PendingReviewCard -Key "$WindowKey/standalone/unknown" -Project $Project `
            -Operation 'Unknown' -Context 'Unclassified Decline/Submit prompt; left pending for human review')
    }
}

function Format-SafeLogEntry($Card) {
    return ('[{0:HH:mm:ss}] PENDING REVIEW | Project="{1}" | Operation="{2}" | {3}' -f `
        (Get-Date), $Card.Project, $Card.Operation, $Card.Context)
}

function Write-ReviewSnapshot([string] $State, [object[]] $Cards, [string] $Path) {
    $payload = [pscustomobject]@{
        UpdatedUtc   = [DateTime]::UtcNow.ToString('o')
        Status       = $State
        AutoSubmit   = $false
        PendingCount = $Cards.Count
        Pending      = @($Cards | Select-Object -First 5 | ForEach-Object {
            [pscustomobject]@{
                Project   = $_.Project
                Operation = $_.Operation
                Context   = $_.Context
                Status    = $_.Status
            }
        })
    }
    $json = $payload | ConvertTo-Json -Depth 4 -Compress
    $tmp = "$Path.tmp.$PID"
    try {
        [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-ReviewPass($Windows, [bool] $IsPaused, [System.Collections.Generic.HashSet[string]] $NotifiedKeys) {
    if ($IsPaused) {
        return [pscustomobject]@{
            Paused        = $true
            Cards         = @()
            Notifications = @()
            AutoSubmitted = 0
        }
    }
    $found = @()
    $notifications = @()
    foreach ($win in $Windows) {
        foreach ($card in $win.Cards) {
            $found += $card
            if ($NotifiedKeys.Add($card.Key)) {
                $notifications += (Format-SafeLogEntry $card)
            }
        }
    }
    return [pscustomobject]@{
        Paused        = $false
        Cards         = $found
        Notifications = $notifications
        AutoSubmitted = 0
    }
}

$restrictFiles = $FileName.Count -gt 0
$pendingFilter = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($name in ($FileName -split ',')) {
    if ($name -cnotmatch $manualFilePattern) { throw 'Specify exact basenames without paths or wildcards.' }
    [void] $pendingFilter.Add($name)
}

if ($Background) {
    if (-not $Watch) { throw 'Use -Background together with -Watch.' }
    $logDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('antigravity-review-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $logDirectory | Out-Null
    $activityLog = Join-Path $logDirectory 'activity.log'
    $errorLog = Join-Path $logDirectory 'errors.log'
    $arguments = @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $PSCommandPath),
        '-Minutes', [string] $Minutes, '-Watch')
    if ($restrictFiles) { $arguments += @('-FileName', ($pendingFilter -join ',')) }
    if ($ConfigPath) { $arguments += @('-ConfigPath', ('"{0}"' -f $ConfigPath)) }
    $launch = @{
        FilePath               = (Get-Process -Id $PID).Path
        ArgumentList           = $arguments
        WindowStyle            = 'Hidden'
        PassThru               = $true
        RedirectStandardOutput = $activityLog
        RedirectStandardError  = $errorLog
    }
    $watcher = Start-Process @launch
    [pscustomobject]@{
        ProcessId       = $watcher.Id
        Mode            = 'notify_only'
        DurationMinutes = $Minutes
        ActivityLog     = $activityLog
        ErrorLog        = $errorLog
    }
    return
}

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$element = [System.Windows.Automation.AutomationElement]
$type = [System.Windows.Automation.ControlType]

if ($SelfTest) {
    if ($Watch -or $Background -or $Pause -or $Resume -or $Stop -or $FileName.Count) {
        throw '-SelfTest only runs the built-in checks.'
    }

    function New-TestControl($ControlType, [string] $Name, [string] $Id = '', [bool] $Enabled = $true,
        [bool] $Offscreen = $false) {
        $obj = [pscustomobject]@{
            Current = [pscustomobject]@{
                ControlType  = $ControlType
                Name         = $Name
                AutomationId = $Id
                IsEnabled    = $Enabled
                IsOffscreen  = $Offscreen
            }
        }
        $obj | Add-Member -MemberType ScriptMethod -Name TryGetCurrentPattern -Value {
            throw 'SECURITY FAILURE: Attempted to acquire UI Automation action pattern during review.'
        }
        return $obj
    }

    # 1. Static guard: script must contain zero Invoke() or Select() automation calls.
    $selfText = Get-Content -LiteralPath $PSCommandPath -Raw -Encoding UTF8
    if ($selfText -match '\.Submission\.Invoke\s*\(' -or $selfText -match '\.Selection\.Select\s*\(') {
        throw 'SECURITY FAILURE: Automatic submission or selection code detected.'
    }

    # 2. Ambiguous controls (multiple submits, multiple radio groups) stay pending and flagged.
    $submit = New-TestControl $type::Button ('Submit ' + [char]0x21B5)
    $skip = New-TestControl $type::Button 'Skip'
    $no = New-TestControl $type::RadioButton '2 No' 'ask-opt-cmd-__write_in__'
    $yes = New-TestControl $type::RadioButton '1 Yes, allow this time' 'ask-opt-cmd-1'
    $otherYes = New-TestControl $type::RadioButton '1 Yes' 'ask-opt-other-1'

    $ambigSubmit = Inspect-CardControls @($yes, $no, $submit, $submit) 'ask-opt-cmd' 'repo-alpha' 'win1'
    if (-not $ambigSubmit.IsBoundary -or -not $ambigSubmit.Card.IsAmbiguous -or $ambigSubmit.Card.AutoSubmitAllowed) {
        throw 'Multiple Submit buttons must be flagged ambiguous and never auto-submitted.'
    }
    $ambigGroup = Inspect-CardControls @($yes, $no, $otherYes, $submit) 'ask-opt-cmd' 'repo-alpha' 'win1'
    if (-not $ambigGroup.IsBoundary -or -not $ambigGroup.Card.IsAmbiguous -or $ambigGroup.Card.AutoSubmitAllowed) {
        throw 'Multiple radio groups must be flagged ambiguous and never auto-submitted.'
    }

    # 3. Upload prompt requires explicit human approval and preserves filenames/host only.
    $question = 'Allow upload "01_example.png", "02_cover.png" to https://www.carousell.sg?'
    $details = 'Files: 01_example.png, 02_cover.png To: https://www.carousell.sg/sell/123/?token=SYNTHETIC_SECRET_999'
    $plainSubmit = New-TestControl $type::Button 'Submit'
    $decline = New-TestControl $type::Button 'Decline'
    $uploadItems = @($plainSubmit, $decline, (New-TestControl $type::Text $question), (New-TestControl $type::Text $details))
    $uploadRes = Inspect-StandaloneCard $uploadItems 'shop-project' 'win2'
    if ($uploadRes.Card.Operation -cne 'Upload' -or -not $uploadRes.Card.RequiresHumanApproval -or $uploadRes.Card.AutoSubmitAllowed) {
        throw 'Upload prompt must be classified as Upload requiring explicit human approval.'
    }
    if ($uploadRes.Card.Context -match 'SYNTHETIC_SECRET_999') {
        throw 'Sensitive query string leaked into upload context summary.'
    }

    # 4. Destructive SQL safeguard preserves SQL warning while redacting raw query text.
    $sqlText = New-TestControl $type::Text 'This SQL includes destructive operations: DROP TABLE users; -- SECRET_TOKEN_XYZ'
    $sqlRes = Inspect-StandaloneCard @($plainSubmit, $decline, $sqlText) 'billing-db' 'win3'
    if ($sqlRes.Card.Operation -cne 'Destructive SQL' -or -not $sqlRes.Card.RequiresHumanApproval -or $sqlRes.Card.AutoSubmitAllowed) {
        throw 'Destructive SQL must be classified as Destructive SQL requiring manual review.'
    }
    if ($sqlRes.Card.Context -match 'DROP TABLE' -or $sqlRes.Card.Context -match 'SECRET_TOKEN_XYZ') {
        throw 'Sensitive SQL prompt content leaked into context summary.'
    }

    # 5. Generic confirmation card redacts raw prompt content.
    $secretLabel = New-TestControl $type::Text 'Run command with API_KEY=SYNTHETIC_KEY_12345'
    $confirmRes = Inspect-CardControls @($yes, $no, $skip, $submit, $secretLabel) 'ask-opt-cmd' 'repo-beta' 'win4'
    if ($confirmRes.Card.Operation -cne 'Confirmation' -or $confirmRes.Card.AutoSubmitAllowed -or
        $confirmRes.Card.Context -match 'SYNTHETIC_KEY_12345') {
        throw 'Confirmation card must redact sensitive prompt content and never auto-submit.'
    }

    # 6. Multi-window pass and paused operation verification.
    $notified = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $simWindows = @(
        [pscustomobject]@{ Project = 'shop-project'; Cards = @($uploadRes.Card) },
        [pscustomobject]@{ Project = 'billing-db'; Cards = @($sqlRes.Card) },
        [pscustomobject]@{ Project = 'repo-beta'; Cards = @($confirmRes.Card) }
    )
    $pausedPass = Invoke-ReviewPass $simWindows $true $notified
    if (-not $pausedPass.Paused -or $pausedPass.Notifications.Count -ne 0 -or $pausedPass.AutoSubmitted -ne 0) {
        throw 'Paused mode must suppress notifications and never auto-submit.'
    }
    $activePass = Invoke-ReviewPass $simWindows $false $notified
    if ($activePass.Cards.Count -ne 3 -or $activePass.Notifications.Count -ne 3 -or $activePass.AutoSubmitted -ne 0) {
        throw 'Active multi-window pass must report all 3 pending cards with 0 auto-submissions.'
    }
    $repeatPass = Invoke-ReviewPass $simWindows $false $notified
    if ($repeatPass.Notifications.Count -ne 0 -or $repeatPass.AutoSubmitted -ne 0) {
        throw 'Already-notified cards should not duplicate notifications or auto-submit.'
    }

    # 7. Project title sanitization.
    if ((Get-SanitizedProjectName 'my-app - Google Antigravity') -cne 'my-app') {
        throw 'Project name extraction failed.'
    }

    Write-Output 'Passed: review-only classification, ambiguous controls, multi-window tracking, uploads, SQL safeguards, log redaction, paused mode, and zero automatic submission.'
    return
}

$config = Get-ReviewConfig $ConfigPath
$scope = [System.Windows.Automation.TreeScope]::Descendants
$radioCondition = [System.Windows.Automation.PropertyCondition]::new(
    $element::ControlTypeProperty, $type::RadioButton)
$cardCondition = [System.Windows.Automation.OrCondition]::new(
    $radioCondition,
    [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, $type::Button),
    [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, $type::Text))
$submitNameConditions = [System.Windows.Automation.Condition[]] @($submitNames | ForEach-Object {
    [System.Windows.Automation.PropertyCondition]::new($element::NameProperty, $_)
})
$submitCondition = [System.Windows.Automation.AndCondition]::new(
    [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, $type::Button),
    [System.Windows.Automation.OrCondition]::new($submitNameConditions))

function Get-AntigravityWindows {
    $expectedPath = Join-Path $env:LOCALAPPDATA 'Programs\antigravity\Antigravity.exe'
    $processes = @(Get-Process -Name Antigravity -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -eq $expectedPath })
    if (-not $processes.Count) { return @() }

    $processIds = @($processes.Id)
    $seen = [System.Collections.Generic.HashSet[IntPtr]]::new()
    $windows = @()
    foreach ($process in $processes) {
        $handle = $process.MainWindowHandle
        if ($handle -ne [IntPtr]::Zero -and $seen.Add($handle)) {
            $windows += $element::FromHandle($handle)
        }
    }
    $root = $element::RootElement
    $any = [System.Windows.Automation.Condition]::TrueCondition
    foreach ($window in $root.FindAll([System.Windows.Automation.TreeScope]::Children, $any)) {
        if ($window.Current.ProcessId -notin $processIds) { continue }
        $handle = [IntPtr] $window.Current.NativeWindowHandle
        if ($handle -ne [IntPtr]::Zero -and $seen.Add($handle)) { $windows += $window }
    }
    return $windows
}

function Find-PendingCardsInWindow($Window) {
    $seenGroups = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $windowHandle = [string] $Window.Current.NativeWindowHandle
    $project = Get-SanitizedProjectName $Window.Current.Name
    $cards = @()

    foreach ($option in $Window.FindAll($scope, $radioCondition)) {
        if ($option.Current.IsOffscreen -or -not $option.Current.IsEnabled -or
            $option.Current.Name -notmatch $yesPattern) { continue }
        $group = $optionPattern.Match($option.Current.AutomationId).Groups['group'].Value
        if (-not $group -or -not $seenGroups.Add($group)) { continue }

        $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
        for ($parent = $walker.GetParent($option);
            $parent -and -not [System.Windows.Automation.Automation]::Compare($parent, $Window);
            $parent = $walker.GetParent($parent)) {
            $items = $parent.FindAll($scope, $cardCondition)
            $inspected = Inspect-CardControls $items $group $project $windowHandle
            if (-not $inspected) { continue }
            if ($inspected.Card) { $cards += $inspected.Card }
            break
        }
    }

    foreach ($submit in $Window.FindAll($scope, $submitCondition)) {
        if ($submit.Current.IsOffscreen -or -not $submit.Current.IsEnabled) { continue }
        $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
        for ($parent = $walker.GetParent($submit);
            $parent -and -not [System.Windows.Automation.Automation]::Compare($parent, $Window);
            $parent = $walker.GetParent($parent)) {
            $inspected = Inspect-StandaloneCard $parent.FindAll($scope, $cardCondition) $project $windowHandle
            if (-not $inspected) { continue }
            if ($inspected.Card) { $cards += $inspected.Card }
            break
        }
    }

    if ($restrictFiles) {
        $cards = @($cards | Where-Object {
            $_.Files.Count -eq 0 -or (@($_.Files | Where-Object { $pendingFilter.Contains($_) }).Count -gt 0)
        })
    }
    return $cards
}

if (-not $Watch) {
    $windows = @(Get-AntigravityWindows)
    if (-not $windows.Count) { Write-Output 'Review preview: no Antigravity window found on this desktop.'; return }
    $count = 0
    foreach ($window in $windows) {
        foreach ($card in (Find-PendingCardsInWindow $window)) {
            $count++
            Write-Output (Format-SafeLogEntry $card)
        }
    }
    if (-not $count) { Write-Output 'Review preview: no pending confirmation card is visible in Antigravity.' }
    return
}

$mutex = [System.Threading.Mutex]::new($false, $mutexName)
$ownsMutex = $false
$stopSignal = $null
$pauseSignal = $null
$notified = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
try {
    try { $ownsMutex = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw 'A review watcher is already active.' }

    $stopSignal = [System.Threading.EventWaitHandle]::new(
        $false, [System.Threading.EventResetMode]::ManualReset, $stopEventName)
    $pauseSignal = [System.Threading.EventWaitHandle]::new(
        $false, [System.Threading.EventResetMode]::ManualReset, $pauseEventName)

    Write-Output "Review watcher started (notify-only, auto-submit disabled) for $Minutes minutes."
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $pollMs = [int]($config.PollIntervalSeconds * 1000)

    while ($clock.Elapsed.TotalMinutes -lt $Minutes -and -not $stopSignal.WaitOne(0)) {
        $isPaused = $pauseSignal.WaitOne(0)
        if ($isPaused) {
            Write-ReviewSnapshot 'PAUSED' @() $statusFilePath
            [void] $stopSignal.WaitOne($pollMs)
            continue
        }

        $windowEntries = @()
        try {
            $windows = @(Get-AntigravityWindows)
        } catch [System.Windows.Automation.ElementNotAvailableException] {
            $windows = @()
        }
        foreach ($window in $windows) {
            try {
                $cards = @(Find-PendingCardsInWindow $window)
                if ($cards.Count) {
                    $windowEntries += [pscustomobject]@{ Cards = $cards }
                }
            } catch [System.Windows.Automation.ElementNotAvailableException] {
                # Window or card refreshed during inspection; retry on next poll.
            }
        }

        $pass = Invoke-ReviewPass $windowEntries $false $notified
        Write-ReviewSnapshot 'WATCHING' $pass.Cards $statusFilePath
        if ($config.NotifyOnPending) {
            foreach ($line in $pass.Notifications) { Write-Output $line }
        }
        [void] $stopSignal.WaitOne($pollMs)
    }

    Write-ReviewSnapshot 'OFF' @() $statusFilePath
    Write-Output "Review watch ended. Notified on $($notified.Count) pending card(s). Auto-submitted: 0."
} finally {
    if ($pauseSignal) { $pauseSignal.Dispose() }
    if ($stopSignal) { $stopSignal.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
