param([string]$RepoRoot=(Split-Path -Parent $PSScriptRoot),[string]$ReferenceError,[string]$ReferenceOnline)
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'network.ps1')
Initialize-CampusNative
$refs=@('System.dll','System.Drawing.dll')
if($PSVersionTable.PSEdition -eq 'Core'){
    $refs=@((Get-ChildItem -Path (Join-Path $PSHOME 'ref/*.dll')).FullName)
    foreach($lib in 'System.Drawing.Common.dll','System.Private.Windows.Core.dll','Microsoft.Win32.SystemEvents.dll'){
        $path=Join-Path $PSHOME $lib
        if([IO.File]::Exists($path)){$refs+=$path}
    }
}
Add-Type -Path (Join-Path $PSScriptRoot 'fixtures/TianyiRefreshWindow.cs') -ReferencedAssemblies $refs
$glyph=[Drawing.Bitmap]::new((Join-Path $RepoRoot 'ui/login-glyph.png'))
$errorPage=[TianyiRefreshWindow]::ErrorFrame($true)
$partial=[TianyiRefreshWindow]::ErrorFrame($false)
$connected=[TianyiRefreshWindow]::ConnectedFrame()
$login=[Drawing.Bitmap]::new(533,914)
$blank=[Drawing.Bitmap]::new(533,914)
try {
    $g=[Drawing.Graphics]::FromImage($blank);try{$g.Clear([Drawing.Color]::White)}finally{$g.Dispose()}
    $g=[Drawing.Graphics]::FromImage($login);try{$g.Clear([Drawing.Color]::White)}finally{$g.Dispose()}
    for($y=0;$y -lt $glyph.Height;$y++){ for($x=0;$x -lt $glyph.Width;$x++){
        if($glyph.GetPixel($x,$y).R -gt 127){$login.SetPixel(241+$x,520+$y,[Drawing.Color]::Green)}
    }}
    foreach($scale in .75,1,1.25,1.5,2){
        $scaled=[Drawing.Bitmap]::new($errorPage,[int](533*$scale),[int](914*$scale))
        $button=[Drawing.Rectangle]::new([int](57*$scale),[int](635*$scale),[int](100*$scale),[int](100*$scale))
        $window=[TianyiRefreshWindow]::new($scaled,$button)
        try {
            $p=[CampusRecovery.LoginScreen]::Read($window.Handle,$glyph,.5,.58)
            if(-not $p.IsEmpty -or [CampusRecovery.LoginScreen]::LastRead -ne 'refresh'){
                throw "The rendered error toolbar was classified as $([CampusRecovery.LoginScreen]::LastRead) at scale $scale, with login point $p."
            }
            if(-not [CampusRecovery.LoginScreen]::RefreshVerified($window.Handle,$glyph,.5,.58)){throw 'The verified refresh command was rejected.'}
            $until=[datetime]::UtcNow.AddSeconds(2)
            while($window.ClickCount -eq 0 -and [datetime]::UtcNow -lt $until){Start-Sleep -Milliseconds 20}
            if($window.ClickCount -ne 1 -or $window.RefreshCount -ne 1){throw 'A single background refresh did not hit the refresh control exactly once.'}
            if($scale -eq 1){
                $window.SetFrame($partial)
                [void][CampusRecovery.LoginScreen]::Read($window.Handle,$glyph,.5,.58)
                if([CampusRecovery.LoginScreen]::LastRead -ne 'error' -or [CampusRecovery.LoginScreen]::RefreshVerified($window.Handle,$glyph,.5,.58)){throw 'An incomplete error toolbar was clicked or lost its error state.'}
                $window.SetFrame($blank)
                [void][CampusRecovery.LoginScreen]::Read($window.Handle,$glyph,.5,.58)
                if([CampusRecovery.LoginScreen]::LastRead -ne 'loading' -or [CampusRecovery.LoginScreen]::RefreshVerified($window.Handle,$glyph,.5,.58)){throw 'A blank loading page looked actionable.'}
                $window.SetFrame($errorPage);[void][CampusRecovery.LoginScreen]::Read($window.Handle,$glyph,.5,.58)
                $window.SetFrame($login)
                if([CampusRecovery.LoginScreen]::RefreshVerified($window.Handle,$glyph,.5,.58) -or $window.ClickCount -ne 1){throw 'A stale refresh click leaked into a new login page.'}
                $window.SetFrame($connected)
                [void][CampusRecovery.LoginScreen]::Read($window.Handle,$glyph,.5,.58)
                if([CampusRecovery.LoginScreen]::LastRead -ne 'connected' -or [CampusRecovery.LoginScreen]::RefreshVerified($window.Handle,$glyph,.5,.58)){throw 'The connected panel appeared actionable or was not recognized.'}
                $window.SetFrame($errorPage);$window.Hide()
                if([CampusRecovery.LoginScreen]::RefreshVerified($window.Handle,$glyph,.5,.58) -or $window.Visible -or $window.ClickCount -ne 1){throw 'Refresh restored or clicked a hidden window.'}
            }
        } finally {$window.Dispose();$scaled.Dispose()}
    }
    foreach($case in @(@($ReferenceError,'refresh'),@($ReferenceOnline,'connected'))){
        if(-not $case[0]){continue}
        $pic=[Drawing.Bitmap]::new([string]$case[0])
        $window=[TianyiRefreshWindow]::new($pic,[Drawing.Rectangle]::new(57,635,100,100))
        try {
            [void][CampusRecovery.LoginScreen]::Read($window.Handle,$glyph,.5,.58)
            if([CampusRecovery.LoginScreen]::LastRead -ne $case[1]){throw ('Local reference not classified as '+$case[1]+'.')}
            if($case[1] -eq 'connected' -and [CampusRecovery.LoginScreen]::RefreshVerified($window.Handle,$glyph,.5,.58)){throw 'Connected reference was clicked.'}
        } finally {$window.Dispose();$pic.Dispose()}
    }
    Write-Output 'PASS: verified native background refresh, scaling, incomplete, blank and stale login pages.'
} finally {$glyph.Dispose();$errorPage.Dispose();$partial.Dispose();$connected.Dispose();$login.Dispose();$blank.Dispose()}
