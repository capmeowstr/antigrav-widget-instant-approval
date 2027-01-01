[CmdletBinding()]
param(
    [string[]] $FileName = @(),
    [ValidateRange(1, 60)]
    [int] $Minutes = 60,
    [switch] $Approve,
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
    if ($Approve -or $Background -or $Resume -or $Stop -or $SelfTest -or $FileName.Count) {
        throw 'Use -Pause by itself.'
    }
    if (-not (Set-NamedSignal $pauseEventName $true)) {
        throw 'No active approval watcher is running.'
    }
    return
}

if ($Resume) {
    if ($Approve -or $Background -or $Pause -or $Stop -or $SelfTest -or $FileName.Count) {
        throw 'Use -Resume by itself.'
    }
    if (-not (Set-NamedSignal $pauseEventName $false)) {
        throw 'No active approval watcher is running.'
    }
    return
}

if ($Stop) {
    if ($Approve -or $Background -or $Pause -or $Resume -or $SelfTest -or $FileName.Count) {
        throw 'Use -Stop by itself.'
    }
    if (Set-NamedSignal $stopEventName $true) {
        return
    }

    # A watcher launched before the stop signal was added has no event to signal.
    $scriptArgument = '(?i)(?:^|\s)-File\s+"' + [regex]::Escape($PSCommandPath) + '"(?=\s|$)'
    $currentSession = (Get-Process -Id $PID).SessionId
    Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe' OR Name = 'powershell.exe'" |
        Where-Object {
            $_.SessionId -eq $currentSession -and $_.CommandLine -match $scriptArgument -and
            $_.CommandLine -match '(?i)\s-Approve(?:\s|$)'
        } | ForEach-Object { Stop-Process -Id $_.ProcessId -ErrorAction Stop }
    return
}

$manualFilePattern = '\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z'
$optionPattern = [regex] '\A(?<group>ask-opt-.+)-(?:[1-9][0-9]*|__write_in__)\z'
$yesPattern = '(?i)\A\s*(?:[0-9]+[.)]?\s+)?yes\b'
$submitNames = @('Submit', ('Submit ' + [char]0x21B5), ('Submit' + [char]0x21B5))
$submitPattern = '\ASubmit(?:\s*' + [char]0x21B5 + ')?\z'
$sqlDangerPattern = '(?i)\b(?:DROP\s+(?:TABLE|DATABASE|SCHEMA|INDEX|VIEW)|DELETE\s+FROM|TRUNCATE\s+TABLE|ALTER\s+TABLE|GRANT\s+|REVOKE\s+|UPDATE\s+[A-Za-z0-9_."`\[\]]+\s+SET\b)|destructive\s+operations'

function Get-ApprovalConfig([string] $Path) {
    $cfg = [pscustomobject]@{
        AllowedProjects = @()
        MaxMinutes      = 60
    }
    $resolved = if ($Path) { $Path } else { Join-Path $PSScriptRoot 'approval.config.json' }
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        return $cfg
    }
    $raw = Get-Content -LiteralPath $resolved -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($raw.allowedProjects) {
        $cfg.AllowedProjects = @($raw.allowedProjects | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    }
    if ($raw.maxMinutes -and [int]$raw.maxMinutes -ge 1 -and [int]$raw.maxMinutes -le 60) {
        $cfg.MaxMinutes = [int]$raw.maxMinutes
    }
    return $cfg
}

function Get-ProjectNameFromTitle([string] $WindowTitle) {
    if ([string]::IsNullOrWhiteSpace($WindowTitle)) { return '' }
    $clean = ($WindowTitle -replace '[\r\n\t]+', ' ').Trim()
    $clean = $clean -replace '\s*[-\u2013\u2014|]\s*(?:Google\s+)?Antigravity.*$', ''
    return $clean.Trim()
}

function Test-ProjectAllowed([string] $WindowTitle, [string[]] $AllowedProjects) {
    if (-not $AllowedProjects -or $AllowedProjects.Count -eq 0) { return $true }
    $project = Get-ProjectNameFromTitle $WindowTitle
    if (-not $project) { return $false }
    foreach ($allowed in $AllowedProjects) {
        if ($project -ieq $allowed) { return $true }
    }
    return $false
}

function Test-DestructiveSqlLabels([string[]] $Labels) {
    if (-not $Labels -or $Labels.Count -eq 0) { return $false }
    $joined = ($Labels -join ' ')
    return ($joined -match $sqlDangerPattern)
}

