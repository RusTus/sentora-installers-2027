# The Sentora panel on Windows (install-test.yml): log in as zadmin, the modules ready for Windows load and the others
# are kept out, "Run the daemon now" goes through zsudo (the service SentoraZsudo), and Apache runs as its own account,
# which can not read MySQL's password, change the panel's code or act as SYSTEM.
$ErrorActionPreference = 'Stop'
$Root = 'C:\zpanel'
function Ok($t) { Write-Host "ok   $t" }

$svc = Get-CimInstance Win32_Service -Filter "Name='Apache2' or Name='SentoraZsudo'"
$svc | Format-Table Name, State, StartName -AutoSize
if (($svc | Where-Object Name -eq 'Apache2').StartName -ne 'NT SERVICE\Apache2') { throw "Apache does not run as its own account: $(($svc | Where-Object Name -eq 'Apache2').StartName)" }
Ok 'Apache runs as NT SERVICE\Apache2 (not LocalSystem)'
if (($svc | Where-Object Name -eq 'SentoraZsudo').State -ne 'Running') { throw 'the service SentoraZsudo does not run' }
Ok 'SentoraZsudo runs (the root jobs, from a fixed list)'
if (-not (Get-ScheduledTask -TaskName 'Sentora daemon' -ErrorAction SilentlyContinue)) { throw "the task 'Sentora daemon' is not there" }
Ok "the task 'Sentora daemon' is there (every 5 minutes)"
$j = Get-Item C:\var\lib\sentora -Force
if ($j.LinkType -ne 'Junction' -or "$($j.Target)" -ne "$Root\data\sentora") { throw "the state folder's junction: $($j.LinkType) $($j.Target)" }
Ok 'state folder: C:\var\lib\sentora -> C:\zpanel\data\sentora'

