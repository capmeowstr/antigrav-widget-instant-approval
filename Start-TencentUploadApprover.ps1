[CmdletBinding()]
param(
    [string[]] $FileName = @(),
    [ValidateRange(1, 60)]
    [int] $Minutes = 60,
    [switch] $Approve,
    [switch] $Background,
    [switch] $Stop,
    [switch] $SelfTest
)

$ErrorActionPreference = 'Stop'
$stopEventName = 'Local\TencentUploadApproverStop'

if ($Stop) {
    if ($Approve -or $Background -or $SelfTest -or $FileName.Count) {
        throw 'Use -Stop by itself.'
    }
    $stopSignal = $null
    if ([System.Threading.EventWaitHandle]::TryOpenExisting($stopEventName, [ref] $stopSignal)) {
        try { [void] $stopSignal.Set() }
        finally { $stopSignal.Dispose() }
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

$uuidPattern = '[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}'
if ($SelfTest) {
    $projectName = 'Project: fixture'
    $projectId = '00000000-0000-0000-0000-000000000001'
} else {
    $configPath = Join-Path $PSScriptRoot 'approval.config.json'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        throw 'Copy approval.config.example.json to approval.config.json and set projectName to your Antigravity project name.'
    }
    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $name = [string] $config.projectName
    $projectId = [string] $config.projectId
    if ([string]::IsNullOrWhiteSpace($name) -or $name -ceq 'your-project') {
        throw 'Set projectName in approval.config.json to your Antigravity project name.'
    }
    if ($projectId -and $projectId -notmatch ('\A' + $uuidPattern + '\z')) {
        throw 'Set projectId to a project UUID or leave it empty.'
    }
    $projectName = "Project: $name"
}
$uploadRules = @{
    'Tencent 3D Mesh Generator' = @{
        Origin = 'https://3d.hunyuan.tencent.com'
        Destination = 'https://3d.hunyuan.tencent.com/studio/creation/model/high'
    }
    'Etsy Draft Stager' = @{
        Origin = 'https://www.etsy.com'
        Destination = 'https://www.etsy.com/your/shops/me/listing-editor/create'
        AllowFragment = $true
    }
}
$manualFilePattern = '\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z'
$fileToken = '"([^<>:"/\\|?*\x00-\x1f]+)"'

function Test-UploadProject([string] $Address, [string] $PinnedProjectId = $projectId) {
    $match = [regex]::Match($Address, ('\Ahttps://127\.0\.0\.1:[0-9]+/\?project=(' + $uuidPattern + ')\z'),
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    return $match.Success -and (-not $PinnedProjectId -or $match.Groups[1].Value -eq $PinnedProjectId)
}

function Get-UploadRequest([string] $Question, [string[]] $Labels, [string] $Agent) {
    $rule = $uploadRules[$Agent]
    if (-not $rule) { return }
    $questionPattern = "\AAllow upload ($fileToken(?:, $fileToken)*) to " +
        [regex]::Escape($rule.Origin) + '\?\z'
    $match = [regex]::Match($Question, $questionPattern)
    if (-not $match.Success) { return }

    $files = @([regex]::Matches($match.Groups[1].Value, $fileToken) | ForEach-Object { $_.Groups[1].Value })
    if ($files -contains '.' -or $files -contains '..') { return }
    $label = if ($files.Count -eq 1) { 'File' } else { 'Files' }
    $detailsPrefix = '{0}: {1} To: ' -f $label, ($files -join ', ')
    $destinationPattern = '\A' + [regex]::Escape($rule.Destination)
    if ($rule.AllowFragment) { $destinationPattern += '(?:#[A-Za-z0-9_-]+)?' }
    $destinationPattern += '\z'

    $destinations = @($Labels |
        Where-Object { $_.StartsWith($detailsPrefix, [StringComparison]::Ordinal) } |
        ForEach-Object { $_.Substring($detailsPrefix.Length) } |
        Where-Object { $_ -cmatch $destinationPattern } |
        Select-Object -Unique)
    if ($destinations.Count -eq 1) {
        return [pscustomobject]@{ Files = $files; Destination = $destinations[0] }
    }
}

if ($SelfTest) {
    if ($Approve -or $Background -or $FileName.Count) { throw '-SelfTest only runs the built-in checks.' }
    $otherProject = 'https://127.0.0.1:60001/?project=00000000-0000-0000-0000-000000000002'
    if (-not (Test-UploadProject "https://127.0.0.1:60001/?project=$projectId") -or
        -not (Test-UploadProject "https://127.0.0.1:60002/?project=$projectId") -or
        (Test-UploadProject $otherProject) -or
        -not (Test-UploadProject $otherProject '') -or
        (Test-UploadProject 'https://127.0.0.1:60001/?project=another-project' '') -or
        (Test-UploadProject "https://example.invalid/?project=$projectId")) {
        throw 'Antigravity project scope self-test failed.'
    }
    $etsyAgent = 'Etsy Draft Stager'
    $galleryQuestion = 'Allow upload "02_spec_card.png", "03_angle_side.png", "04_angle_back.png", "05_angle_top.png" to https://www.etsy.com?'
    $galleryDetails = 'Files: 02_spec_card.png, 03_angle_side.png, 04_angle_back.png, 05_angle_top.png To: https://www.etsy.com/your/shops/me/listing-editor/create#media'
    $gallery = Get-UploadRequest $galleryQuestion @($galleryDetails) $etsyAgent
    if (($gallery.Files -join ', ') -cne '02_spec_card.png, 03_angle_side.png, 04_angle_back.png, 05_angle_top.png' -or
        (Get-UploadRequest $galleryQuestion @($galleryDetails.Replace('04_angle_back.png, ', '')) $etsyAgent)) {
        throw 'The Etsy gallery upload card should be recognized.'
    }
    $videoQuestion = 'Allow upload "turntable_360.mp4" to https://www.etsy.com?'
    $videoDetails = 'File: turntable_360.mp4 To: https://www.etsy.com/your/shops/me/listing-editor/create#media'
    $assetNames = @('turntable_360.mp4', 'Delivery Guide.pdf', 'models, STL.zip', 'readme')
    foreach ($assetName in $assetNames) {
        $assetQuestion = $videoQuestion.Replace('turntable_360.mp4', $assetName)
        $assetDetails = $videoDetails.Replace('turntable_360.mp4', $assetName).Replace('#media', '#digital-files')
        $asset = Get-UploadRequest $assetQuestion @($assetDetails) $etsyAgent
        if ($asset.Files.Count -ne 1 -or $asset.Files[0] -cne $assetName) {
            throw 'Etsy single-file upload with an arbitrary extension should be recognized.'
        }
    }
    if ((Get-UploadRequest $videoQuestion @($videoDetails.Replace('/create#media', '/publish')) $etsyAgent) -or
        (Get-UploadRequest $videoQuestion @($videoDetails) 'Tencent 3D Mesh Generator') -or
        (Get-UploadRequest 'Publish the listing?' @($videoDetails) $etsyAgent)) {
        throw 'Etsy draft upload scope self-test failed.'
    }
    $tencentAgent = 'Tencent 3D Mesh Generator'
    $origin = $uploadRules[$tencentAgent].Origin
    $destination = $uploadRules[$tencentAgent].Destination
    $name = 'side_slot_phone_charging_stand.png'
    $question = 'Allow upload "{0}" to {1}?' -f $name, $origin
    $details = "File: $name To: $destination"
    if ((Get-UploadRequest $question @($details) $tencentAgent).Files[0] -cne $name -or
        (Get-UploadRequest ($question.Replace($origin, "$origin.invalid")) @($details) $tencentAgent) -or
        (Get-UploadRequest $question @("$details/other") $tencentAgent) -or
        (Get-UploadRequest $question @($details.Replace($name, 'other.png')) $tencentAgent) -or
        (Get-UploadRequest 'Allow running a command?' @($details) $tencentAgent) -or
        (Get-UploadRequest $question @() $tencentAgent) -or
        (Get-UploadRequest ($question.Replace($name, "../$name")) @($details.Replace($name, "../$name")) $tencentAgent) -or
        "../$name" -cmatch $manualFilePattern -or '*.png' -cmatch $manualFilePattern) {
        throw 'Approval matching self-test failed.'
    }
    Write-Output 'Passed: project scope, single-file and multi-file uploads, arbitrary extensions, wrong destinations, publishing and unrelated prompts.'
    return
}

$restrictFiles = $FileName.Count -gt 0
$pending = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$submitted = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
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
    $launch = @{
        FilePath = (Get-Process -Id $PID).Path
        ArgumentList = $arguments
        WindowStyle = 'Hidden'
        PassThru = $true
        RedirectStandardOutput = $activityLog
        RedirectStandardError = $errorLog
    }
    $watcher = Start-Process @launch
    [pscustomobject]@{
        ProcessId = $watcher.Id
        DurationMinutes = $Minutes
        ActivityLog = $activityLog
        ErrorLog = $errorLog
    }
    return
}

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName WindowsBase
$nativeWindowApi = [System.Windows.DependencyObject].Assembly.GetType('MS.Win32.UnsafeNativeMethods', $true)
$foregroundWindowMethod = $nativeWindowApi.GetMethod('GetForegroundWindow',
    [System.Reflection.BindingFlags] 'Static,Public,NonPublic')
if (-not $foregroundWindowMethod) { throw 'The Windows foreground-window check is unavailable.' }

function Get-AntigravityWindow {
    $expectedPath = Join-Path $env:LOCALAPPDATA 'Programs\antigravity\Antigravity.exe'
    $windows = @(Get-Process -Name Antigravity -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.Path -eq $expectedPath })
    if ($windows.Count -eq 1) {
        return [System.Windows.Automation.AutomationElement]::FromHandle($windows[0].MainWindowHandle)
    }
}