function Find-CardControls($Items, [string] $Group) {
    $visible = @($Items | Where-Object { -not $_.Current.IsOffscreen })
    $options = @($Items | Where-Object { $_.Current.ControlType -eq $type::RadioButton -and
        $optionPattern.IsMatch($_.Current.AutomationId) })
    $otherOptions = @($options | Where-Object {
        $optionPattern.Match($_.Current.AutomationId).Groups['group'].Value -cne $Group
    })
    if ($otherOptions.Count) { return @{ IsBoundary = $true } }

    $yesOptions = @($options | Where-Object { $_.Current.IsEnabled -and
        -not $_.Current.IsOffscreen -and $_.Current.Name -match $yesPattern })
    $buttons = @($visible | Where-Object { $_.Current.ControlType -eq $type::Button })
    $submit = @($buttons | Where-Object { $_.Current.Name -cmatch $submitPattern })
    if ($yesOptions.Count -eq 0 -or $submit.Count -eq 0) { return }
    if ($submit.Count -gt 1) { return @{ IsBoundary = $true } }

    # A second option or the card's Skip button distinguishes the form from a nearby Submit button.
    if ($options.Count -lt 2 -and -not ($buttons | Where-Object { $_.Current.Name -ceq 'Skip' })) { return }

    # Preserve destructive SQL safeguard even on Yes/Submit radio confirmation cards.
    $labels = @($visible | Where-Object { $_.Current.ControlType -eq $type::Text } |
        ForEach-Object { ($_.Current.Name -replace '\s*[\r\n]+\s*', ' ').Trim() } |
        Where-Object { $_ })
    if (Test-DestructiveSqlLabels $labels) { return @{ IsBoundary = $true } }

    $yes = $yesOptions | Where-Object { $_.Current.Name -match '\A\s*(?:[0-9]+[.)]?\s+)?Yes, allow this time\s*\z' } |
        Select-Object -First 1
    if (-not $yes) { $yes = $yesOptions[0] }
    return @{ Yes = $yes; Submit = $submit[0] }
}

function Get-RequestedUploadFiles([string[]] $Labels) {
    $fileToken = '"([^<>:"/\\|?*\x00-\x1f]+)"'
    $questions = @($Labels | Where-Object {
        $_ -cmatch ('\AAllow upload ' + $fileToken + '(?:, ' + $fileToken + ')* to https?://\S+\?\z')
    } | Select-Object -Unique)
    if ($questions.Count -ne 1) { return }

    $files = @([regex]::Matches($questions[0], $fileToken) | ForEach-Object { $_.Groups[1].Value })
    $label = if ($files.Count -eq 1) { 'File' } else { 'Files' }
    $prefix = '{0}: {1} To: ' -f $label, ($files -join ', ')
    if ($Labels | Where-Object { $_.StartsWith($prefix, [StringComparison]::Ordinal) }) { return $files }
}

function Find-StandaloneUploadControls($Items) {
    $visible = @($Items | Where-Object { -not $_.Current.IsOffscreen })
    $buttons = @($visible | Where-Object { $_.Current.ControlType -eq $type::Button })
    $submit = @($buttons | Where-Object { $_.Current.Name -cmatch $submitPattern })
    $decline = @($buttons | Where-Object { $_.Current.Name -ceq 'Decline' })
    if ($submit.Count -gt 1 -or $decline.Count -gt 1 -or
        ($visible | Where-Object { $_.Current.ControlType -eq $type::RadioButton })) {
        return @{ IsBoundary = $true }
    }
    if ($buttons.Count -ne 2 -or $submit.Count -ne 1 -or $decline.Count -ne 1 -or
        -not $submit[0].Current.IsEnabled -or -not $decline[0].Current.IsEnabled) { return }

    $labels = @($visible | Where-Object { $_.Current.ControlType -eq $type::Text } |
        ForEach-Object { ($_.Current.Name -replace '\s*[\r\n]+\s*', ' ').Trim() } |
        Where-Object { $_ -and $_ -cne 'Decline' -and $_ -cnotmatch $submitPattern } |
        Select-Object -Unique)
    if (Test-DestructiveSqlLabels $labels) { return @{ IsBoundary = $true } }

    $carousell = 'https://(?:www\.)?carousell\.sg'
    $question = @($labels | Where-Object { $_ -cmatch ('\AAllow upload .* to ' + $carousell + '/?\?\z') })
    $details = @($labels | Where-Object { $_ -cmatch ('\AFiles?: .* To: ' + $carousell + '(?:/\S*)?\z') })
    if ($labels.Count -ne 2 -or $question.Count -ne 1 -or $details.Count -ne 1) { return }

    $files = @(Get-RequestedUploadFiles $labels)
    if (-not $files.Count) { return }
    return @{ Submit = $submit[0]; Files = $files; Question = $question[0]; Details = $details[0] }
}

