[CmdletBinding(DefaultParameterSetName = 'Widget')]
param(
    [Parameter(ParameterSetName = 'Check')]
    [switch] $Check,
    [Parameter(ParameterSetName = 'Test')]
    [switch] $SelfTest
)

$ErrorActionPreference = 'Stop'
$watcherMutexName = 'Local\TencentUploadApprover'
$pauseEventName = 'Local\TencentUploadApproverPaused'
$statusFilePath = Join-Path ([System.IO.Path]::GetTempPath()) 'antigravity-review-status.json'
$watcherScript = Join-Path $PSScriptRoot 'Start-TencentUploadApprover.ps1'

function Test-UploadWatcher([string] $Name) {
    $handle = $null
    if ([System.Threading.Mutex]::TryOpenExisting($Name, [ref] $handle)) {
        $handle.Dispose()
        return $true
    }
    return $false
}

function Test-WatcherPaused([string] $Name) {
    $handle = $null
    if ([System.Threading.EventWaitHandle]::TryOpenExisting($Name, [ref] $handle)) {
        try { return $handle.WaitOne(0) }
        finally { $handle.Dispose() }
    }
    return $false
}

function Get-WatcherStatus([string] $MutexName = $watcherMutexName, [string] $PauseName = $pauseEventName) {
    try {
        if (-not (Test-UploadWatcher $MutexName)) { return 'OFF' }
        if (Test-WatcherPaused $PauseName) { return 'PAUSED' }
        return 'WATCHING'
    } catch [System.UnauthorizedAccessException] {
        return 'UNAVAILABLE'
    }
}

function Get-ReviewSnapshot([string] $Path = $statusFilePath) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

if ($SelfTest) {
    $testMutexName = 'Local\UploadApprovalStatusTest-' + [guid]::NewGuid()
    $testPauseName = 'Local\UploadApprovalPauseTest-' + [guid]::NewGuid()
    if ((Get-WatcherStatus $testMutexName $testPauseName) -cne 'OFF') {
        throw 'Inactive watcher was not reported as OFF.'
    }
    $testWatcher = [System.Threading.Mutex]::new($true, $testMutexName)
    $testPause = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $testPauseName)
    try {
        if ((Get-WatcherStatus $testMutexName $testPauseName) -cne 'WATCHING') {
            throw 'Active watcher was not reported as WATCHING.'
        }
        [void] $testPause.Set()
        if ((Get-WatcherStatus $testMutexName $testPauseName) -cne 'PAUSED') {
            throw 'Paused watcher was not reported as PAUSED.'
        }
        [void] $testPause.Reset()
        if ((Get-WatcherStatus $testMutexName $testPauseName) -cne 'WATCHING') {
            throw 'Resumed watcher was not reported as WATCHING.'
        }
    } finally {
        $testPause.Dispose()
        $testWatcher.ReleaseMutex()
        $testWatcher.Dispose()
    }
    if ((Get-WatcherStatus $testMutexName $testPauseName) -cne 'OFF') {
        throw 'Stopped watcher was not reported as OFF.'
    }
    Write-Output 'Passed: OFF, WATCHING, PAUSED, WATCHING, OFF state transitions.'
    return
}

if ($Check) {
    Get-WatcherStatus
    return
}