function Find-UploadCard($Window) {
    $scope = [System.Windows.Automation.TreeScope]::Descendants
    $element = [System.Windows.Automation.AutomationElement]
    $type = [System.Windows.Automation.ControlType]
    # The active project breadcrumb is independent of the chat's title.
    $breadcrumbCondition = [System.Windows.Automation.AndCondition]::new(
        [System.Windows.Automation.PropertyCondition]::new($element::NameProperty, $projectName),
        [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, $type::Hyperlink))
    $breadcrumbs = $Window.FindAll($scope, $breadcrumbCondition)
    if ($breadcrumbs.Count -ne 1) { return }
    $projectAddress = $breadcrumbs[0].GetCurrentPropertyValue([System.Windows.Automation.ValuePattern]::ValueProperty, $true)
    if (-not (Test-UploadProject $projectAddress)) { return }

    $radioCondition = [System.Windows.Automation.PropertyCondition]::new(
        $element::ControlTypeProperty, $type::RadioButton)
    $choices = @($Window.FindAll($scope, $radioCondition) | Where-Object {
        $_.Current.ControlType -eq $type::RadioButton -and
        $_.Current.Name -cmatch '^(1\s+)?Yes, allow this time$' -and
        $_.Current.AutomationId -cmatch '^ask-opt-.*-1$'
    })
    if ($choices.Count -ne 1) { return }

    $yes = $choices[0]
    $optionId = $yes.Current.AutomationId
    $noId = $optionId.Substring(0, $optionId.Length - 1) + '__write_in__'
    $cardCondition = [System.Windows.Automation.OrCondition]::new(
        $radioCondition,
        [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, $type::Text),
        [System.Windows.Automation.PropertyCondition]::new($element::ControlTypeProperty, $type::Button))
    $container = $yes
    for ($depth = 0; $depth -lt 7; $depth++) {
        $container = [System.Windows.Automation.TreeWalker]::RawViewWalker.GetParent($container)
        if ($null -eq $container -or [System.Windows.Automation.Automation]::Compare($container, $Window)) { return }

        $items = $container.FindAll($scope, $cardCondition)
        $no = @($items | Where-Object {
            $_.Current.ControlType -eq $type::RadioButton -and $_.Current.AutomationId -ceq $noId
        })
        if ($no.Count -ne 1) { continue }
        $labels = @($items | Where-Object { $_.Current.ControlType -eq $type::Text } |
            ForEach-Object { ($_.Current.Name -replace '\s*[\r\n]+\s*', ' ').Trim() })
        $questions = @($labels | Where-Object { $_ -clike 'Allow upload "*' } | Select-Object -Unique)
        $buttons = @($items | Where-Object {
            $_.Current.ControlType -eq $type::Button -and
            ($_.Current.Name -ceq 'Submit' -or $_.Current.Name -ceq ('Submit ' + [char] 0x21B5))
        })
        if ($questions.Count -ne 1 -or $buttons.Count -ne 1) { continue }

        foreach ($agent in $uploadRules.Keys) {
            $upload = Get-UploadRequest $questions[0] $labels $agent
            if (-not $upload) { continue }
            if ($restrictFiles -and @($upload.Files | Where-Object { -not $pending.Contains($_) }).Count) { continue }
            $approvalKey = "$optionId|$($upload.Destination)|$($upload.Files -join '|')"
            if ($submitted.Contains($approvalKey)) { return }
            $agentCondition = [System.Windows.Automation.OrCondition]::new(
                [System.Windows.Automation.PropertyCondition]::new($element::NameProperty, $agent),
                [System.Windows.Automation.PropertyCondition]::new($element::NameProperty, "Open Subagent: $agent"))
            if (-not $Window.FindFirst($scope, $agentCondition)) { return }
            return [pscustomobject]@{
                Files = $upload.Files
                Destination = $upload.Destination
                Key = $approvalKey
                Yes = $yes
                Submit = $buttons[0]
            }
        }
        return
    }
}

