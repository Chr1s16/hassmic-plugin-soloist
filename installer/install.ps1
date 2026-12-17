# Spotify Connect (Soloist) on the Echo: installs the permanent service and the hassmic plugin, reboots the Echo and
# checks everything after the reboot.  Re-running is safe.  The API key already on the Echo (/data/local/soloist/apikey)
# is never read here: the Echo pipes it into Soloist itself.
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Ip <echo-ip> [-NoReboot] [-NoPluginWait] [-Uninstall [-All]]
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Ip <echo-ip> -Clean          only free space on /data (safe FireOS junk)
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Ip <echo-ip> -SpaceOnly      only report the free space on /data
#   -NoPluginWait: stop after the service, with what to do for the plugin, when it is not installed yet
param([switch]$NoReboot, [switch]$NoPluginWait, [switch]$Uninstall, [switch]$All, [Parameter(Mandatory = $true)][string]$Ip, [string]$Adb = 'adb', [switch]$Clean, [switch]$SpaceOnly)
$ErrorActionPreference = 'Continue'
$d = "${Ip}:5555"; $here = Split-Path -Parent $MyInvocation.MyCommand.Path
$stage = Join-Path $here 'stage'; $hmp = Join-Path $here 'soloist-1.0.0.hmp'
$log = Join-Path $here ('soloist-install-log-{0:yyyyMMdd-HHmmss}.txt' -f (Get-Date))
$S = '/dev/soloist-inst'; $R = '/data/local/soloist'
$url = 'https://soloist-builds.spotifycdn.com/soloist_release_arm32.tar.gz'
$script:results = @()
function Say([string]$s) { Add-Content -Path $log -Value $s -Encoding utf8; Write-Output $s }
function Adb { & $Adb -s $d @args 2>&1 | ForEach-Object { "$_".TrimEnd("`r") } }
$dev = if (Test-Path (Join-Path $here 'device')) { Join-Path $here 'device' } else { Join-Path $here 'installer\device' }
function DevSh([string]$file, [string]$args1 = '') {
    # a script pushed and run (PowerShell's quoting does not reach adb's shell intact), then removed from the Echo
    Adb push (Join-Path $dev $file) "/data/local/tmp/$file" | Out-Null
    $o = Adb shell "sh /data/local/tmp/$file $args1"
    Adb shell "rm -f /data/local/tmp/$file" | Out-Null
    $o
}
function Done([int]$code) { & $Adb disconnect $d | Out-Null; & $Adb kill-server | Out-Null; exit $code }
function Check() { (DevSh 'check.sh' | Select-Object -Last 1) }
function Field([string]$line, [string]$k) { if ($line -match "(^| )$k=([^ ]*)") { $Matches[2] } else { '' } }
function TcpOk([string]$h, [int]$p) {
    $c = New-Object Net.Sockets.TcpClient
    try { $t = $c.ConnectAsync($h, $p); return ($t.Wait(2500) -and $c.Connected) } catch { return $false } finally { $c.Close() }
}
function MdnsSees([string]$target, [string]$name) {
    # a PTR query for _spotify-connect._tcp.local from an ordinary port: answered by unicast (RFC 6762 6.7)
    $q = [byte[]](0,0, 0,0, 0,1, 0,0, 0,0, 0,0)
    foreach ($lab in '_spotify-connect','_tcp','local') { $b = [Text.Encoding]::ASCII.GetBytes($lab); $q += [byte]$b.Length; $q += $b }
    $q += [byte[]](0, 0,12, 0,1)
    $u = New-Object Net.Sockets.UdpClient(0); $u.Client.ReceiveTimeout = 1500; $seen = $false
    try {
        [void]$u.Send($q, $q.Length, $target, 5353)
        $end = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $end -and -not $seen) {
            try { $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Any, 0); $r = $u.Receive([ref]$ep) } catch { continue }
            if ([Text.Encoding]::UTF8.GetString($r).Contains($name)) { $seen = $true }
        }
    } finally { $u.Close() }
    return $seen
}
function WaitFor([scriptblock]$cond, [int]$secs, [string]$what, [int]$every = 5) {
    $end = (Get-Date).AddSeconds($secs); $next = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $end) {
        if (& $cond) { return $true }
        if ((Get-Date) -gt $next) { Say "   ... still waiting for $what"; $next = (Get-Date).AddSeconds(60) }
        Start-Sleep -Seconds $every
    }
    return [bool](& $cond)
}

