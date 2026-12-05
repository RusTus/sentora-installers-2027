<?php
// Web Hardening on a Windows panel: bans and flood protection in Windows Firewall (netsh, PowerShell and schtasks
// answered here, the websites' logs really read), ModSecurity's Windows path (httpd.exe -t, the root jobs' gentle
// restart, the quoted include line), and the page's Windows texts. Run from bans.sh (env PH_W, PH_DB, PH_MOD).
$W = getenv('PH_W');
$MOD = getenv('PH_MOD');
$PAGES = getenv('PH_PAGES');
$pass = 0;
$fail = 0;
function check($ok, $what, $extra = '')
{
    global $pass, $fail;
    if ($ok) {
        $pass++;
        echo "  ok   $what\n";
    } else {
        $fail++;
        echo "  FAIL $what" . ($extra !== '' ? "\n       " . str_replace("\n", "\n       ", (string) $extra) : '') . "\n";
    }
}
function section($t)
{
    echo "\n== $t\n";
}

// a Windows panel's own classes (the core's sys_versions and sys_winvhosts)
class sys_versions
{
    static function IsWindows()
    {
        return true;
    }

    static function CanRun($p)
    {
        return is_file($p) && (bool) preg_match('/\.(exe|com|bat)$/i', $p);
    }
}

foreach (array('php', 'apache/bin', 'apache/modules', 'apache/modsecurity.d', 'modsec', 'configs/apache', 'data/modsecurity', 'logs/apache', 'logs/domains/bob', 'panel/etc/modsecurity/coreruleset/rules') as $d) {
    @mkdir("$W/$d", 0755, true);
}
file_put_contents("$W/php/php.exe", '');
file_put_contents("$W/php/php.ini", '');
file_put_contents("$W/apache/bin/httpd.exe", '');
file_put_contents("$W/modsec/mod_security2.so", '');
file_put_contents("$W/panel/etc/modsecurity/coreruleset/VERSION", "OWASP CRS 4.25.2\n");
putenv('PH_OPTS=' . json_encode(array('server_ip' => '198.51.100.9', 'php_exer' => "$W/php/php.exe", 'httpd_exe' => "$W/apache/bin/httpd.exe",
    'apache_vhost' => "$W/configs/apache/sentora-vhosts.conf", 'apache_sn' => 'Apache2', 'log_dir' => "$W/logs/", 'sentora_root' => "$W/panel/")));

chdir(__DIR__ . '/root');
require __DIR__ . '/root/dryden/loader.inc.php';
require $MOD . '/code/ph.php';
require $MOD . '/code/daemon.php';
require $MOD . '/code/modsec.php';
require $MOD . '/code/bans.php';
require $MOD . '/code/winbans.php';
require $MOD . '/code/controller.ext.php';