# --- logging in
$pw = (Get-Content "$Root\configs\panel\zadmin-password.txt" -Raw).Trim()
$s = New-Object Microsoft.PowerShell.Commands.WebRequestSession
function Page($url, $body) {
    try {
        # (Apache restarting (the daemon does that after a change) does not take the request at all: asked again, for up to
        # 30 s; anything that did answer counts as it is)
        for ($try = 1; ; $try++) {
            try {
                if ($body) { return Invoke-WebRequest "http://127.0.0.1$url" -WebSession $s -Method Post -Body $body -UseBasicParsing -TimeoutSec 60 }
                return Invoke-WebRequest "http://127.0.0.1$url" -WebSession $s -UseBasicParsing -TimeoutSec 60
            } catch [System.Net.WebException] {
                if ($_.Exception.Status -ne [System.Net.WebExceptionStatus]::ConnectFailure -or $try -ge 15) { throw }
                Start-Sleep 2
            }
        }
    } catch {
        # (which address, and what it said: a bare "403" says nothing)
        $said = ''; try { $said = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch { }
        $said = ($said -replace '(?s)<(script|style).*?</\1>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim()
        throw "$(if ($body) { 'POST' } else { 'GET' }) $url : $($_.Exception.Message) $($said.Substring(0, [Math]::Min(300, $said.Length)))"
    }
}
function Token($html) { if ($html -match 'name="csfr_token" value="([^"]+)"') { return $Matches[1] }; throw 'no form token on the page' }
$p = Page '/' $null
$p = Page '/' @{ inUsername = 'zadmin'; inPassword = 'wrong-password'; inSessionSecurity = 'on'; csfr_token = (Token $p.Content); sublogin2 = 'LogIn' }
if ($p.Content -match '\?module=packages') { throw 'a wrong password logged in' }
Ok 'a wrong password does not log in'
$p = Page '/' $null
$p = Page '/' @{ inUsername = 'zadmin'; inPassword = $pw; inSessionSecurity = 'on'; csfr_token = (Token $p.Content); sublogin2 = 'LogIn' }
if ($p.Content -notmatch '\?module=packages') { throw 'zadmin could not log in' }
Ok 'zadmin logs in'

# --- the modules: ready ones load, the others are kept out (page, menu, search list)
foreach ($m in @('packages', 'manage_clients', 'mysql_databases', 'mysql_users', 'my_account', 'sentoraconfig', 'faqs', 'client_notices', 'domains', 'sub_domains', 'parked_domains', 'sencrypt', 'dns_manager', 'dns_admin', 'ftp_management', 'mailboxes', 'cron', 'aliases', 'distlists', 'webmail', 'services', 'user_logviewer', 'phpmyadmin', 'backupmgr', 'protected_directories', 'panel_update', 'apache_admin', 'apache_status', 'ftp_admin', 'moduleadmin', 'widget_admin', 'system_logviewer', 'server_monitor', 'site_health', 'forwarders', 'file_manager', 'backup_admin', 'mail_admin', 'spamav_admin', 'spamav', 'repo_browser', 'branding', 'autoip', 'matomo', 'php_versions')) {
    $c = (Page "/?module=$m" $null).Content
    if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw "module $m does not load" }
}
Ok 'the modules ready for Windows load (packages, clients, MySQL, my account, settings, FAQs, notices, domains, subdomains, parked domains, Sencrypt, DNS Manager, DNS Config, FTP Accounts, Mailboxes, Cron Manager, Aliases, Distribution Lists, Webmail, Services, Domain Logs, phpMyAdmin, Backup Manager, Protected Directories, Panel Update, Apache Config, FTP Config, Module Admin, Widget Admin, System Log Viewer, Server Monitor, Site Health, Forwarders, File Manager, Backup Config)'
foreach ($m in @('goaccess_stats')) {
    if ((Page "/?module=$m" $null).Content -notmatch 'Unable to find requested module') { throw "module $m is not kept out on Windows" }
}
# --- Repo Browser: the add-on repository's list read again, zGod (Windows-ready) installed by the daemon and its page
# loads; an add-on for Linux only (Visitor Stats) is refused with why
function RunDaemonNow { $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) } }
function RbQueue($action, $body) { $p = Page '/?module=repo_browser' $null; $b = @{ csfr_token = (Token $p.Content) }; foreach ($k in $body.Keys) { $b[$k] = $body[$k] }; $r = Page "/?module=repo_browser&action=$action" $b; $script:rbSaid = (([regex]::Matches($r.Content, '(?s)class="[^"]*(zannounce|alert)[^"]*"[^>]*>(.{0,300}?)</') | ForEach-Object { $_.Groups[2].Value -replace '<[^>]+>', ' ' -replace '\s+', ' ' }) -join ' | ') }
function RbLast($like) {
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $myExe = (Get-ChildItem "$Root\bin" -Recurse -Filter mysql.exe | Select-Object -First 1).FullName
    $r = (& $myExe --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT CONCAT(zq_status_vc, ' | ', REPLACE(REPLACE(zq_output_tx, '\r', ' '), '\n', ' ')) FROM sentora_core.x_zppy_queue WHERE zq_args_tx LIKE '$like' ORDER BY zq_id_pk DESC LIMIT 1") -join ''
    Remove-Item Env:\MYSQL_PWD
    return $r
}
$repo = 'https://raw.githubusercontent.com/RusTus/sentora-installers-2027/master2027/sentora-repo'
RbQueue 'CheckAll' @{}
RunDaemonNow
$st = ''
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $st = RbLast '%update%'; if ($st -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
if ($st -notmatch '^done ') { throw "Repo Browser: the repository's list was not read: $st" }
RbQueue 'AddModule' @{ inInstallModule = "${repo}:::zgod" }
RunDaemonNow
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $st = RbLast '%install%zgod%'; if ($st -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
if ($st -notmatch '^done ') { throw "Repo Browser: zGod was not installed: $st (the page said: $script:rbSaid)" }
$c = (Page '/?module=zgod' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:' -or $c -notmatch 'zGod') { throw 'Repo Browser: zGod was installed but its page does not load' }
RbQueue 'AddModule' @{ inInstallModule = "${repo}:::visitor_stats" }
RunDaemonNow
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $st = RbLast '%install%visitor_stats%'; if ($st -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
if ($st -notmatch '^failed .*does not work on Windows' -or (Test-Path "$Root\panel\modules\visitor_stats")) { throw "Repo Browser: Visitor Stats (Linux only) was not refused: $st" }
Ok 'Repo Browser: the repository read, zGod installed from it and its page loads; Visitor Stats (Linux only) refused, with why'
# --- PHP-Adminer from this branch's own add-ons (served by the panel as a repository of its own, so what is tested is
# what will be published): installed, a MySQL user of zadmin's logs in and sees its database; root is refused
$tr = "$Root\panel\testrepo"
New-Item -ItemType Directory -Path $tr -Force | Out-Null
$srcRepo = Join-Path $PSScriptRoot '..\..\..\sentora-repo'
foreach ($f in @('PHP-Adminer.zpp', 'PHP-Adminer.xml', 'payment_plans.zpp', 'payment_plans.xml', 'docker_hosting.zpp', 'docker_hosting.xml', 'quickfig.zpp', 'quickfig.xml', 'apps.zpp', 'apps.xml', 'php_hardening.zpp', 'php_hardening.xml', 'log_forwarder.zpp', 'log_forwarder.xml', 'SHA256SUMS')) { Copy-Item (Join-Path $srcRepo $f) $tr -Force }
[IO.File]::WriteAllText("$tr\packages.txt", "PHP-Adminer`npayment_plans`ndocker_hosting`nquickfig`napps`nphp_hardening`nlog_forwarder`n")
# (this repository alone while PHP-Adminer and Payment Plans are installed: zppy takes a module from the first list that has it)
$repoList = "$Root\panel\etc\zppy-cache\repo.list"
$repoKeep = Get-Content $repoList -Raw
[IO.File]::WriteAllText($repoList, "127.0.0.1/testrepo`n")
RbQueue 'CheckAll' @{}
RunDaemonNow
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; if ((Get-Content "$Root\panel\etc\zppy-cache\package.list" -Raw -ErrorAction SilentlyContinue) -match 'PHP-Adminer\s+127\.0\.0\.1/testrepo' -and (Get-Content "$Root\panel\etc\zppy-cache\package.list" -Raw) -match 'payment_plans\s+127\.0\.0\.1/testrepo') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
RbQueue 'AddModule' @{ inInstallModule = '127.0.0.1/testrepo:::PHP-Adminer' }
RunDaemonNow
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $st = RbLast '%install%PHP-Adminer%'; if ($st -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
RbQueue 'AddModule' @{ inInstallModule = '127.0.0.1/testrepo:::payment_plans' }
RunDaemonNow
$ppSt = ''
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $ppSt = RbLast '%install%payment_plans%'; if ($ppSt -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
RbQueue 'AddModule' @{ inInstallModule = '127.0.0.1/testrepo:::docker_hosting' }
RunDaemonNow
$dhSt = ''
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $dhSt = RbLast '%install%docker_hosting%'; if ($dhSt -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
RbQueue 'AddModule' @{ inInstallModule = '127.0.0.1/testrepo:::quickfig' }
RunDaemonNow
$qfSt = ''
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $qfSt = RbLast '%install%quickfig%'; if ($qfSt -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
RbQueue 'AddModule' @{ inInstallModule = '127.0.0.1/testrepo:::apps' }
RunDaemonNow
$apSt = ''
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $apSt = RbLast '%install%apps%'; if ($apSt -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
RbQueue 'AddModule' @{ inInstallModule = '127.0.0.1/testrepo:::php_hardening' }
RunDaemonNow
$whSt = ''
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $whSt = RbLast '%install%php_hardening%'; if ($whSt -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
RbQueue 'AddModule' @{ inInstallModule = '127.0.0.1/testrepo:::log_forwarder' }
RunDaemonNow
$lfSt = ''
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $lfSt = RbLast '%install%log_forwarder%'; if ($lfSt -match '^(done|failed) ') { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
[IO.File]::WriteAllText($repoList, $repoKeep)
# (Docker Hosting: its nodes are Linux servers; the panel's side runs on Windows. Installed, its page loads, the daemon
# runs it, and the app backups' folder is beside the panel's with Apache's account allowed to change it)
if ($dhSt -notmatch '^done ') { throw "Docker Hosting was not installed from this branch's add-ons: $dhSt (the page said: $script:rbSaid)" }
$c = (Page '/?module=docker_hosting' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:' -or $c -notmatch 'Docker Hosting') { throw "Docker Hosting was installed but its page does not load: $(($c -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, 400))" }
$c = (Page '/?module=docker_hosting&tab=nodes' $null).Content
if ($c -notmatch 'sentora2027-docker-node') { throw "Docker Hosting: the Nodes tab does not show the node's install command" }
RunDaemonNow
$dhDir = "$Root\backups\docker-apps"
for ($i = 0; $i -lt 40 -and -not (Test-Path $dhDir); $i++) { Start-Sleep 3 }
if (-not (Test-Path $dhDir)) { throw "Docker Hosting: the daemon did not make its backups folder ($dhDir): $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Docker Hosting' | Select-Object -Last 4) -join ' / ')" }
$dhAcl = (icacls.exe $dhDir) -join ' '
if ($dhAcl -notmatch 'NT SERVICE\\Apache2:\(OI\)\(CI\)\(M\)') { throw "Docker Hosting: Apache's account may not change the backups folder: $dhAcl" }
if (Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Docker Hosting: not run') { throw "Docker Hosting: the daemon's part stopped: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" | Select-String 'Docker Hosting: not run' | Select-Object -Last 1))" }
Ok "Docker Hosting: installed from this branch's add-ons, its page loads with the node's install command, the daemon runs it and made $dhDir (Apache's account may change it)"
if ($ppSt -notmatch '^done ') { throw "Payment Plans was not installed from this branch's add-ons: $ppSt (the page said: $script:rbSaid)" }
$c = (Page '/?module=payment_plans' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:' -or $c -notmatch 'Payment Plans|Billing') { throw "Payment Plans was installed but its page does not load: $(($c -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, [Math]::Min(300, $c.Length)))" }
Ok "Payment Plans: installed from this branch's add-ons and its page loads"
if ($st -notmatch '^done ') { throw "PHP-Adminer was not installed from this branch's add-ons: $st (the page said: $script:rbSaid)" }
$p = Page '/?module=mysql_databases' $null
$null = Page '/?module=mysql_databases&action=CreateDatabase' @{ csfr_token = (Token $p.Content); inDatabase = "ad$n" }
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$myX = (Get-ChildItem "$Root\bin" -Recurse -Filter mysql.exe | Select-Object -First 1).FullName
$adDb = (& $myX --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT CONCAT(my_id_pk, ' ', my_name_vc) FROM sentora_core.x_mysql_databases WHERE my_name_vc LIKE '%ad$n' AND my_deleted_ts IS NULL") -join ''
Remove-Item Env:\MYSQL_PWD
if ($adDb -notmatch '^(\d+) (\S+)$') { throw "PHP-Adminer: no database made on the MySQL Databases page ($adDb)" }
$adDbId = $Matches[1]; $adDbName = $Matches[2]
$p = Page '/?module=mysql_users' $null
$null = Page '/?module=mysql_users&action=CreateUser' @{ csfr_token = (Token $p.Content); inUserName = "ad$n"; inDatabase = $adDbId; inAccess = '3' }
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$adUser = (& $myX --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT mu_name_vc FROM sentora_core.x_mysql_users WHERE mu_name_vc LIKE '%ad$n' AND mu_deleted_ts IS NULL") -join ''
$adPw = "Ad-Pass-$n-Zz9"
$adHosts = ''; $adAlter = ''
if ($adUser) {
    $adHosts = (& $myX --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT CONCAT(user, '@', host, ' ', plugin) FROM mysql.user WHERE user = '$adUser'" 2>&1) -join ' | '
    $ErrorActionPreference = 'Continue'
    $adAlter = (& $myX --protocol=TCP -h 127.0.0.1 -u root -e "ALTER USER '$adUser'@'localhost' IDENTIFIED BY '$adPw'" 2>&1) -join ' '
    $ErrorActionPreference = 'Stop'
}
Remove-Item Env:\MYSQL_PWD
if (-not $adUser) { throw 'PHP-Adminer: no MySQL user made on the MySQL Users page' }
$adm = '/modules/PHP-Adminer/app/index.php'
try { $a0 = Page $adm $null } catch {
    $body = ''; try { $body = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch { }
    $elog = (Get-Content "$Root\logs\apache\panel-error.log" -Tail 5 -ErrorAction SilentlyContinue) -join ' / '
    throw "PHP-Adminer: its page answered $($_.Exception.Message): $(($body -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, [Math]::Min(300, $body.Length))) (Apache: $elog)"
}
if ($a0.Content -notmatch 'auth\[username\]') { throw "PHP-Adminer: its login form does not show: $(($a0.Content -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, [Math]::Min(300, $a0.Content.Length)))" }
# (curl.exe with a cookie file for Adminer's login: Adminer keeps the login's key in a cookie it sets on the redirect
# after the login, which Windows PowerShell's web requests drop when they follow it)
$jar = Join-Path $env:TEMP "adminer-$n.cookies"
# (the panel's own login goes into the cookie file, as curl would have kept it)
function AdmJar { [IO.File]::WriteAllText($jar, ((@('# Netscape HTTP Cookie File') + @($s.Cookies.GetCookies('http://127.0.0.1/') | ForEach-Object { "127.0.0.1`tFALSE`t/`tFALSE`t0`t$($_.Name)`t$($_.Value)" })) -join "`n") + "`n") }
AdmJar
function Adm($q, $post) {
    $a = @('-s', '-c', $jar, '-b', $jar)
    if ($post) { foreach ($k in $post.Keys) { $a += @('--data-urlencode', "$k=$($post[$k])") } }
    $ErrorActionPreference = 'Continue'
    $o = (& curl.exe @a "http://127.0.0.1$adm$q" 2>&1) -join "`n"
    $ErrorActionPreference = 'Stop'
    return $o
}
# (Adminer 6 takes a login only with the token its login form carries)
function AdmToken($html) { $m = [regex]::Match($html, "name=['""]token['""] value=['""]([^'""]+)['""]"); if ($m.Success) { return $m.Groups[1].Value }; throw "PHP-Adminer: no token on its login form: $(($html -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, [Math]::Min(300, $html.Length)))" }
$tok = AdmToken (Adm '' $null)
$null = Adm '' @{ 'auth[driver]' = 'server'; 'auth[server]' = 'MySQL on this server'; 'auth[username]' = $adUser; 'auth[password]' = $adPw; 'auth[db]' = ''; token = $tok }
$a2 = Adm "?server=MySQL+on+this+server&username=$adUser" $null
if ($a2 -notmatch [regex]::Escape($adDbName) -or $a2 -notmatch '(?i)logout') {
    $adErr = [regex]::Match($a2, '(?is)class=.error.[^>]*>(.{0,200}?)<').Groups[1].Value
    throw "PHP-Adminer: $adUser logged in does not see ${adDbName} (Adminer said: $adErr; MySQL has: $adHosts): $(($a2 -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, [Math]::Min(400, $a2.Length)))"
}
AdmJar
$tok = AdmToken (Adm '' $null)
$a3 = Adm '' @{ 'auth[driver]' = 'server'; 'auth[server]' = 'MySQL on this server'; 'auth[username]' = 'root'; 'auth[password]' = 'x'; 'auth[db]' = ''; token = $tok }
$a3 = Adm "?server=MySQL+on+this+server&username=root" $null
Remove-Item $jar -Force -ErrorAction SilentlyContinue
if ($a3 -match 'Logout|logout') { throw 'PHP-Adminer: root was let in' }
Remove-Item $tr -Recurse -Force
Ok "PHP-Adminer: installed from this branch's add-ons; zadmin's MySQL user $adUser logs in and sees $adDbName; root is refused"
$front = (Page '/' $null).Content
if ($front -match '\?module=(goaccess_stats)\b') { throw "the page offers a module not ready for Windows: $($Matches[0])" }
Ok 'the modules not ready for Windows are kept out (their pages, the menu, the dashboard)'

# --- "Run the daemon now": the page asks zsudo, the service runs the daemon
$log = "$Root\logs\panel\daemon-panel-run.log"
Remove-Item $log -ErrorAction SilentlyContinue
$p = Page '/?module=sentoraconfig' $null
$p = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
if ($p.Content -notmatch 'The daemon is starting now') {
    [IO.File]::WriteAllText("$Root\logs\panel\test-rundaemon.html", $p.Content)
    $said = ([regex]::Matches($p.Content, '(?s)zannounce[a-z]*[^>]*>(.{0,400}?)</') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', ' ').Trim() }) -join ' / '
    $direct = & cmd /c "`"$Root\panel\bin\zsudo.bat`" daemon-run 2>&1"
    $rc = $LASTEXITCODE
    # the same request from inside Apache (its account), with what each step sees
    $fw = $Root -replace '\\', '/'
    $why = "$Root\panel\ztest-$([guid]::NewGuid().ToString('N')).php"
    [IO.File]::WriteAllText($why, @"
<?php
foreach (array('C:/var', 'C:/var/lib', 'C:/var/lib/sentora', '/var/lib/sentora/zsudo/new', 'C:/var/lib/sentora/zsudo/queue', '$fw/data/sentora/zsudo/queue') as `$d) { echo `$d, '=', (is_dir(`$d) ? 'dir' : 'no'), ' '; }
`$z = '$fw/panel/bin/zsudo.bat';
echo 'exec=', (is_executable(`$z) ? 'yes' : 'no'), ' cwd=', getcwd(), ' ';
exec(escapeshellcmd(`$z) . ' daemon-run 2>&1', `$o, `$r);
echo 'rc=', `$r, ' out=', implode(' | ', `$o);
"@)
    try { $inside = (Invoke-WebRequest "http://127.0.0.1/$(Split-Path $why -Leaf)" -UseBasicParsing -TimeoutSec 30).Content } catch { $inside = "$_" } finally { Remove-Item $why -Force }
    throw "the page did not start the daemon (HTTP $($p.StatusCode), $($p.Content.Length) bytes; it said: '$said'). zsudo run here as Administrator: $direct (exit $rc). Inside Apache: $inside. The page is in logs\panel\test-rundaemon.html"
}
$done = $false
for ($i = 0; $i -lt 60 -and -not $done; $i++) { Start-Sleep 2; $done = (Test-Path $log) -and ((Get-Content $log -Raw) -match 'Daemon run complete') }
Get-Content "$Root\logs\panel\zsudo.log" -ErrorAction SilentlyContinue | Select-Object -Last 4
if (-not $done) { throw "the daemon did not run through zsudo: $(Get-Content $log -Raw -ErrorAction SilentlyContinue)" }
Ok '"Run the daemon now": asked by the page, run by SentoraZsudo, finished'
# a request that is not on the list is refused
$r = & cmd /c "`"$Root\panel\bin\zsudo.bat`" service sshd restart 2>&1"
if ($LASTEXITCODE -eq 0) { throw "zsudo took a request that is not on its list: $r" }
Ok "zsudo refuses what is not on its list ($r)"

# --- what Apache's account can not do (a one-off page, removed after)
$probe = "$Root\panel\ztest-$([guid]::NewGuid().ToString('N')).php"
[IO.File]::WriteAllText($probe, @'
<?php
$r = array();
$r[] = 'mysqlpw:' . (@file_get_contents('C:/zpanel/configs/mysql/root-password.txt') === false ? 'no' : 'YES');
$r[] = 'writecode:' . (@file_put_contents('C:/zpanel/panel/index.php', 'x', FILE_APPEND) === false ? 'no' : 'YES');
$r[] = 'writephpini:' . (@file_put_contents('C:/zpanel/bin/php/php.ini', "\n", FILE_APPEND) === false ? 'no' : 'YES');
$r[] = 'zadminpw:' . (@file_get_contents('C:/zpanel/configs/panel/zadmin-password.txt') === false ? 'no' : 'YES');
$r[] = 'queue:' . (is_writable('C:/var/lib/sentora/zsudo/queue') ? 'yes' : 'no');
$r[] = 'rootjobs:' . (@file_put_contents('C:/zpanel/data/sentora/accounts/x', 'x') === false ? 'no' : 'YES');
$r[] = 'phplist:' . (@file_put_contents('C:/zpanel/data/sentora/phpaccounts/wanted.txt', "x\n", FILE_APPEND) === false ? 'no' : 'YES');
$r[] = 'whoami:' . trim((string) @shell_exec('whoami'));
echo implode('|', $r);
'@)
try { $c = (Invoke-WebRequest "http://127.0.0.1/$(Split-Path $probe -Leaf)" -UseBasicParsing -TimeoutSec 30).Content } finally { Remove-Item $probe -Force }
"   Apache's account: $c"
foreach ($want in @('mysqlpw:no', 'writecode:no', 'writephpini:no', 'zadminpw:no', 'queue:yes', 'rootjobs:no', 'phplist:no')) {
    if ($c -notmatch [regex]::Escape($want)) { throw "Apache's account: wanted $want, got $c" }
}
if ($c -match 'whoami:nt authority\\system') { throw 'PHP in Apache runs as SYSTEM' }
Ok "Apache's account can not read MySQL's or zadmin's password, change the panel's code or php.ini, or write root's state (nor the list of PHP accounts); it can ask zsudo; it is not SYSTEM"

# --- a client made in the panel gets its own PHP (its Windows account); deleted, it goes (the files stay)
$cname = 'winphp' + (Get-Random -Minimum 1000 -Maximum 9999)
$p = Page '/?module=manage_clients&show=New' $null
$pkg = if ($p.Content -match '(?s)name="inNewPackage"[^>]*>.*?<option[^>]*value="(\d+)"') { $Matches[1] } else { throw 'no package to make a client with' }
# (a client in the Users group: an administrator is never switched off for not paying, so Payment Plans' check below needs one)
$grp = if ($p.Content -match '(?s)name="inNewGroup".*?<option[^>]*value="(\d+)"[^>]*>\s*Users\s*<') { $Matches[1] } elseif ($p.Content -match '(?s)name="inNewGroup"[^>]*>.*?<option[^>]*value="(\d+)"') { $Matches[1] } else { throw 'no group to make a client in' }
$p = Page '/?module=manage_clients&action=CreateClient' @{ csfr_token = (Token $p.Content); inNewUserName = $cname; inNewPackage = $pkg; inNewGroup = $grp; inNewFullName = 'Windows PHP test'; inNewEmailAddress = "$cname@example.test"; inNewPassword = 'Winphp-Test-1234' }
$p = Page '/?module=manage_clients' $null
if ($p.Content -notmatch $cname) { throw "the client $cname was not made" }
$ok = $false
for ($i = 0; $i -lt 60 -and -not $ok; $i++) { Start-Sleep 3; $ok = (Get-Service "SentoraPHP-$cname" -ErrorAction SilentlyContinue).Status -eq 'Running' }
if (-not $ok) { throw "the client $cname has no PHP of its own after 3 minutes (zsudo.log: $((Get-Content "$Root\logs\panel\zsudo.log" -Tail 6 -ErrorAction SilentlyContinue) -join ' / '))" }
if (-not (Test-Path "$Root\configs\apache\php-accounts\$cname.conf") -or -not (Test-Path "$Root\hostdata\$cname\public_html")) { throw "the client $cname's PHP is not complete" }
$acct = (Get-CimInstance Win32_Service -Filter "Name='SentoraPHP-$cname'").StartName
if ($acct -ne "NT SERVICE\SentoraPHP-$cname") { throw "its PHP runs as $acct" }
Ok "a client made in the panel ($cname) gets its own PHP: service SentoraPHP-$cname as $acct, its folder and Apache's part"
# --- Payment Plans on Windows: an unpaid client is switched off (its site shows the "switched off" page; the panel's
# hooks run in a PHP of their own, the Windows way) and on again once paid
$ppId = if ($p.Content -match "show=Delete&amp;other=(\d+)`"[^>]*aria-label=`"[^`"]*$cname") { $Matches[1] } else { throw "no id for $cname" }
$ppDom = "pp$(Get-Random -Minimum 1000 -Maximum 9999).example.net"
New-Item -ItemType Directory -Path "$Root\hostdata\$cname\public_html\pp_site" -Force | Out-Null
Set-Content "$Root\hostdata\$cname\public_html\pp_site\index.html" 'payment plans test site' -Encoding ASCII
function PpSql($sql) {
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $myExe = (Get-ChildItem "$Root\bin" -Recurse -Filter mysql.exe | Select-Object -First 1).FullName
    $r = (& $myExe --protocol=TCP -h 127.0.0.1 -u root -N -e $sql) -join ''
    Remove-Item Env:\MYSQL_PWD
    return $r
}
$null = PpSql "INSERT INTO sentora_core.x_vhosts (vh_acc_fk, vh_name_vc, vh_directory_vc, vh_type_in, vh_enabled_in, vh_created_ts) VALUES ($ppId, '$ppDom', '/pp_site/', 1, 1, UNIX_TIMESTAMP()); UPDATE sentora_core.x_settings SET so_value_tx = 'true' WHERE so_name_vc = 'apache_changed'"
function PpSite { $ErrorActionPreference = 'Continue'; (& curl.exe -s --max-time 30 -H "Host: $ppDom" 'http://127.0.0.1/' 2>&1) -join "`n" }
function PpWait($want) { for ($i = 0; $i -lt 40; $i++) { if ($i % 10 -eq 0) { RunDaemonNow }; Start-Sleep 3; if ((PpSite) -match $want) { return $true } }; return $false }
if (-not (PpWait 'payment plans test site')) { throw "Payment Plans: the client's test site $ppDom is not served: $(PpSite)" }
$ppPhp = Join-Path $env:TEMP 'pp-switch.php'
$ppCode = @'
<?php
chdir('PANEL');
require 'dryden/loader.inc.php'; require 'cnf/db.php'; require 'inc/dbc.inc.php';
require 'modules/payment_plans/code/pp.php'; require 'modules/payment_plans/code/payments.php';
pp::Ensure();
$u = (int) $argv[2];
if ($argv[1] === 'off') {
    echo pp::SwitchOff(array('in_acc_fk' => $u, 'in_number_vc' => 'WIN-TEST', 'in_seller_fk' => 1, 'in_id_pk' => 0)) ? 'off' : 'refused';
} else {
    pp::SwitchOn($u);
    echo 'on';
}
'@
$ppCode = $ppCode -replace 'PANEL', (($Root -replace '\\', '/') + '/panel')
[IO.File]::WriteAllText($ppPhp, $ppCode)
function PpSwitch($what) { $ErrorActionPreference = 'Continue'; $o = (& "$Root\bin\php\php.exe" $ppPhp $what $ppId 2>&1) -join ' '; $ErrorActionPreference = 'Stop'; return $o }
# (with Apache Config's "Allow Disabled" on, the panel's default on every system, a switched-off client's sites stay up:
# off for this check, then back as it was)
$ppAllow = PpSql "SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc = 'apache_allow_disabled'"
$null = PpSql "UPDATE sentora_core.x_settings SET so_value_tx = 'false' WHERE so_name_vc = 'apache_allow_disabled'"
$o = PpSwitch 'off'
$en = PpSql "SELECT CONCAT(ac_enabled_in, ' ', (SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc = 'apache_changed')) FROM sentora_core.x_accounts WHERE ac_id_pk = $ppId"
if ($o -notmatch 'off$' -or $en -notmatch '^0 ') { throw "Payment Plans: the client was not switched off (said: $o; enabled and apache_changed: $en)" }
if (-not (PpWait 'Website Disabled')) { throw "Payment Plans: the switched-off client's site still shows: $(PpSite)" }
$o = PpSwitch 'on'
$en = PpSql "SELECT ac_enabled_in FROM sentora_core.x_accounts WHERE ac_id_pk = $ppId"
if ($o -notmatch 'on$' -or $en -ne '1') { throw "Payment Plans: the client was not switched on again (said: $o; enabled: $en)" }
if (-not (PpWait 'payment plans test site')) { throw "Payment Plans: the client switched on again but its site shows: $(PpSite)" }
# --- quotas: the site's bytes are counted (its own bandwidth log), and an account over its disk or bandwidth quota shows
# the static page saying so; back under, its site again (the client gets a package of its own for this, then its old one)
$null = PpSql "INSERT INTO sentora_core.x_packages (pk_name_vc, pk_reseller_fk, pk_enablephp_in, pk_created_ts) VALUES ('QuotaTest$ppId', 1, 1, UNIX_TIMESTAMP()); INSERT INTO sentora_core.x_quotas (qt_package_fk, qt_domains_in, qt_diskspace_bi, qt_bandwidth_bi) VALUES (LAST_INSERT_ID(), 10, 0, 0); UPDATE sentora_core.x_accounts SET ac_package_fk = (SELECT MAX(pk_id_pk) FROM sentora_core.x_packages WHERE pk_name_vc = 'QuotaTest$ppId') WHERE ac_id_pk = $ppId"
$qPkg = PpSql "SELECT ac_package_fk FROM sentora_core.x_accounts WHERE ac_id_pk = $ppId"
# (two daemon runs: the core module's counts, the next one's websites follow; up to 6 minutes)
function QWait($want) { for ($i = 0; $i -lt 120; $i++) { if ($i % 15 -eq 0) { RunDaemonNow }; Start-Sleep 3; if ((PpSite) -match $want) { return $true } }; return $false }
for ($i = 0; $i -lt 5; $i++) { $null = PpSite }
$qBw = ''
for ($i = 0; $i -lt 40 -and $qBw -notmatch '^[1-9]'; $i++) { if ($i % 10 -eq 0) { RunDaemonNow }; Start-Sleep 3; $qBw = PpSql "SELECT bd_transamount_bi FROM sentora_core.x_bandwidth WHERE bd_acc_fk = $ppId AND bd_month_in = DATE_FORMAT(NOW(), '%Y%m')" }
if ($qBw -notmatch '^[1-9]') { throw "Quotas: the site's bandwidth was not counted (its bandwidth log is there: $(Test-Path "$Root\logs\domains\$cname\$ppDom-bandwidth.log"); figure: '$qBw')" }
Ok "Quotas: a site's bytes sent are counted for its account ($qBw bytes for 5 requests to $ppDom)"
[IO.File]::WriteAllBytes("$Root\hostdata\$cname\public_html\pp_site\big.bin", (New-Object byte[] (2 * 1048576)))
$null = PpSql "UPDATE sentora_core.x_quotas SET qt_diskspace_bi = 1048576 WHERE qt_package_fk = $qPkg"
if (-not (QWait 'disk limit has been exceeded')) { throw "Quotas: the client over its 1 MB disk quota still gets its site: $(PpSite) (disk figure: $(PpSql "SELECT bd_diskamount_bi FROM sentora_core.x_bandwidth WHERE bd_acc_fk = $ppId AND bd_month_in = DATE_FORMAT(NOW(), '%Y%m')"))" }
Remove-Item "$Root\hostdata\$cname\public_html\pp_site\big.bin" -Force
if (-not (QWait 'payment plans test site')) { throw "Quotas: the client back under its disk quota still shows the quota page: $(PpSite)" }
Ok "Quotas: an account over its disk quota (2 MB in a 1 MB package) shows the disk quota page on its site; back under, its site"
$null = PpSql "UPDATE sentora_core.x_quotas SET qt_bandwidth_bi = 1 WHERE qt_package_fk = $qPkg"
if (-not (QWait "bandwidth has been exceeded")) { throw "Quotas: the client over its bandwidth quota still gets its site: $(PpSite)" }
$null = PpSql "UPDATE sentora_core.x_quotas SET qt_bandwidth_bi = 0 WHERE qt_package_fk = $qPkg"
if (-not (QWait 'payment plans test site')) { throw "Quotas: the client with no bandwidth limit again still shows the quota page: $(PpSite)" }
$null = PpSql "UPDATE sentora_core.x_accounts SET ac_package_fk = $pkg WHERE ac_id_pk = $ppId; UPDATE sentora_core.x_packages SET pk_deleted_ts = UNIX_TIMESTAMP() WHERE pk_id_pk = $qPkg"
Ok "Quotas: an account over its bandwidth quota shows the bandwidth quota page; with no limit again, its site"
$null = PpSql "UPDATE sentora_core.x_settings SET so_value_tx = '$ppAllow' WHERE so_name_vc = 'apache_allow_disabled'; UPDATE sentora_core.x_vhosts SET vh_deleted_ts = UNIX_TIMESTAMP() WHERE vh_name_vc = '$ppDom'; UPDATE sentora_core.x_settings SET so_value_tx = 'true' WHERE so_name_vc = 'apache_changed'"
Remove-Item $ppPhp -Force
Ok "Payment Plans: an unpaid client ($cname) switched off shows the switched-off page on its site (Allow Disabled off); switched on, its site is back"
$id = if ($p.Content -match "show=Delete&amp;other=(\d+)`"[^>]*aria-label=`"[^`"]*$cname") { $Matches[1] } else { throw "no delete link for $cname" }
$p = Page "/?module=manage_clients&show=Delete&other=$id" $null
$p = Page '/?module=manage_clients&action=DeleteClient' @{ csfr_token = (Token $p.Content); inDelete = $id }
$gone = $false
for ($i = 0; $i -lt 60 -and -not $gone; $i++) { Start-Sleep 3; $gone = -not (Get-Service "SentoraPHP-$cname" -ErrorAction SilentlyContinue) -and -not (Test-Path "$Root\configs\apache\php-accounts\$cname.conf") }
if (-not $gone) { throw "the deleted client $cname still has its PHP after 3 minutes" }
if (Test-Path "$Root\configs\apache\php-accounts\$cname.conf") { throw "Apache still has the deleted client's part" }
if (-not (Test-Path "$Root\hostdata\$cname")) { throw "the deleted client's files went too" }
Ok "the client deleted in the panel: its PHP and Apache's part go, its files stay"
$z = (Get-Service 'SentoraPHP-zadmin' -ErrorAction SilentlyContinue).Status
if ($z -ne 'Running') { throw "zadmin has no PHP of its own ($z)" }
Ok 'zadmin has its own PHP too (every live account)'

# --- websites: a domain and a parked domain added in the panel are served by Apache; the domain's PHP runs as its
# account's own Windows account (sys_winvhosts writes them at the daemon run, SentoraZsudo restarts Apache gently)
$n = Get-Random -Minimum 1000 -Maximum 9999
$dom = "shop$n.example.net"; $park = "parked$n.org"
$p = Page '/?module=domains' $null
$p = Page '/?module=domains&action=CreateDomain' @{ csfr_token = (Token $p.Content); inDomain = $dom; inAutoHome = '1'; inDestination = '' }
$p = Page '/?module=parked_domains' $null
$p = Page '/?module=parked_domains&action=CreateParkedDomain' @{ csfr_token = (Token $p.Content); inDomain = $park }
$parkedSaid = ([regex]::Matches($p.Content, '(?s)class="alert[^"]*"[^>]*>(.*?)</div>') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', ' ' -replace '&times;|\u00d7', '' -replace '\s+', ' ').Trim() }) -join ' / '
$p = Page '/?module=sentoraconfig' $null
$p = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
function Site($h, $path) { $ErrorActionPreference = 'Continue'; (& curl.exe -s --max-time 30 -H "Host: $h" "http://127.0.0.1$path" 2>&1) -join "`n" }
$ok = $false
for ($i = 0; $i -lt 60 -and -not $ok; $i++) { Start-Sleep 3; $ok = (Site $dom '/') -match 'Your Sentora account is active' }
if (-not $ok) { throw "the domain $dom is not served (sentora-vhosts.conf: $(Test-Path "$Root\configs\apache\sentora-vhosts.conf"); daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -Tail 8 -ErrorAction SilentlyContinue) -join ' / '))" }
Ok "a domain added in the panel ($dom) is served: its folder and welcome page were made, Apache has its site"
if ((Site "www.$dom" '/') -notmatch 'Your Sentora account is active') { throw "www.$dom is not served" }
Ok "www.$dom too"
$folder = Get-ChildItem "$Root\hostdata\zadmin\public_html" -Directory | Where-Object Name -eq ($dom -replace '\.', '_')
Set-Content "$($folder.FullName)\who.php" '<?php echo trim((string) shell_exec("whoami"));' -Encoding ASCII
$w = Site $dom '/who.php'
if ($w -ne 'nt service\sentoraphp-zadmin') { throw "the domain's PHP runs as: $w" }
Ok "its PHP runs as the account's own Windows account ($w), not Apache's"
# --- QuickFig (from this branch's add-ons): its worker runs as the account's own PHP (a FastCGI request with the
# account's key to the worker the daemon keeps in hostdata\NAME\.quickfig, closed to the account); a WordPress setting
# saved on its page lands in wp-config.php; a junction an account plants as its .quickfig is set aside, never followed
if ($qfSt -notmatch '^done ') { throw "QuickFig was not installed from this branch's add-ons: $qfSt" }
$wp = $folder.FullName
New-Item -ItemType Directory -Path "$wp\wp-includes" -Force | Out-Null
[IO.File]::WriteAllText("$wp\wp-config.php", "<?php`ndefine('DB_NAME', 'wp');`ndefine('WP_DEBUG', false);`n`$table_prefix = 'wp_';`nrequire_once ABSPATH . 'wp-settings.php';`n")
[IO.File]::WriteAllText("$wp\wp-settings.php", "<?php`n")
[IO.File]::WriteAllText("$wp\wp-load.php", "<?php`n")
[IO.File]::WriteAllText("$wp\wp-includes\version.php", "<?php`n`$wp_version = '6.9';`n")
RunDaemonNow
$qfDir = "$Root\hostdata\zadmin\.quickfig"
for ($i = 0; $i -lt 40 -and -not (Test-Path "$qfDir\helper.php"); $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
if (-not (Test-Path "$qfDir\helper.php")) { throw "QuickFig: the daemon did not put its worker in $qfDir ($((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'QuickFig' | Select-Object -Last 4) -join ' / '))" }
$qfAcl = (icacls.exe $qfDir) -join ' '
if ($qfAcl -notmatch 'NT SERVICE\\SentoraPHP-zadmin:\(OI\)\(CI\)\(RX\)' -or $qfAcl -match 'SentoraPHP-zadmin:\(OI\)\(CI\)\(M\)|SentoraPHP-zadmin:\(I\)') { throw "QuickFig: the account may change its worker's folder: $qfAcl" }
$c = (Page '/?module=quickfig' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'QuickFig: its page does not load' }
if ($c -notmatch "site=(\d+)`"><b>$([regex]::Escape($dom))</b>") { throw "QuickFig: $dom is not in its list of sites" }
$qfSite = $Matches[1]
$c = (Page "/?module=quickfig&site=$qfSite" $null).Content
if ($c -notmatch 'DISALLOW_FILE_EDIT|theme and plugin editor') { $tx = ($c -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' '); throw "QuickFig: the site's WordPress settings are not shown: $($tx.Substring(0, [Math]::Min(600, $tx.Length)))" }
$p = Page "/?module=quickfig&site=$qfSite&action=Save" @{ csfr_token = (Token $c); q_DISALLOW_FILE_EDIT = 'on' }
$cfg = [IO.File]::ReadAllText("$wp\wp-config.php")
if ($cfg -notmatch "define\(\s*'DISALLOW_FILE_EDIT',\s*true\s*\)") { $tx = ($p.Content -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' '); throw "QuickFig: the setting did not reach wp-config.php ($cfg): $($tx.Substring(0, [Math]::Min(600, $tx.Length)))" }
$owner = (Get-Acl "$wp\wp-config.php").Owner
Ok "QuickFig: installed from this branch's add-ons, its worker in $qfDir (the account only reads it), a setting saved on its page is in wp-config.php (the file's owner: $owner)"
# (an account that plants a junction as its .quickfig: the daemon sets it aside and changes nothing where it leads)
$qfTarget = "$Root\configs\php"
$aclBefore = (icacls.exe $qfTarget) -join ' '
Remove-Item "$Root\hostdata\zadmin\.quickfig" -Recurse -Force -ErrorAction SilentlyContinue
cmd.exe /c "mklink /J `"$Root\hostdata\zadmin\.quickfig`" `"$qfTarget`"" | Out-Null
RunDaemonNow
$aside = $null
for ($i = 0; $i -lt 40 -and -not $aside; $i++) { Start-Sleep 3; $aside = Get-ChildItem "$Root\hostdata\zadmin" -Force -Filter '.quickfig-set-aside-*' -ErrorAction SilentlyContinue | Select-Object -First 1; if ($i % 10 -eq 9) { RunDaemonNow } }
if (-not $aside) { throw "QuickFig: a junction planted as zadmin's .quickfig was not set aside" }
if (((icacls.exe $qfTarget) -join ' ') -ne $aclBefore) { throw "QuickFig: the rights of $qfTarget changed through the junction: $((icacls.exe $qfTarget) -join ' ')" }
if (Test-Path "$qfTarget\helper.php") { throw "QuickFig: its worker was written through the junction into $qfTarget" }
cmd.exe /c "rmdir `"$($aside.FullName)`"" | Out-Null
for ($i = 0; $i -lt 40 -and -not (Test-Path "$qfDir\helper.php"); $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
if (-not (Test-Path "$qfDir\helper.php")) { throw "QuickFig: the daemon did not make zadmin's worker again after the junction" }
Ok "QuickFig: a junction planted as an account's .quickfig is set aside; nothing changed where it led"
# --- Apps (from this branch's add-ons): WordPress installed into a folder of the domain through its page, by Apps'
# worker as the account's own PHP (hostdata\NAME\.apps, closed to the account; the task on its input, never on a command
# line); the site serves it, its files are the account's; removed again, its folder goes and its database too
if ($apSt -notmatch '^done ') { throw "Apps was not installed from this branch's add-ons: $apSt" }
RunDaemonNow
$apDir = "$Root\hostdata\zadmin\.apps"
for ($i = 0; $i -lt 40 -and -not (Test-Path "$apDir\worker.php"); $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
if (-not (Test-Path "$apDir\worker.php")) { throw "Apps: the daemon did not put its worker in $apDir ($((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Apps' | Select-Object -Last 4) -join ' / '))" }
$apAcl = (icacls.exe $apDir) -join ' '
if ($apAcl -notmatch 'NT SERVICE\\SentoraPHP-zadmin:\(OI\)\(CI\)\(RX\)' -or $apAcl -match 'SentoraPHP-zadmin:\(OI\)\(CI\)\(M\)|SentoraPHP-zadmin:\(I\)') { throw "Apps: the account may change its worker's folder: $apAcl" }
$c = (Page '/?module=apps' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:' -or $c -notmatch 'Install WordPress' -or $c -notmatch 'Install OpenCart') { throw 'Apps: its page does not load, or does not offer WordPress and OpenCart' }
if ($c -match 'Install Snipe-IT|Deploy from Git') { throw 'Apps: Snipe-IT or Git deploy is offered on Windows' }
$c = (Page '/?module=apps&app=wordpress' $null).Content
if ($c -notmatch "<option value=`"(\d+)`"[^>]*>$([regex]::Escape($dom))</option>") { throw "Apps: $dom is not among the websites of the install form" }
$apSite = $Matches[1]
$apPass = 'Apps-test-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
[IO.File]::WriteAllText("$Root\hostdata\zadmin\tmp\apps-trace", '')
$p = Page '/?module=apps&action=Install' @{ csfr_token = (Token $c); inApp = 'wordpress'; inSite = $apSite; inFolder = 'blog'; inTitle = 'Apps test blog'; inAdmin = 'blogowner'; inEmail = 'owner@example.net'; inPass = $apPass; inPass2 = $apPass }
$said = ([regex]::Matches($p.Content, '(?s)class="ap-msg[^"]*"[^>]*>(.*?)</div>') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim() }) -join ' / '
if ($said -notmatch 'is being installed') { throw "Apps: the install was not taken: $said" }
$apId = PpSql "SELECT ap_id_pk FROM sentora_core.x_apps WHERE ap_sub_vc = 'blog' AND ap_deleted_in IS NULL ORDER BY ap_id_pk DESC LIMIT 1"
$apState = ''
for ($i = 0; $i -lt 100; $i++) { Start-Sleep 6; $apState = PpSql "SELECT ap_state_vc FROM sentora_core.x_apps WHERE ap_id_pk = $apId"; if ($apState -in @('ready', 'failed')) { break }; if ($i % 5 -eq 4) { RunDaemonNow } }
$apOut = PpSql "SELECT REPLACE(ap_out_tx, '\n', ' / ') FROM sentora_core.x_apps WHERE ap_id_pk = $apId"
Remove-Item "$Root\hostdata\zadmin\tmp\apps-trace" -Force -ErrorAction SilentlyContinue
if ($apState -ne 'ready') {
    Write-Host "Apps clues: MySQL users: $(PpSql "SELECT GROUP_CONCAT(CONCAT(user, '@', host, ' ', plugin) SEPARATOR ', ') FROM mysql.user WHERE user LIKE 'zadmin\_wp%'"); name resolving off: $(PpSql 'SELECT @@skip_name_resolve')"
    Write-Host "Apps clues: MySQL log: $((Get-Content "$Root\logs\mysql\mysql_error.log" -Tail 6 -ErrorAction SilentlyContinue) -join ' / ')"
}
if ($apState -ne 'ready') { throw "Apps: WordPress was not installed (state $apState): $apOut (daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Apps' | Select-Object -Last 4) -join ' / '))" }
$blog = Join-Path $folder.FullName 'blog'
if ($apOut -notmatch 'verifies against checksums' -or $apOut -notmatch 'password is the one you chose' -or $apOut -match 'Admin password: \w{6}') {
    # (what is there, to see which step did not say what it did)
    $wpc = "$Root\data\sentora\apps\wp-cli.phar"
    Write-Host "Apps clues: wp-config.php there: $(Test-Path "$blog\wp-config.php"); php-error.log: $((Get-Content "$Root\hostdata\zadmin\tmp\php-error.log" -Tail 8 -ErrorAction SilentlyContinue) -join ' / ')"
    Write-Host "Apps clues: blog folder: $((Get-ChildItem $blog -ErrorAction SilentlyContinue | Select-Object -First 12 | ForEach-Object Name) -join ', ')"
    $ErrorActionPreference = 'Continue'
    Write-Host "Apps clues: wp --info: $((& "$Root\bin\php\php.exe" -c "$Root\configs\php\zadmin.ini" -d auto_prepend_file= -d open_basedir= -d display_errors=stderr $wpc --info 2>&1) -join ' / ')"
    Write-Host "Apps clues: wp core version: $((& "$Root\bin\php\php.exe" -c "$Root\configs\php\zadmin.ini" -d auto_prepend_file= -d open_basedir= -d display_errors=stderr $wpc --path=$blog core version 2>&1) -join ' / ')"
    throw "Apps: WordPress's install did not do every step: $apOut"
}
# (MySQL restarted first: the site's own first login then needs MySQL's public key, which its PHP must be able to read)
$myDeps = @((Get-Service MySQL).DependentServices | Where-Object Status -eq 'Running')
Restart-Service MySQL -Force; $myDeps | Start-Service; Start-Sleep 3
$apPage = Site $dom '/blog/'
if ($apPage -notmatch 'Apps test blog') { throw "Apps: the new WordPress is not served at http://$dom/blog/: $($apPage.Substring(0, [Math]::Min(300, $apPage.Length)))" }
if ((Site $dom '/blog/wp-login.php') -notmatch 'user_login') { throw 'Apps: its login page is not served' }
$owner = (Get-Acl "$blog\wp-config.php").Owner
if ($owner -notmatch 'SentoraPHP-zadmin') { throw "Apps: wp-config.php was not written by the account's own PHP (its owner: $owner)" }
$apVer = PpSql "SELECT ap_version_vc FROM sentora_core.x_apps WHERE ap_id_pk = $apId"
if (Get-ChildItem "$Root\hostdata\zadmin\tmp" -Filter "apps-task-$apId.*" -ErrorAction SilentlyContinue) { throw 'Apps: the task files were left in the account''s tmp folder' }
Ok "Apps: installed from this branch's add-ons; WordPress $apVer installed at http://$dom/blog/ through its page by the account's own PHP (wp-config.php's owner: $owner), checked against wordpress.org"
$c = (Page '/?module=apps' $null).Content
$p = Page '/?module=apps&action=Remove' @{ csfr_token = (Token $c); inId = $apId }
for ($i = 0; $i -lt 100; $i++) { Start-Sleep 6; $apState = PpSql "SELECT ap_state_vc FROM sentora_core.x_apps WHERE ap_id_pk = $apId"; if ($apState -in @('removed', 'failed')) { break }; if ($i % 5 -eq 4) { RunDaemonNow } }
if ($apState -ne 'removed' -or (Test-Path $blog)) { throw "Apps: WordPress was not removed (state $apState, folder there: $(Test-Path $blog)): $(PpSql "SELECT ap_out_tx FROM sentora_core.x_apps WHERE ap_id_pk = $apId")" }
$apDb = PpSql "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'zadmin\_wp%'"
if ($apDb -ne '0') { throw "Apps: the removed app's database is still there" }
Ok 'Apps: removed on its page: its folder and its database are gone'
# OpenCart the same way: its own installer as the account's PHP, then made safe (install/ gone, storage/ out of the website,
# admin/ renamed); the shop and its admin are served; removed again with its storage folder and database
$c = (Page '/?module=apps&app=opencart' $null).Content
if ($c -notmatch "<option value=`"(\d+)`"[^>]*>$([regex]::Escape($dom))</option>") { throw "Apps: $dom is not among the websites of OpenCart's install form" }
$p = Page '/?module=apps&action=Install' @{ csfr_token = (Token $c); inApp = 'opencart'; inSite = $Matches[1]; inFolder = 'shop'; inTitle = 'Apps test shop'; inAdmin = 'shopowner'; inEmail = 'owner@example.net'; inPass = $apPass; inPass2 = $apPass }
$said = ([regex]::Matches($p.Content, '(?s)class="ap-msg[^"]*"[^>]*>(.*?)</div>') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim() }) -join ' / '
if ($said -notmatch 'is being installed') { throw "Apps: OpenCart's install was not taken: $said" }
$ocId = PpSql "SELECT ap_id_pk FROM sentora_core.x_apps WHERE ap_sub_vc = 'shop' AND ap_app_vc = 'opencart' AND ap_deleted_in IS NULL ORDER BY ap_id_pk DESC LIMIT 1"
$apState = ''
for ($i = 0; $i -lt 100; $i++) { Start-Sleep 6; $apState = PpSql "SELECT ap_state_vc FROM sentora_core.x_apps WHERE ap_id_pk = $ocId"; if ($apState -in @('ready', 'failed')) { break }; if ($i % 5 -eq 4) { RunDaemonNow } }
$apOut = PpSql "SELECT REPLACE(ap_out_tx, '\n', ' / ') FROM sentora_core.x_apps WHERE ap_id_pk = $ocId"
if ($apState -ne 'ready') { throw "Apps: OpenCart was not installed (state $apState): $apOut (php-error.log: $((Get-Content "$Root\hostdata\zadmin\tmp\php-error.log" -Tail 6 -ErrorAction SilentlyContinue) -join ' / '))" }
$shop = Join-Path $folder.FullName 'shop'
$ocLogin = PpSql "SELECT ap_login_vc FROM sentora_core.x_apps WHERE ap_id_pk = $ocId"
$ocStore = "$Root\hostdata\zadmin\opencart-storage\app$ocId"
if ($apOut -notmatch 'password is the one you chose' -or $ocLogin -notmatch '^admin[0-9a-f]{6}/$' -or (Test-Path "$shop\install") -or (Test-Path "$shop\admin") -or (Test-Path "$shop\system\storage") -or -not (Test-Path $ocStore)) {
    throw "Apps: OpenCart was not made safe (admin: $ocLogin; install/ there: $(Test-Path "$shop\install"); admin/ there: $(Test-Path "$shop\admin"); storage moved: $(Test-Path $ocStore)): $apOut"
}
$ocPage = Site $dom '/shop/'
if ($ocPage -notmatch 'Apps test shop') { throw "Apps: the new OpenCart is not served at http://$dom/shop/: $(($ocPage -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, [Math]::Min(400, ($ocPage -replace '<[^>]+>', ' ' -replace '\s+', ' ').Length)))" }
if ((Site $dom "/shop/$ocLogin") -notmatch 'input-username|name="username"') { throw "Apps: OpenCart's admin login is not served at /shop/$ocLogin" }
$owner = (Get-Acl "$shop\config.php").Owner
if ($owner -notmatch 'SentoraPHP-zadmin') { throw "Apps: OpenCart's config.php was not written by the account's own PHP (its owner: $owner)" }
Ok "Apps: OpenCart installed at http://$dom/shop/ by the account's own PHP and made safe (admin at $ocLogin, storage outside the website)"
$c = (Page '/?module=apps' $null).Content
$p = Page '/?module=apps&action=Remove' @{ csfr_token = (Token $c); inId = $ocId }
for ($i = 0; $i -lt 100; $i++) { Start-Sleep 6; $apState = PpSql "SELECT ap_state_vc FROM sentora_core.x_apps WHERE ap_id_pk = $ocId"; if ($apState -in @('removed', 'failed')) { break }; if ($i % 5 -eq 4) { RunDaemonNow } }
if ($apState -ne 'removed' -or (Test-Path $shop) -or (Test-Path $ocStore)) { throw "Apps: OpenCart was not removed (state $apState, folder there: $(Test-Path $shop), storage there: $(Test-Path $ocStore)): $(PpSql "SELECT ap_out_tx FROM sentora_core.x_apps WHERE ap_id_pk = $ocId")" }
if ((PpSql "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'zadmin\_oc%'") -ne '0') { throw "Apps: the removed OpenCart's database is still there" }
Ok 'Apps: OpenCart removed on its page: its folder, its storage folder and its database are gone'
# --- Web Hardening (from this branch's add-ons): ModSecurity switched on through its page turns attacks on a website
# away (403) and lets an ordinary request through; a ban by hand is a block rule in Windows Firewall, gone on Unban;
# flood protection's every-minute task (SYSTEM) bans an address that sent too many requests in a minute
if ($whSt -notmatch '^done ') { throw "Web Hardening was not installed from this branch's add-ons: $whSt" }
function Code($h, $path) { $ErrorActionPreference = 'Continue'; (& curl.exe -s --max-time 30 -o NUL -w '%{http_code}' -H "Host: $h" "http://127.0.0.1$path" 2>&1) -join '' }
function WhPage($tab, $action, $body) { $q = Page ("/?module=php_hardening" + $(if ($tab) { "&tab=$tab" })) $null; $b = @{ csfr_token = (Token $q.Content) }; foreach ($k in $body.Keys) { $b[$k] = $body[$k] }; return Page ("/?module=php_hardening" + $(if ($tab) { "&tab=$tab" }) + "&action=$action") $b }
function WhDaemonLog { (Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Web Hardening' | Select-Object -Last 5) -join ' / ' }
$c = (Page '/?module=php_hardening' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:' -or $c -notmatch 'ModSecurity \(in Apache\)' -or $c -notmatch 'Not on Windows') { throw 'Web Hardening: its page does not load the Windows way' }
$msConf = "$Root\configs\apache\modsecurity.d\sentora-web-hardening.conf"
$null = WhPage '' 'ModSec' @{ inMsMode = 'on'; inMsLevel = '1'; inMsThreshold = '5' }
RunDaemonNow
for ($i = 0; $i -lt 40 -and -not (Test-Path $msConf); $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
if (-not (Test-Path $msConf)) { throw "Web Hardening: ModSecurity was not switched on ($(WhDaemonLog))" }
Start-Sleep 5
$mods = (& "$Root\bin\apache\bin\httpd.exe" -M -f "$Root\configs\apache\httpd.conf" 2>&1) -join ' '
if ($mods -notmatch 'security2_module' -or $mods -notmatch 'reqtimeout_module') { throw "Web Hardening: Apache has not loaded ModSecurity and mod_reqtimeout: $mods" }
$xss = Code $dom '/?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E'; $sqli = Code $dom '/?id=1%27%20OR%20%271%27%3D%271%27%20--%20'; $trav = Code $dom '/?file=../../../../windows/win.ini'; $plain = Code $dom '/?page=about&lang=en'
if ($xss -ne '403' -or $sqli -ne '403' -or $trav -ne '403') { throw "Web Hardening: ModSecurity did not turn the attacks away (cross-site scripting $xss, SQL injection $sqli, path traversal $trav; 403 expected) ($(WhDaemonLog))" }
if ($plain -eq '403' -or $plain -eq '000') { throw "Web Hardening: an ordinary request was refused ($plain)" }
$pnlHost = PpSql "SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc = 'sentora_domain'"
$pnl = Code $pnlHost '/?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E'
if ($pnl -eq '403') { throw 'Web Hardening: the panel itself was blocked (it is only watched)' }
RunDaemonNow
$caught = '0'
for ($i = 0; $i -lt 20; $i++) { Start-Sleep 3; $caught = PpSql "SELECT COUNT(*) FROM sentora_core.x_ph_caught WHERE ca_feature_vc = 'modsecurity' AND ca_action_vc = 'drop'"; if ([int]$caught -ge 3) { break }; if ($i % 10 -eq 9) { RunDaemonNow } }
if ([int]$caught -lt 3) { throw "Web Hardening: the blocked requests are not in its list ($caught)" }
Ok "Web Hardening: installed from this branch's add-ons; ModSecurity switched on through its page: cross-site scripting, SQL injection and path traversal 403, an ordinary request $plain, the panel itself only watched ($pnl); $caught blocked requests in its list"
$null = WhPage '' 'ModSec' @{ inMsMode = 'off'; inMsLevel = '1'; inMsThreshold = '5' }
RunDaemonNow
for ($i = 0; $i -lt 40 -and (Test-Path $msConf); $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
Start-Sleep 5
if ((Test-Path $msConf) -or (Code $dom '/?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E') -eq '403') { throw 'Web Hardening: ModSecurity was not switched off again' }
if ((Get-Service (PpSql "SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc = 'apache_sn'")).Status -ne 'Running') { throw 'Web Hardening: Apache does not run after ModSecurity was switched off' }
Ok 'Web Hardening: ModSecurity switched off again: its file gone, Apache runs, the same request passes'
# bans by hand: Windows Firewall (the daemon replaces the rule when the list changes: one read while it does finds nothing, and the loop reads again)
function BanRule { @(Get-NetFirewallRule -DisplayName 'Sentora Web Hardening bans' -ErrorAction SilentlyContinue | ForEach-Object { ($_ | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue).RemoteAddress }) }
$null = WhPage 'bans' 'Ban' @{ inBanIp = '203.0.113.77'; inBanHours = '1'; inBanWhy = 'Windows test' }
for ($i = 0; $i -lt 30 -and (BanRule) -notcontains '203.0.113.77'; $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
$rule = @(Get-NetFirewallRule -DisplayName 'Sentora Web Hardening bans' -ErrorAction SilentlyContinue)
if ((BanRule) -notcontains '203.0.113.77' -or $rule[0].Action -ne 'Block' -or $rule[0].Direction -ne 'Inbound' -or $rule[0].Enabled -ne 'True') { throw "Web Hardening: the ban by hand is not a block rule in Windows Firewall ($((BanRule) -join ', ')) ($(WhDaemonLog))" }
# (the add-on's own part: the module's description above it names fail2ban for Linux panels; the daemon writes the
# rule first and the page's list when its run ends, a moment later)
for ($k = 0; $k -lt 10; $k++) {
    if ($k) { Start-Sleep 3 }
    $c = (Page '/?module=php_hardening&tab=bans' $null).Content
    $i = $c.IndexOf('ph-pagetabs'); $c = if ($i -ge 0) { $c.Substring($i) } else { '' }
    if ($c -match '203\.0\.113\.77') { break }
}
if ($c -notmatch '203\.0\.113\.77' -or $c -notmatch 'Windows Firewall (on|off)' -or $c -match 'fail2ban') {
    $tx = ($c -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ')
    throw "Web Hardening: the Bans page does not show the ban the Windows way (address shown: $($c -match '203\.0\.113\.77'); Windows Firewall shown: $($c -match 'Windows Firewall (on|off)'); fail2ban named: $($c -match 'fail2ban')): $($tx.Substring(0, [Math]::Min(500, $tx.Length)))"
}
$null = WhPage 'bans' 'Unban' @{ inUnban = '203.0.113.77' }
for ($i = 0; $i -lt 30 -and (BanRule) -contains '203.0.113.77'; $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
if ((BanRule) -contains '203.0.113.77') { throw 'Web Hardening: Unban did not take the address out of Windows Firewall' }
Ok 'Web Hardening: a ban by hand is an inbound block rule in Windows Firewall ("Sentora Web Hardening bans"), shown on the Bans page; Unban takes it away'
# flood protection: on through its page; the daemon sets up the every-minute task; an address over the limit in a
# website's log is banned by that task (the daemon not asked)
$null = WhPage 'flood' 'Flood' @{ inFloodOn = '1'; inFloodLimit = '30'; inFloodMinutes = '10' }
RunDaemonNow
for ($i = 0; $i -lt 30 -and -not (Get-ScheduledTask -TaskName 'Sentora Web Hardening' -ErrorAction SilentlyContinue); $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
$ft = Get-ScheduledTask -TaskName 'Sentora Web Hardening' -ErrorAction SilentlyContinue
if (-not $ft -or $ft.Principal.UserId -notmatch 'SYSTEM') { throw "Web Hardening: flood protection's every-minute task was not set up ($(WhDaemonLog))" }
$floodLog = "$Root\logs\domains\zadmin\floodtest.example-access.log"
[IO.File]::WriteAllText($floodLog, '')
# (the task sees the new log once, from its end; then the requests come)
Start-Sleep 75
$t = [DateTime]::UtcNow.ToString('dd/MMM/yyyy:HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
$lines = (1..45 | ForEach-Object { "203.0.113.88 - - [$t +0000] `"GET /search?q=$_ HTTP/1.1`" 200 512 `"-`" `"flood-test`" 900" }) -join "`n"
[IO.File]::AppendAllText($floodLog, $lines + "`n")
for ($i = 0; $i -lt 40 -and (BanRule) -notcontains '203.0.113.88'; $i++) { Start-Sleep 3 }
if ((BanRule) -notcontains '203.0.113.88') { throw "Web Hardening: the every-minute task did not ban an address with 45 requests in a minute ($((Get-ScheduledTaskInfo -TaskName 'Sentora Web Hardening').LastTaskResult)) ($(WhDaemonLog))" }
Ok 'Web Hardening: flood protection: its every-minute task (SYSTEM) banned an address that sent 45 requests in a minute, in Windows Firewall'
$null = WhPage 'bans' 'Unban' @{ inUnban = '203.0.113.88' }
$null = WhPage 'flood' 'Flood' @{ inFloodOn = '0'; inFloodLimit = '300'; inFloodMinutes = '60' }
RunDaemonNow
for ($i = 0; $i -lt 30 -and ((Get-ScheduledTask -TaskName 'Sentora Web Hardening' -ErrorAction SilentlyContinue) -or (BanRule)); $i++) { Start-Sleep 3; if ($i % 10 -eq 9) { RunDaemonNow } }
Remove-Item $floodLog -Force -ErrorAction SilentlyContinue
if ((Get-ScheduledTask -TaskName 'Sentora Web Hardening' -ErrorAction SilentlyContinue) -or (BanRule)) { throw 'Web Hardening: flood protection off: its task or its ban rule is still there' }
Ok 'Web Hardening: flood protection off: its task and the ban rule are gone'
# --- another PHP version for one domain (Domains page): the account's own service runs it too (its own php-cgi and
# pool), still as the account's Windows account; back to the panel's PHP, the domain goes back
# (a failure here is reported at the very end, so the checks after it still run)
$phpFail = $null
try {
if (Test-Path "$Root\bin\php-8.4\php-cgi.exe") {
    $c = (Page '/?module=php_versions' $null).Content
    if ($c -match 'Fatal error|Uncaught|Warning:' -or $c -notmatch 'PHP 8\.4' -or $c -notmatch 'name="inEnabled_8_4" value="1" checked' -or $c -match 'sentora-php-install 7\.1|-fpm ') { $tx = (($c -replace '(?s)<script.*?</script>', ' ') -replace '<[^>]+>', ' ' -replace '\s+', ' '); $at = [Math]::Max(0, $tx.IndexOf('PHP 8.5')); throw "PHP versions: the PHP Versions page does not show 8.4 switched on the Windows way: $($tx.Substring($at, [Math]::Min(600, $tx.Length - $at)))" }
    Ok 'PHP versions: the PHP Versions page shows 8.4 (and 8.3) switched on, without Linux''s PHP-FPM and updates'
    Set-Content "$($folder.FullName)\v.php" '<?php echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION . " " . trim((string) shell_exec("whoami"));' -Encoding ASCII
    # (the domain's ID: the DNS part below looks it up later)
    $pvMy = (Get-ChildItem "$Root\bin" -Recurse -Filter mysql.exe | Select-Object -First 1).FullName
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $pvId = (& $pvMy --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT vh_id_pk FROM sentora_core.x_vhosts WHERE vh_name_vc='$dom' AND vh_deleted_ts IS NULL") -join ''
    Remove-Item Env:\MYSQL_PWD
    if ($pvId -notmatch '^\d+$') { throw "PHP versions: no domain ID for $dom ($pvId)" }
    function SetPhp($ver) {
        $p = Page '/?module=domains' $null
        $null = Page '/?module=domains&action=SetPhpVersion' @{ csfr_token = (Token $p.Content); inDomainId = $pvId; inPhpVersion = $ver }
        $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) }
    }
    SetPhp '8.4'
    $pv = ''
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep 3; $pv = Site $dom '/v.php'; if ($pv -match '^8\.4 ') { break }
        if ($i % 10 -eq 9) { $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) } }
    }
    if ($pv -ne '8.4 nt service\sentoraphp-zadmin') {
        $myc = (Get-ChildItem "$Root\bin" -Recurse -Filter mysql.exe | Select-Object -First 1).FullName
        $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
        $dbv = (& $myc --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT CONCAT(vh_type_in, ':', IFNULL(vh_php_version_vc, 'none')) FROM sentora_core.x_vhosts WHERE vh_id_pk=$pvId; SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc='php_versions_enabled'") -join ' / '
        Remove-Item Env:\MYSQL_PWD
        $ErrorActionPreference = 'Continue'
        $syncSaid = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$Root\bin\phpaccount.ps1" sync 2>&1 | Out-String)
        $ErrorActionPreference = 'Stop'
        Write-Host "   (diagnosis) domain type:version / enabled: $dbv"
        Write-Host "   (diagnosis) wanted.txt: $((Get-Content "$Root\data\sentora\phpaccounts\wanted.txt" -ErrorAction SilentlyContinue) -join ' | ')"
        Write-Host "   (diagnosis) zadmin.json: $(Get-Content "$Root\configs\php\accounts\zadmin.json" -Raw -ErrorAction SilentlyContinue)"
        Write-Host "   (diagnosis) phpaccount.ps1 sync now: $syncSaid"
        Write-Host "   (diagnosis) zadmin.conf pools: $((Select-String -Path "$Root\configs\apache\php-accounts\zadmin.conf" -Pattern 'balancer://' | ForEach-Object Line) -join ' | ')"
        throw "PHP versions: $dom set to PHP 8.4 answers '$pv' (pool: $(Select-String -Path "$Root\configs\apache\php-accounts\zadmin.conf" -Pattern 'php84' -ErrorAction SilentlyContinue); daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'PHP|Websites' | Select-Object -Last 4) -join ' / '))" }
    Ok "PHP versions: $dom set to PHP 8.4 on the Domains page runs it, as the account's own Windows account"
    SetPhp ''
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep 3; $pv = Site $dom '/v.php'; if ($pv -match '^8\.5 ') { break }
        if ($i % 10 -eq 9) { $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) } }
    }
    if ($pv -notmatch '^8\.5 ') { throw "PHP versions: back to the panel's PHP, $dom answers '$pv'" }
    Ok "PHP versions: back to the panel's PHP (8.5), $dom runs it again"
    Remove-Item "$($folder.FullName)\v.php" -Force
    # --- PHP Versions > Extensions: bz2 (shipped, not switched on by the installer) on for the panel's PHP 8.5: the
    # daemon tries it, writes it into php.ini, and the account's PHP is rebuilt with it; then off again. com_dotnet is
    # never offered (COM would let a site run any program)
    function ExtSave($want) {
        $c = (Page '/?module=php_versions' $null).Content
        $b = @{ csfr_token = (Token $c) }
        foreach ($m in [regex]::Matches($c, 'name="(peon_[a-z0-9_]+)" value="1"( checked)?')) { if ($m.Groups[2].Success) { $b[$m.Groups[1].Value] = '1' } }
        foreach ($k in $want.Keys) { if ($want[$k]) { $b[$k] = '1' } else { $b.Remove($k) } }
        $p = Page '/?module=php_versions&action=SaveExtensions' $b
        if ($p.Content -notmatch 'Saved\. The daemon tries PHP') { throw "PHP extensions: not saved: $(([regex]::Match($p.Content, '(?s)zannounce\w*[^>]*>(.{0,300})')).Groups[1].Value)" }
    }
    Set-Content "$($folder.FullName)\e.php" '<?php echo extension_loaded("bz2") ? "bz2 on" : "bz2 off";' -Encoding ASCII
    $c = ''
    for ($i = 0; $i -lt 40; $i++) {
        $c = (Page '/?module=php_versions' $null).Content
        if ($c -match 'name="peon_8_5__bz2"') { break }
        if ($i % 10 -eq 0) { $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) } }
        Start-Sleep 3
    }
    if ($c -notmatch 'name="peon_8_5__bz2"') { throw "PHP extensions: the page does not offer bz2 for PHP 8.5 (the daemon's list: $(Get-Content "$Root\data\sentora\php-extensions.json" -Raw -ErrorAction SilentlyContinue | Select-Object -First 1))" }
    if ($c -match 'name="peon_[0-9_]+__com_dotnet"' -or $c -notmatch 'com_dotnet') { throw 'PHP extensions: com_dotnet is offered, or not listed as never offered' }
    if ((Site $dom '/e.php') -ne 'bz2 off') { throw "PHP extensions: bz2 is already on for $dom" }
    function ExtWait($want) {
        $got = ''
        for ($i = 0; $i -lt 60; $i++) {
            Start-Sleep 3; $got = Site $dom '/e.php'; if ($got -eq $want) { break }
            if ($i % 10 -eq 0) { $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) } }
        }
        return $got
    }
    ExtSave @{ 'peon_8_5__bz2' = $true }
    $got = ExtWait 'bz2 on'
    if ($got -ne 'bz2 on') { throw "PHP extensions: bz2 switched on, but $dom says '$got' (php.ini: $((Select-String -Path "$Root\bin\php\php.ini" -Pattern 'bz2' | ForEach-Object Line) -join ' | '); daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'PHP' | Select-Object -Last 4) -join ' / '))" }
    $pm = (& "$Root\bin\php\php.exe" -m 2>&1) -join ' '
    if ($pm -notmatch '\bbz2\b' -or $pm -match 'Warning') { throw "PHP extensions: the panel's PHP after bz2 was switched on: $pm" }
    Ok "PHP extensions: bz2 switched on for PHP 8.5 on the page: tried first, in php.ini, and $dom's PHP (the account's service) has it"
    ExtSave @{ 'peon_8_5__bz2' = $false }
    $got = ExtWait 'bz2 off'
    if ($got -ne 'bz2 off') { throw "PHP extensions: bz2 switched off, but $dom says '$got'" }
    Remove-Item "$($folder.FullName)\e.php" -Force
    Ok 'PHP extensions: switched off again, gone from the site''s PHP; com_dotnet is never offered'
} else { throw 'PHP versions: the installer did not add PHP 8.4 (bin\php-8.4)' }
} catch { $phpFail = "$_"; Write-Host "   (reported at the end) $phpFail" }
# (a daemon run that began before the parked domain was saved serves the domain first: the next run brings the parked one)
$pk = ''
for ($i = 0; $i -lt 60; $i++) {
    $pk = Site $park '/'; if ($pk -ne '' -and $pk -notmatch 'inUsername|Your Sentora account is active') { break }
    # (asked again now and then: a run that was already going when it was asked does not pick the parked domain up)
    if ($i -gt 0 -and $i % 10 -eq 0) { $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) } }
    Start-Sleep 3
}
if ($pk -match 'inUsername|Your Sentora account is active' -or $pk -eq '') {
    $inConf = Select-String -Path "$Root\configs\apache\sentora-vhosts.conf" -Pattern ([regex]::Escape($park)) -Context 0, 4 -ErrorAction SilentlyContinue | Out-String
    throw "the parked domain $park is not served (the page said: '$parkedSaid'; in sentora-vhosts.conf: $($inConf.Trim()); it answered: $(($pk -replace '\s+', ' ').Substring(0, [Math]::Min(160, $pk.Length))))"
}
Ok "a parked domain ($park) shows the parking page"
if ((Site "nothere$n.example.net" '/') -notmatch 'inUsername') { throw 'a name no site claims does not land on the panel' }
Ok 'a name no site claims still lands on the panel (httpd-vhosts.conf stays first)'

# --- HTTPS: a certificate made on the Sencrypt page gives the domain its HTTPS site (sys_winvhosts at the daemon run),
# plain HTTP sends visitors there except Let's Encrypt's check files; the key is where the account's own PHP can not read it
function Tls($h, $path) { $ErrorActionPreference = 'Continue'; (& curl.exe -sk --max-time 30 --resolve "${h}:443:127.0.0.1" "https://$h$path" 2>&1) -join "`n" }
if ((Tls "nothere$n.example.net" '/') -notmatch 'inUsername') { throw 'HTTPS: a name no site claims does not land on the panel' }
Ok 'HTTPS: the panel answers on 443 with the server certificate (names no site claims)'
$p = Page '/?module=sencrypt' $null
$p = Page '/?module=sencrypt&ShowPanel=third-party&action=Makenew' @{ csfr_token = (Token $p.Content); inDomain = $dom; inName = 'Test State'; inAddress = 'admin@example.test'; inCity = 'Test City'; inCountry = 'US'; inCompany = 'Test Company' }
$crt = "$Root\data\sentora\certs\zadmin\ssl\sencrypt\third_party\$dom\cert.pem"
$key = "$Root\data\sentora\certs\zadmin\ssl\sencrypt\third_party\$dom\private.pem"
if (-not (Test-Path $crt) -or -not (Test-Path $key)) {
    $said = ([regex]::Matches($p.Content, '(?s)class="alert[^"]*"[^>]*>(.{0,300}?)</') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', ' ').Trim() }) -join ' / '
    throw "Sencrypt made no certificate for $dom (the page said: '$said'; certs: $((Get-ChildItem "$Root\data\sentora\certs" -Recurse -ErrorAction SilentlyContinue | ForEach-Object FullName) -join ', '))"
}
Ok "Sencrypt made a self-signed certificate for $dom (in the panel's certs folder, not the site's)"
$p = Page '/?module=sentoraconfig' $null
$p = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
$ok = $false
for ($i = 0; $i -lt 60 -and -not $ok; $i++) { Start-Sleep 3; $ok = (Tls $dom '/') -match 'Your Sentora account is active' }
if (-not $ok) { throw "HTTPS: $dom is not served (sentora-vhosts.conf: $((Select-String -Path "$Root\configs\apache\sentora-vhosts.conf" -Pattern 'HTTPS|SSLCert' | ForEach-Object Line) -join ' / '); daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -Tail 8 -ErrorAction SilentlyContinue) -join ' / '))" }
# (Windows' curl uses Schannel, which does not show the certificate: .NET asks for it, with the name as SNI)
function CertSubject($h) {
    $c = New-Object Net.Sockets.TcpClient('127.0.0.1', 443)
    try {
        $ssl = New-Object Net.Security.SslStream($c.GetStream(), $false, ([Net.Security.RemoteCertificateValidationCallback] { $true }))
        $ssl.AuthenticateAsClient($h)
        return $ssl.RemoteCertificate.Subject
    } finally { $c.Close() }
}
$subj = CertSubject $dom
if ($subj -notmatch "CN=$([regex]::Escape($dom))(,|$)") { throw "HTTPS: $dom does not show its own certificate: $subj" }
Ok "HTTPS: $dom is served with its own certificate"
if ((Tls $dom '/who.php') -ne 'nt service\sentoraphp-zadmin') { throw "HTTPS: the domain's PHP runs as: $(Tls $dom '/who.php')" }
Ok 'HTTPS: its PHP is the account''s own, as on HTTP'
$ErrorActionPreference = 'Continue'
$r = (& curl.exe -s -o NUL --max-time 30 -w '%{http_code} %{redirect_url}' -H "Host: $dom" 'http://127.0.0.1/page?x=1' 2>&1) -join ''
$ErrorActionPreference = 'Stop'
if ($r -ne "301 https://$dom/page?x=1") { throw "HTTP does not send visitors to HTTPS: $r" }
Ok "plain HTTP sends visitors to https://$dom/ (301)"
$acme = "$Root\data\sentora\acme\.well-known\acme-challenge"
Set-Content "$acme\test-token-$n" "token-$n" -Encoding ASCII
Set-Content "$acme\test-$n.php" '<?php echo 40 + 2;' -Encoding ASCII
if ((Site $dom "/.well-known/acme-challenge/test-token-$n").Trim() -ne "token-$n") { throw "Let's Encrypt's check file is not served on plain HTTP: $(Site $dom "/.well-known/acme-challenge/test-token-$n")" }
if ((Site $dom "/.well-known/acme-challenge/test-$n.php") -match '^\s*42\s*$') { throw 'a PHP file in the check folder was run' }
Remove-Item "$acme\test-token-$n", "$acme\test-$n.php" -Force
Ok "Let's Encrypt's check files are served on plain HTTP for every site (as files only, never run)"
Set-Content "$($folder.FullName)\key.php" ('<?php echo trim((string) shell_exec(''type "' + $key + '" 2>&1''));') -Encoding ASCII
$k = Tls $dom '/key.php'
Remove-Item "$($folder.FullName)\key.php" -Force
if ($k -match 'PRIVATE KEY') { throw "the account's own PHP can read the site's private key" }
Ok "the account's own PHP can not read the site's private key ($(($k -split "`n")[0]))"
# deleting the certificate on the Sencrypt page: its files go, and the domain is back on plain HTTP at the next daemon run
$p = Page '/?module=sencrypt' $null
$p = Page '/?module=sencrypt&action=TPDelete' @{ csfr_token = (Token $p.Content); inName = $dom }
if (Test-Path $key) { throw "deleting the certificate on the Sencrypt page left its key ($key)" }
$p = Page '/?module=sentoraconfig' $null
$p = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
$ok = $false
for ($i = 0; $i -lt 80 -and -not $ok; $i++) {
    Start-Sleep 3; $ok = (Site $dom '/') -match 'Your Sentora account is active'
    # (a daemon run busy with a long job when it was asked: ask again)
    if (-not $ok -and $i % 30 -eq 29) { $p = Page '/?module=sentoraconfig' $null; $p = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) } }
}
if (-not $ok) { throw "after deleting its certificate, $dom is not back on plain HTTP (daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-Object -First 3) -join ' / ')): $(Site $dom '/')" }
if ((CertSubject $dom) -match "CN=$([regex]::Escape($dom))(,|$)") { throw "after deleting its certificate, $dom still shows it" }
Ok "a certificate deleted on the Sencrypt page: its files go, $dom is back on plain HTTP"

# --- the panel's own certificate: one made on the Sencrypt page for the panel's name becomes the server's (configs\ssl:
# panel, webmail, IMAP and SMTP) at the daemon run, the installer's is kept beside it; deleted, the installer's comes back
function CertOn($h, $port) {
    $c = New-Object Net.Sockets.TcpClient('127.0.0.1', $port)
    try {
        $ssl = New-Object Net.Security.SslStream($c.GetStream(), $false, ([Net.Security.RemoteCertificateValidationCallback] { $true }))
        $ssl.AuthenticateAsClient($h)
        return (New-Object Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)).Thumbprint
    } finally { $c.Close() }
}
function Thumb($file) { (New-Object Security.Cryptography.X509Certificates.X509Certificate2($file)).Thumbprint }
function DaemonNow { $p = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) } }
$srv = "$Root\configs\ssl\server.crt"
$instThumb = Thumb $srv
$mailUp = $false
try { $t = New-Object Net.Sockets.TcpClient('127.0.0.1', 993); $t.Close(); $mailUp = $true } catch { }
$p = Page '/?module=sencrypt' $null
$p = Page '/?module=sencrypt&ShowPanel=third-party&action=Makenew' @{ csfr_token = (Token $p.Content); inDomain = $pnlHost; inName = 'Test State'; inAddress = 'admin@example.test'; inCity = 'Test City'; inCountry = 'US'; inCompany = 'Test Company' }
$pcrt = "$Root\data\sentora\certs\zadmin\ssl\sencrypt\third_party\$pnlHost\cert.pem"
if (-not (Test-Path $pcrt)) { throw "Sencrypt made no certificate for the panel's name $pnlHost (panel_ssl_tx: $(PpSql "SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc = 'panel_ssl_tx'"))" }
$newThumb = Thumb $pcrt
DaemonNow
$ok = $false
for ($i = 0; $i -lt 80 -and -not $ok; $i++) {
    Start-Sleep 3
    try { $ok = (CertOn $pnlHost 443) -eq $newThumb } catch { }
    if (-not $ok -and $i % 30 -eq 29) { DaemonNow }
}
if (-not $ok) { throw "the panel's certificate made on the Sencrypt page is not served on 443 (server.crt: $(Thumb $srv), want $newThumb; daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Panel certificate') -join ' / '))" }
if ((Thumb "$srv.installer") -ne $instThumb) { throw "the installer's certificate was not kept beside it (server.crt.installer)" }
Ok "the panel's own certificate made on the Sencrypt page ($pnlHost) is the server's on 443; the installer's is kept beside it"
if ($mailUp) {
    $ok = $false
    for ($i = 0; $i -lt 40 -and -not $ok; $i++) { try { $ok = (CertOn $pnlHost 993) -eq $newThumb } catch { }; if (-not $ok) { Start-Sleep 3 } }
    if (-not $ok) { throw "IMAPS (993) does not show the panel's new certificate (daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Panel certificate') -join ' / '))" }
    Ok 'the mail server (IMAPS 993) shows it too'
}
$p = Page '/?module=sencrypt' $null
$p = Page '/?module=sencrypt&action=TPDelete' @{ csfr_token = (Token $p.Content); inName = $pnlHost }
if (Test-Path $pcrt) { throw "deleting the panel's certificate on the Sencrypt page left $pcrt" }
DaemonNow
$ok = $false
for ($i = 0; $i -lt 80 -and -not $ok; $i++) {
    Start-Sleep 3
    try { $ok = (Thumb $srv) -eq $instThumb -and (CertOn $pnlHost 443) -eq $instThumb } catch { }
    if (-not $ok -and $i % 30 -eq 29) { DaemonNow }
}
if (-not $ok) { throw "after deleting the panel's certificate, the installer's is not back (server.crt: $(Thumb $srv), want $instThumb; daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Panel certificate') -join ' / '))" }
if ($mailUp) {
    $ok = $false
    for ($i = 0; $i -lt 40 -and -not $ok; $i++) { try { $ok = (CertOn $pnlHost 993) -eq $instThumb } catch { }; if (-not $ok) { Start-Sleep 3 } }
    if (-not $ok) { throw 'after deleting the panel''s certificate, IMAPS (993) does not show the installer''s again' }
}
Ok "the panel's certificate deleted on the Sencrypt page: the installer's is the server's again$(if ($mailUp) { ' (443 and 993)' })"

# --- DNS: the default records made on the DNS Manager page are answered by CoreDNS (the daemon writes db.DOMAIN, marked as
# the panel's; CoreDNS reads it by itself); a zone the administrator made with dnszone.ps1 is never touched
$zones = "$Root\configs\dns\zones"
$adminZones = @{}
Get-ChildItem $zones -Filter 'db.*' | ForEach-Object { $adminZones[$_.Name] = (Get-FileHash $_.FullName).Hash }
$my = (Get-ChildItem "$Root\bin" -Recurse -Filter mysql.exe | Select-Object -First 1).FullName
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$vid = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT vh_id_pk FROM sentora_core.x_vhosts WHERE vh_name_vc='$dom' AND vh_deleted_ts IS NULL") -join ''
$sip = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc='server_ip'") -join ''
Remove-Item Env:\MYSQL_PWD
if ($vid -notmatch '^\d+$') { throw "no domain id for $dom ($vid)" }
$p = Page '/?module=dns_manager' $null
$p = Page '/?module=dns_manager&action=CreateDefaultRecords' @{ csfr_token = (Token $p.Content); inDomain = $vid; inUserID = '1' }
$p = Page '/?module=sentoraconfig' $null
$p = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
$a = $null
for ($i = 0; $i -lt 40 -and -not $a; $i++) {
    Start-Sleep 3
    try { $a = @(Resolve-DnsName $dom -Server 127.0.0.1 -Type A -DnsOnly -ErrorAction Stop | Where-Object Type -eq 'A') } catch { $a = $null }
}
if (-not $a) { throw "CoreDNS does not answer for $dom (zone file: $(Test-Path "$zones\db.$dom"); daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -Tail 6 -ErrorAction SilentlyContinue) -join ' / '))" }
if ($sip -and $a[0].IPAddress -ne $sip) { throw "$dom answers $($a[0].IPAddress), not the server's address $sip" }
Ok "DNS: the default records made on the DNS Manager page are answered by CoreDNS ($dom A $($a[0].IPAddress))"
$mx = @(Resolve-DnsName $dom -Server 127.0.0.1 -Type MX -DnsOnly -ErrorAction SilentlyContinue | Where-Object Type -eq 'MX')
if (-not $mx) { throw "DNS: $dom has no MX record" }
Ok "DNS: and its MX ($($mx[0].NameExchange))"
if ((Get-Content "$zones\db.$dom" -TotalCount 1) -notmatch '^; Made by the Sentora panel') { throw "the zone file of $dom is not marked as the panel's" }
foreach ($k in $adminZones.Keys) {
    if (-not (Test-Path "$zones\$k") -or (Get-FileHash "$zones\$k").Hash -ne $adminZones[$k]) { throw "the panel changed or removed a zone it did not make: $k" }
}
Ok "DNS: the zones made with dnszone.ps1 are left as they are ($($adminZones.Keys -join ', '))"
$before = (Get-Process coredns -ErrorAction Stop).StartTime
$p = Page '/?module=dns_admin' $null
$p = Page '/?module=dns_admin&action=UpdateService' @{ csfr_token = (Token $p.Content); inReloadService = '1' }
# (it is restarting: a moment before it runs again)
$after = $null
for ($i = 0; $i -lt 20 -and -not ($after -and $after -gt $before); $i++) { $after = (Get-Process coredns -ErrorAction SilentlyContinue).StartTime; if (-not ($after -and $after -gt $before)) { Start-Sleep 1 } }
if (-not $after -or $after -le $before) { throw "DNS Config's reload button did not restart CoreDNS (before $before, after $after)" }
$back = $null
for ($i = 0; $i -lt 30 -and -not $back; $i++) { $back = Resolve-DnsName $dom -Server 127.0.0.1 -Type A -DnsOnly -ErrorAction SilentlyContinue; if (-not $back) { Start-Sleep 1 } }
if (-not $back) { throw "after the restart CoreDNS does not answer for $dom" }
Ok 'DNS Config: its reload button restarts CoreDNS through SentoraZsudo, and the zones are answered again'

# --- FTP: an account made on the FTP Accounts page becomes an SFTPGo user at the daemon run (sys_winftp, through SFTPGo's
# API as SYSTEM), logs in over FTPS with its password and lands in its own folder; deleted on the page, it goes
if (Get-Service SFTPGo -ErrorAction SilentlyContinue) {
    $fu = "ftp$n"; $fpw = "Ftp-Test-$n-Aa9"; $fname = "zadmin_$fu"
    $p = Page '/?module=ftp_management' $null
    $p = Page '/?module=ftp_management&action=CreateFTP' @{ csfr_token = (Token $p.Content); inFTPUsername = $fu; inPassword = $fpw; inAccess = 'RW'; inAutoHome = '1'; inDestination = ''; inDomainDestination = '' }
    $p = Page '/?module=sentoraconfig' $null
    $p = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
    function FtpTry($user, $pass, $extra) { $ErrorActionPreference = 'Continue'; $o = (& curl.exe -s -S --max-time 30 --ssl-reqd -k -u "${user}:$pass" @extra 2>&1) -join "`n"; return @($LASTEXITCODE, $o) }
    Set-Content "$env:TEMP\ftp-up-$n.txt" "uploaded-$n" -Encoding ASCII
    $r = $null
    for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $r = FtpTry $fname $fpw @('-T', "$env:TEMP\ftp-up-$n.txt", 'ftp://127.0.0.1/'); if ($r[0] -eq 0) { break } }
    if ($r[0] -ne 0) { throw "FTP: $fname can not log in and upload (curl $($r[0]): $($r[1]); daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'FTP' | Select-Object -Last 4) -join ' / '))" }
    $landed = Get-ChildItem "$Root\hostdata\zadmin" -Recurse -Filter "ftp-up-$n.txt" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $landed -or $landed.DirectoryName -notlike "$Root\hostdata\zadmin\*") { throw "FTP: the upload did not land in the account's folder ($($landed.FullName))" }
    Ok "FTP: an account made on the page logs in over FTPS (TLS required) and its upload lands in $($landed.DirectoryName)"
    $r = FtpTry $fname 'Wrong-Pass-123' @('ftp://127.0.0.1/')
    if ($r[0] -eq 0) { throw 'FTP: a wrong password logged in' }
    $ErrorActionPreference = 'Continue'; $plain = (& curl.exe -s --max-time 15 -u "${fname}:$fpw" 'ftp://127.0.0.1/' 2>&1) -join ' '; $plainRc = $LASTEXITCODE; $ErrorActionPreference = 'Stop'
    if ($plainRc -eq 0) { throw 'FTP: a login without TLS was let in' }
    Ok 'FTP: a wrong password and a login without TLS are refused'
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $fid = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT ft_id_pk FROM sentora_core.x_ftpaccounts WHERE ft_user_vc='$fname' AND ft_deleted_ts IS NULL") -join ''
    Remove-Item Env:\MYSQL_PWD
    $p = Page '/?module=ftp_management' $null
    $p = Page '/?module=ftp_management&action=DeleteFTP' @{ csfr_token = (Token $p.Content); inDelete = $fid }
    $p = Page '/?module=sentoraconfig' $null
    $p = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
    for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $r = FtpTry $fname $fpw @('ftp://127.0.0.1/'); if ($r[0] -ne 0) { break } }
    if ($r[0] -eq 0) { throw "FTP: $fname still logs in after it was deleted on the page" }
    if (-not (Test-Path $landed.FullName)) { throw 'FTP: deleting the account removed its files' }
    Ok 'FTP: deleted on the page, it can no longer log in; its files stay'
}

# --- Webmail opens Roundcube at /webmail (over HTTPS); the domain's logs are there to read
$p = Page '/?module=webmail' $null
if ($p.Content -notmatch 'href="/webmail/"') { throw 'the Webmail page does not open /webmail/' }
Ok 'Webmail: the page opens Roundcube at /webmail'
$p = Page '/?module=user_logviewer' $null
if ($p.Content -notmatch [regex]::Escape($dom)) { throw "the Domain Logs page does not list $dom" }
Ok "Domain Logs: $dom is listed"
# a moved site's .htaccess with "Options +FollowSymLinks" gets error 500 (a junction could lead into another account's
# files); Domain Logs explains it to the client, and the line the explanation gives makes the site work again
$symDir = Join-Path $folder.FullName 'symtest'
New-Item -ItemType Directory -Path $symDir -Force | Out-Null
Set-Content "$symDir\index.html" 'symlinks test' -Encoding ASCII
Set-Content "$symDir\.htaccess" "Options +FollowSymLinks`r`nDirectoryIndex index.html" -Encoding ASCII
$c = Code $dom '/symtest/'
if ($c -ne '500') { throw "an .htaccess with Options +FollowSymLinks answered $c, not 500" }
$p = $null
for ($i = 0; $i -lt 10; $i++) { $p = Page '/?module=user_logviewer' $null; if ($p.Content -match 'gives error 500') { break }; Start-Sleep 2 }
if ($p.Content -notmatch 'gives error 500' -or $p.Content -notmatch 'symtest/\.htaccess' -or $p.Content -notmatch 'SymLinksIfOwnerMatch') {
    $el = Get-ChildItem "$Root\logs\domains\zadmin" -Filter "$dom-error.log" -ErrorAction SilentlyContinue | Select-Object -First 1
    throw "Domain Logs does not explain the error 500 (error log: $(if ($el) { (Get-Content $el.FullName -Tail 3) -join ' | ' } else { 'none' }))"
}
Set-Content "$symDir\.htaccess" "Options +SymLinksIfOwnerMatch`r`nDirectoryIndex index.html" -Encoding ASCII
$c = Code $dom '/symtest/'
if ($c -ne '200') { throw "with Options +SymLinksIfOwnerMatch the site answered $c, not 200" }
$p = Page '/?module=user_logviewer' $null
if ($p.Content -match 'gives error 500') { throw 'Domain Logs still shows the error 500 explanation after the .htaccess was changed' }
Remove-Item $symDir -Recurse -Force
Ok 'Domain Logs: an .htaccess with Options +FollowSymLinks (error 500) is explained, and the line it gives makes the site work'
$pm = Page '/etc/apps/phpmyadmin/' $null
if ($pm.Content -notmatch 'pma_username') { throw "phpMyAdmin does not show its login: $(($pm.Content -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, [Math]::Min(300, $pm.Content.Length)))" }
$ErrorActionPreference = 'Continue'; $setup = (& curl.exe -s -o NUL -w '%{http_code}' 'http://127.0.0.1/etc/apps/phpmyadmin/setup/' 2>&1) -join ''; $ErrorActionPreference = 'Stop'
if ($setup -eq '200') { throw "phpMyAdmin's setup folder is reachable" }
Ok "phpMyAdmin: its login page shows (cookie login), its setup folder is gone ($setup)"

# --- Backup Manager: "Back up now" makes a zip of the account's site in its backups folder (the worker as SYSTEM, through
# SentoraZsudo); the page downloads and deletes it
$bdir = "$Root\hostdata\zadmin\backups"
$before = @(Get-ChildItem $bdir -Filter '*.zip' -ErrorAction SilentlyContinue).Count
$p = Page '/?module=backupmgr' $null
$p = Page '/?module=backupmgr&action=BackupNow' @{ csfr_token = (Token $p.Content) }
$zip = $null
for ($i = 0; $i -lt 60 -and -not $zip; $i++) { Start-Sleep 3; $zip = Get-ChildItem $bdir -Filter '*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1; if ($zip -and @(Get-ChildItem $bdir -Filter '*.zip').Count -le $before) { $zip = $null } }
if (-not $zip) { throw "Backup Manager made no backup in $bdir (zsudo log: $((Get-Content "$Root\logs\panel\zsudo.log" -Tail 4 -ErrorAction SilentlyContinue) -join ' / '))" }
Start-Sleep 3
Add-Type -AssemblyName System.IO.Compression.FileSystem
$entries = [IO.Compression.ZipFile]::OpenRead($zip.FullName); $names = @($entries.Entries | ForEach-Object FullName); $entries.Dispose()
if (-not ($names -match "^public_html/$([regex]::Escape($folder.Name))/who\.php$")) { throw "the backup does not hold the site's files: $($names[0..5] -join ', ')" }
Ok "Backup Manager: Back up now made $($zip.Name) with the site's files ($($names.Count) entries)"
$ErrorActionPreference = 'Continue'
$dl = (& curl.exe -s -o NUL -w '%{http_code} %{size_download}' -b ("PHPSESSID=" + ($s.Cookies.GetCookies('http://127.0.0.1/') | Where-Object Name -eq 'PHPSESSID').Value) "http://127.0.0.1/modules/backupmgr/code/downloadbackup.php?id=1&file=$($zip.Name)" 2>&1) -join ''
$ErrorActionPreference = 'Stop'
if ($dl -notmatch '^200 [1-9]') {
    $why = @(Get-ChildItem "$Root\logs\apache\error.log", "$Root\logs\apache\panel-error.log", "$Root\logs\php\*.log" -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Tail 4 }) -join ' / '
    throw "the backup does not download from the page: $dl (logs: $why)"
}
Ok "Backup Manager: it downloads from the page ($dl)"
$bn = [IO.Path]::GetFileNameWithoutExtension($zip.Name)
$p = Page '/?module=backupmgr' $null
$p = Page '/?module=backupmgr&action=DeleteBackup' @{ csfr_token = (Token $p.Content); "inDelete_$bn" = '1'; "inDelete_$($zip.Name)" = '1' }
if (Test-Path $zip.FullName) { throw 'Backup Manager could not delete the backup' }
Ok 'Backup Manager: it deletes from the page'

# --- Cron: a task made in Cron Manager runs at its minute (the task 'Sentora cron', bin\sentora-cron.php) as the account's
# own Windows account through its own PHP, never as SYSTEM; its output is the log Cron Manager shows
if (-not (Get-ScheduledTask -TaskName 'Sentora cron' -ErrorAction SilentlyContinue)) { throw "the task 'Sentora cron' is not there" }
Set-Content "$($folder.FullName)\cronjob.php" '<?php echo "cron ran as ", trim((string) shell_exec("whoami")), "\n";' -Encoding ASCII
$p = Page '/?module=cron' $null
$timing = if ($p.Content -match 'value="\* \* \* \* \*"') { '* * * * *' } else { '*/5 * * * *' }
$p = Page '/?module=cron&action=CreateCron' @{ csfr_token = (Token $p.Content); inScript = "$($folder.Name)/cronjob.php"; inTiming = $timing; inDescription = 'Windows test' }
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$cid = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT ct_id_pk FROM sentora_core.x_cronjobs WHERE ct_fullpath_vc LIKE '%/cronjob.php' AND ct_deleted_ts IS NULL ORDER BY ct_id_pk DESC LIMIT 1") -join ''
Remove-Item Env:\MYSQL_PWD
if ($cid -notmatch '^\d+$') {
    $said = ([regex]::Matches($p.Content, '(?s)class="[^"]*(alert|msg)[^"]*"[^>]*>(.{0,300}?)</') | ForEach-Object { ($_.Groups[2].Value -replace '<[^>]+>', ' ').Trim() }) -join ' / '
    throw "Cron Manager did not save the task ($said)"
}
$log = "$Root\hostdata\zadmin\tmp\cron-$cid.log"
$wait = if ($timing -eq '* * * * *') { 150 } else { 420 }
for ($i = 0; $i -lt $wait / 5 -and -not ((Test-Path $log) -and ((Get-Content $log -Raw) -match 'Finished')); $i++) { Start-Sleep 5 }
if (-not (Test-Path $log)) { throw "the cron task $cid did not run within $wait seconds (task 'Sentora cron': $((Get-ScheduledTaskInfo -TaskName 'Sentora cron').LastTaskResult))" }
$c = Get-Content $log -Raw
if ($c -notmatch 'cron ran as nt service\\sentoraphp-zadmin') { throw "the cron task did not run as the account's own PHP: $c" }
Ok "Cron: a task made in Cron Manager ran at its minute as nt service\sentoraphp-zadmin, its log in tmp\cron-$cid.log"
$p = Page '/?module=cron' $null
if ($p.Content -notmatch 'cron ran as|Finished|ran') { Write-Host '   (note: the Cron Manager page does not show the run yet)' }
$p = Page '/?module=cron&action=DeleteCron' @{ csfr_token = (Token $p.Content); inJob = $cid }
Remove-Item "$($folder.FullName)\cronjob.php" -Force

# --- Protected Directories: a folder protected on the page asks for a login (the daemon writes its .htaccess block and
# password file on Windows); its user gets in with the password; unprotected, it is open again
$p = Page '/?module=protected_directories' $null
$p = Page '/?module=protected_directories&action=CreateProtection' @{ csfr_token = (Token $p.Content); inPath = $folder.Name; inMessage = 'Windows test' }
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$pid2 = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT x_htpasswd_file_id FROM sentora_core.x_htpasswd_file WHERE x_htpasswd_file_target LIKE '%/$($folder.Name)' AND x_htpasswd_file_deleted IS NULL ORDER BY x_htpasswd_file_id DESC LIMIT 1") -join ''
Remove-Item Env:\MYSQL_PWD
if ($pid2 -notmatch '^\d+$') {
    $said = ([regex]::Matches($p.Content, '(?s)zannounce[a-z]*[^>]*>(.{0,300}?)</') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', ' ').Trim() }) -join ' / '
    throw "Protected Directories did not save the protection of $($folder.Name) (the page said: '$said')"
}
$p = Page "/?module=protected_directories&control=Edit&id=$pid2" $null
$p = Page "/?module=protected_directories&control=Edit&id=$pid2&action=AddUser" @{ csfr_token = (Token $p.Content); inId = $pid2; inUser = 'guest'; inPassword = "Guest-Pass-$n-Aa9" }
$p = Page '/?module=sentoraconfig' $null
$null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
function AuthCode($cred) { $ErrorActionPreference = 'Continue'; $a = @('-s', '-o', 'NUL', '-w', '%{http_code}', '--max-time', '20', '-H', "Host: $dom"); if ($cred) { $a += @('-u', $cred) }; (& curl.exe @a 'http://127.0.0.1/' 2>&1) -join '' }
$c = ''
for ($i = 0; $i -lt 40 -and $c -ne '401'; $i++) { Start-Sleep 3; $c = AuthCode $null }
if ($c -ne '401') { throw "Protected Directories: $dom does not ask for a login ($c; .htaccess: $(Get-Content "$($folder.FullName)\.htaccess" -Raw -ErrorAction SilentlyContinue))" }
# (a wrong password must get 401; anything but 401 or 200 is Apache between restarts, asked again)
$w = ''
for ($i = 0; $i -lt 10 -and $w -ne '401' -and $w -ne '200'; $i++) { $w = AuthCode "guest:Wrong-Pass-1"; if ($w -ne '401' -and $w -ne '200') { Start-Sleep 3 } }
if ($w -ne '401') { throw "Protected Directories: a wrong password was not refused ($w)" }
$c = ''
for ($i = 0; $i -lt 20 -and $c -ne '200'; $i++) { $c = AuthCode "guest:Guest-Pass-$n-Aa9"; if ($c -ne '200') { Start-Sleep 3 } }
if ($c -ne '200') { throw "Protected Directories: its user does not get in ($c)" }
Ok "Protected Directories: $dom asks for a login, a wrong password is refused, its user gets in"
$p = Page '/?module=protected_directories' $null
$p = Page '/?module=protected_directories&action=DeleteProtection' @{ csfr_token = (Token $p.Content); inId = $pid2 }
$p = Page '/?module=sentoraconfig' $null
$null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
$c = ''
for ($i = 0; $i -lt 40 -and $c -ne '200'; $i++) { Start-Sleep 3; $c = AuthCode $null }
if ($c -ne '200') { throw "Protected Directories: unprotected, $dom still answers $c" }
Ok 'Protected Directories: unprotected on the page, the folder is open again'

# --- "Site not found falls back to panel login" (panel_fallback) switched off: names no site claims get Not Found, the
# server's own addresses still open the panel; on again: they open the panel
function SetFallback($v) {
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    & $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_settings SET so_value_tx='$v' WHERE so_name_vc='panel_fallback'; UPDATE sentora_core.x_settings SET so_value_tx='true' WHERE so_name_vc='apache_changed';" | Out-Null
    Remove-Item Env:\MYSQL_PWD
    $p = Page '/?module=sentoraconfig' $null
    $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
}
function Code($h) { $ErrorActionPreference = 'Continue'; (& curl.exe -s -o NUL -w '%{http_code}' --max-time 20 -H "Host: $h" 'http://127.0.0.1/' 2>&1) -join '' }
SetFallback 'false'
$c = ''
for ($i = 0; $i -lt 40 -and $c -ne '404'; $i++) { Start-Sleep 3; $c = Code "nothere$n.example.net" }
if ($c -ne '404') { throw "panel_fallback off: a name no site claims still gets $c (sentora-fallback.conf: $(Get-Content "$Root\configs\apache\sentora-fallback.conf" -Raw -ErrorAction SilentlyContinue))" }
if ((Site '127.0.0.1' '/') -notmatch 'inUsername') { throw 'panel_fallback off: the server''s own address no longer opens the panel' }
if ((Site $dom '/') -notmatch 'Your Sentora account is active') { throw "panel_fallback off: $dom is no longer served" }
Ok 'Site not found falls back to panel login, off: unknown names get 404, 127.0.0.1 still opens the panel, the sites are served'
SetFallback 'true'
$c = ''
for ($i = 0; $i -lt 40 -and $c -ne '200'; $i++) { Start-Sleep 3; $c = Code "nothere$n.example.net" }
if ((Site "nothere$n.example.net" '/') -notmatch 'inUsername') { throw 'panel_fallback on again: a name no site claims does not open the panel' }
Ok 'on again: names no site claims open the panel'

$late = @()
# --- File Manager: run by the account's own PHP at /sentora-fm/NAME/ (the panel sends a signed one-minute pass); it lists
# the account's folder and serves its files; without the pass, with a forged or a used one it refuses; the panel's own
# PHP does not run it on Windows
try {
$fmFile = Get-ChildItem $folder.FullName -File | Select-Object -First 1
$r = Page '/modules/file_manager/code/open.php' $null
if ($r.Content -notmatch 'public_html' -or $r.BaseResponse.ResponseUri.AbsolutePath -notmatch '^/sentora-fm/zadmin/') { throw "the File Manager did not open (ended at $($r.BaseResponse.ResponseUri), $($r.Content.Length) bytes: $(($r.Content -replace '<[^>]+>', ' ' -replace '\s+', ' ').Substring(0, [Math]::Min(300, ($r.Content -replace '<[^>]+>', ' ' -replace '\s+', ' ').Length))))" }
$raw = Page "/sentora-fm/zadmin/raw.php?f=$([uri]::EscapeDataString("public_html/$($folder.Name)/$($fmFile.Name)"))" $null
if ($raw.RawContentLength -ne $fmFile.Length) { throw "the File Manager did not serve $($fmFile.Name) ($($raw.RawContentLength) of $($fmFile.Length) bytes)" }
Ok "File Manager: opened from the panel as the account's own PHP (/sentora-fm/zadmin/), lists its folder and serves its files"
function FmCode($url) { $ErrorActionPreference = 'Continue'; (& curl.exe -s -o NUL -w '%{http_code}' --max-time 20 "http://127.0.0.1$url" 2>&1) -join '' }
$c1 = FmCode '/sentora-fm/zadmin/index.php'
$c2 = FmCode '/sentora-fm/zadmin/index.php?t=eyJ1IjoiemFkbWluIiwiZXhwIjo5OTk5OTk5OTk5LCJuIjoiMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAifQ.0000000000000000000000000000000000000000000000000000000000000000'
$c3 = FmCode '/modules/file_manager/app/index.php'
if ($c1 -ne '403' -or $c2 -ne '403' -or $c3 -ne '403') { throw "the File Manager let in a stranger: without a pass $c1, a forged pass $c2, the panel's own copy $c3 (403 each expected)" }
# a pass used once does not work again
$hop = Invoke-WebRequest 'http://127.0.0.1/modules/file_manager/code/open.php' -WebSession $s -MaximumRedirection 0 -UseBasicParsing -ErrorAction SilentlyContinue
$pass = "$($hop.Headers.Location)"
$first = FmCode $pass; $again = FmCode $pass
if ($first -ne '302' -or $again -ne '403') { throw "a File Manager pass: first use $first (302 expected), second use $again (403 expected)" }
Ok 'File Manager: refuses without the pass, with a forged one, a pass used twice, and the panel''s own copy (403 each)'
} catch { $late += "$_" }

# --- Module Admin: every module listed, the ones not ready for Windows marked, no add-on upload (add-ons are Linux's)
$c = (Page '/?module=moduleadmin' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Module Admin page does not load' }
if ($c -notmatch 'not on Windows yet' -or $c -match 'name="modulefile"') { throw 'Module Admin does not mark the modules not ready for Windows, or offers the add-on upload' }
Ok 'Module Admin: the modules not ready for Windows are marked; no add-on upload on Windows'

# --- Widget Admin: a widget uploaded on the page is checked and installed by the daemon (SYSTEM) into the panel
$wd = Join-Path $env:TEMP "widget$n"
New-Item -ItemType Directory -Force -Path $wd | Out-Null
[IO.File]::WriteAllText("$wd\widget.xml", "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`n<widget><id>wintest$n</id><name>Windows test</name><description>A test widget.</description><version>1.0</version><author>test</author><default>false</default><groups>administrators</groups></widget>`n")
[IO.File]::WriteAllText("$wd\widget.php", "<?php`nclass dashboard_widget_wintest$n`n{`n    static function Render(`$user)`n    {`n        return '<p>Windows widget</p>';`n    }`n}`n")
Compress-Archive -Path "$wd\widget.xml", "$wd\widget.php" -DestinationPath "$wd.zip" -Force
$p = Page '/?module=widget_admin' $null
if ($p.Content -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Widget Admin page does not load' }
$ck = ($s.Cookies.GetCookies('http://127.0.0.1') | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; '
$up = & curl.exe -s --max-time 60 -H "Cookie: $ck" -F "csfr_token=$(Token $p.Content)" -F "inWidgetFile=@$wd.zip;type=application/zip" 'http://127.0.0.1/?module=widget_admin&action=UploadWidget' 2>&1 | Out-String
if ($up -notmatch 'is queued') { throw "Widget Admin: the upload was not queued: $(([regex]::Matches($up, '(?s)zannounce[a-z]*[^>]*>(.{0,300}?)</') | ForEach-Object { $_.Groups[1].Value }) -join ' / ')" }
$p = Page '/?module=sentoraconfig' $null
$null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
$wf = "$Root\panel\etc\dashboard-widgets\wintest$n\widget.php"
for ($i = 0; $i -lt 110 -and -not (Test-Path $wf); $i++) { Start-Sleep 3 }
if (-not (Test-Path $wf)) {
    $dl = (Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String -Pattern 'Widget|widget_admin|Fatal|Warning' | Select-Object -Last 8) -join ' | '
    throw "Widget Admin: the widget was not installed. Results: $(Get-Content C:\var\lib\sentora\widget-results.json -Raw -ErrorAction SilentlyContinue) Queue: $((Get-ChildItem C:\var\lib\sentora\tmp -Filter 'widget-*' -ErrorAction SilentlyContinue).Name -join ', ') Daemon: $dl"
}
Ok 'Widget Admin: a widget uploaded on the page was checked and installed by the daemon'
# (the upload went with a copy of the session's cookie, and the panel renews the session on such a request: log in again)
$s = New-Object Microsoft.PowerShell.Commands.WebRequestSession
$p = Page '/' $null
$p = Page '/' @{ inUsername = 'zadmin'; inPassword = $pw; inSessionSecurity = 'on'; csfr_token = (Token $p.Content); sublogin2 = 'LogIn' }
if ($p.Content -notmatch '\?module=packages') { throw 'zadmin could not log in again after the widget upload' }

# --- FTP Config: SFTPGo's name and passive ports from the settings, no ProFTPD settings or text
try {
$c = (Page '/?module=ftp_admin' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the FTP Config page does not load' }
$fa = if ($c -match '(?s)(<div class="fa" id="fa">.*)$') { $Matches[1] } else { '' }
$bad = @()
if ($fa -eq '') { $bad += 'no FTP Config part on the page' }
if ($fa -match 'ProFTPD') { $bad += 'it names ProFTPD' }
if ($fa -match '60000-65535') { $bad += 'ProFTPD''s passive ports' }
if ($fa -match 'name="ftp_db"') { $bad += 'ProFTPD''s database setting' }
if ($fa -notmatch 'SFTPGo') { $bad += 'SFTPGo is not named' }
if ($fa -notmatch '50000-50100') { $bad += 'not SFTPGo''s passive ports' }
if ($bad) { $tx = ($fa -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim(); throw "the FTP Config page does not show SFTPGo's settings: $($bad -join ', '). It shows: $($tx.Substring(0, [Math]::Min(700, $tx.Length)))" }
Ok 'FTP Config: the page shows SFTPGo, its passive ports (50000-50100) and no ProFTPD settings'
} catch { $late += "$_" }

# --- Apache Config: a domain's own lines (saved on its page) and the lines for every website go into the Windows sites;
# a line Apache refuses switches off only that domain's lines (the page says so), the rest stays live
try {
$p = Page '/?module=apache_admin' $null
if ($p.Content -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Apache Config page does not load' }
if ($p.Content -match '/etc/hosts|name="php_pool_children"') { throw 'the Apache Config page shows Linux-only settings on Windows' }
function Loc($h, $path) { $ErrorActionPreference = 'Continue'; (& curl.exe -s -o NUL -w '%{http_code} %{redirect_url}' --max-time 20 -H "Host: $h" "http://127.0.0.1$path" 2>&1) -join '' }
function SaveVhost($custom) {
    $p = Page "/?module=apache_admin&show=Vhost&id=$vid" $null
    if ($p.Content -match 'Allow FollowSymLinks|SSL settings') { throw 'the domain page shows Linux-only settings on Windows' }
    $null = Page "/?module=apache_admin&show=Vhost&id=$vid&action=SaveVhost" @{ csfr_token = (Token $p.Content); vh_id_pk = $vid; vh_enabled_in = '1'; vh_custom_tx = $custom }
    $p = Page '/?module=sentoraconfig' $null
    $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
}
# (the lines for every website first: saving the domain starts the daemon, and a run already under way would miss them)
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_settings SET so_value_tx='Redirect 302 /sentora-every https://example.com/every' WHERE so_name_vc='global_vhcustom';" | Out-Null
Remove-Item Env:\MYSQL_PWD
SaveVhost 'Redirect 302 /sentora-own https://example.com/own'
$c = ''
for ($i = 0; $i -lt 40 -and $c -notmatch '^302 https://example.com/own'; $i++) { Start-Sleep 3; $c = Loc $dom '/sentora-own' }
if ($c -notmatch '^302 https://example.com/own') { throw "Apache Config: the domain's own lines are not in its site ($c)" }
Ok "Apache Config: $dom's own lines (saved on its page) are in its site"
$c = Loc $dom '/sentora-every'
if ($c -notmatch '^302 https://example.com/every') { throw "Apache Config: the lines for every website are not in $dom's site ($c)" }
Ok 'Apache Config: the lines for every website are in each site'
SaveVhost 'ThisIsNotAnApacheDirective on'
$off = ''
for ($i = 0; $i -lt 40 -and $off -eq ''; $i++) {
    Start-Sleep 3
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $off = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc='apache_custom_problems'") -join ''
    Remove-Item Env:\MYSQL_PWD
    if ($off -notmatch "vh:$($vid):custom") { $off = '' }
}
if ($off -eq '') { throw "Apache Config: a line Apache refuses was not switched off: $(Get-Content "$Root\logs\panel\daemon-panel-run.log" -Raw -ErrorAction SilentlyContinue)" }
if ((Site $dom '/') -notmatch 'Your Sentora account is active') { throw "Apache Config: $dom is no longer served after a refused line" }
if ((Loc $dom '/sentora-every') -notmatch '^302 ') { throw 'Apache Config: the lines for every website went away with the refused line' }
if ((Page '/?module=apache_admin' $null).Content -notmatch 'Apache did not take some settings') { throw 'Apache Config: the page does not say a line was switched off' }
Ok 'Apache Config: a line Apache refuses is switched off (the page says so); the site and everything else stay live'
# --- Apache Config: PHP processes per account (php_win_processes): the panel's accounts follow it (phpaccount.ps1 sync
# rebuilds them with that many php-cgi processes and ports), then back to 3
function WinProcs($n) {
    $p = Page '/?module=apache_admin' $null
    if ($p.Content -notmatch 'name="php_win_processes"') { throw 'Apache Config: the page does not offer PHP processes per account on Windows' }
    $null = Page '/?module=apache_admin&action=UpdateApacheConfig' @{ csfr_token = (Token $p.Content); php_win_processes = "$n" }
    RunDaemonNow
    $got = ''
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep 3
        $j = Get-Content "$Root\configs\php\accounts\zadmin.json" -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -ErrorAction SilentlyContinue
        $pc = [string](Get-Content "$Root\configs\apache\php-accounts\zadmin.conf" -Raw -ErrorAction SilentlyContinue)
        $m = if ($pc -match '(?s)<Proxy "balancer://php-zadmin">(.*?)</Proxy>') { ([regex]::Matches($Matches[1], 'BalancerMember')).Count } else { 0 }
        $got = "processes $($j.processes), $m in the pool"
        if ($j -and [int]$j.processes -eq $n -and $m -eq $n -and (Site $dom '/') -match 'Your Sentora account is active') { return }
        if ($i % 10 -eq 9) { RunDaemonNow }
    }
    throw "Apache Config: PHP processes per account set to $n, zadmin's PHP has $got (wanted.txt: $((Get-Content "$Root\data\sentora\phpaccounts\wanted.txt" -ErrorAction SilentlyContinue) -join ' | '))"
}
WinProcs 5
Ok 'Apache Config: PHP processes per account set to 5: zadmin''s PHP was rebuilt with 5 processes, the site answers'
WinProcs 3
Ok 'Apache Config: PHP processes per account back to 3'
# --- Apache Status: Apache's status page for the panel (from this server, with the key only Apache's folder holds); a
# hosted site can not read it, neither from its PHP (no key) nor by handing its requests to it (the guard)
$c = (Page '/?module=apache_status' $null).Content
if ($c -notmatch 'data-url="modules/apache_status/code/status.php"') { $tx = (($c -replace '(?s)<script.*?</script>', ' ') -replace '<[^>]+>', ' ' -replace '\s+', ' '); $at = [Math]::Max(0, $tx.IndexOf('Apache Status')); throw "Apache Status: the page does not see Apache's status page: $($tx.Substring($at, [Math]::Min(400, $tx.Length - $at)))" }
$j = (Page '/modules/apache_status/code/status.php' $null).Content
if ($j -notmatch '"t":' -or $j -match '"error"') { throw "Apache Status: its figures did not come: $($j.Substring(0, [Math]::Min(300, $j.Length)))" }
Set-Content "$($folder.FullName)\st.php" '<?php $c = @file_get_contents("http://127.0.0.1/server-status?auto", false, stream_context_create(array("http" => array("ignore_errors" => true)))); echo ($c !== false && strpos($c, "Total Accesses") !== false) ? "OPEN" : "closed";' -Encoding ASCII
$st = Site $dom '/st.php'
Remove-Item "$($folder.FullName)\st.php" -Force
if ($st -ne 'closed') { throw "Apache Status: a hosted site's PHP reads Apache's status page ($st)" }
New-Item -ItemType Directory -Path "$($folder.FullName)\stx" -Force | Out-Null
Set-Content "$($folder.FullName)\stx\.htaccess" 'SetHandler server-status' -Encoding ASCII
$h1 = Site $dom '/stx/'
Set-Content "$($folder.FullName)\stx\.htaccess" "RewriteEngine On`r`nRewriteRule ^x$ - [H=server-status]" -Encoding ASCII
$h2 = Site $dom '/stx/x'
Remove-Item "$($folder.FullName)\stx" -Recurse -Force
if ($h1 -match 'Total Accesses|Apache Server Status|Server uptime' -or $h2 -match 'Total Accesses|Apache Server Status|Server uptime') { throw 'Apache Status: a hosted site handed its requests to the status page' }
Ok "Apache Status: the panel reads Apache's status page; a hosted site can not (its PHP has no key; SetHandler and [H=] are refused)"
SaveVhost ''
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_settings SET so_value_tx='' WHERE so_name_vc='global_vhcustom'; UPDATE sentora_core.x_settings SET so_value_tx='true' WHERE so_name_vc='apache_changed';" | Out-Null
Remove-Item Env:\MYSQL_PWD
} catch { $late += "$_" }

# --- Log Forwarder (from this branch's add-ons): no rsyslog on Windows; the task "Sentora Log Forwarder" (SYSTEM) follows
# the chosen logs and sends them over TLS. A receiver on this server (PHP, with a CA of its own making, the name
# logs.test) must get the website's new lines as syslog, the queues and the panel's key closed to Apache
try {
if ($lfSt -notmatch '^done ') { throw "Log Forwarder was not installed from this branch's add-ons: $lfSt (the page said: $script:rbSaid)" }
$lfDir = Join-Path $env:TEMP 'lf-receiver'
New-Item -ItemType Directory -Path $lfDir -Force | Out-Null
$lfGot = Join-Path $lfDir 'got.txt'
Remove-Item $lfGot -Force -ErrorAction SilentlyContinue
@'
<?php
// a TLS receiver for the test: a CA and a certificate for logs.test made here, then every line it gets into got.txt
$d = $argv[1];
$cnf = $d . '/o.cnf';
file_put_contents($cnf, "[req]\ndefault_bits = 2048\ndistinguished_name = dn\n[dn]\n[ca]\nbasicConstraints = critical,CA:TRUE\nkeyUsage = critical,keyCertSign\n[srv]\nbasicConstraints = CA:FALSE\nsubjectAltName = DNS:logs.test\nextendedKeyUsage = serverAuth\n");
$o = function ($ext) use ($cnf) { return array('config' => $cnf, 'digest_alg' => 'sha256', 'x509_extensions' => $ext); };
$caKey = openssl_pkey_new(array('config' => $cnf, 'private_key_type' => OPENSSL_KEYTYPE_EC, 'curve_name' => 'prime256v1'));
$ca = openssl_csr_sign(openssl_csr_new(array('commonName' => 'Sentora test CA'), $caKey, $o('ca')), null, $caKey, 2, $o('ca'), 1);
$key = openssl_pkey_new(array('config' => $cnf, 'private_key_type' => OPENSSL_KEYTYPE_EC, 'curve_name' => 'prime256v1'));
$crt = openssl_csr_sign(openssl_csr_new(array('commonName' => 'logs.test'), $key, $o('srv')), $ca, $caKey, 2, $o('srv'), 2);
openssl_x509_export($ca, $caPem); openssl_x509_export($crt, $crtPem); openssl_pkey_export($key, $keyPem, null, array('config' => $cnf));
file_put_contents($d . '/ca.pem', $caPem); file_put_contents($d . '/srv.pem', $crtPem . $keyPem);
$s = stream_socket_server('tls://127.0.0.1:16514', $e, $es, STREAM_SERVER_BIND | STREAM_SERVER_LISTEN, stream_context_create(array('ssl' => array('local_cert' => $d . '/srv.pem', 'verify_peer' => false))));
if (!$s) { file_put_contents($d . '/error.txt', $es); exit(1); }
file_put_contents($d . '/ready.txt', 'yes');
while (true) { $c = @stream_socket_accept($s, 3600); if (!$c) { continue; } while (!feof($c)) { $b = fread($c, 65536); if ($b === false || $b === '') { if (feof($c)) break; continue; } file_put_contents($d . '/got.txt', $b, FILE_APPEND); } fclose($c); }
'@ | Set-Content (Join-Path $lfDir 'receiver.php') -Encoding ASCII
Remove-Item (Join-Path $lfDir 'ready.txt') -Force -ErrorAction SilentlyContinue
$lfProc = Start-Process "$Root\bin\php\php.exe" -ArgumentList @('-c', "$Root\bin\php\php.ini", (Join-Path $lfDir 'receiver.php'), $lfDir) -WindowStyle Hidden -PassThru
for ($i = 0; $i -lt 20 -and -not (Test-Path (Join-Path $lfDir 'ready.txt')); $i++) { Start-Sleep 1 }
if (-not (Test-Path (Join-Path $lfDir 'ready.txt'))) { throw "Log Forwarder: the test's receiver did not start: $(Get-Content (Join-Path $lfDir 'error.txt') -Raw -ErrorAction SilentlyContinue)" }
# (the name its certificate carries: logs.test is this server)
Add-Content "$env:windir\System32\drivers\etc\hosts" "`r`n127.0.0.1 logs.test" -Encoding ASCII
$c = (Page '/?module=log_forwarder' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'Log Forwarder: its page does not load' }
$vh = PpSql "SELECT vh_id_pk FROM sentora_core.x_vhosts WHERE vh_name_vc = '$dom' AND vh_deleted_ts IS NULL"
if ($c -notmatch "value=`"access:$vh`"" -or $c -notmatch 'value="server:mail"') { throw "Log Forwarder: the page does not offer the website's access log (access:$vh) and Stalwart's log" }
$enc = { param($v) [uri]::EscapeDataString([string]$v) }
$body = "csfr_token=$(& $enc (Token $c))&inId=0&inName=Windows%20test&inHost=logs.test&inPort=16514&inFraming=line&inCa=$(& $enc (Get-Content (Join-Path $lfDir 'ca.pem') -Raw))&inLogs%5B%5D=access%3A$vh&inLogs%5B%5D=server%3Apanel-logins"
$r = Page '/?module=log_forwarder&action=Save' $body
if ($r.Content -match 'zannounceerror') { throw "Log Forwarder: the destination was not saved: $((([regex]::Match($r.Content, '(?s)zannounceerror[^>]*>(.{0,300}?)</')).Groups[1].Value -replace '<[^>]+>', ' ').Trim())" }
RunDaemonNow
$lfTask = $null
for ($i = 0; $i -lt 30 -and -not $lfTask; $i++) { Start-Sleep 3; $lfTask = Get-ScheduledTask -TaskName 'Sentora Log Forwarder' -ErrorAction SilentlyContinue; if ($i % 10 -eq 9) { RunDaemonNow } }
$lfLog = { (Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Log Forwarder|destination|Elk node' | Select-Object -Last 8) -join ' / ' }
if (-not $lfTask) { throw "Log Forwarder: its every-minute task was not set up ($(& $lfLog))" }
if ($lfTask.Principal.UserId -notmatch 'SYSTEM') { throw "Log Forwarder: its task does not run as SYSTEM: $($lfTask.Principal.UserId)" }
# new requests to the website: their lines must come in within two minutes or so (the task runs every minute)
$mark = "lf-test-$n"
$ok = $false
for ($i = 0; $i -lt 40 -and -not $ok; $i++) {
    # (Site, not Code: the panel_fallback part above made Code ask for / only)
    $null = Site $dom "/?$mark"
    Start-Sleep 5
    $got = Get-Content $lfGot -Raw -ErrorAction SilentlyContinue
    $ok = $got -and $got -match [regex]::Escape($mark) -and $got -match ('\[sentora@32473 account="zadmin" domain="' + [regex]::Escape($dom) + '" log="access"\]')
}
$shipLog = Get-Content "$Root\data\sentora\logforward\spool\sent.json" -Raw -ErrorAction SilentlyContinue
if (-not $ok) { throw "Log Forwarder: the receiver did not get the website's lines as syslog. Got: $(if ($got) { $got.Substring(0, [Math]::Min(400, $got.Length)) } else { 'nothing' }); the task: $shipLog; daemon: $(& $lfLog); task result: $((Get-ScheduledTaskInfo -TaskName 'Sentora Log Forwarder').LastTaskResult)" }
$line = ($got -split "`n" | Where-Object { $_ -match [regex]::Escape($mark) } | Select-Object -First 1)
if ($line -notmatch '^<\d+>1 \d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d+[+-]\d\d:\d\d \S+ sentora - access ') { throw "Log Forwarder: the line is not RFC 5424 syslog: $line" }
# what only Administrators and SYSTEM may use: the queues and the panel's key for the Elk node (Apache's account not)
foreach ($d in @("$Root\data\sentora\logforward\spool", "$Root\data\sentora\elk-keys")) {
    $acl = (icacls $d) -join ' '
    if ($acl -match 'Apache2|Users|Everyone|S-1-1-0|S-1-5-32-545' ) { throw "Log Forwarder: $d is open to others: $acl" }
}
if (-not (Test-Path "$Root\data\sentora\elk-keys\panel.crt") -or (PpSql "SELECT LENGTH(so_value_tx) FROM sentora_core.x_settings WHERE so_name_vc = 'elk_panel_cert'") -lt 100) { throw "Log Forwarder: the panel's certificate for an Elk node was not made ($(& $lfLog))" }
$st = Get-Content "$Root\data\sentora\logforward\status.json" -Raw | ConvertFrom-Json
$stD = @($st.dest.PSObject.Properties | ForEach-Object { $_.Value })
if (-not $stD -or $stD[0].state -ne 'on') { throw "Log Forwarder: the page's state does not say forwarding: $($st.dest | ConvertTo-Json -Compress)" }
$c = (Page '/?module=log_forwarder' $null).Content
if ($c -match '.{0,120}(Fatal error|Uncaught|Warning:|rsyslog).{0,120}') { throw "Log Forwarder: its page shows an error or names rsyslog on Windows: $($Matches[0] -replace '<[^>]+>', ' ')" }
New-Item -ItemType Directory -Path "$Root\logs\pages" -Force | Out-Null
[IO.File]::WriteAllText("$Root\logs\pages\log-forwarder.html", $c)
Ok "Log Forwarder: installed from this branch's add-ons; a destination with its own CA; the task (SYSTEM) sent the website's new lines as RFC 5424 syslog over TLS; queues and the Elk key closed to Apache; the panel's Elk certificate made"
} catch { $late += "$_" } finally { if ($lfProc) { Stop-Process -Id $lfProc.Id -Force -ErrorAction SilentlyContinue } }

# --- Server Monitor: the live figures come from the service SentoraStats (SYSTEM) through the page's own endpoint
try {
if ((Get-Service SentoraStats -ErrorAction SilentlyContinue).Status -ne 'Running') { throw 'the service SentoraStats does not run' }
$c = (Page '/?module=server_monitor' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Server Monitor page does not load' }
if ($c -notmatch 'id="sm-hard"' -or $c -notmatch 'Windows Firewall, listening ports') { throw 'Server Monitor does not show the Hardening card with the Windows checks' }
$j = $null; $said = ''
for ($i = 0; $i -lt 20 -and -not $j; $i++) {
    try { $raw = (Page '/modules/server_monitor/code/stats.php?info=1' $null).Content; $said = $raw.Substring(0, [Math]::Min(300, $raw.Length)); $j = $raw | ConvertFrom-Json }
    catch {
        $said = "$($_.Exception.Message)"
        try { $rs = $_.Exception.Response; $said += ' ' + [int]$rs.StatusCode + ' ' + (New-Object IO.StreamReader($rs.GetResponseStream())).ReadToEnd() } catch { }
        Start-Sleep 3
    }
}
if (-not $j) {
    $wf = 'C:\zpanel\data\sentora\monitor\winstats.json'
    $head = "$(Get-Content $wf -Raw -ErrorAction SilentlyContinue)"; $head = $head.Substring(0, [Math]::Min(300, $head.Length))
    throw "Server Monitor: no figures. The page answered: $said. winstats.json ($((Get-Item $wf -ErrorAction SilentlyContinue).LastWriteTime)): $head. Its rights: $((icacls $wf) -join ' '). Its log: $(Get-Content "$Root\logs\panel\winstats-service.log" -Raw -ErrorAction SilentlyContinue)"
}
function SmMissing($j) {
    $m = @()
    if (@($j.cpu.cpu).Count -ne 8) { $m += 'cpu' }
    if ([int64]$j.mem.total -le 0) { $m += 'memory' }
    if (-not (@($j.fs) | Where-Object { $_.mount -eq 'C:' -and [int64]$_.total -gt 0 })) { $m += "disk C: (fs: $(($j.fs | ConvertTo-Json -Compress)))" }
    if (@($j.procs).Count -lt 10) { $m += "processes ($(@($j.procs).Count))" }
    if ($j.services.Apache -ne $true -or $j.services.MySQL -ne $true) { $m += "services ($(($j.services | ConvertTo-Json -Compress)))" }
    if (-not $j.info.os) { $m += 'system name' }
    return $m
}
$miss = SmMissing $j
for ($i = 0; $i -lt 5 -and $miss; $i++) { Start-Sleep 4; try { $j = (Page '/modules/server_monitor/code/stats.php?info=1' $null).Content | ConvertFrom-Json; $miss = SmMissing $j } catch { } }
if ($miss) { throw "Server Monitor: the figures are not complete (5 samples): $($miss -join '; ')" }
Ok "Server Monitor: live figures from SentoraStats (CPU, $([math]::Round($j.mem.total / 1GB, 1)) GB memory, disk C:, $(@($j.procs).Count) processes; Apache and MySQL running; $($j.info.os))"
# Apache's account may read the figures, never write them
$acl = (icacls C:\zpanel\data\sentora\monitor) -join ' '
if ($acl -match 'Apache2:\(OI\)\(CI\)\((M|F|W)') { throw "the monitor folder lets Apache write: $acl" }
} catch { $late += "$_" }

# --- the Hardening card on Windows: "Run the check now" has bin/sentora-hardening-win.php (SYSTEM, started by the daemon)
# write a report the card reads, with a score and the Windows sections
try {
$q = Page '/?module=server_monitor' $null
$null = Page '/?module=server_monitor&action=HardeningCheck' @{ csfr_token = (Token $q.Content) }
$hj = $null; $t0 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 5
for ($i = 0; $i -lt 40; $i++) {
    try { $hj = (Page '/modules/server_monitor/code/hardening.php' $null).Content | ConvertFrom-Json } catch { $hj = $null }
    if ($hj -and $hj.report -and [int64]$hj.report.time -ge $t0) { break }
    if ($i % 10 -eq 9) { RunDaemonNow }
    Start-Sleep 5
}
$hl = Get-Content "$Root\logs\panel\hardening.log" -Raw -ErrorAction SilentlyContinue
if (-not $hj -or -not $hj.report -or [int64]$hj.report.time -lt $t0) { throw "Hardening (Windows): no new report after Run the check now. Its log: $hl" }
$r = $hj.report
$secs = @($r.checks | ForEach-Object { $_.section -replace '\s*\(.*\)\s*$', '' } | Select-Object -Unique)
$miss = @('Windows Firewall', 'Listening ports', 'Remote access and file sharing', 'Accounts and passwords', 'Updates, antivirus and time', 'TLS and the panel', 'Backups') | Where-Object { $secs -notcontains $_ }
if (-not $r.windows -or $miss -or @($r.checks).Count -lt 12 -or [int]$r.score -le 0 -or [int]$r.score -gt 100) { throw "Hardening (Windows): the report is not complete (score $($r.score), $(@($r.checks).Count) checks, missing: $($miss -join ', ')). Its log: $hl" }
if ($hl -match 'Warning:|Fatal error|Notice:|Deprecated:') { throw "Hardening (Windows): PHP complained: $hl" }
if (Test-Path 'C:\zpanel\data\sentora\tmp\hardening-request') { throw 'Hardening (Windows): the request was not taken' }
# MySQL, Stalwart's admin and ClamAV must be on loopback only (the installer's own setup)
$bad = @($r.checks | Where-Object { $_.section -like 'Listening ports*' -and $_.status -eq 'fail' } | ForEach-Object { $_.text })
if ($bad) { throw "Hardening (Windows): ports open to the network: $($bad -join '; ')" }
[IO.File]::WriteAllText("$Root\logs\hardening-report.json", ($hj | ConvertTo-Json -Depth 6))
Ok "Hardening (Windows): Run the check now gave a report: score $($r.score) ($($r.ok) OK, $($r.warn) WARN, $($r.fail) FAIL) in $($secs.Count) sections; the panel's own ports on loopback"
} catch { $late += "$_" }

# --- System Log Viewer: the Windows logs from the log_dir setting (the panel's, the sites', Apache's), none of Linux's
try {
$c = (Page '/?module=system_logviewer' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the System Log Viewer page does not load' }
if ($c -notmatch [regex]::Escape("$dom-access.log") -or $c -notmatch 'php_errors\.log|error\.log') {
    $names = ([regex]::Matches($c, 'lv-item-name">([^<]+)<') | ForEach-Object { $_.Groups[1].Value }) -join ', '
    $why = "$Root\panel\ztest-$([guid]::NewGuid().ToString('N')).php"
    [IO.File]::WriteAllText($why, '<?php foreach (array("C:/zpanel/logs", "C:/zpanel/logs/apache", "C:/zpanel/logs/domains") as $d) { echo $d, " dir=", (is_dir($d) ? 1 : 0), " read=", (is_readable($d) ? 1 : 0), " link=", (is_link($d) ? 1 : 0), " scan=", implode("|", (array) @scandir($d)), " glob=", implode("|", (array) glob($d . "/*")), "; "; }')
    try { $inside = (Invoke-WebRequest "http://127.0.0.1/$(Split-Path $why -Leaf)" -UseBasicParsing -TimeoutSec 30).Content } catch { $inside = "$_" } finally { Remove-Item $why -Force }
    $shown = 'no module part'
    if ($c -match '(?s)id="zmodule_header_[^"]*"(.*)$') { $tx = ($Matches[1] -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim(); $shown = $tx.Substring(0, [Math]::Min(900, $tx.Length)) }
    throw "System Log Viewer does not list the Windows logs (a site's access log, Apache's or PHP's). Listed: '$names'. The page shows: $shown. Inside Apache: $inside"
}
Ok "System Log Viewer: lists the Windows logs ($dom's access log, Apache's and PHP's)"
} catch { $late += "$_" }

# --- Site Health: the daemon (SYSTEM) checks each site and reads its logs; the client's page shows the site answering
try {
$f = 'C:\zpanel\data\sentora\sitehealth'
# (its check runs with the daemon's hourly jobs: the next run does them)
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_settings SET so_value_tx='0' WHERE so_name_vc='daemon_hourrun';" | Out-Null
Remove-Item Env:\MYSQL_PWD
for ($i = 0; $i -lt 40 -and -not (Get-ChildItem $f -Filter 'acct-*.json' -ErrorAction SilentlyContinue); $i++) {
    if ($i % 10 -eq 0) { $p = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) } }
    Start-Sleep 3
}
$c = (Page '/?module=site_health' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Site Health page does not load' }
if ($c -notmatch [regex]::Escape($dom) -or $c -notmatch 'Answers') {
    $dl = (Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String -Pattern 'Site Health' | Select-Object -Last 4) -join ' | '
    throw "Site Health: $dom is not shown as checked (files: $((Get-ChildItem $f -ErrorAction SilentlyContinue).Name -join ', '); daemon: $dl)"
}
Ok "Site Health: $dom was checked by the daemon and its page shows it answering"
} catch { $late += "$_" }

# --- Backup Config: the off-server backup to a folder (the page's form, Test connection, Back up now: the databases, the
# settings, the websites and the mailboxes there; Stalwart runs again after), and the daily backup of every account
try {
$c = (Page '/?module=backup_admin' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Backup Config page does not load' }
if ($c -match 'Another SSH server|A Sentora backup node') { throw 'Backup Config shows Linux-only parts on Windows (SSH, backup node)' }
if ($c -notmatch 'data-tab="restore"') { throw 'Backup Config: no Restore tab' }
# (for the restore below: a database of zadmin's and a file in its website, as they are at the copy)
$rdb = "zadmin_rt$n"; $rfile = "$Root\hostdata\zadmin\public_html\restore-test-$n.txt"
[IO.File]::WriteAllText($rfile, 'original')
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$zid = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT ac_id_pk FROM sentora_core.x_accounts WHERE ac_user_vc='zadmin'") -join ''
& $my --protocol=TCP -h 127.0.0.1 -u root -e "CREATE DATABASE $rdb; CREATE TABLE $rdb.t (v VARCHAR(20)); INSERT INTO $rdb.t VALUES ('before'); INSERT INTO sentora_core.x_mysql_databases (my_acc_fk, my_name_vc, my_created_ts) VALUES ($zid, '$rdb', UNIX_TIMESTAMP())"
Remove-Item Env:\MYSQL_PWD
$ob = 'C:\sentora-offsite-test'
$obState = 'C:\zpanel\data\sentora\offsite-backup.json'
function ObState { try { Get-Content $obState -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $null } }
$p = Page '/?module=backup_admin&action=SaveOffsite' @{ csfr_token = (Token $c); inDest = 'folder'; inOffsiteEnabled = '1'; inOffsitePath = $ob; inOffsiteTime = '23:59'; inOffsiteKeep = '3'; inOffsiteMail = '1' }
$st = $null
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; $st = ObState; if ($st -and $st.check_time -and $st.check_ok) { break } }
if (-not ($st -and $st.check_ok)) { throw "Backup Config: the folder's test did not pass (state: $($st | ConvertTo-Json -Compress); log: $(Get-Content "$Root\logs\panel\offsite-backup.log" -Raw -ErrorAction SilentlyContinue))" }
Ok "Backup Config: a folder saved on the page passes its test ($($st.check_message))"
$t0 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$p = Page '/?module=backup_admin' $null
$p = Page '/?module=backup_admin&action=OffsiteNow' @{ csfr_token = (Token $p.Content) }
for ($i = 0; $i -lt 100; $i++) { Start-Sleep 3; $st = ObState; if ($st -and [int64]$st.last_run -ge $t0) { break } }
# (the night is named by the panel's own time zone: the newest one there)
$night = (Get-ChildItem (Join-Path $ob $env:COMPUTERNAME) -Directory -ErrorAction SilentlyContinue | Where-Object Name -match '^20\d\d-\d\d-\d\d$' | Sort-Object Name | Select-Object -Last 1).FullName
if (-not $night) { $night = Join-Path $ob "$env:COMPUTERNAME\no-night" }
$miss = @()
foreach ($f in @("$night\databases\sentora_core.sql.gz", "$night\config\configs.zip", "$night\manifest.json", "$ob\$env:COMPUTERNAME\files\hostdata\zadmin\public_html", "$ob\$env:COMPUTERNAME\files\mail")) { if (-not (Test-Path $f)) { $miss += $f } }
if (-not ($st -and $st.result -eq 'ok') -or $miss) { throw "Backup Config: Back up now did not make the copy (state: $($st | ConvertTo-Json -Compress); missing: $($miss -join ', '); log: $(Get-Content "$Root\logs\panel\offsite-backup.log" -Raw -ErrorAction SilentlyContinue); PHP: $((Get-Content "$Root\logs\php\php_errors.log" -Tail 6 -ErrorAction SilentlyContinue) -join ' / '); running: $((Get-CimInstance Win32_Process -Filter "Name='php.exe' OR Name='mysqldump.exe' OR Name='robocopy.exe'" | ForEach-Object { $_.Name + ':' + $_.CommandLine }) -join ' | '))" }
if ((Get-Service Stalwart).Status -ne 'Running') { throw 'Backup Config: Stalwart did not start again after the mailboxes were copied' }
$gz = [IO.Compression.GZipStream]::new([IO.File]::OpenRead("$night\databases\sentora_core.sql.gz"), [IO.Compression.CompressionMode]::Decompress)
$head = (New-Object IO.StreamReader($gz)).ReadToEnd(); $gz.Close()
if ($head -notmatch 'CREATE TABLE `x_accounts`') { throw 'Backup Config: the panel database dump holds no x_accounts table' }
Ok "Backup Config: Back up now copied the databases, the settings, the websites and the mailboxes to $ob ($($st.message)); Stalwart runs again"
# --- Restore: after the copy the file and the database change; Read the backups lists the night with zadmin and its
# database; Restore this account puts both back (what was there is saved first, Administrators and SYSTEM only)
[IO.File]::WriteAllText($rfile, 'changed')
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE $rdb.t SET v='changed'; CREATE TABLE $rdb.extra (x INT)"
Remove-Item Env:\MYSQL_PWD
$catFile = 'C:\zpanel\data\sentora\restore-catalog.json'; $rsFile = 'C:\zpanel\data\sentora\panel-restore.json'
$t1 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$p = Page '/?module=backup_admin' $null
$p = Page '/?module=backup_admin&action=RestoreList' @{ csfr_token = (Token $p.Content) }
$cat = $null
for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; try { $cat = Get-Content $catFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $cat = $null }; if ($cat -and [int64]$cat.time -ge $t1) { break } }
$snapR = @($cat.snapshots) | Where-Object { $_.date -eq (Split-Path $night -Leaf) } | Select-Object -First 1
$accR = @($snapR.accounts) | Where-Object { $_.username -eq 'zadmin' } | Select-Object -First 1
if (-not $accR -or @($accR.databases) -notcontains $rdb) { throw "Restore: Read the backups did not list the night with zadmin and $rdb ($(Get-Content $catFile -Raw -ErrorAction SilentlyContinue))" }
Ok "Restore: Read the backups lists the night $($snapR.date) of $($snapR.server) with zadmin and its database"
$c = (Page "/?module=backup_admin&snap=$($snapR.server)/$($snapR.date)" $null).Content
if ($c -notmatch 'Restore this account' -or $c -notmatch 'action=RestoreFull') { throw 'Restore: the snapshot does not offer one account and the whole panel' }
$p = Page "/?module=backup_admin&action=RestoreAccount&snap=$($snapR.server)/$($snapR.date)" @{ csfr_token = (Token $c); inServer = $snapR.server; inDate = $snapR.date; inAccount = 'zadmin'; inPart_files = '1'; inPart_databases = '1' }
$rs = $null
for ($i = 0; $i -lt 60; $i++) { Start-Sleep 3; try { $rs = Get-Content $rsFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $rs = $null }; if ($rs -and -not $rs.running -and [int64]$rs.finished -ge $t1) { break } }
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$v = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT v FROM $rdb.t") -join ''
$extra = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$rdb' AND TABLE_NAME='extra'") -join ''
Remove-Item Env:\MYSQL_PWD
$fileNow = Get-Content $rfile -Raw -ErrorAction SilentlyContinue
if (-not $rs -or $rs.result -ne 'ok' -or $v -ne 'before' -or $extra -ne '0' -or $fileNow -ne 'original') { throw "Restore: zadmin was not put back (state: $($rs | ConvertTo-Json -Compress); database: $v, extra table: $extra; file: $fileNow; log: $(Get-Content "$Root\logs\panel\panel-restore.log" -Raw -ErrorAction SilentlyContinue))" }
$saved = Get-ChildItem "$Root\data\before-restore" -Directory | Where-Object Name -like 'zadmin-*' | Sort-Object Name | Select-Object -Last 1
if (-not $saved -or -not (Test-Path "$($saved.FullName)\databases\$rdb.sql") -or -not (Test-Path "$($saved.FullName)\hostdata\public_html\restore-test-$n.txt")) { throw "Restore: what zadmin had before was not saved ($($saved.FullName))" }
$acl = (Get-Acl "$Root\data\before-restore").Access | ForEach-Object { "$($_.IdentityReference)" }
if ($acl -match 'Apache2|SentoraPHP|Users') { throw "Restore: the saved copies can be read by others: $($acl -join ', ')" }
Ok "Restore: Restore this account put zadmin's website file and database back as they were that night; what it had before is saved ($($saved.Name), Administrators and SYSTEM only)"
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "DROP DATABASE $rdb; DELETE FROM sentora_core.x_mysql_databases WHERE my_name_vc='$rdb'"
Remove-Item Env:\MYSQL_PWD
Remove-Item $rfile -Force
# the daily backup of every account (Client backups tab), at the daemon's next daily run
$p = Page '/?module=backup_admin' $null
$p = Page '/?module=backup_admin&action=UpdateConfig' @{ csfr_token = (Token $p.Content); schedule_bu = 'true'; purge_bu = 'true'; purge_date = '30'; disk_bu = 'true'; inSaveSystem = '1' }
$before = @(Get-ChildItem "$Root\hostdata\zadmin\backups" -Filter '*.zip' -ErrorAction SilentlyContinue).Count
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_settings SET so_value_tx='0' WHERE so_name_vc='daemon_dayrun';" | Out-Null
Remove-Item Env:\MYSQL_PWD
$p = Page '/?module=sentoraconfig' $null
$null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) }
$after = $before
for ($i = 0; $i -lt 60 -and $after -le $before; $i++) { Start-Sleep 3; $after = @(Get-ChildItem "$Root\hostdata\zadmin\backups" -Filter '*.zip' -ErrorAction SilentlyContinue).Count }
if ($after -le $before) { throw "Backup Config: the daily backup of every account made no backup for zadmin (daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Backup' | Select-Object -Last 4) -join ' / '))" }
Ok 'Backup Config: the daily backup of every account made a backup for zadmin'
} catch { $late += "$_" }

# --- Branding: the page saves a company name; a panel address of its own gets its site in the Windows sites (between
# BRANDING lines), which says "being set up" until it has its certificate (no DNS for it here, so it stays so); taken
# away, its site goes
try {
$c = (Page '/?module=branding' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Branding page does not load' }
$p = Page '/?module=branding&action=Save' @{ csfr_token = (Token $c); inName = "Win Hosting $n"; inWelcome = ''; inVariant = '' }
if ($p.Content -notmatch 'Branding saved') { throw 'Branding: the name was not saved' }
$bh = "panel$n.example.net"
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$zid = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT ac_id_pk FROM sentora_core.x_accounts WHERE ac_user_vc='zadmin'") -join ''
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_branding SET br_host_vc='$bh' WHERE br_acc_fk=$zid; UPDATE sentora_core.x_settings SET so_value_tx='true' WHERE so_name_vc='apache_changed'"
Remove-Item Env:\MYSQL_PWD
$q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) }
$ok = $false
for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; $ok = ((Get-Content "$Root\configs\apache\sentora-vhosts.conf" -Raw) -match "# BRANDING: $([regex]::Escape($bh))") -and ((Site $bh '/') -match 'being set up') }
if (-not $ok) { throw "Branding: the address $bh has no site that says it is being set up (it answered: $((Site $bh '/').Substring(0, [Math]::Min(200, (Site $bh '/').Length))))" }
if ((Site $bh '/.well-known/acme-challenge/nothing-here') -match 'being set up') { throw 'Branding: Let''s Encrypt''s check is not let through on the address' }
Ok "Branding: a name saved on the page; the panel address $bh has its site (being set up until its certificate; Let's Encrypt's check let through)"
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_branding SET br_host_vc=NULL, br_name_vc='' WHERE br_acc_fk=$zid; UPDATE sentora_core.x_settings SET so_value_tx='true' WHERE so_name_vc='apache_changed'"
Remove-Item Env:\MYSQL_PWD
$q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) }
$ok = $false
for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; $ok = (Get-Content "$Root\configs\apache\sentora-vhosts.conf" -Raw) -notmatch "# BRANDING: $([regex]::Escape($bh))" }
if (-not $ok) { throw 'Branding: the address''s site stayed after it was taken away' }
Ok 'Branding: the address taken away, its site goes'
} catch { $late += "$_" }

# --- AutoIP: off at first on Windows; switched on with an IP service that answers 1.2.3.4 (a file on this server), the
# panel's address and the domain's A record follow it, and CoreDNS answers the new address; then all is put back
try {
$c = (Page '/?module=autoip' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the AutoIP page does not load' }
if ($c -match 'name="inScript"') { throw 'AutoIP: the page offers a script (not on Windows)' }
if ($c -match 'name="inEnabled" value="1"\s+CHECKED') { throw 'AutoIP: it is switched on at first on Windows' }
Ok 'AutoIP: the page loads, switched off at first on Windows, no script'
# (a plain file every site serves as it is: Let's Encrypt's check folder)
$ipFile = "$Root\data\sentora\acme\.well-known\acme-challenge\autoip-test-$n"
[IO.File]::WriteAllText($ipFile, "1.2.3.4`n")
$ErrorActionPreference = 'Continue'; $served = (& curl.exe -s --max-time 10 "http://127.0.0.1/.well-known/acme-challenge/autoip-test-$n" 2>&1) -join ''; $ErrorActionPreference = 'Stop'
if ($served.Trim() -ne '1.2.3.4') { throw "AutoIP: the test's IP file is not served as it is ($served)" }
$p = Page '/?module=autoip&action=updateautoip' @{ csfr_token = (Token $c); inUpdate = '1'; inEnabled = '1'; inCommand = "http://127.0.0.1/.well-known/acme-challenge/autoip-test-$n"; inEmail = '' }
$q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) }
$ok = $false
for ($i = 0; $i -lt 40 -and -not $ok; $i++) {
    Start-Sleep 3
    try { $a = @(Resolve-DnsName $dom -Server 127.0.0.1 -Type A -DnsOnly -ErrorAction Stop | Where-Object Type -eq 'A') } catch { $a = @() }
    $ok = ($a.Count -gt 0 -and $a[0].IPAddress -eq '1.2.3.4')
    if (-not $ok -and $i % 10 -eq 9) { $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) } }
}
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
$nowIp = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc='server_ip'") -join ''
Remove-Item Env:\MYSQL_PWD
if (-not $ok -or $nowIp -ne '1.2.3.4') { throw "AutoIP: the new address did not reach the panel ($nowIp) and DNS ($($a | ForEach-Object IPAddress)) (log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'IP' | Select-Object -Last 5) -join ' / '))" }
Ok "AutoIP: switched on, the panel's address and $dom's A record follow the public address (1.2.3.4), CoreDNS answers it"
$c = (Page '/?module=autoip' $null).Content
$null = Page '/?module=autoip&action=updateautoip' @{ csfr_token = (Token $c); inUpdate = '1'; inCommand = 'https://api.ipify.org'; inEmail = '' }
Remove-Item $ipFile -Force
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_settings SET so_value_tx='$sip' WHERE so_name_vc='server_ip'; UPDATE sentora_core.x_dns SET dn_target_vc='$sip' WHERE dn_target_vc='1.2.3.4'; UPDATE sentora_core.x_settings SET so_value_tx=CONCAT(so_value_tx, ',$vid') WHERE so_name_vc='dns_hasupdates'"
Remove-Item Env:\MYSQL_PWD
$q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) }
} catch { $late += "$_" }

# --- Matomo: set up by the installer; the daemon makes a Matomo site for the domain, and the hourly run imports its log
# with Python (the site was visited above)
try {
if (-not (Test-Path "$Root\panel\etc\apps\matomo\config\config.ini.php")) { throw 'Matomo: the installer did not set it up (no config.ini.php)' }
$c = (Page '/?module=matomo' $null).Content
if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Matomo page does not load' }
$null = Site $dom '/'; $null = Site $dom '/?from=matomo-test'
$env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
& $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_settings SET so_value_tx='0' WHERE so_name_vc='daemon_hourrun'" | Out-Null
Remove-Item Env:\MYSQL_PWD
$q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) }
$row = ''
for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep 5
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $row = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT CONCAT(ms_idsite_in, ' ', ms_offset_bi) FROM sentora_core.x_matomo_sites WHERE ms_domain_vc='$dom' AND ms_deleted_in=0") -join ''
    Remove-Item Env:\MYSQL_PWD
    if ($row -match '^[1-9]\d* [1-9]') { break }
    if ($i % 12 -eq 11) {
        $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
        & $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_settings SET so_value_tx='0' WHERE so_name_vc='daemon_hourrun'" | Out-Null
        Remove-Item Env:\MYSQL_PWD
        $q = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $q.Content) }
    }
}
if ($row -notmatch '^[1-9]\d* [1-9]') {
    # (diagnosis: Matomo's own login to MySQL, with the password in its config, and how MySQL has that user)
    $mc = Get-Content "$Root\panel\etc\apps\matomo\config\config.ini.php" -Raw -ErrorAction SilentlyContinue
    $mpw = if ($mc -match '(?m)^password\s*=\s*"([^"]*)"') { $Matches[1] } else { '' }
    $mhost = if ($mc -match '(?m)^host\s*=\s*"([^"]*)"') { $Matches[1] } else { '?' }
    $env:MYSQL_PWD = $mpw
    $ErrorActionPreference = 'Continue'
    $mlogin = (& $my --protocol=TCP -h 127.0.0.1 -u matomo -N -e "SELECT CURRENT_USER()" 2>&1) -join ' '
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $muser = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT CONCAT(user,'@',host,' ',plugin,' ',password_last_changed) FROM mysql.user WHERE user='matomo'" 2>&1) -join ' | '
    $ErrorActionPreference = 'Stop'
    Remove-Item Env:\MYSQL_PWD
    Write-Host "   (diagnosis) Matomo's config: host $mhost, password $($mpw.Length) characters; its login now: $mlogin; MySQL: $muser"
    throw "Matomo: no site with its log imported for $dom ($row; daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Matomo|matomo|import' | Select-Object -Last 6) -join ' / '))" }