$restrictFiles = $FileName.Count -gt 0
$pending = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($name in ($FileName -split ',')) {
    if ($name -cnotmatch $manualFilePattern) { throw 'Specify exact basenames without paths or wildcards.' }
    [void] $pending.Add($name)
}

if ($Background) {
    if (-not $Approve) { throw 'Use -Background together with -Approve.' }
    $logDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('tencent-approval-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $logDirectory | Out-Null
    $activityLog = Join-Path $logDirectory 'activity.log'
    $errorLog = Join-Path $logDirectory 'errors.log'
    $arguments = @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $PSCommandPath),
        '-Minutes', [string] $Minutes, '-Approve')
    if ($restrictFiles) { $arguments += @('-FileName', ($pending -join ',')) }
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
    if ($Approve -or $Background -or $Pause -or $Resume -or $Stop -or $FileName.Count) {
        throw '-SelfTest only runs the built-in checks.'
    }

    function New-TestControl($ControlType, [string] $Name, [string] $Id = '', [bool] $Enabled = $true,
        [bool] $Offscreen = $false) {
        [pscustomobject]@{ Current = [pscustomobject]@{
            ControlType  = $ControlType
            Name         = $Name
            AutomationId = $Id
            IsEnabled    = $Enabled
            IsOffscreen  = $Offscreen
        } }
    }

    $submit = New-TestControl $type::Button ('Submit ' + [char]0x21B5)
    $skip = New-TestControl $type::Button 'Skip'
    $no = New-TestControl $type::RadioButton '2 No (tell the agent what to do instead)' 'ask-opt-carousell-__write_in__'
    $yes = New-TestControl $type::RadioButton '1 Yes, allow this time' 'ask-opt-carousell-1'
    $carousell = Find-CardControls @($yes, $no, $skip, $submit) 'ask-opt-carousell'
    if ($carousell.Yes -ne $yes -or $carousell.Submit -ne $submit) { throw 'Carousell card should match.' }

    $yesSecond = New-TestControl $type::RadioButton '2 Yes' 'ask-opt-command-2'
    $noFirst = New-TestControl $type::RadioButton '1 No' 'ask-opt-command-1'
    $command = Find-CardControls @($noFirst, $yesSecond, $submit) 'ask-opt-command'
    if ($command.Yes -ne $yesSecond) { throw 'A Yes option in the second position should match.' }

    $yesAlways = New-TestControl $type::RadioButton '3 Yes, always allow' 'ask-opt-carousell-3'
    $alternative = Find-CardControls @($yesAlways, $yes, $no, $submit) 'ask-opt-carousell'
    if ($alternative.Yes -ne $yes) { throw 'The one-time Yes should take precedence.' }

    # Destructive SQL must be rejected on both Yes/Submit radio cards AND standalone cards.
    $sqlDrop = New-TestControl $type::Text 'Run SQL: DROP TABLE users;'
    $sqlUpdate = New-TestControl $type::Text 'Run SQL: UPDATE accounts SET role = ''admin'';'
    if ((Find-CardControls @($yes, $no, $submit, $sqlDrop) 'ask-opt-carousell').Yes -or
        (Find-CardControls @($yes, $no, $submit, $sqlUpdate) 'ask-opt-carousell').Yes) {
        throw 'Destructive SQL must be rejected even on Yes/Submit radio cards.'
    }

    $text = New-TestControl $type::Text 'Yes, allow this time'
    $yesterday = New-TestControl $type::RadioButton 'Yesterday' 'ask-opt-carousell-1'
    $hidden = New-TestControl $type::RadioButton 'Yes' 'ask-opt-carousell-1' $true $true
    $disabled = New-TestControl $type::RadioButton 'Yes' 'ask-opt-carousell-1' $false
    $unrelated = New-TestControl $type::RadioButton 'Yes' 'preferences-1'
    foreach ($other in @($text, $yesterday, $hidden, $disabled, $unrelated)) {
        if (Find-CardControls @($other, $no, $skip, $submit) 'ask-opt-carousell') {
            throw "The card should not match option '$($other.Current.Name)' with ID '$($other.Current.AutomationId)'."
        }
    }
    if ((Find-CardControls @($yes, $submit) 'ask-opt-carousell') -or
        (Find-CardControls @($yes, $no, $skip) 'ask-opt-carousell') -or
        (Find-CardControls @($yes, $no, $yesSecond, $submit) 'ask-opt-carousell').Yes -or
        (Find-CardControls @($yes, $no, $submit, $submit) 'ask-opt-carousell').Yes) {
        throw 'A missing or unrelated Submit button should not match.'
    }

    $question = 'Allow upload "01_example.png", "02_cover.png" to https://www.carousell.sg?'
    $details = 'Files: 01_example.png, 02_cover.png To: https://www.carousell.sg/sell/123/'
    $files = @(Get-RequestedUploadFiles @($question, $details))
    if (($files -join ', ') -cne '01_example.png, 02_cover.png' -or
        (Get-RequestedUploadFiles @($question, $details.Replace('02_cover.png', 'another.png')))) {
        throw 'The optional exact file filter should only read confirmed filenames.'
    }

    $plainSubmit = New-TestControl $type::Button 'Submit'
    $decline = New-TestControl $type::Button 'Decline'
    $uploadQuestion = New-TestControl $type::Text $question
    $uploadDetails = New-TestControl $type::Text $details
    $standaloneItems = @($plainSubmit, $decline, $uploadQuestion, $uploadDetails)
    $standalone = Find-StandaloneUploadControls $standaloneItems
    if ($standalone.Submit -ne $plainSubmit -or ($standalone.Files -join ', ') -cne ($files -join ', ')) {
        throw 'A standalone Carousell upload should match and retain its filenames.'
    }
    $sqlWarning = New-TestControl $type::Text 'This SQL includes destructive operations (DROP, DELETE, TRUNCATE or UPDATE without WHERE).'
    $wrongDomain = New-TestControl $type::Text ($details.Replace('carousell.sg', 'carousell.sg.example.com'))
    $disabledSubmit = New-TestControl $type::Button 'Submit' '' $false
    if ((Find-StandaloneUploadControls @($plainSubmit, $decline, $sqlWarning)).Submit -or
        (Find-StandaloneUploadControls ($standaloneItems + $sqlWarning)).Submit -or
        (Find-StandaloneUploadControls @($plainSubmit, $decline, $uploadQuestion, $wrongDomain)) -or
        (Find-StandaloneUploadControls @($disabledSubmit, $decline, $uploadQuestion, $uploadDetails)) -or
        (Find-StandaloneUploadControls ($standaloneItems + $submit)).Submit -or
        (Find-StandaloneUploadControls ($standaloneItems + $yes)).Submit) {
        throw 'A destructive, unrelated, disabled, ambiguous, or radio-option card should not match as a standalone upload.'
    }

    # Optional project filter checks
    if (-not (Test-ProjectAllowed 'my-game - Antigravity' @()) -or
        -not (Test-ProjectAllowed 'my-game - Google Antigravity' @('my-game')) -or
        (Test-ProjectAllowed 'other-repo - Google Antigravity' @('my-game'))) {
        throw 'Optional allowedProjects filter failed.'
    }

    Write-Output 'Passed: instant Yes/Submit approval, Carousell uploads, destructive SQL safeguards (radio + standalone), and optional project filter.'
    return
}