// a stand-in Windows: Windows Firewall's rules, the scheduled tasks, Apache
$GLOBALS['win'] = array('rules' => array(), 'tasks' => array(), 'fwOff' => false, 'calls' => array(), 'syntax' => true, 'modules' => " core_module (static)\n reqtimeout_module (shared)\n");
ph_daemon::$run = function ($cmd) {
    $w = &$GLOBALS['win'];
    $w['calls'][] = $cmd;
    $rule = 'name="' . ph_winbans::RULE . '"';
    if (strpos($cmd, 'powershell.exe ') === 0 && strpos($cmd, 'Get-NetFirewallProfile') !== false) {
        return array(0, $w['fwOff'] ? "1\r\n" : "0\r\n");
    }
    if ($cmd === 'netsh advfirewall firewall show rule ' . $rule) {
        return $w['rules'] ? array(0, 'Rule Name: ' . ph_winbans::RULE) : array(1, 'No rules match the specified criteria.');
    }
    if ($cmd === 'netsh advfirewall firewall delete rule ' . $rule) {
        $had = count($w['rules']);
        $w['rules'] = array();
        return $had ? array(0, "Deleted $had rule(s).\r\nOk.") : array(1, 'No rules match the specified criteria.');
    }
    if (strpos($cmd, 'netsh advfirewall firewall add rule ' . $rule . ' dir=in action=block ') === 0 && preg_match('/ remoteip=([0-9a-f.:,]+)$/', $cmd, $m)) {
        $w['rules'][] = explode(',', $m[1]);
        return array(0, 'Ok.');
    }
    if (preg_match('/^schtasks \/Query \/TN "([^"]+)"$/', $cmd, $m)) {
        return isset($w['tasks'][$m[1]]) ? array(0, $m[1]) : array(1, 'ERROR: The system cannot find the file specified.');
    }
    if (preg_match('/^schtasks \/Create \/TN "([^"]+)" \/SC MINUTE \/MO 1 \/RU SYSTEM \/RL HIGHEST \/F \/TR "(.+)"$/', $cmd, $m)) {
        $w['tasks'][$m[1]] = $m[2];
        return array(0, 'SUCCESS');
    }
    if (preg_match('/^schtasks \/Delete \/TN "([^"]+)" \/F$/', $cmd, $m)) {
        unset($w['tasks'][$m[1]]);
        return array(0, 'SUCCESS');
    }
    if (preg_match('/^"[^"]+httpd\.exe" (-t|-M) -f "[^"]+httpd\.conf"$/', $cmd, $m)) {
        return $m[1] === '-M' ? array(0, $w['modules']) : ($w['syntax'] ? array(0, 'Syntax OK') : array(1, 'AH00526: Syntax error on line 3'));
    }
    if ($cmd === 'zsudo service Apache2 graceful') {
        return array(0, 'done');
    }
    if ($cmd === 'sc query Apache2') {
        return array(0, "SERVICE_NAME: Apache2\r\n        STATE              : 4  RUNNING\r\n");
    }
    return array(127, 'not expected: ' . $cmd);
};
function calls()
{
    $c = $GLOBALS['win']['calls'];
    $GLOBALS['win']['calls'] = array();
    return $c;
}
function ruleIps()
{
    $out = array();
    foreach ($GLOBALS['win']['rules'] as $r) {
        $out = array_merge($out, $r);
    }
    sort($out);
    return $out;
}
function page(array $get, array $post = array(), $action = '')
{
    module_controller::$msg = array();
    $_GET = $get;
    $_POST = $post;
    if ($action !== '') {
        call_user_func(array('module_controller', 'do' . $action));
    }
    return module_controller::PageHtml();
}
function save($name, $html)
{
    global $PAGES;
    if ($PAGES) {
        @mkdir($PAGES, 0755, true);
        file_put_contents("$PAGES/$name.html", $html);
    }
}
function logLine($ip, $t, $req)
{
    return $ip . ' - - [' . gmdate('d/M/Y:H:i:s', $t) . ' +0000] "' . $req . ' HTTP/1.1" 200 512 "-" "test" 1200' . "\n";
}
ph::Ensure();
$zdbh->exec("INSERT INTO x_accounts (ac_id_pk, ac_user_vc, ac_group_fk) VALUES (1, 'zadmin', 1), (3, 'bob', 3)");
$GLOBALS['PH_ME'] = 1;
$_SERVER['REMOTE_ADDR'] = '192.0.2.50';
$access = "$W/logs/domains/bob/shop.example-access.log";
file_put_contents($access, logLine('203.0.113.99', time() - 3600, 'GET /old'));

// ---------------------------------------------------------------------------------------------
section('Bans by hand: a block rule in Windows Firewall');
check(ph::Win() && ph::Versions() === array(), 'a Windows panel: no PHP versions for Snuffleupagus');
$t0 = time();
ph_bans::Ask('ban', '203.0.113.66', 1, 'tried passwords', 'zadmin');
ph_bans::Ask('ban', '203.0.113.67', 0, '', 'zadmin');
ph_bans::Ask('ban', '198.51.100.9', 0, '', 'zadmin');
$log = ph_bans::DaemonRun($t0);
$c = calls();
check(ruleIps() === array('203.0.113.66', '203.0.113.67'), 'both in the firewall\'s ban rule', json_encode($GLOBALS['win']['rules']) . "\n" . implode("\n", $c));
check(in_array('Web Hardening, bans: 198.51.100.9 is on the never-ban list, not banned', $log, true), 'this server\'s own address (server_ip) is never banned', implode("\n", $log));
check((string) $zdbh->query("SELECT COUNT(*) FROM x_settings WHERE so_name_vc LIKE 'fail2ban%'")->fetchColumn() === '0', 'no fail2ban settings added on Windows');
$st = ph_bans::State();
check($st['running'] && $st['version'] === 'Windows Firewall' && $st['reqtimeout'] && count($st['jails'][ph_bans::MANUAL]) === 2 && $st['jails'][ph_bans::FLOOD] === array(), 'the state for the page: firewall on, two bans by hand', json_encode($st));
ph_bans::DaemonRun($t0 + 60);
$c = calls();
check(!preg_grep('/firewall (add|delete) rule/', $c), 'nothing changed: the rules are not written again', implode("\n", $c));
$GLOBALS['win']['rules'] = array();
ph_bans::DaemonRun($t0 + 90);
calls();
check(ruleIps() === array('203.0.113.66', '203.0.113.67'), 'a rule taken away by hand in Windows Firewall is put back');
ph_bans::DaemonRun($t0 + 3700);
calls();
check(ruleIps() === array('203.0.113.67') && !isset(ph_bans::Manual()['203.0.113.66']), 'an hour later the hour\'s ban ran out; the other stays');
ph::Set('ban_asked', json_encode(array(array('do' => 'ban', 'ip' => '1.2.3.4" & calc & "', 'hours' => 0), array('do' => 'ban', 'ip' => '1.2.3.4,0.0.0.0/0', 'hours' => 0))));
ph_bans::DaemonRun($t0 + 3720);
$c = calls();
check(!preg_grep('/calc|0\.0\.0\.0/', $c) && ruleIps() === array('203.0.113.67'), 'a request with something that is not one address never reaches a command', implode("\n", $c));
ph_bans::Ask('unban', '203.0.113.67');
ph_bans::DaemonRun($t0 + 3730);
$c = calls();
check(ruleIps() === array() && preg_grep('/firewall delete rule/', $c) && !preg_grep('/firewall add rule/', $c), 'unbanned: the rule is gone, none added for nobody', implode("\n", $c));
$many = array();
for ($i = 1; $i <= 160; $i++) {
    $many[] = '203.0.' . intdiv($i, 250) . '.' . ($i % 250);
}
ph_winbans::SetRules($many);
check(count($GLOBALS['win']['rules']) === 2 && count(ruleIps()) === 160, '160 addresses: two rules (a command line holds only so much)');
ph_winbans::SetRules(array());
calls();