Set-Content -Path $log -Value "Soloist install $(Get-Date -Format s)" -Encoding utf8
& $Adb connect $d | Out-Null
if ((Adb shell id -u | Select-Object -Last 1) -ne '0') { Say "FAIL: no root adb shell on $d (is the Echo on and adb over Wi-Fi open?)"; Done 1 }

if ($Clean -or $SpaceOnly) {
    Say '== free space on /data'
    DevSh 'clean-space.sh' $(if ($Clean) { '--clean' } else { '' }) | ForEach-Object { Say $_ }
    Done 0
}

if ($Uninstall) {
    Say '== uninstall'
    DevSh 'uninstall.sh' $(if ($All) { '--all' } else { '' }) | ForEach-Object { Say $_ }
    Say 'The plugin itself: hassmic settings page -> Plugins -> Spotify Connect (Soloist) -> Remove.'
    Done 0
}

foreach ($need in @('base.sqsh', 'soloist-fetch', 'SHA256SUMS', 'install.sh', 'libpulse.so.0', 'libpulse.so.0.sha256')) {
    if (-not (Test-Path (Join-Path $stage $need))) { Say "FAIL: $stage\$need is missing. Run this from the release bundle (soloist-1.0.0.zip)."; Done 1 }
}
Say '== 0 free space on /data'
$sp = DevSh 'clean-space.sh'
$sp | ForEach-Object { Say "   $_" }
if ($sp -match 'SPACE_LOW') { Say '   NOTE: less than 34 MB free on /data. hassmic refuses a plugin file when less than 32 MB would stay free.'; Say '         If the plugin install is refused, run this script with -Clean and install the plugin again.' }

Say '== 1 the Soloist build (downloaded here, so the Echo needs no download now)'
$tar = Join-Path $here 'soloist_release_arm32.tar.gz'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $url -OutFile "$tar.part" -UseBasicParsing -TimeoutSec 300
    Move-Item -Force "$tar.part" $tar; Say "   $([math]::Round((Get-Item $tar).Length / 1MB, 1)) MB from $url"
} catch { Say "   download on the PC failed ($($_.Exception.Message)): the Echo downloads it itself"; $tar = $null }

Say '== 2 files to the Echo (into RAM: /dev/soloist-inst)'
DevSh 'prep.sh' | ForEach-Object { Say "   $_" }
foreach ($f in Get-ChildItem $stage -File) { Adb push $f.FullName "$S/$($f.Name)" | Select-Object -Last 1 | ForEach-Object { Say "   $_" } }
# the shim is kept in /data/local/tmp until step 5b: install-stage.sh removes the RAM staging
foreach ($f in 'libpulse.so.0', 'libpulse.so.0.sha256') { Adb push (Join-Path $stage $f) "/data/local/tmp/soloist-$f" | Out-Null }
$targ = ''
if ($tar) { Adb push $tar "$S/soloist_release_arm32.tar.gz" | Select-Object -Last 1 | ForEach-Object { Say "   $_" }; $targ = "--tarball $S/soloist_release_arm32.tar.gz" }

Say '== 3 preflight (nothing changes yet)'
$pf = DevSh 'preflight.sh'
$pf | ForEach-Object { Say "   $_" }
if (-not ($pf -match '^PREFLIGHT_RC=0$')) { Say 'FAIL: the Echo lacks something the service needs (above): nothing was changed.'; DevSh 'prep.sh' | Out-Null; Done 1 }

Say '== 4 install on the Echo (stops the probe; the image is made on the Echo: a few minutes)'
$out = DevSh 'install-stage.sh' $targ
$out | ForEach-Object { Say "   $_" }
if (-not ($out -match '^INSTALL_RC=0$')) { Say 'FAIL: the install stopped (see above; nothing was changed after the step that failed).'; Done 1 }