function Get-ControlPatterns($Card) {
    $selection = $null
    $submission = $null
    if ($Card.Yes.Current.IsEnabled -and
        $Card.Yes.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref] $selection) -and
        $Card.Submit.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref] $submission)) {
        return [pscustomobject]@{ Selection = $selection; Submission = $submission }
    }
}

function Get-ForegroundWindowHandle {
    # UI Automation focus can change while the operating system's foreground window stays put.
    return [IntPtr] $foregroundWindowMethod.Invoke($null, $null)
}

if (-not $Approve) {
    $window = Get-AntigravityWindow
    if (-not $window) { Write-Output 'Preview: no single Antigravity window found on this desktop.'; return }
    $card = Find-UploadCard $window
    if (-not $card) { Write-Output 'Preview: no matching upload card is visible in Antigravity.'; return }
    Write-Output "Preview: $($card.Files -join ', ') -> $($card.Destination)"
    if (Get-ControlPatterns $card) {
        Write-Output 'Background selection and submit controls are available.'
    } else {
        Write-Output 'The card matched, but this window does not expose both background controls.'
    }
    return
}

$mutex = [System.Threading.Mutex]::new($false, 'Local\TencentUploadApprover')
$ownsMutex = $false
$stopSignal = $null
try {
    try { $ownsMutex = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw 'An approval run is already active.' }

    $stopSignal = [System.Threading.EventWaitHandle]::new(
        $false, [System.Threading.EventResetMode]::ManualReset, $stopEventName)
    Write-Output "Watching for $Minutes minutes. $projectName"
    Write-Output 'Upload destinations: Tencent High mode and Etsy draft media.'
    if ($restrictFiles) {
        Write-Output ('Approved files: ' + (($pending | Sort-Object) -join ', '))
    } else {
        Write-Output 'Filenames are read automatically from single-file and multi-file upload cards.'
    }
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalMinutes -lt $Minutes -and (-not $restrictFiles -or $pending.Count) -and
        -not $stopSignal.WaitOne(0)) {
        try {
            $window = Get-AntigravityWindow
            $foreground = Get-ForegroundWindowHandle
            $antigravityHandle = if ($window) { [IntPtr] $window.Current.NativeWindowHandle }
            if ($window -and $foreground -ne [IntPtr]::Zero -and $foreground -ne $antigravityHandle) {
                $foregroundElement = [System.Windows.Automation.AutomationElement]::FromHandle($foreground)
                $foregroundProcess = Get-Process -Id $foregroundElement.Current.ProcessId -ErrorAction SilentlyContinue
                if (-not $foregroundProcess -or $foregroundProcess.ProcessName -in @('Antigravity', 'LockApp', 'LogonUI')) {
                    [void] $stopSignal.WaitOne(1000)
                    continue
                }
                $card = Find-UploadCard $window
                if ($card) {
                    $patterns = Get-ControlPatterns $card
                    if ($patterns -and (Get-ForegroundWindowHandle) -eq $foreground -and -not $stopSignal.WaitOne(0)) {
                        if (-not $patterns.Selection.Current.IsSelected) { $patterns.Selection.Select() }
                        $afterSelection = Get-ForegroundWindowHandle
                        if ($afterSelection -eq $antigravityHandle) {
                            throw 'Antigravity became the foreground window during selection. The watcher stopped before submitting.'
                        }
                        $latest = if ($afterSelection -eq $foreground) { Find-UploadCard $window }
                        if ($latest -and $latest.Key -ceq $card.Key) {
                            $patterns = Get-ControlPatterns $latest
                            if ($patterns -and $patterns.Selection.Current.IsSelected -and
                                $latest.Submit.Current.IsEnabled -and (Get-ForegroundWindowHandle) -eq $foreground -and
                                -not $stopSignal.WaitOne(0)) {
                                $patterns.Submission.Invoke()
                                [void] $submitted.Add($card.Key)
                                foreach ($name in $card.Files) { [void] $pending.Remove($name) }
                                Write-Output ('{0:HH:mm:ss} Submitted {1} -> {2}' -f (Get-Date), ($card.Files -join ', '), $card.Destination)
                                if ((Get-ForegroundWindowHandle) -eq $antigravityHandle) {
                                    throw 'Antigravity became the foreground window during submission. The watcher stopped.'
                                }
                            }
                        }
                    }
                }
            }
        } catch [System.Windows.Automation.ElementNotAvailableException] {
            # Antigravity can replace the card while it is being read. The next pass reads a fresh tree.
        }
        [void] $stopSignal.WaitOne(1000)
    }
    Write-Output "Watch ended. Submitted $($submitted.Count) upload approval(s)."
    if ($pending.Count) { Write-Output ('Still pending: ' + (($pending | Sort-Object) -join ', ')) }
} finally {
    if ($stopSignal) { $stopSignal.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