// ---------------------------------------------------------------------------------------------
section('Flood protection: the websites\' logs, every minute');
ph_bans::DaemonRun();
check(!isset($GLOBALS['win']['tasks'][ph_winbans::TASK]), 'off: no every-minute task');
ph::Set('flood_on', '1');
ph::Set('flood_limit', '30');
ph::Set('flood_minutes', '60');
$log = ph_bans::DaemonRun();
calls();
$task = isset($GLOBALS['win']['tasks'][ph_winbans::TASK]) ? $GLOBALS['win']['tasks'][ph_winbans::TASK] : '';
check(strpos($task, 'php.exe\\" -c \\"') !== false && strpos($task, 'winflood.php\\"') !== false && strlen($task) <= 250, 'on: the task "Sentora Web Hardening" runs winflood.php every minute as SYSTEM', $task . "\n" . implode("\n", $log));
check(ruleIps() === array(), 'what was in the log before is not counted (read from its end)');
$now = time();
$lines = '';
for ($i = 0; $i < 40; $i++) {
    $lines .= logLine('203.0.113.50', $now, 'GET /search?q=' . $i);
    $lines .= logLine('203.0.113.52', $now, 'GET /img/p' . $i . '.png?v=2');
}
for ($i = 0; $i < 20; $i++) {
    $lines .= logLine('203.0.113.51', $now, 'POST /cart');
}
for ($i = 0; $i < 40; $i++) {
    $lines .= logLine('192.0.2.77', $now, 'GET /');
}
file_put_contents($access, $lines . substr(logLine('203.0.113.53', $now, 'GET /half'), 0, 20), FILE_APPEND);
ph::Set('ban_never', '192.0.2.0/24');
$log = ph_winbans::DaemonRun($now, true);
$c = calls();
check(ruleIps() === array('203.0.113.50'), '40 pages in a minute: banned; 20: not; 40 pictures: not counted; the never-ban list: not banned', json_encode(ruleIps()) . "\n" . implode("\n", $log));
check(!preg_grep('/schtasks/', $c), 'the every-minute run leaves its own task alone');
$fb = ph_winbans::FloodBans();
check(isset($fb['203.0.113.50']) && $fb['203.0.113.50']['until'] === $now + 3600, 'banned for the time chosen (an hour)');
$st = ph_bans::State();
check(count($st['jails'][ph_bans::FLOOD]) === 1 && $st['flood_logs'] === 1, 'the page sees it under "Too many requests"', json_encode($st));
file_put_contents($access, substr(logLine('203.0.113.53', $now, 'GET /half'), 20) . str_repeat(logLine('203.0.113.51', $now, 'POST /cart'), 11), FILE_APPEND);
ph_winbans::DaemonRun($now + 5, true);
calls();
check(ruleIps() === array('203.0.113.50', '203.0.113.51'), 'a minute counted across two looks: 20 + 11 requests is over 30');
$pos = json_decode(ph::Get('wflood_pos'), true);
check(isset($pos[$access]) && $pos[$access] === filesize($access), 'a half-written line waits for its end');
ph_bans::Ask('unban', '203.0.113.50');
ph_winbans::DaemonRun($now + 10, true);
calls();
check(ruleIps() === array('203.0.113.51') && !isset(ph_winbans::FloodBans()['203.0.113.50']), 'unban takes a flood ban away too');
ph_winbans::DaemonRun($now + 3700, true);
calls();
check(ruleIps() === array(), 'an hour later the flood ban ran out');
file_put_contents($access, '');
file_put_contents($access, str_repeat(logLine('203.0.113.60', $now + 3700, 'GET /'), 31), FILE_APPEND);
ph_winbans::DaemonRun($now + 3710, true);
calls();
check(ruleIps() === array('203.0.113.60'), 'a log emptied (cleaned up) is read again from its start');
ph::Set('flood_on', '0');
ph_bans::DaemonRun();
calls();
check(!isset($GLOBALS['win']['tasks'][ph_winbans::TASK]), 'flood protection off: the task is gone');