$config = Get-ApprovalConfig $ConfigPath
if ($Minutes -gt $config.MaxMinutes) { $Minutes = $config.MaxMinutes }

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
    if (-not $processes.Count) { return }

    $processIds = @($processes.Id)
    $seen = [System.Collections.Generic.HashSet[IntPtr]]::new()
    foreach ($process in $processes) {
        $handle = $process.MainWindowHandle
        if ($handle -ne [IntPtr]::Zero -and $seen.Add($handle)) {
            $win = $element::FromHandle($handle)
            if (Test-ProjectAllowed $win.Current.Name $config.AllowedProjects) { $win }
        }
    }
    # Antigravity can open additional chat windows under the same process.
    $root = $element::RootElement
    $any = [System.Windows.Automation.Condition]::TrueCondition
    foreach ($window in $root.FindAll([System.Windows.Automation.TreeScope]::Children, $any)) {
        if ($window.Current.ProcessId -notin $processIds) { continue }
        $handle = [IntPtr] $window.Current.NativeWindowHandle
        if ($handle -ne [IntPtr]::Zero -and $seen.Add($handle)) {
            if (Test-ProjectAllowed $window.Current.Name $config.AllowedProjects) { $window }
        }
    }
}

function Find-ConfirmationCards($Window, [string] $OnlyGroup = '') {
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $windowHandle = $Window.Current.NativeWindowHandle
    foreach ($option in $Window.FindAll($scope, $radioCondition)) {
        if ($option.Current.IsOffscreen -or -not $option.Current.IsEnabled -or
            $option.Current.Name -notmatch $yesPattern) { continue }
        $group = $optionPattern.Match($option.Current.AutomationId).Groups['group'].Value
        if (-not $group -or ($OnlyGroup -and $group -cne $OnlyGroup) -or -not $seen.Add($group)) { continue }

        $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
        for ($parent = $walker.GetParent($option);
            $parent -and -not [System.Windows.Automation.Automation]::Compare($parent, $Window);
            $parent = $walker.GetParent($parent)) {
            $items = $parent.FindAll($scope, $cardCondition)
            $controls = Find-CardControls $items $group
            if (-not $controls) { continue }
            if ($controls.IsBoundary) { break }

            $files = @()
            if ($restrictFiles) {
                $labels = @($items | Where-Object { $_.Current.ControlType -eq $type::Text } |
                    ForEach-Object { ($_.Current.Name -replace '\s*[\r\n]+\s*', ' ').Trim() })
                $files = @(Get-RequestedUploadFiles $labels)
                if (-not $files.Count -or @($files | Where-Object { -not $pending.Contains($_) }).Count) { break }
            }

            [pscustomobject]@{
                Group  = $group
                Key    = "$windowHandle/$group"
                Files  = $files
                Yes    = $controls.Yes
                Submit = $controls.Submit
            }
            break
        }
    }
}