$created = $false
$widgetMutex = [System.Threading.Mutex]::new($false, 'Local\UploadApprovalStatusWidget', [ref] $created)
try {
    if (-not $created) { return }

    Add-Type -AssemblyName PresentationFramework
    [xml] $layout = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Antigravity Review Notifier" Width="376" Height="78"
        WindowStyle="None" ResizeMode="NoResize" ShowInTaskbar="True"
        ShowActivated="False" Topmost="True" WindowStartupLocation="Manual"
        AllowsTransparency="True" Background="Transparent" FontFamily="Segoe UI"
        UseLayoutRounding="True">
    <Border Background="#FCFDFE" BorderBrush="#BAC6D0" BorderThickness="1"
            CornerRadius="12" Padding="12,8,8,8">
        <Grid>
            <Grid.ColumnDefinitions>
                <ColumnDefinition x:Name="LogoColumn" Width="32"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="66"/>
                <ColumnDefinition Width="66"/>
                <ColumnDefinition Width="24"/>
            </Grid.ColumnDefinitions>
            <Image x:Name="ProductLogo" Width="24" Height="24" Stretch="Uniform"
                   HorizontalAlignment="Left" VerticalAlignment="Center"
                   RenderOptions.BitmapScalingMode="HighQuality"
                   AutomationProperties.Name="Antigravity logo"/>
            <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,6,0">
                <TextBlock Text="Antigravity Review" Foreground="#0F172A" FontSize="12.5"
                           FontWeight="SemiBold"/>
                <TextBlock x:Name="ContextLine" Text="Manual approval only (OFF)" Foreground="#475569"
                           FontSize="10.5" TextTrimming="CharacterEllipsis"/>
                <TextBlock x:Name="ActionMessage" Visibility="Collapsed" Foreground="#9F1239"
                           FontSize="10" TextTrimming="CharacterEllipsis"/>
            </StackPanel>
            <Button x:Name="PauseButton" Grid.Column="2" Width="60" Height="27"
                    VerticalAlignment="Center" Content="Pause" FontWeight="SemiBold" FontSize="11.5"
                    Foreground="White" Background="#D97706" Cursor="Hand" IsEnabled="False">
                <Button.Template>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="PauseSurface" CornerRadius="9"
                                Background="{TemplateBinding Background}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="PauseSurface" Property="Opacity" Value="0.84"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="PauseSurface" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Button.Template>
            </Button>
            <Button x:Name="ToggleButton" Grid.Column="3" Width="60" Height="27"
                    VerticalAlignment="Center" Content="OFF" FontWeight="SemiBold" FontSize="11.5"
                    Foreground="White" Background="#64748B" Cursor="Hand">
                <Button.Template>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="ButtonSurface" CornerRadius="9"
                                Background="{TemplateBinding Background}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="ButtonSurface" Property="Opacity" Value="0.84"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="ButtonSurface" Property="Opacity" Value="0.60"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Button.Template>
            </Button>
            <Button x:Name="CloseButton" Grid.Column="4" Width="22" Height="22"
                    VerticalAlignment="Top" Content="&#x00D7;" FontSize="15"
                    Background="Transparent" Foreground="#334155" BorderThickness="0"
                    ToolTip="Close widget" AutomationProperties.Name="Close review widget"/>
        </Grid>
    </Border>
</Window>
'@
    $reader = [System.Xml.XmlNodeReader]::new($layout)
    try { $window = [System.Windows.Markup.XamlReader]::Load($reader) }
    finally { $reader.Close() }

    $logoPath = Join-Path $PSScriptRoot 'assets\antigravity-logo.png'
    if (Test-Path -LiteralPath $logoPath -PathType Leaf) {
        $logo = [System.Windows.Media.Imaging.BitmapImage]::new()
        $logo.BeginInit()
        $logo.CacheOption = [System.Windows.Media.BitmapCacheOption]::OnLoad
        $logo.UriSource = [Uri]::new($logoPath, [UriKind]::Absolute)
        $logo.EndInit()
        $logo.Freeze()
        $window.FindName('ProductLogo').Source = $logo
    } else {
        $window.FindName('LogoColumn').Width = [System.Windows.GridLength]::new(0)
    }

    $toggleButton = $window.FindName('ToggleButton')
    $pauseButton = $window.FindName('PauseButton')
    $contextLine = $window.FindName('ContextLine')
    $actionMessage = $window.FindName('ActionMessage')
    $closeButton = $window.FindName('CloseButton')
    $bc = [System.Windows.Media.BrushConverter]::new()
    $watchBrush = $bc.ConvertFromString('#0284C7')
    $pauseBrush = $bc.ConvertFromString('#D97706')
    $offBrush = $bc.ConvertFromString('#64748B')
    $transition = [pscustomobject]@{ Target = $null; Deadline = [DateTime]::MinValue; Message = $null }

    function Update-Status {
        $status = Get-WatcherStatus
        if ($transition.Target -eq $status -or ($transition.Target -eq 'WATCHING' -and $status -eq 'PAUSED')) {
            $transition.Target = $null
            $transition.Message = $null
        } elseif ($transition.Target -and [DateTime]::UtcNow -ge $transition.Deadline) {
            $transition.Message = "Could not switch to $($transition.Target.ToLowerInvariant())"
            $transition.Target = $null
        }

        $isRunning = $status -eq 'WATCHING' -or $status -eq 'PAUSED'
        $label = if ($transition.Target -eq 'WATCHING') { 'Starting' }
            elseif ($transition.Target -eq 'OFF') { 'Stopping' }
            elseif ($status -eq 'UNAVAILABLE') { 'N/A' }
            elseif ($isRunning) { 'Stop' }
            else { 'Watch' }

        $toggleButton.Content = $label
        $toggleButton.Background = if ($isRunning) { $watchBrush } else { $offBrush }
        $toggleButton.IsEnabled = -not $transition.Target -and $status -ne 'UNAVAILABLE'
        $toggleButton.ToolTip = if ($isRunning) { 'Stop review notifications' }
            elseif ($status -eq 'OFF') { 'Watch for pending Antigravity prompts (notify-only, never auto-approves)' }
            else { 'Watcher status unavailable' }
        [System.Windows.Automation.AutomationProperties]::SetName($toggleButton, $toggleButton.ToolTip)

        $pauseButton.IsEnabled = $isRunning -and -not $transition.Target
        $pauseButton.Content = if ($status -eq 'PAUSED') { 'Resume' } else { 'Pause' }
        $pauseButton.Background = if ($status -eq 'PAUSED') { $watchBrush } else { $pauseBrush }
        $pauseButton.ToolTip = if ($status -eq 'PAUSED') { 'Resume review notifications' } else { 'Pause review notifications' }

        if ($status -eq 'PAUSED') {
            $contextLine.Text = 'Paused - notifications muted'
        } elseif ($status -eq 'WATCHING') {
            $snap = Get-ReviewSnapshot
            if ($snap -and $snap.PendingCount -gt 0 -and $snap.Pending.Count -gt 0) {
                $first = $snap.Pending[0]
                $contextLine.Text = "Pending ($($snap.PendingCount)): $($first.Project) - $($first.Operation)"
                $contextLine.ToolTip = $first.Context
            } else {
                $contextLine.Text = 'Watching (notify-only) - 0 pending'
                $contextLine.ToolTip = 'Approve prompts explicitly in Antigravity'
            }
        } else {
            $contextLine.Text = 'Manual approval only (OFF)'
            $contextLine.ToolTip = $null
        }

        $actionMessage.Text = $transition.Message
        $actionMessage.Visibility = if ($transition.Message) { 'Visible' } else { 'Collapsed' }
        $window.Title = "Antigravity Review - $status"
    }

    $toggleButton.Add_Click({
        $status = Get-WatcherStatus
        if ($transition.Target -or $status -eq 'UNAVAILABLE') { return }
        $isRunning = $status -eq 'WATCHING' -or $status -eq 'PAUSED'
        $target = if ($isRunning) { 'OFF' } else { 'WATCHING' }
        $transition.Target = $target
        $transition.Deadline = [DateTime]::UtcNow.AddSeconds(8)
        $transition.Message = $null
        $actionMessage.ToolTip = $null
        Update-Status
        if (-not $transition.Target) { return }
        try {
            if ($isRunning) { & $watcherScript -Stop }
            else { & $watcherScript -Watch -Background | Out-Null }
        } catch {
            $transition.Message = "Could not switch to $($target.ToLowerInvariant())"
            $actionMessage.ToolTip = $_.Exception.Message
            $transition.Target = $null
        }
        Update-Status
    })

    $pauseButton.Add_Click({
        $status = Get-WatcherStatus
        if ($transition.Target -or ($status -ne 'WATCHING' -and $status -ne 'PAUSED')) { return }
        try {
            if ($status -eq 'PAUSED') { & $watcherScript -Resume }
            else { & $watcherScript -Pause }
            $transition.Message = $null
        } catch {
            $transition.Message = 'Could not toggle pause'
            $actionMessage.ToolTip = $_.Exception.Message
        }
        Update-Status
    })

    $workArea = [System.Windows.SystemParameters]::WorkArea
    $window.Left = $workArea.Right - $window.Width - 16
    $window.Top = $workArea.Bottom - $window.Height - 16

    $dispatcher = [System.Windows.Threading.Dispatcher]::CurrentDispatcher
    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromSeconds(1)
    $timer.Add_Tick({ Update-Status })
    $closeButton.Add_Click({ $window.Close() })
    $window.Add_MouseLeftButtonDown({
        param($sender, $eventArgs)
        if ($eventArgs.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
            $sender.DragMove()
        }
    })
    $window.Add_Closed({
        $timer.Stop()
        $dispatcher.BeginInvokeShutdown([System.Windows.Threading.DispatcherPriority]::Normal)
    })

    Update-Status
    $window.Show()
    $timer.Start()
    [System.Windows.Threading.Dispatcher]::Run()
} finally {
    $widgetMutex.Dispose()
}
