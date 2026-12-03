param([string]$RepoRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $RepoRoot 'network.ps1')
Initialize-CampusNative
$assembly = [CampusRecovery.StatusTray].Assembly
$dpiScope = $assembly.GetType('CampusRecovery.LoginScreen+DpiScope', $true)
$scope = [Activator]::CreateInstance($dpiScope, $true)
try {
    $make = [CampusRecovery.StatusTray].GetMethod('MakeStatus',[Reflection.BindingFlags]'Static,NonPublic')
    $message = ('校园网正在等待天翼客户端完成认证。' + [Environment]::NewLine + '连接恢复后将继续检查代理。' + [Environment]::NewLine) * 12
    foreach ($dpi in 96,120,144,192) {
        $area = [Drawing.Rectangle]::new(-1200,0,[int](300*$dpi/96),[int](235*$dpi/96))
        $card = $make.Invoke($null,[object[]]@('loading',[string]$message,$area,$dpi))
        try {
            $viewport = @($card.Controls | Where-Object { $_ -is [Windows.Forms.Panel] })[0]
            $label = $viewport.Controls[0].Controls[0]
            $preferred = $label.GetPreferredSize([Drawing.Size]::new($label.Width,0))
            if ($label.Text -cne $message -or $label.Height -lt $preferred.Height -or $label.Width -lt $preferred.Width) {
                throw "Status text is clipped or incomplete at $dpi DPI."
            }
            if (-not $area.Contains($card.Bounds) -or $viewport.AutoScrollMinSize.Height -le $viewport.Height) {
                throw "Long content cannot fit or scroll within the working area at $dpi DPI."
            }
        } finally { $card.Dispose() }
    }
    Write-Output 'PASS: complete multiline status and accessible overflow at 100%, 125%, 150%, and 200%.'
    $calls = [Collections.Generic.List[bool]]::new()
    $handler = [Action[bool]]{ param($add) $calls.Add($add) }
    $menuFactory = [CampusRecovery.StatusTray].GetMethod('MakeSettingsMenu',[Reflection.BindingFlags]'Static,NonPublic')
    $root=New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('campus-tray-'+[guid]::NewGuid().ToString('N')))
    $menu = $menuFactory.Invoke($null,[object[]]@($handler,$root.FullName))
    try {
        if ($menu.Items['AddAccount'].Text -cne '添加账号…' -or $menu.Items['Settings'].Text -cne '账号与设置…') { throw 'Tray account commands are missing.' }
        $menu.Items['AddAccount'].PerformClick()
        $menu.Items['Settings'].PerformClick()
        if ($calls.Count -ne 2 -or -not $calls[0] -or $calls[1]) { throw 'Tray commands selected the wrong settings mode.' }
        $toggle=$menu.Items['Monitoring']
        if ($toggle.Text -cne '暂停监测（手动换号）') { throw 'Missing pause command.' }
        $toggle.PerformClick()
        if (-not [CampusRecovery.MonitorControl]::IsPaused($root.FullName) -or $toggle.Text -cne '恢复监测') { throw 'Pause was not persisted.' }
        $reopened=$menuFactory.Invoke($null,[object[]]@($handler,$root.FullName))
        try {
            if ($reopened.Items['Monitoring'].Text -cne '恢复监测') { throw 'Pause did not survive reopening.' }
            $reopened.Items['Monitoring'].PerformClick()
            if ([CampusRecovery.MonitorControl]::IsPaused($root.FullName)) { throw 'Resume did not clear manual mode.' }
        } finally { $reopened.Dispose() }
    } finally { $menu.Dispose(); [IO.File]::Delete((Join-Path $root.FullName 'monitor-paused')); [IO.Directory]::Delete($root.FullName) }
    $makeCommand = [CampusRecovery.StatusTray].GetMethod('SettingsStartInfo',[Reflection.BindingFlags]'Static,NonPublic')
    $path = Join-Path ([IO.Path]::GetTempPath()) '校园网 & tray (test)!\status.txt'
    $script = Join-Path (Split-Path -Parent $path) 'tools\settings.ps1'
    foreach ($add in $false,$true) {
        $command = $makeCommand.Invoke($null,[object[]]@([string]$path,[bool]$add))
        $end = '-File "'+$script+'"' + $(if ($add) { ' -AddAccount' } else { '' })
        if ($command.UseShellExecute -or -not $command.CreateNoWindow -or -not $command.Arguments.EndsWith($end,[StringComparison]::OrdinalIgnoreCase)) {
            throw 'Tray does not start the intended settings script directly.'
        }
    }
    Write-Output 'PASS: right-click settings commands and fixed-script arguments.'
} finally { $scope.Dispose() }