function Get-ControlPatterns($Card) {
    $selection = $null
    $submission = $null
    if ((-not $Card.Yes -or $Card.Yes.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref] $selection)) -and
        $Card.Submit.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref] $submission)) {
        return [pscustomobject]@{ Selection = $selection; Submission = $submission }
    }
}

function Get-StandaloneUploadCard($Window, $Submit) {
    if ($Submit.Current.IsOffscreen -or -not $Submit.Current.IsEnabled) { return }
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    for ($parent = $walker.GetParent($Submit);
        $parent -and -not [System.Windows.Automation.Automation]::Compare($parent, $Window);
        $parent = $walker.GetParent($parent)) {
        $controls = Find-StandaloneUploadControls $parent.FindAll($scope, $cardCondition)
        if (-not $controls) { continue }
        if ($controls.IsBoundary -or -not [System.Windows.Automation.Automation]::Compare($controls.Submit, $Submit)) { return }
        if ($restrictFiles -and ($controls.Files | Where-Object { -not $pending.Contains($_) })) { return }

        $runtimeId = $Submit.GetRuntimeId() -join '.'
        $key = "$($Window.Current.NativeWindowHandle)/upload/$runtimeId/$($controls.Files.Count)"
        return [pscustomobject]@{
            Key    = $key
            Files  = $controls.Files
            Yes    = $null
            Submit = $Submit
        }
    }
}

function Find-ActionableCards($Window) {
    Find-ConfirmationCards $Window
    foreach ($submit in $Window.FindAll($scope, $submitCondition)) {
        Get-StandaloneUploadCard $Window $submit
    }
}

