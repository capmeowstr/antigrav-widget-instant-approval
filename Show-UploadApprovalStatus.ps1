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
        return 'ON'
    } catch [System.UnauthorizedAccessException] {
        return 'UNAVAILABLE'
    }
}

if ($SelfTest) {
    $testName = 'Local\UploadApprovalStatusTest-' + [guid]::NewGuid()
    $testPauseName = 'Local\UploadApprovalPauseTest-' + [guid]::NewGuid()
    if ((Get-WatcherStatus $testName $testPauseName) -cne 'OFF') { throw 'Inactive watcher was not reported as OFF.' }
    $testWatcher = [System.Threading.Mutex]::new($true, $testName)
    $testPause = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $testPauseName)
    try {
        if ((Get-WatcherStatus $testName $testPauseName) -cne 'ON') { throw 'Active watcher was not reported as ON.' }
        [void] $testPause.Set()
        if ((Get-WatcherStatus $testName $testPauseName) -cne 'PAUSED') { throw 'Paused watcher was not reported as PAUSED.' }
        [void] $testPause.Reset()
        if ((Get-WatcherStatus $testName $testPauseName) -cne 'ON') { throw 'Resumed watcher was not reported as ON.' }
    } finally {
        $testPause.Dispose()
        $testWatcher.ReleaseMutex()
        $testWatcher.Dispose()
    }
    if ((Get-WatcherStatus $testName $testPauseName) -cne 'OFF') { throw 'Stopped watcher was not reported as OFF.' }
    Write-Output 'Passed: OFF, ON, PAUSED, ON, OFF after the watcher stops.'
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
        Title="Anti-Gravity Approval" Width="356" Height="63"
        WindowStyle="None" ResizeMode="NoResize" ShowInTaskbar="True"
        ShowActivated="False" Topmost="True" WindowStartupLocation="Manual"
        AllowsTransparency="True" Background="Transparent" FontFamily="Segoe UI"
        UseLayoutRounding="True">
    <Border Background="#FCFDFE" BorderBrush="#BAC6D0" BorderThickness="1"
            CornerRadius="12" Padding="13,8,8,8">
        <Grid>
            <Grid.ColumnDefinitions>
                <ColumnDefinition x:Name="LogoColumn" Width="34"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="64"/>
                <ColumnDefinition Width="64"/>
                <ColumnDefinition Width="25"/>
            </Grid.ColumnDefinitions>
            <Image x:Name="ProductLogo" Width="24" Height="24" Stretch="Uniform"
                   HorizontalAlignment="Left" VerticalAlignment="Center"
                   RenderOptions.BitmapScalingMode="HighQuality"
                   AutomationProperties.Name="Antigravity logo"/>
            <StackPanel Grid.Column="1" VerticalAlignment="Center">
                <TextBlock Text="Anti-Gravity Approval" Foreground="#0F172A" FontSize="13"
                           FontWeight="SemiBold"/>
                <TextBlock x:Name="ActionMessage" Visibility="Collapsed" Foreground="#9F1239"
                           FontSize="10" TextTrimming="CharacterEllipsis"/>
            </StackPanel>
            <Button x:Name="PauseButton" Grid.Column="2" Width="58" Height="27"
                    VerticalAlignment="Center" Content="Pause" FontWeight="SemiBold" FontSize="11.5"
                    Foreground="White" Background="#D97706" Cursor="Hand" IsEnabled="False">
                <Button.Template>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="PauseSurface" CornerRadius="10"
                                Background="{TemplateBinding Background}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="PauseSurface" Property="Opacity" Value="0.84"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="PauseSurface" Property="Opacity" Value="0.40"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Button.Template>
            </Button>
            <Button x:Name="ToggleButton" Grid.Column="3" Width="58" Height="27"
                    VerticalAlignment="Center" Content="OFF" FontWeight="SemiBold" FontSize="13"
                    Foreground="White" Background="#64748B" Cursor="Hand">
                <Button.Template>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="ButtonSurface" CornerRadius="10"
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
            <Button x:Name="CloseButton" Grid.Column="4" Width="24" Height="24"
                    VerticalAlignment="Top" Content="&#x00D7;" FontSize="16"
                    Background="Transparent" Foreground="#334155" BorderThickness="0"
                    ToolTip="Close widget" AutomationProperties.Name="Close status widget"/>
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
        $logo.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $logo.UriSource = [Uri]::new($logoPath, [UriKind]::Absolute)
        $logo.EndInit()
        $logo.Freeze()
        $window.FindName('ProductLogo').Source = $logo
    } else {
        $window.FindName('LogoColumn').Width = [System.Windows.GridLength]::new(0)
    }

    $toggleButton = $window.FindName('ToggleButton')
    $pauseButton = $window.FindName('PauseButton')
    $actionMessage = $window.FindName('ActionMessage')
    $closeButton = $window.FindName('CloseButton')
    $bc = [System.Windows.Media.BrushConverter]::new()
    $onBrush = $bc.ConvertFromString('#16804A')
    $pauseBrush = $bc.ConvertFromString('#D97706')
    $offBrush = $bc.ConvertFromString('#64748B')
    $transition = [pscustomobject]@{ Target = $null; Deadline = [DateTime]::MinValue; Message = $null }

    function Update-Status {
        $status = Get-WatcherStatus
        if ($transition.Target -eq $status -or ($transition.Target -eq 'ON' -and $status -eq 'PAUSED')) {
            $transition.Target = $null
            $transition.Message = $null
        } elseif ($transition.Target -and [DateTime]::UtcNow -ge $transition.Deadline) {
            $transition.Message = "Could not turn $($transition.Target.ToLowerInvariant())"
            $transition.Target = $null
        }

        $isRunning = $status -eq 'ON' -or $status -eq 'PAUSED'
        $label = if ($transition.Target -eq 'ON') { 'Starting' }
            elseif ($transition.Target -eq 'OFF') { 'Stopping' }
            elseif ($status -eq 'UNAVAILABLE') { 'N/A' }
            elseif ($isRunning) { 'ON' }
            else { 'OFF' }
        $color = if ($status -eq 'ON') { $onBrush } elseif ($status -eq 'PAUSED') { $pauseBrush } else { $offBrush }
        $toggleButton.Content = $label
        $toggleButton.Background = $color
        $toggleButton.IsEnabled = -not $transition.Target -and $status -ne 'UNAVAILABLE'
        $toggleButton.ToolTip = if ($isRunning) { 'Stop automatic chat approvals' }
            elseif ($status -eq 'OFF') { 'Automatically approve Yes in open chats for 60 minutes (destructive SQL excluded)' }
            else { 'Watcher status unavailable' }
        [System.Windows.Automation.AutomationProperties]::SetName($toggleButton, $toggleButton.ToolTip)

        $pauseButton.IsEnabled = $isRunning -and -not $transition.Target
        $pauseButton.Content = if ($status -eq 'PAUSED') { 'Resume' } else { 'Pause' }
        $pauseButton.Background = if ($status -eq 'PAUSED') { $onBrush } else { $pauseBrush }
        $pauseButton.ToolTip = if ($status -eq 'PAUSED') { 'Resume instant approvals' } else { 'Pause instant approvals' }

        $actionMessage.Text = $transition.Message
        $actionMessage.Visibility = if ($transition.Message) { 'Visible' } else { 'Collapsed' }
        $window.Title = "Anti-Gravity Approval - $status"
    }

    $toggleButton.Add_Click({
        $status = Get-WatcherStatus
        if ($transition.Target -or $status -eq 'UNAVAILABLE') { return }

        $isRunning = $status -eq 'ON' -or $status -eq 'PAUSED'
        $target = if ($isRunning) { 'OFF' } else { 'ON' }
        $transition.Target = $target
        $transition.Deadline = [DateTime]::UtcNow.AddSeconds(8)
        $transition.Message = $null
        $actionMessage.ToolTip = $null
        Update-Status
        if (-not $transition.Target) { return }
        try {
            if ($isRunning) { & $watcherScript -Stop }
            else { & $watcherScript -Approve -Background | Out-Null }
        } catch {
            $transition.Message = "Could not turn $($target.ToLowerInvariant())"
            $actionMessage.ToolTip = $_.Exception.Message
            $transition.Target = $null
        }
        Update-Status
    })

    $pauseButton.Add_Click({
        $status = Get-WatcherStatus
        if ($transition.Target -or ($status -ne 'ON' -and $status -ne 'PAUSED')) { return }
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