Say '== 5 the plugin'
$c = Check; Say "   $c"
if ((Field $c 'plugin') -eq 'none') {
    try { Set-Clipboard -Value $hmp } catch {}
    Say ''
    Say '   >>> Install the plugin now, on the hassmic settings page (it opens in your browser):'
    if ((Field $c 'community') -ne 'on') { Say '       a. Plugins -> switch "Community plugins" on (a file you install yourself counts as one)' }
    Say '       b. Plugins -> "Install from file..." -> choose this file (its path is on the clipboard):'
    Say "          $hmp"
    Say '       c. Check the list of what it may do, press Install, then press the ACTION button on top of the Echo (the dot)'
    Say '          when the page asks (the ring shows it waits).'
    Say ''
    if ($NoPluginWait) { Say '   (-NoPluginWait: stopping here; the service plays through the Amazon mixer until the plugin is in)'; DevSh 'verify.sh' 0 | ForEach-Object { Say "   $_" }; Done 2 }
    try { Start-Process "http://${Ip}:28931/" } catch {}
    if (-not (WaitFor { $x = Check; (Field $x 'plugin') -eq 'on' -and (Field $x 'listening') -eq '1' } 1200 'the plugin install')) {
        Say 'FAIL: the plugin was not installed within 20 minutes. Run this script again once it is.'; Done 1 }
}
elseif ((Field $c 'plugin') -eq 'off') { Say '   the plugin is installed but switched off: switch it on on the Plugins page' 
    if (-not (WaitFor { (Field (Check) 'plugin') -eq 'on' } 600 'the plugin to be switched on')) { Done 1 } }
Say "   plugin on and running: $(Check)"

Say '== 5b the audio shim (1.0.0, after the plugin: an older plugin ignores its audio)'
DevSh 'install-shim.sh' | ForEach-Object { Say "   $_" }
if (-not (WaitFor { $x = Check; (Field $x 'soloist') -eq '1' } 120 'Soloist in plugin mode')) { Say '   Soloist did not start (see the status below)' }

Say '== 6 a test tone through the plugin (one quiet beep from the Echo)'
DevSh 'selftest.sh' | ForEach-Object { Say "   $_" }

Say '== 7 the Spotify login'
$expect = '0'
if ((Field (Check) 'login') -ne 'true') {
    Say '   >>> Open Spotify on your phone or PC (same Wi-Fi), tap the devices icon and pick "Echo Spotify" (or the name you set).'
    Say '       Once is enough: the login stays on the Echo. (Waiting up to 10 minutes; press Ctrl+C to skip.)'
    if (WaitFor { (Field (Check) 'login') -eq 'true' } 600 'Spotify to pick the device') { $expect = '1'; Say '   logged in' } else { Say '   not logged in: the reboot test will not cover the login' }
} else { $expect = '1'; Say '   already logged in' }

if ($NoReboot) { Say '== no reboot (-NoReboot)'; DevSh 'verify.sh' $expect | ForEach-Object { Say "   $_" }; Done 0 }
Say '== 8 reboot'
Adb reboot | Out-Null
Start-Sleep -Seconds 30
$back = WaitFor { & $Adb connect $d | Out-Null; (Adb shell getprop sys.boot_completed | Select-Object -Last 1) -eq '1' } 420 'the Echo to boot' 10
if (-not $back) { Say 'FAIL: the Echo did not come back on adb within 7 minutes'; Done 1 }
Say '   up again; waiting for hassmic, the plugin and Soloist'
WaitFor { $x = Check; (Field $x 'soloist') -eq '1' -and (Field $x 'listening') -eq '1' -and ($expect -ne '1' -or (Field $x 'login') -eq 'true') } 300 'Soloist after the boot' | Out-Null
Start-Sleep -Seconds 20

Say '== 9 checks after the reboot'
$v = DevSh 'verify.sh' $expect
$v | ForEach-Object { Say "   $_" }
if (TcpOk $Ip 7870) { Say '   PASS the zeroconf port 7870 answers from this PC'; $v += 'PASS' } else { Say '   FAIL the zeroconf port 7870 does not answer from this PC'; $v += 'FAIL' }
if (MdnsSees $Ip '_spotify-connect') { Say '   PASS Spotify Connect is announced on the network (mDNS)' } else { Say '   INFO no mDNS answer to this PC (the Spotify app is the real test)' }
$fails = @($v | Where-Object { $_ -match '^FAIL' }).Count
Say ''
if ($fails -eq 0) { Say "ALL CHECKS PASSED. Log: $log" } else { Say "$fails CHECK(S) FAILED. Log: $log" }
Done $(if ($fails -eq 0) { 0 } else { 1 })