Ok "Matomo: the daemon made a Matomo site for $dom (id $($row.Split(' ')[0])) and the hourly run imported its log with Python"
} catch { $late += "$_" }

if ($late) { throw ($late -join ' || ') }

# --- Mailboxes: a mailbox made on the Mailboxes page becomes a Stalwart account at the daemon run (sys_winmail, through
# Stalwart's API as SYSTEM) and logs in over IMAPS with its password; a new password works, the old one no longer;
# switched off it can not log in; deleted on the page, it goes
if (Get-Service Stalwart -ErrorAction SilentlyContinue) {
    function ImapLogin($user, $pass) {
        $c = New-Object Net.Sockets.TcpClient('127.0.0.1', 993)
        try {
            $ssl = New-Object Net.Security.SslStream($c.GetStream(), $false, ([Net.Security.RemoteCertificateValidationCallback] { $true }))
            $ssl.AuthenticateAsClient('localhost')
            $rd = New-Object IO.StreamReader($ssl); $wr = New-Object IO.StreamWriter($ssl); $wr.NewLine = "`r`n"; $wr.AutoFlush = $true
            $null = $rd.ReadLine()
            $wr.WriteLine('a1 LOGIN "' + $user + '" "' + $pass + '"')
            do { $l = $rd.ReadLine() } while ($l -and $l -notmatch '^a1 ')
            return [bool]($l -match '^a1 OK')
        } finally { $c.Close() }
    }
    # (a message to an address on this server, the way mail from outside arrives: port 25, no login)
    function MailTo($to, $subject) {
        # (as another mail server would: a real domain in EHLO, STARTTLS when offered; .NET's own sender says only the
        # computer's name, which Stalwart rightly refuses)
        # (with a Date and a Message-ID, as every real mail program sends: without them the spam rules count it as spam)
        $py = "import smtplib,ssl,sys,email.utils`ns=smtplib.SMTP('127.0.0.1',25,local_hostname='outside.example',timeout=30)`ns.ehlo()`nif s.has_extn('starttls'):`n    s.starttls(context=ssl._create_unverified_context()); s.ehlo()`ns.sendmail('tester@outside.example',[sys.argv[1]],'From: tester@outside.example\r\nTo: '+sys.argv[1]+'\r\nDate: '+email.utils.formatdate()+'\r\nMessage-ID: '+email.utils.make_msgid(domain='outside.example')+'\r\nSubject: '+sys.argv[2]+'\r\n\r\nWindows panel test\r\n')`ns.quit()"
        $ErrorActionPreference = 'Continue'
        $o = (& python -c $py $to $subject 2>&1) -join ' '
        $ErrorActionPreference = 'Stop'
        if ($LASTEXITCODE -ne 0) { throw "sending to $to failed: $o" }
    }
    # (whether a mailbox has a message with this subject, in its inbox or its junk folder)
    function ImapHas($user, $pass, $subject) {
        $c = New-Object Net.Sockets.TcpClient('127.0.0.1', 993)
        try {
            $ssl = New-Object Net.Security.SslStream($c.GetStream(), $false, ([Net.Security.RemoteCertificateValidationCallback] { $true }))
            $ssl.AuthenticateAsClient('localhost')
            $rd = New-Object IO.StreamReader($ssl); $wr = New-Object IO.StreamWriter($ssl); $wr.NewLine = "`r`n"; $wr.AutoFlush = $true
            $null = $rd.ReadLine(); $n2 = 0
            function Cmd($line) { $script:n2++; $tag = "t$script:n2"; $wr.WriteLine("$tag $line"); $all = @(); do { $l = $rd.ReadLine(); $all += $l } while ($l -and $l -notmatch "^$tag "); return ,$all }
            $null = Cmd ('LOGIN "' + $user + '" "' + $pass + '"')
            foreach ($box in @('INBOX', '"Junk Mail"')) {
                $null = Cmd "SELECT $box"
                $s = Cmd ('SEARCH SUBJECT "' + $subject + '"')
                if (($s | Where-Object { $_ -match '^\* SEARCH \d' })) { return $true }
            }
            return $false
        } finally { $c.Close() }
    }
    function MailRun { $p = Page '/?module=sentoraconfig' $null; $null = Page '/?module=sentoraconfig&action=RunDaemon' @{ csfr_token = (Token $p.Content) } }
    $box = "box$n"; $addr = "$box@$dom"; $mpw = "Mail-Test-$n-Aa9"; $mpw2 = "Mail-New-$n-Bb8"
    $p = Page '/?module=mailboxes' $null
    $p = Page '/?module=mailboxes&action=AddMailbox' @{ csfr_token = (Token $p.Content); inAddress = $box; inDomain = $dom; inPassword = $mpw }
    MailRun
    $ok = $false
    for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; try { $ok = ImapLogin $addr $mpw } catch { $ok = $false } }
    if (-not $ok) { throw "Mail: $addr can not log in over IMAPS (daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Mail' | Select-Object -Last 4) -join ' / '))" }
    if (ImapLogin $addr 'Wrong-Pass-123') { throw 'Mail: a wrong password logged in' }
    Ok "Mail: a mailbox made on the Mailboxes page ($addr) logs in over IMAPS; a wrong password does not"
    # an alias of it, and a distribution list with it and alice@example.test (made with mailuser.ps1)
    $al = "al$n"; $lst = "list$n"
    $p = Page '/?module=aliases' $null
    $p = Page '/?module=aliases&action=CreateAlias' @{ csfr_token = (Token $p.Content); inAddress = $al; inDomain = $dom; inDestination = $addr; inCreate = '1' }
    $p = Page '/?module=distlists' $null
    $p = Page '/?module=distlists&action=AddDistList' @{ csfr_token = (Token $p.Content); inAddress = $lst; inDomain = $dom; inCreate = '1' }
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $dlid = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT dl_id_pk FROM sentora_core.x_distlists WHERE dl_address_vc='$lst@$dom' AND dl_deleted_ts IS NULL") -join ''
    Remove-Item Env:\MYSQL_PWD
    if ($dlid -notmatch '^\d+$') { throw "Distribution Lists did not make $lst@$dom" }
    foreach ($member in @($addr, 'alice@example.test')) {
        $p = Page "/?module=distlists&show=Edit&other=$dlid" $null
        $p = Page "/?module=distlists&show=Edit&other=$dlid&action=UpdateDistList" @{ csfr_token = (Token $p.Content); inDLID = $dlid; inAdd = '1'; inAddAddress = $member }
    }
    MailRun
    Start-Sleep 5
    $sa = "alias test $n"; $sl = "list test $n"
    MailTo "$al@$dom" $sa
    MailTo "$lst@$dom" $sl
    $ok = $false
    for ($i = 0; $i -lt 30 -and -not $ok; $i++) { Start-Sleep 3; try { $ok = (ImapHas $addr $mpw $sa) } catch { $ok = $false } }
    if (-not $ok) { throw "Mail: a message to the alias $al@$dom did not reach $addr (daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Mail' | Select-Object -Last 4) -join ' / '))" }
    Ok "Mail: an alias made on the Aliases page ($al@$dom) delivers to its mailbox"
    $ok = $false
    for ($i = 0; $i -lt 30 -and -not $ok; $i++) { Start-Sleep 3; try { $ok = (ImapHas $addr $mpw $sl) -and (ImapHas 'alice@example.test' 'Alice-Pass-1234' $sl) } catch { $ok = $false } }
    if (-not $ok) { throw "Mail: a message to the list $lst@$dom did not reach both members (daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Mail' | Select-Object -Last 4) -join ' / '))" }
    Ok "Mail: a distribution list made on its page ($lst@$dom) delivers to both its members"
    # (the mail in the mailboxes counts toward the account's disk usage: Stalwart's figure per mailbox, Quota/get)
    MailRun
    $mu = ''
    for ($i = 0; $i -lt 60 -and $mu -notmatch 'zadmin.*mail [1-9]'; $i++) { Start-Sleep 3; $mu = (Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Disk usage for user "zadmin"|Mail sizes' | Select-Object -Last 2) -join ' / ' }
    if ($mu -notmatch 'zadmin.*mail [1-9]') { throw "Quotas: the mail in zadmin's mailboxes is not counted in its disk usage ($mu)" }
    Ok "Quotas: the mail in an account's mailboxes counts toward its disk usage ($mu)"
    # forwarders: to alice@example.test with a copy kept (a Sieve script on the mailbox), then also to
    # bob@example.test (two addresses go through a list of the panel's: Stalwart redirects once per script)
    $p = Page '/?module=forwarders' $null
    $p = Page '/?module=forwarders&action=CreateForwarder' @{ csfr_token = (Token $p.Content); inAddress = $addr; inDestinationName = 'alice'; inDestinationDomain = 'example.test'; inKeepMessage = '1' }
    MailRun
    Start-Sleep 8
    $sf = "forward test $n"
    MailTo $addr $sf
    $ok = $false
    for ($i = 0; $i -lt 30 -and -not $ok; $i++) { Start-Sleep 3; try { $ok = (ImapHas $addr $mpw $sf) -and (ImapHas 'alice@example.test' 'Alice-Pass-1234' $sf) } catch { $ok = $false } }
    if (-not $ok) { throw "Mail: a forwarder from $addr to alice@example.test (copy kept) did not deliver to both (daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Mail' | Select-Object -Last 4) -join ' / '))" }
    Ok "Mail: a forwarder made on the Forwarders page ($addr to alice@example.test, copy kept) delivers to both"
    $p = Page '/?module=forwarders' $null
    $p = Page '/?module=forwarders&action=CreateForwarder' @{ csfr_token = (Token $p.Content); inAddress = $addr; inDestinationName = 'bob'; inDestinationDomain = 'example.test'; inKeepMessage = '1' }
    MailRun
    Start-Sleep 8
    $sf2 = "forward two test $n"
    MailTo $addr $sf2
    $ok = $false
    for ($i = 0; $i -lt 30 -and -not $ok; $i++) { Start-Sleep 3; try { $ok = (ImapHas $addr $mpw $sf2) -and (ImapHas 'alice@example.test' 'Alice-Pass-1234' $sf2) -and (ImapHas 'bob@example.test' 'Bob-Pass-5678' $sf2) } catch { $ok = $false } }
    if (-not $ok) { throw "Mail: forwarders from $addr to two addresses did not deliver to all three (daemon log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Mail' | Select-Object -Last 4) -join ' / '))" }
    Ok "Mail: forwarders to two addresses (alice and bob, copy kept) deliver to all three"
    # --- Mail Config: the Windows settings (webmail, ActiveSync, Stalwart's limits) and no SOGo; saved, the daemon
    # writes the webmail's file, closes ActiveSync's address (and opens it again), and sets Stalwart's largest message and
    # login block; a mailbox's size is its Stalwart disk quota
    function Stal($method, $argsJson) {
        $adm = Get-Content "$Root\configs\stalwart\admin.txt" -Raw
        $su = if ($adm -match '(?m)^user=(.+)$') { $Matches[1].Trim() } else { '' }; $sp = if ($adm -match '(?m)^password=(.+)$') { $Matches[1].Trim() } else { '' }
        $ErrorActionPreference = 'Continue'
        $ss = ((& curl.exe -sk --max-time 20 -u "${su}:$sp" 'https://127.0.0.1:8443/jmap/session' 2>&1) -join '') | ConvertFrom-Json
        $acct = $ss.primaryAccounts.'urn:stalwart:jmap'
        $f = Join-Path $env:TEMP "stal-$n.json"
        [IO.File]::WriteAllText($f, ('{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["' + $method + '",' + $argsJson.Replace('"ACCT"', '"' + $acct + '"') + ',"c0"]]}'))
        $r = (& curl.exe -sk --max-time 20 -u "${su}:$sp" -H 'Content-Type: application/json' --data-binary "@$f" 'https://127.0.0.1:8443/jmap/' 2>&1) -join ''
        $ErrorActionPreference = 'Stop'
        return $r
    }
    function Eas { $ErrorActionPreference = 'Continue'; (& curl.exe -sk -o NUL -w '%{http_code}' -X OPTIONS -u alice@example.test:wrong-password --max-time 20 https://127.0.0.1/Microsoft-Server-ActiveSync 2>&1) -join '' }
    function MailCfg($vals) {
        $p = Page '/?module=mail_admin' $null
        $b = @{ csfr_token = (Token $p.Content) }; foreach ($k in $vals.Keys) { $b[$k] = $vals[$k] }
        $p = Page '/?module=mail_admin&action=UpdateConfig' $b
        if ($p.Content -match 'Fatal error|Uncaught|Warning:') { throw 'Mail Config: saving failed' }
        MailRun
    }
    $c = (Page '/?module=mail_admin' $null).Content
    if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the Mail Config page does not load' }
    $bad = @()
    foreach ($w in @('name="webmail_language"', 'name="webmail_timezone"', 'name="mail_activesync"', 'name="mail_max_message_mb"', 'name="mail_ban_logins"', 'name="max_mail_size"')) { if ($c -notmatch [regex]::Escape($w)) { $bad += "no $w" } }
    if ($c -match 'SOGo|name="sogo_') { $bad += 'it shows SOGo' }
    if ($c -notmatch 'IMAP') { $bad += 'no mail services box' }
    if ($bad) { throw "Mail Config: the page is not the Windows one: $($bad -join ', ')" }
    Ok 'Mail Config: the page shows the webmail, ActiveSync and mail server settings and the services, no SOGo'
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $qmb = [int]((& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT quota FROM sentora_postfix.mailbox WHERE username='$addr'") -join '')
    Remove-Item Env:\MYSQL_PWD
    $r = Stal 'x:Account/get' '{"accountId":"ACCT","properties":["emailAddress","quotas"]}'
    $got = (($r | ConvertFrom-Json).methodResponses[0][1].list | Where-Object { $_.emailAddress -eq $addr }).quotas.maxDiskQuota
    if ($qmb -le 0 -or [int64]$got -ne [int64]$qmb * 1048576) { throw "Mail Config: $addr's size in Stalwart is '$got', the panel's is $qmb MB ($($r.Substring(0, [Math]::Min(400, $r.Length))))" }
    Ok "Mail Config: a mailbox's size ($qmb MB) is its Stalwart disk quota"
    if ((Eas) -ne '401') { throw "Mail Config: ActiveSync does not answer before the change ($(Eas))" }
    MailCfg @{ webmail_language = 'de_DE'; webmail_refresh = '120'; mail_activesync = 'false'; mail_max_message_mb = '20'; mail_ban_logins = '500' }
    $rcp = "$Root\configs\stalwart\roundcube-panel.inc.php"
    $ok = $false
    for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; $t = Get-Content $rcp -Raw -ErrorAction SilentlyContinue; $ok = ($t -match "'de_DE'") -and ($t -match "refresh_interval'\] = 120") -and ((Eas) -eq '403') }
    if (-not $ok) { throw "Mail Config: the daemon did not apply the webmail settings and ActiveSync off ($rcp has: $t; ActiveSync: $(Eas); log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Mail Config' | Select-Object -Last 4) -join ' / '))" }
    Ok 'Mail Config: saved, the webmail gets its language and new-mail check, and ActiveSync''s address is closed (403)'
    $r1 = Stal 'x:MtaStageData/get' '{"accountId":"ACCT","ids":["singleton"],"properties":["maxMessageSize"]}'
    $r2 = Stal 'x:Security/get' '{"accountId":"ACCT","ids":["singleton"],"properties":["authBanRate"]}'
    if ($r1 -notmatch '"else":"20971520"' -or $r2 -notmatch '"count":500') { throw "Mail Config: Stalwart did not get its new limits: $r1 / $r2" }
    Ok 'Mail Config: Stalwart takes messages up to 20 MB and blocks after 500 wrong passwords (its own settings, read back)'
    if ((Get-Service Apache2).Status -ne 'Running') { throw 'Mail Config: Apache does not run after the change' }
    MailCfg @{ webmail_language = 'auto'; webmail_refresh = '60'; mail_activesync = 'true'; mail_max_message_mb = '100'; mail_ban_logins = '100' }
    $ok = $false
    for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; $ok = (Eas) -eq '401' }
    if (-not $ok) { throw "Mail Config: ActiveSync switched on again does not answer ($(Eas))" }
    Ok 'Mail Config: ActiveSync switched on again answers (401 for a wrong password)'
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $mid = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT mb_id_pk FROM sentora_core.x_mailboxes WHERE mb_address_vc='$addr' AND mb_deleted_ts IS NULL") -join ''
    Remove-Item Env:\MYSQL_PWD
    $p = Page "/?module=mailboxes&show=Edit&other=$mid" $null
    $p = Page "/?module=mailboxes&show=Edit&other=$mid&action=UpdateMailbox" @{ csfr_token = (Token $p.Content); inSave = $mid; inPassword = $mpw2; inEnabled = '1' }
    MailRun
    $ok = $false
    for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; try { $ok = (ImapLogin $addr $mpw2) -and -not (ImapLogin $addr $mpw) } catch { $ok = $false } }
    if (-not $ok) { throw "Mail: the new password of $addr does not work (or the old one still does)" }
    Ok 'Mail: a password changed on the page works at once after the daemon run, the old one no longer'
    $p = Page "/?module=mailboxes&show=Edit&other=$mid" $null
    $p = Page "/?module=mailboxes&show=Edit&other=$mid&action=UpdateMailbox" @{ csfr_token = (Token $p.Content); inSave = $mid; inPassword = '' }
    MailRun
    $off = $false
    for ($i = 0; $i -lt 40 -and -not $off; $i++) { Start-Sleep 3; try { $off = -not (ImapLogin $addr $mpw2) } catch { $off = $false } }
    if (-not $off) { throw "Mail: $addr switched off on the page still logs in" }
    Ok 'Mail: switched off on the page, it can not log in'
    $p = Page '/?module=mailboxes' $null
    $p = Page '/?module=mailboxes&action=ConfirmDeleteMailbox' @{ csfr_token = (Token $p.Content); inDelete = $mid }
    MailRun
    Start-Sleep 5
    $left = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$Root\bin\mailuser.ps1" list 2>&1 | Out-String
    if ($left -match [regex]::Escape($addr)) { throw "Mail: $addr is still in Stalwart after it was deleted on the page" }
    if ($left -notmatch 'alice@example\.test') { throw "Mail: a mailbox made with mailuser.ps1 (alice@example.test) went: $left" }
    Ok 'Mail: deleted on the page, it goes from Stalwart; mailboxes made with mailuser.ps1 stay'
    # --- (look only, for Mail > SpamAV on Windows) how Stalwart marks spam: GTUBE to alice, then the headers it got and
    # the folder it went to
    $probe = @"
import imaplib,smtplib,ssl,time,email
s=smtplib.SMTP('127.0.0.1',25,local_hostname='outside.example',timeout=30); s.ehlo()
if s.has_extn('starttls'): s.starttls(context=ssl._create_unverified_context()); s.ehlo()
s.sendmail('spammer@outside.example',['alice@example.test'],'From: spammer@outside.example\r\nTo: alice@example.test\r\nSubject: gtube probe $n\r\n\r\nXJS*C4JDBQADN1.NSBN3*2IDNEN*GTUBE-STANDARD-ANTI-UBE-TEST-EMAIL*C.34X\r\n')
s.quit(); time.sleep(15)
m=imaplib.IMAP4_SSL('127.0.0.1',993,ssl_context=ssl._create_unverified_context()); m.login('alice@example.test','Alice-Pass-1234')
for box in ['INBOX','"Junk Mail"']:
    m.select(box); t,d=m.search(None,'SUBJECT','"gtube probe $n"')
    for i in d[0].split():
        t,x=m.fetch(i,'(BODY.PEEK[HEADER])'); h=email.message_from_bytes(x[0][1])
        print('PROBE folder',box); [print('PROBE',k+':',v.replace('\r\n',' ')[:300]) for k,v in h.items() if k.lower().startswith(('x-spam','authentication','x-stalwart'))]
"@
    $ErrorActionPreference = 'Continue'
    # (from a file: Windows PowerShell 5.1 drops the double quotes inside an argument)
    $probeFile = Join-Path $env:TEMP "spam-probe-$n.py"; [IO.File]::WriteAllText($probeFile, $probe)
    $pr = (& python $probeFile 2>&1) -join "`n"
    $ErrorActionPreference = 'Stop'
    Write-Host "   (look) Stalwart and a spam message:`n$pr"
    # --- Mail > SpamAV (the mailbox owner's page): the choices become a Sieve filter on the mailbox, which Stalwart takes
    $sbox = "spam$n"; $saddr = "$sbox@$dom"; $spw = "Spam-Test-$n-Cc7"
    $p = Page '/?module=mailboxes' $null
    $p = Page '/?module=mailboxes&action=AddMailbox' @{ csfr_token = (Token $p.Content); inAddress = $sbox; inDomain = $dom; inPassword = $spw }
    MailRun
    $ok = $false
    for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; try { $ok = ImapLogin $saddr $spw } catch { $ok = $false } }
    if (-not $ok) { throw "SpamAV: the mailbox $saddr made for the test does not log in" }
    $sk = 0
    function SpamPrefs($vals) {
        $p = Page '/?module=spamav' $null
        if ($p.Content -notmatch [regex]::Escape($saddr)) { throw "SpamAV: $saddr is not on Mail > SpamAV" }
        $b = @{ csfr_token = (Token $p.Content); inMailbox = $saddr; inScore = ''; inAction = ''; inAllow = ''; inBlock = '' }
        foreach ($k in $vals.Keys) { $b[$k] = $vals[$k] }
        $p = Page "/?module=spamav&action=SavePrefs&edit=$saddr" $b
        if ($p.Content -notmatch 'saved') { throw "SpamAV: the settings of $saddr were not saved: $(([regex]::Match($p.Content, '(?s)alert[^>]*>(.{0,300})')).Groups[1].Value)" }
        MailRun
        Start-Sleep 5
        $bad = Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String ([regex]::Escape("filter (forwarder, spam choices) of $saddr")) | Select-Object -Last 1
        if ($bad -and $bad.Line -ne $script:spamBad) { $script:spamBad = $bad.Line; throw "SpamAV: Stalwart did not take the filter: $($bad.Line)" }
    }
    # the folder a message lands in: GTUBE (spam) or a plain one, from the sender given
    function SpamLands($from, $gtube, $dated = $true) {
        $script:sk++
        $subj = "spamav $n-$($script:sk)"
        $text = if ($gtube) { 'XJS*C4JDBQADN1.NSBN3*2IDNEN*GTUBE-STANDARD-ANTI-UBE-TEST-EMAIL*C.34X' } else { 'Hello, the meeting is at ten tomorrow. Regards, Sam' }
        $py = @"
import imaplib,smtplib,ssl,time,email.utils
s=smtplib.SMTP('127.0.0.1',25,local_hostname='outside.example',timeout=30); s.ehlo()
if s.has_extn('starttls'): s.starttls(context=ssl._create_unverified_context()); s.ehlo()
dated=$(if ($dated) { 'True' } else { 'False' })
hd=('Date: '+email.utils.formatdate()+'\r\nMessage-ID: '+email.utils.make_msgid(domain='outside.example')+'\r\n') if dated else ''
s.sendmail('$from',['$saddr'],'From: Sam <$from>\r\nTo: $saddr\r\n'+hd+'Subject: $subj\r\n\r\n$text\r\n')
s.quit()
for t in range(20):
    time.sleep(3)
    m=imaplib.IMAP4_SSL('127.0.0.1',993,ssl_context=ssl._create_unverified_context()); m.login('$saddr','$spw')
    for box in ['INBOX','"Junk Mail"']:
        if m.select(box)[0]!='OK': continue
        t2,d=m.search(None,'SUBJECT','"$subj"')
        for i in d[0].split():
            t3,x=m.fetch(i,'(BODY.PEEK[HEADER.FIELDS (X-SPAM-SCORE)])'); print('SCORE',x[0][1].decode(errors='replace').strip())
            print('FOLDER',box.strip('"')); raise SystemExit
    m.logout()
print('FOLDER none')
"@
        $f = Join-Path $env:TEMP "spamav-$n-$($script:sk).py"; [IO.File]::WriteAllText($f, $py)
        $ErrorActionPreference = 'Continue'
        $r = (& python $f 2>&1) -join "`n"
        $ErrorActionPreference = 'Stop'
        $script:lastScore = if ($r -match 'score=(-?[\d.]+)') { [double]$Matches[1] } else { $null }
        if ($r -match 'SCORE (.*)') { Write-Host "   ($from, $(if ($gtube) { 'spam' } else { 'plain' })) $($Matches[1].Trim())" }
        if ($r -match 'FOLDER (.+)') { return $Matches[1].Trim() }
        throw "SpamAV: the test message did not get through: $r"
    }
    $at = SpamLands 'spammer@outside.example' $true
    if ($at -ne 'Junk Mail') { throw "SpamAV: with no choices made, spam went to $at, not Junk Mail" }
    SpamPrefs @{ inEnabled = '1'; inAction = 'inbox' }
    # (the mail server takes the new filter within a minute: a message sent sooner may still meet the old one)
    $at = SpamLands 'spammer@outside.example' $true
    for ($k = 0; $k -lt 3 -and $at -ne 'INBOX'; $k++) { Write-Host "   (went to ${at}: the new filter may not be in use yet; again in 20 s)"; Start-Sleep 20; $at = SpamLands 'spammer@outside.example' $true }
    if ($at -ne 'INBOX') { throw "SpamAV: set to 'Inbox, marked', spam went to $at" }
    Ok 'SpamAV: a mailbox set to keep spam in the inbox gets it there (no choice: Junk Mail)'
    SpamPrefs @{ inEnabled = '1'; inScore = '10'; inAction = 'folder'; inAllow = 'friend@outside.example'; inBlock = "pest.example`n*@nuisance.example" }
    $at = SpamLands 'pal@pest.example' $false
    if ($at -ne 'Junk Mail') { throw "SpamAV: a blocked sender's (pest.example) plain message went to $at" }
    $at = SpamLands 'friend@outside.example' $true
    if ($at -ne 'INBOX') { throw "SpamAV: an allowed sender's spam went to $at" }
    # (Stalwart here: spam without a date scores about 11.6, with one about 9.1; both are spam by its own score 5)
    $at = SpamLands 'someone@outside.example' $true $false
    if ($at -ne 'Junk Mail') { throw "SpamAV: spam scoring 10 or more with sensitivity 10 went to $at" }
    $at = SpamLands 'someone@outside.example' $true
    if ($at -ne 'INBOX') { throw "SpamAV: spam scoring under 10 with sensitivity 10 went to $at" }
    $at = SpamLands 'someone@outside.example' $false
    if ($at -ne 'INBOX') { throw "SpamAV: a plain message with sensitivity 10 went to $at" }
    Ok 'SpamAV: blocked senders to Junk Mail, allowed senders to the inbox, the sensitivity counts the score'
    SpamPrefs @{ inAction = 'folder' }
    $at = SpamLands 'spammer@outside.example' $true
    if ($at -ne 'INBOX') { throw "SpamAV: with the filter off for the mailbox, spam went to $at" }
    Ok 'SpamAV: the filter switched off for a mailbox lets everything into the inbox'
    # --- the SpamAV figures: a virus sent to the mailbox is refused; the daemon reads Stalwart's log and the refusals into
    # the counts and the activity the pages show
    $vpy = @"
import smtplib,ssl
s=smtplib.SMTP('127.0.0.1',25,local_hostname='outside.example',timeout=60); s.ehlo()
if s.has_extn('starttls'): s.starttls(context=ssl._create_unverified_context()); s.ehlo()
try:
    s.sendmail('germs@outside.example',['$saddr'],'From: germs@outside.example\r\nTo: $saddr\r\nSubject: virus $n\r\n\r\nX5O!P%@AP[4\\PZX54(P^)7CC)7}`$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!`$H+H*\r\n'); print('VIRUS accepted')
except smtplib.SMTPDataError as e: print('VIRUS refused',e.smtp_code)
"@
    $vf = Join-Path $env:TEMP "spamav-virus-$n.py"; [IO.File]::WriteAllText($vf, $vpy)
    $ErrorActionPreference = 'Continue'
    $vr = (& python $vf 2>&1) -join ' '
    $ErrorActionPreference = 'Stop'
    if ($vr -notmatch 'VIRUS refused 554') { throw "SpamAV: a virus sent to $saddr was not refused: $vr" }
    $fig = ''
    for ($i = 0; $i -lt 12; $i++) {
        MailRun
        Start-Sleep 5
        $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
        $fig = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT CONCAT(COALESCE(SUM(dd_scanned_in),0),' ',COALESCE(SUM(dd_spam_in),0),' ',COALESCE(SUM(dd_virus_in),0)) FROM sentora_core.x_spamav_daily WHERE dd_mailbox_vc='$saddr'") -join ''
        Remove-Item Env:\MYSQL_PWD
        $fp = $fig.Split(' ')
        if ($fp.Count -eq 3 -and [int]$fp[0] -ge 5 -and [int]$fp[1] -ge 2 -and [int]$fp[2] -ge 1) { break }
    }
    if (-not ($fp.Count -eq 3 -and [int]$fp[0] -ge 5 -and [int]$fp[1] -ge 2 -and [int]$fp[2] -ge 1)) { throw "SpamAV: the figures of $saddr are not counted (checked, spam, viruses: $fig; daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'SpamAV' | Select-Object -Last 4) -join ' / '))" }
    $c = (Page "/?module=spamav&box=$saddr" $null).Content
    if ($c -notmatch 'EICAR' -or $c -notmatch 'germs@outside\.example') { throw "SpamAV: the virus is not in the activity on Mail > SpamAV" }
    $c = (Page '/?module=spamav_admin' $null).Content
    if ($c -notmatch 'Spam caught') { throw 'SpamAV Admin: the overview has no mail figures' }
    Ok "SpamAV: the figures are read from the mail server's log (for $saddr checked $($fp[0]), spam $($fp[1]), viruses $($fp[2])); the virus is in the activity"
    # (look only, for the mail figures on Windows) what Stalwart's log says about these messages
    $sl = Get-ChildItem "$Root\logs\stalwart" -Filter 'stalwart.log*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
    if ($sl) {
        $lines = Get-Content $sl.FullName -Tail 4000 | Select-String -SimpleMatch $saddr, 'spam', 'Spam', 'sieve', 'Sieve' | Select-Object -Last 40
        Write-Host "   (look) Stalwart's log ($($sl.Name)):`n$(($lines | ForEach-Object { $_.Line.Substring(0, [Math]::Min(400, $_.Line.Length)) }) -join "`n")"
    }
    # --- SpamAV Admin: ClamAV's settings go into clamd.conf (ClamAV restarts and answers again), the spam scores into
    # Stalwart's spam filter; no SpamAssassin; the file scanning tab
    # ClamAV restarted by the daemon: wait for a new process (the old one still answers until it is stopped), then its answer
    function ClamPid { (Get-CimInstance Win32_Service -Filter "Name='ClamAV'" -ErrorAction SilentlyContinue).ProcessId }
    function ClamBack($was) { for ($i = 0; $i -lt 60 -and (ClamPid) -eq $was; $i++) { Start-Sleep 3 }; for ($i = 0; $i -lt 100 -and -not (ClamUp); $i++) { Start-Sleep 3 }; return (ClamUp) }
    function ClamUp { try { $c = New-Object Net.Sockets.TcpClient('127.0.0.1', 3310); $st = $c.GetStream(); $b = [Text.Encoding]::ASCII.GetBytes("zPING`0"); $st.Write($b, 0, $b.Length); $buf = New-Object byte[] 16; $k = $st.Read($buf, 0, 16); $c.Close(); return ([Text.Encoding]::ASCII.GetString($buf, 0, $k) -match 'PONG') } catch { return $false } }
    function SaSave($section, $vals) {
        $p = Page '/?module=spamav_admin' $null
        $b = @{ csfr_token = (Token $p.Content); inSection = $section }; foreach ($k in $vals.Keys) { $b["in_$k"] = $vals[$k] }
        $p = Page '/?module=spamav_admin&action=Save' $b
        if ($p.Content -match 'Fatal error|Uncaught|Warning:') { throw "SpamAV: saving $section failed" }
        if ($p.Content -notmatch 'settings saved') { $tx = ($p.Content -replace '(?s)<script.*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' '); throw "SpamAV: $section was not saved: $($tx.Substring(0, [Math]::Min(500, $tx.Length)))" }
        MailRun
    }
    $c = (Page '/?module=spamav_admin' $null).Content
    if ($c -match 'Unable to find requested module|Fatal error|Uncaught|Warning:') { throw 'the SpamAV Admin page does not load' }
    $bad = @()
    if ($c -notmatch 'name="in_clam_max_file_size"') { $bad += 'no ClamAV settings' }
    if ($c -notmatch 'name="in_sa_required_score"') { $bad += 'no spam score' }
    # (the page's own part: the menu lists every module with its description)
    $sa = if ($c -match '(?s)(<div class="sa" id="sa".*)$') { $Matches[1] } else { '' }
    if ($sa -eq '') { $bad += 'no SpamAV part on the page' }
    if ($sa -cmatch 'SpamAssassin') { $bad += "it names SpamAssassin ($((($sa -split 'SpamAssassin')[0] -replace '(?s)^.*(.{160})$', '$1') -replace '\s+', ' '))" }
    if ($sa -notmatch 'data-tab="files"') { $bad += 'no file scanning tab' }
    if ($c -match 'name="in_sa_subject_tag"|name="in_clam_scan_outgoing"') { $bad += 'it shows Linux-only settings' }
    if ($c -notmatch 'name="in_sa_default_action"') { $bad += 'no where spam goes' }
    if ($bad) { throw "SpamAV Admin: the page is not the Windows one: $($bad -join ', ')" }
    Ok 'SpamAV Admin: the page shows ClamAV''s and Stalwart''s settings, no SpamAssassin or file scanning'
    $spam = @{ sa_enabled = '1'; sa_required_score = '6'; sa_reject_score = '20'; sa_default_action = 'folder' }
    SaSave 'spamassassin' $spam
    $ok = $false
    for ($i = 0; $i -lt 30 -and -not $ok; $i++) { Start-Sleep 3; $r = Stal 'x:SpamSettings/get' '{"accountId":"ACCT","ids":["singleton"],"properties":["enable","scoreSpam","scoreReject"]}'; $ok = ($r -match '"scoreSpam":6(\.0)?[,}]') -and ($r -match '"scoreReject":20(\.0)?[,}]') }
    if (-not $ok) { throw "SpamAV: Stalwart's spam filter did not get the scores: $r" }
    Ok 'SpamAV Admin: the spam score (6) and the refuse score (20) are Stalwart''s, read back'
    SaSave 'spamassassin' @{ sa_enabled = '1'; sa_required_score = '5'; sa_reject_score = '0'; sa_default_action = 'folder' }
    # the senders always allowed and always blocked: Stalwart's own rules take 100 off or add 100 (to alice, who has no
    # filter of her own)
    SaSave 'spamassassin' @{ sa_enabled = '1'; sa_required_score = '5'; sa_reject_score = '0'; sa_default_action = 'folder'; sa_allow_from = "vip@outside.example`n*@friends.example"; sa_block_from = 'pest.example' }
    $keepBox = $saddr; $keepPw = $spw; $saddr = 'alice@example.test'; $spw = 'Alice-Pass-1234'
    try {
        $sc = $null
        for ($i = 0; $i -lt 4; $i++) { $null = SpamLands 'vip@outside.example' $true; $sc = $script:lastScore; if ($sc -ne $null -and $sc -lt 0) { break }; MailRun; Start-Sleep 5 }
        if ($sc -eq $null -or $sc -ge 0) { throw "SpamAV Admin: spam from an always-allowed sender scored $sc (daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'SpamAV' | Select-Object -Last 3) -join ' / '))" }
        $sb = $null
        for ($i = 0; $i -lt 4; $i++) { $at = SpamLands 'someone@pest.example' $false; $sb = $script:lastScore; if ($sb -ne $null -and $sb -ge 50) { break }; MailRun; Start-Sleep 5 }
        if ($sb -eq $null -or $sb -lt 50 -or $at -ne 'Junk Mail') { throw "SpamAV Admin: a plain message from an always-blocked domain scored $sb and went to $at" }
    } finally { $saddr = $keepBox; $spw = $keepPw }
    SaSave 'spamassassin' @{ sa_enabled = '1'; sa_required_score = '5'; sa_reject_score = '0'; sa_default_action = 'folder'; sa_allow_from = ''; sa_block_from = '' }
    Ok "SpamAV Admin: senders always allowed (spam scored $sc) and always blocked (a plain message scored $sb, to Junk Mail) through Stalwart's own rules"
    # "where spam goes" for a panel mailbox whose owner chose nothing (its choices cleared; a mailbox made outside the
    # panel, as alice, gets no filter): through the panel's filter on the mailbox; back to Stalwart's own handling (Junk
    # Mail) at the default
    $null = PpSql "DELETE FROM sentora_core.x_spamav_prefs WHERE sp_mailbox_vc = '$saddr'"
    SaSave 'spamassassin' @{ sa_enabled = '1'; sa_required_score = '5'; sa_reject_score = '0'; sa_default_action = 'inbox' }
    $at = $null
    for ($i = 0; $i -lt 4 -and $at -ne 'INBOX'; $i++) { $at = SpamLands 'spammer@outside.example' $true; if ($at -ne 'INBOX') { MailRun; Start-Sleep 10 } }
    if ($at -ne 'INBOX') { throw "SpamAV Admin: with spam to the inbox, spam went to $at (daemon: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'Mail: ' | Select-Object -Last 3) -join ' / '))" }
    SaSave 'spamassassin' @{ sa_enabled = '1'; sa_required_score = '5'; sa_reject_score = '0'; sa_default_action = 'folder' }
    for ($i = 0; $i -lt 4 -and $at -ne 'Junk Mail'; $i++) { $at = SpamLands 'spammer@outside.example' $true; if ($at -ne 'Junk Mail') { MailRun; Start-Sleep 10 } }
    if ($at -ne 'Junk Mail') { throw "SpamAV Admin: back at the default, spam went to $at" }
    Ok "SpamAV Admin: where spam goes (the inbox) for a mailbox whose owner chose nothing, and back to Junk Mail at the default"

    # --- Restore of mail: a message in a panel mailbox, a copy (Back up now), the message deleted; Restore this account with
    # its mailboxes puts it back once (the backup's store opened by a Stalwart of its own in recovery mode, on 127.0.0.1)
    function ImapSubjects($user, $pass, $subject, [switch]$Delete) {
        $c = New-Object Net.Sockets.TcpClient('127.0.0.1', 993)
        try {
            $ssl = New-Object Net.Security.SslStream($c.GetStream(), $false, ([Net.Security.RemoteCertificateValidationCallback] { $true }))
            $ssl.AuthenticateAsClient('localhost')
            $rd = New-Object IO.StreamReader($ssl); $wr = New-Object IO.StreamWriter($ssl); $wr.NewLine = "`r`n"; $wr.AutoFlush = $true
            $null = $rd.ReadLine(); $script:n3 = 0
            function Cmd3($line) { $script:n3++; $tag = "u$script:n3"; $wr.WriteLine("$tag $line"); $all = @(); do { $l = $rd.ReadLine(); $all += $l } while ($l -and $l -notmatch "^$tag "); return ,$all }
            $null = Cmd3 ('LOGIN "' + $user + '" "' + $pass + '"')
            # (the inbox and the junk folder: where it lands is the spam rules' choice, not what this checks)
            $count = 0
            foreach ($box in @('INBOX', '"Junk Mail"')) {
                if ((Cmd3 "SELECT $box")[-1] -notmatch '^u\d+ OK') { continue }
                $ids = @(((Cmd3 ('SEARCH SUBJECT "' + $subject + '"')) | Where-Object { $_ -match '^\* SEARCH' }) -replace '^\* SEARCH\s*', '' -split '\s+' | Where-Object { $_ })
                if ($Delete -and $ids) { $null = Cmd3 ('STORE ' + ($ids -join ',') + ' +FLAGS (\Deleted)'); $null = Cmd3 'EXPUNGE' }
                $count += $ids.Count
            }
            return $count
        } finally { $c.Close() }
    }
    $rsubj = "Restore-me-$n"
    MailTo $saddr $rsubj
    $k = 0
    for ($i = 0; $i -lt 30 -and $k -lt 1; $i++) { Start-Sleep 2; $k = ImapSubjects $saddr $spw $rsubj }
    if ($k -lt 1) { throw "Restore of mail: the test message did not arrive in $saddr" }
    $t2 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $p = Page '/?module=backup_admin' $null
    $p = Page '/?module=backup_admin&action=OffsiteNow' @{ csfr_token = (Token $p.Content) }
    $st = $null
    for ($i = 0; $i -lt 100; $i++) { Start-Sleep 3; $st = ObState; if ($st -and [int64]$st.last_run -ge $t2) { break } }
    if (-not ($st -and $st.result -eq 'ok' -and [int64]$st.last_run -ge $t2)) { throw "Restore of mail: Back up now did not make the copy (state: $($st | ConvertTo-Json -Compress))" }
    $null = ImapSubjects $saddr $spw $rsubj -Delete
    if ((ImapSubjects $saddr $spw $rsubj) -ne 0) { throw 'Restore of mail: the test message could not be deleted' }
    $t3 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $p = Page '/?module=backup_admin' $null
    $p = Page '/?module=backup_admin&action=RestoreList' @{ csfr_token = (Token $p.Content) }
    $cat = $null
    for ($i = 0; $i -lt 40; $i++) { Start-Sleep 3; try { $cat = Get-Content $catFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $cat = $null }; if ($cat -and [int64]$cat.time -ge $t3) { break } }
    $snapM = @($cat.snapshots) | Where-Object { $_.server -eq $env:COMPUTERNAME } | Select-Object -First 1
    $accM = @($snapM.accounts) | Where-Object { $_.username -eq 'zadmin' } | Select-Object -First 1
    if (-not $snapM -or -not $snapM.mail -or [int]$accM.mailboxes -lt 1) { throw "Restore of mail: the night is not listed with its mailboxes ($(Get-Content $catFile -Raw -ErrorAction SilentlyContinue))" }
    $c = (Page "/?module=backup_admin&snap=$($snapM.server)/$($snapM.date)" $null).Content
    if ($c -notmatch 'name="inPart_mail" value="1" checked' -or $c -notmatch 'action=RestoreFull') { throw 'Restore of mail: the snapshot page offers no mailboxes or no whole-panel restore' }
    $p = Page "/?module=backup_admin&action=RestoreAccount&snap=$($snapM.server)/$($snapM.date)" @{ csfr_token = (Token $c); inServer = $snapM.server; inDate = $snapM.date; inAccount = 'zadmin'; inPart_mail = '1' }
    $rs = $null
    for ($i = 0; $i -lt 100; $i++) { Start-Sleep 3; try { $rs = Get-Content $rsFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $rs = $null }; if ($rs -and -not $rs.running -and [int64]$rs.finished -ge $t3) { break } }
    $k = ImapSubjects $saddr $spw $rsubj
    $rlog = "log: $((Get-Content "$Root\logs\panel\panel-restore.log" -Tail 8 -ErrorAction SilentlyContinue) -join ' / '); Stalwart's copy: $((Get-Content "$Root\logs\panel\panel-restore-mail.log" -Tail 5 -ErrorAction SilentlyContinue) -join ' / ')"
    if (-not $rs -or $rs.result -ne 'ok' -or $k -ne 1) { throw "Restore of mail: the message was not put back once (found $k; state: $($rs | ConvertTo-Json -Compress); $rlog)" }
    if (Test-Path "$Root\data\restore-mail") { throw 'Restore of mail: the copy of the mail store was not removed' }
    if (Get-CimInstance Win32_Process -Filter "Name='stalwart.exe'" | Where-Object { $_.CommandLine -match 'restore-mail' }) { throw 'Restore of mail: the copy''s Stalwart still runs' }
    Ok "Restore of mail: Restore this account put the deleted message back in $saddr, once ($($rs.message))"

    # --- Restore the whole panel, from that same night: what changed since goes back (zadmin's e-mail address), the
    # mailbox and the websites still work, this server's off-server settings are kept, what it had is saved first
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $mailWas = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT ac_email_vc FROM sentora_core.x_accounts WHERE ac_user_vc='zadmin'") -join ''
    & $my --protocol=TCP -h 127.0.0.1 -u root -e "UPDATE sentora_core.x_accounts SET ac_email_vc='after-the-backup@example.test' WHERE ac_user_vc='zadmin'"
    Remove-Item Env:\MYSQL_PWD
    $t4 = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $c = (Page "/?module=backup_admin&snap=$($snapM.server)/$($snapM.date)" $null).Content
    $p = Page "/?module=backup_admin&action=RestoreFull&snap=$($snapM.server)/$($snapM.date)" @{ csfr_token = (Token $c); inServer = $snapM.server; inDate = $snapM.date; inConfirm = 'RESTORE' }
    $rs = $null
    for ($i = 0; $i -lt 200; $i++) { Start-Sleep 3; try { $rs = Get-Content $rsFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $rs = $null }; if ($rs -and -not $rs.running -and [int64]$rs.finished -ge $t4) { break } }
    $rlog = "log: $((Get-Content "$Root\logs\panel\panel-restore.log" -Tail 12 -ErrorAction SilentlyContinue) -join ' / '); daemon: $((Get-Content "$Root\logs\panel\panel-restore-daemon.log" -ErrorAction SilentlyContinue | Select-String 'Fatal|Warning|error|fail' | Select-Object -Last 6) -join ' / ')"
    if (-not $rs -or $rs.result -ne 'ok') { throw "Restore the whole panel: it did not finish well (state: $($rs | ConvertTo-Json -Compress); $rlog)" }
    $env:MYSQL_PWD = (Get-Content "$Root\configs\mysql\root-password.txt" -Raw).Trim()
    $mailNow = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -e "SELECT ac_email_vc FROM sentora_core.x_accounts WHERE ac_user_vc='zadmin'") -join ''
    # (-r: the mysql tool writes a \ as \\ otherwise)
    $pathNow = (& $my --protocol=TCP -h 127.0.0.1 -u root -N -r -e "SELECT so_value_tx FROM sentora_core.x_settings WHERE so_name_vc='offsite_path'") -join ''
    Remove-Item Env:\MYSQL_PWD
    if ($mailNow -ne $mailWas) { throw "Restore the whole panel: zadmin's e-mail address is $mailNow, not $mailWas as at the backup" }
    if ($pathNow -ne $ob) { throw "Restore the whole panel: the off-server folder is $pathNow, not this server's $ob" }
    if (-not (ImapLogin $saddr $spw) -or (ImapSubjects $saddr $spw $rsubj) -ne 1) { throw 'Restore the whole panel: the mailbox does not log in, or its mail is not there once' }
    $full = Get-ChildItem "$Root\data\before-restore" -Directory | Where-Object Name -like 'full-*' | Sort-Object Name | Select-Object -Last 1
    if (-not $full -or -not (Test-Path "$($full.FullName)\databases\sentora_core.sql") -or -not (Test-Path "$($full.FullName)\configs\mysql")) { throw "Restore the whole panel: what the server had was not saved first ($($full.FullName))" }
    if (Test-Path "$($full.FullName)\keep.json") { throw 'Restore the whole panel: the file with the off-server password was left behind' }
    $c = (Page '/?module=backup_admin' $null).Content
    if ($c -match 'Fatal error|Uncaught' -or $c -notmatch 'data-tab="restore"') { throw 'Restore the whole panel: the panel does not work after it' }
    Ok "Restore the whole panel: from $($snapM.date), what changed since went back, the mailbox and the panel work, this server's off-server folder was kept, what it had is saved in $($full.Name)"
    if (Get-Service ClamAV -ErrorAction SilentlyContinue) {
        $clam = @{ clam_enabled = '1'; clam_on_fail = 'Defer'; clam_max_file_size = '30'; clam_max_scan_size = '200'; clam_max_recursion = '17'; clam_max_files = '10000'
                   clam_scan_archive = '1'; clam_scan_pdf = '1'; clam_scan_ole2 = '1'; clam_block_macros = '1'; clam_scan_html = '1'; clam_phishing_sigs = '1'
                   clam_phishing_urls = '1'; clam_heuristic = '1'; clam_db_checks = '12'; clam_threads = '8' }
        $pid0 = ClamPid
        SaSave 'clamav' $clam
        $cc = "$Root\bin\clamav\clamd.conf"
        $ok = $false
        for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; $t = Get-Content $cc -Raw; $ok = ($t -match '(?m)^MaxFileSize 30M') -and ($t -match '(?m)^OLE2BlockMacros yes') }
        if (-not $ok) { throw "SpamAV: clamd.conf did not get the settings (log: $((Get-Content "$Root\logs\panel\daemon-panel-run.log" -ErrorAction SilentlyContinue | Select-String 'SpamAV' | Select-Object -Last 4) -join ' / '))" }
        if (-not (ClamBack $pid0)) { throw 'SpamAV: ClamAV does not answer again after its settings changed' }
        Ok 'SpamAV Admin: ClamAV''s settings are in clamd.conf (largest file 30 MB, Office macros blocked) and ClamAV answers again'
        $o = (Page '/?module=spamav_admin' $null).Content
        if ($o -notmatch 'sa-pill on') { throw 'SpamAV: the Overview does not say the scanners work' }
        Ok 'SpamAV Admin: the Overview shows ClamAV and the spam filter working'
        $clam['clam_max_file_size'] = '64'; $clam.Remove('clam_block_macros')
        $pid0 = ClamPid
        SaSave 'clamav' $clam
        $ok = $false
        for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; $ok = (Get-Content $cc -Raw) -match '(?m)^MaxFileSize 64M' }
        if (-not (ClamBack $pid0)) { throw 'SpamAV: ClamAV does not answer after its settings went back' }
        # --- File scanning: Scan now finds the EICAR test file in a website and moves it to the quarantine (Administrators
        # and SYSTEM only); a copy behind a junction that leads out of the account is not followed; Put back restores it
        $site = "$Root\hostdata\zadmin\public_html"
        $outside = "C:\sentora-fs-outside-$n"
        try { Add-MpPreference -ExclusionPath $site, $outside, "$Root\data\quarantine" -ErrorAction Stop } catch { }
        $eicar = 'X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'
        [IO.File]::WriteAllText("$site\eicar-$n.txt", $eicar)
        New-Item -ItemType Directory -Path $outside -Force | Out-Null
        [IO.File]::WriteAllText("$outside\outside-eicar-$n.txt", $eicar)
        $null = & cmd /c "mklink /J `"$site\link-$n`" `"$outside`"" 2>&1
        SaSave 'filescan' @{ fs_enabled = '1'; fs_hour = '3'; fs_full_day = '0'; fs_max_file_size = '25'; fs_quarantine = '1'; fs_notify_owner = '1' }
        $p = Page '/?module=spamav_admin&tab=files' $null
        $p = Page '/?module=spamav_admin&action=FileRequest' @{ csfr_token = (Token $p.Content); inWhat = 'full'; inId = '' }
        $ok = $false
        for ($i = 0; $i -lt 60 -and -not $ok; $i++) { Start-Sleep 3; $ok = -not (Test-Path "$site\eicar-$n.txt") }
        $fsLog = (Get-Content "$Root\logs\panel\filescan-last.log" -ErrorAction SilentlyContinue) -join ' / '
        if (-not $ok) { throw "File scanning: the EICAR test file was not moved to the quarantine (scan log: $fsLog)" }
        if ($fsLog -match 'outside-eicar') { throw "File scanning: it followed a junction out of the account: $fsLog" }
        if (-not (Test-Path "$outside\outside-eicar-$n.txt")) { throw 'File scanning: the file outside the account (behind a junction) was touched' }
        # (the file is moved first, the results written when the scan ends: a moment later)
        $f = $null; $stJson = ''
        for ($i = 0; $i -lt 20 -and -not $f; $i++) {
            if ($i) { Start-Sleep 3 }
            $st = Get-Content "$Root\data\sentora\filescan.json" -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
            $stJson = [string]($st | ConvertTo-Json -Depth 4 -Compress)
            $f = $st.findings | Where-Object { $_.path -like "*eicar-$n.txt" -and $_.status -eq 'quarantined' } | Select-Object -First 1
        }
        if (-not $f) { throw "File scanning: the finding is not in its results: $($stJson.Substring(0, [Math]::Min(400, $stJson.Length))) (scan log: $fsLog)" }
        $acl = (Get-Acl "$Root\data\quarantine\$($f.id)").Access | ForEach-Object { "$($_.IdentityReference)" }
        if ($acl -match 'Apache2|SentoraPHP|Users') { throw "File scanning: the quarantined file is readable by others: $($acl -join ', ')" }
        Ok "File scanning: Scan now found the EICAR test file ($($f.sig)), moved it to the quarantine (Administrators and SYSTEM only), did not follow a junction out of the account"
        $c = (Page '/?module=spamav_admin&tab=files' $null).Content
        if ($c -notmatch [regex]::Escape("eicar-$n.txt")) { throw 'File scanning: the page does not list the finding' }
        $p = Page '/?module=spamav_admin&action=FileRequest' @{ csfr_token = (Token $c); inWhat = 'restore'; inId = $f.id }
        $ok = $false
        for ($i = 0; $i -lt 40 -and -not $ok; $i++) { Start-Sleep 3; $ok = Test-Path "$site\eicar-$n.txt" }
        if (-not $ok) { throw 'File scanning: Put back did not restore the file' }
        Ok 'File scanning: the page lists it, and Put back restores it where it was'
        Remove-Item "$site\eicar-$n.txt" -Force
        cmd /c "rmdir `"$site\link-$n`"" | Out-Null
        Remove-Item $outside -Recurse -Force
    }
}

# (the PHP versions check above, when it failed)
# the pages changed for Windows, saved for a look with the panel's stylesheets (uploaded with the logs)
$pages = Join-Path $Root 'logs\pages'
New-Item -ItemType Directory -Path $pages -Force | Out-Null
foreach ($pg in @(@('spamav', '/?module=spamav'), @('spamav-admin', '/?module=spamav_admin'), @('php-versions', '/?module=php_versions'), @('mail-admin', '/?module=mail_admin'), @('server-monitor', '/?module=server_monitor'), @('backup-restore', $(if ($snapM) { "/?module=backup_admin&snap=$($snapM.server)/$($snapM.date)" } else { '/?module=backup_admin' })))) {
    try { [IO.File]::WriteAllText((Join-Path $pages "$($pg[0]).html"), (Page $pg[1] $null).Content) } catch { Write-Host "   (could not save the page $($pg[1]): $_)" }
}
if ($phpFail) { throw $phpFail }