// ---------------------------------------------------------------------------------------------
section('When Windows Firewall is off');
$GLOBALS['win']['fwOff'] = true;
ph_bans::DaemonRun();
calls();
$st = ph_bans::State();
check(!$st['running'] && strpos($st['problem'], 'Windows Firewall is off') !== false, 'said on the page: the bans do nothing while it is off');
$GLOBALS['win']['fwOff'] = false;
ph_bans::DaemonRun();
calls();

// ---------------------------------------------------------------------------------------------
section('The page on Windows');
$html = page(array('tab' => 'bans'));
save('win-bans', $html);
check(strpos($html, 'Windows Firewall on') !== false && strpos($html, 'fail2ban') === false && strpos($html, 'Remote Desktop') !== false && strpos($html, 'jails watching') === false,
    'Bans: Windows Firewall, no fail2ban');
check(strpos($html, '203.0.113.60') !== false && strpos($html, 'Too many requests') !== false, 'the flood ban listed');
ph::Set('flood_on', '1');
ph_bans::DaemonRun();
calls();
$html = page(array('tab' => 'flood'));
save('win-flood', $html);
check(strpos($html, 'read every minute') !== false && strpos($html, 'is-ok">On</span></h3><p class="ph-wide">Some attacks') !== false, 'Flood protection: read every minute; slow attacks: on (mod_reqtimeout)');
$html = page(array());
save('win-main', $html);
check(strpos($html, 'Not on Windows') !== false && strpos($html, 'Snuffleupagus rules') === false && strpos($html, 'ModSecurity (in Apache)') !== false, 'the first tab: ModSecurity, and why there is no PHP part');

// ---------------------------------------------------------------------------------------------
section('ModSecurity on Windows');
$conf = "$W/configs/apache/httpd.conf";
file_put_contents($conf, "Define ZROOT \"C:/zpanel\"\r\nHeader always set X-Frame-Options \"SAMEORIGIN\"\r\n\r\n");
ph::Set('ms:mode', 'watch');
$line = ph_modsec::Apply();
check(strpos($line, 'do not include the ModSecurity folder') !== false, 'httpd.conf without its line: said, nothing written', $line);
file_put_contents($conf, "# ModSecurity, when the Web Hardening add-on switches it on (empty otherwise)\r\nIncludeOptional \"$W/apache/modsecurity.d/*.conf\"\r\n");
$line = ph_modsec::Apply();
$c = calls();
$file = "$W/apache/modsecurity.d/" . ph_modsec::FILE;
$text = (string) @file_get_contents($file);
check(strpos($line, 'ModSecurity watching') === 0 && strpos($text, 'SecRuleEngine DetectionOnly') !== false && strpos($text, 'SecAuditLog') !== false, 'the quoted line found; written, watching', $line . "\n" . implode("\n", $c));
check(preg_grep('/httpd\.exe" -t -f/', $c) && in_array('zsudo service Apache2 graceful', $c, true) && in_array('sc query Apache2', $c, true), 'tested with httpd.exe -t, then Apache\'s gentle restart through the root jobs', implode("\n", $c));
ph::Set('ms:mode', 'on');
$GLOBALS['win']['syntax'] = false;
$line = ph_modsec::Apply();
calls();
check(strpos($line, 'Apache refused') !== false && strpos((string) file_get_contents($file), 'SecRuleEngine DetectionOnly') !== false, 'Apache refuses the new settings: the old ones stay', $line);
$GLOBALS['win']['syntax'] = true;
ph::Set('ms:mode', 'off');
$line = ph_modsec::Apply();
calls();
check($line === 'switched off' && !is_file($file), 'off: the file is gone, Apache restarted');

// ---------------------------------------------------------------------------------------------
section('Removing Web Hardening on Windows');
ph_bans::Ask('ban', '203.0.113.70');
ph_bans::DaemonRun();
calls();
$log = ph_daemon::AllOff();
check(ruleIps() === array() && !isset($GLOBALS['win']['tasks'][ph_winbans::TASK]), 'its firewall rules and its task are gone', implode("\n", $log));

echo "\n$pass passed, $fail failed\n";
exit($fail ? 1 : 0);