function Submit-ConfirmationCard($Window, $Card) {
    if ($stopSignal.WaitOne(0) -or $pauseSignal.WaitOne(0) -or $clock.Elapsed.TotalMinutes -ge $Minutes) { return }

    if (-not $Card.Yes) {
        $latest = Get-StandaloneUploadCard $Window $Card.Submit
        if (-not $latest -or $latest.Key -cne $Card.Key) { return }
        $patterns = Get-ControlPatterns $latest
        if (-not $patterns -or $stopSignal.WaitOne(0) -or $pauseSignal.WaitOne(0) -or $clock.Elapsed.TotalMinutes -ge $Minutes) { return }

        $patterns.Submission.Invoke()
        return $latest
    }

    $optionId = $Card.Yes.Current.AutomationId
    $optionName = $Card.Yes.Current.Name
    $patterns = Get-ControlPatterns $Card
    if (-not $patterns -or $stopSignal.WaitOne(0) -or $pauseSignal.WaitOne(0) -or $clock.Elapsed.TotalMinutes -ge $Minutes) { return }
    if (-not $patterns.Selection.Current.IsSelected) { $patterns.Selection.Select() }

    # Antigravity can render a new card after the selection.
    $latest = Find-ConfirmationCards $Window $Card.Group | Select-Object -First 1
    if (-not $latest -or $latest.Key -cne $Card.Key -or
        $latest.Yes.Current.AutomationId -cne $optionId -or $latest.Yes.Current.Name -cne $optionName -or
        -not $latest.Submit.Current.IsEnabled) { return }

    $patterns = Get-ControlPatterns $latest
    if (-not $patterns -or -not $patterns.Selection.Current.IsSelected -or
        $stopSignal.WaitOne(0) -or $pauseSignal.WaitOne(0) -or $clock.Elapsed.TotalMinutes -ge $Minutes) { return }

    $patterns.Submission.Invoke()
    return $latest
}

if (-not $Approve) {
    $windows = @(Get-AntigravityWindows)
    if (-not $windows.Count) { Write-Output 'Preview: no Antigravity window found on this desktop.'; return }
    $count = 0
    foreach ($window in $windows) {
        foreach ($card in (Find-ActionableCards $window)) {
            $count++
            $capability = if (Get-ControlPatterns $card) { 'controls available' } else { 'controls unavailable' }
            $action = if ($card.Yes) { "$($card.Yes.Current.Name) / $($card.Submit.Current.Name)" }
                else { 'Carousell upload / Submit' }
            Write-Output "Preview: $action ($capability)"
        }
    }
    if (-not $count) { Write-Output 'Preview: no matching confirmation card is visible in Antigravity.' }
    return
}

$mutex = [System.Threading.Mutex]::new($false, $mutexName)
$ownsMutex = $false
$stopSignal = $null
$pauseSignal = $null
$submitted = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
try {
    try { $ownsMutex = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw 'An approval run is already active.' }

    $stopSignal = [System.Threading.EventWaitHandle]::new(
        $false, [System.Threading.EventResetMode]::ManualReset, $stopEventName)
    $pauseSignal = [System.Threading.EventWaitHandle]::new(
        $false, [System.Threading.EventResetMode]::ManualReset, $pauseEventName)

    Write-Output "Watching chat confirmation cards in Antigravity for $Minutes minutes."
    if ($restrictFiles) { Write-Output "Approved file filter active ($($pending.Count) file(s))." }

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalMinutes -lt $Minutes -and (-not $restrictFiles -or $pending.Count) -and
        -not $stopSignal.WaitOne(0)) {
        if ($pauseSignal.WaitOne(0)) {
            [void] $stopSignal.WaitOne(500)
            continue
        }
        try {
            $windows = @(Get-AntigravityWindows)
        } catch [System.Windows.Automation.ElementNotAvailableException] {
            $windows = @()
        }
        foreach ($window in $windows) {
            if ($stopSignal.WaitOne(0) -or $pauseSignal.WaitOne(0)) { break }
            try {
                foreach ($card in (Find-ActionableCards $window)) {
                    if ($stopSignal.WaitOne(0) -or $pauseSignal.WaitOne(0)) { break }
                    if ($submitted.Contains($card.Key)) { continue }
                    $latest = Submit-ConfirmationCard $window $card
                    if (-not $latest) { continue }
                    [void] $submitted.Add($card.Key)
                    foreach ($name in $latest.Files) { [void] $pending.Remove($name) }
                    Write-Output ('{0:HH:mm:ss} Submitted confirmation {1}' -f (Get-Date), $submitted.Count)
                }
            } catch [System.Windows.Automation.ElementNotAvailableException] {
                # Antigravity can replace a card during a render. Read a fresh tree next time.
            } catch [System.Windows.Automation.ElementNotEnabledException] {
                # The UI can disable an action between checking and invoking it.
            }
        }
        [void] $stopSignal.WaitOne(1000)
    }

    Write-Output "Watch ended. Submitted $($submitted.Count) confirmation(s)."
} finally {
    if ($pauseSignal) { $pauseSignal.Dispose() }
    if ($stopSignal) { $stopSignal.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
