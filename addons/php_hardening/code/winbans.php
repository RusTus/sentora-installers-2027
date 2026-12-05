<?php

/**
 * Web Hardening on Windows: bans and flood protection without fail2ban (there is none for Windows).
 *
 * The same page and the same settings as on Linux (ph_bans: the never-ban list, the requests waiting in
 * x_ph_settings, bans by hand); what differs is who does it. Bans are Windows Firewall block rules
 * ("Sentora Web Hardening bans", every port, inbound), written again whenever the list of banned addresses
 * changes. Flood protection reads the websites' access logs itself: every request (pictures, styles,
 * scripts and fonts not counted, as on Linux) is counted per address and per minute of the log's own
 * time, and an address over the limit in one minute is banned for the time chosen. It runs on every
 * daemon run and, while flood protection is on, every minute by the scheduled task "Sentora Web
 * Hardening" (SYSTEM, code/winflood.php), which the daemon sets up and takes away again.
 *
 * Every address goes through PHP's own parser before it reaches a command; the firewall commands take no
 * other words from the page.
 *
 * @package Sentora
 * @license GPL-3.0 https://www.gnu.org/licenses/gpl-3.0.html
 *
 * Written by RusTus, 2026-12-05
 */
class ph_winbans
{
    /** The firewall rules' name (several rules of this name when there are many addresses). */
    const RULE = 'Sentora Web Hardening bans';
    /** Addresses in one rule (a command line holds about 8000 characters). */
    const PER_RULE = 150;
    /** At most this many addresses banned for too many requests at once (the oldest go first). */
    const MAX_FLOOD = 2000;
    /** The scheduled task that looks for floods every minute. */
    const TASK = 'Sentora Web Hardening';
    /** At most this much of each log read in one go. */
    const CHUNK = 8388608;

    // ----- state -----

    /**
     * The addresses banned for too many requests: ip => since, until.
     *
     * @return array<string, array{since: int, until: int}>
     */
    static function FloodBans()
    {
        $m = json_decode(ph::Get('wflood_bans'), true);
        return is_array($m) ? $m : array();
    }

    // ----- the firewall -----

    /**
     * Whether Windows Firewall is on for every profile (a block rule does nothing while it is off). Asked of PowerShell,
     * whose answer is the same in every language (netsh's is translated).
     *
     * @return bool
     */
    static function FirewallOn()
    {
        list($rc, $out) = ph_daemon::Run('powershell.exe -NoProfile -NonInteractive -Command "@(Get-NetFirewallProfile | Where-Object { [string]$_.Enabled -eq \'False\' }).Count"');
        return $rc === 0 && trim($out) === '0';
    }

    /**
     * Whether the firewall has the ban rules (netsh's exit code: the same in every language).
     *
     * @return bool
     */
    static function HasRules()
    {
        return ph_daemon::Run('netsh advfirewall firewall show rule name="' . self::RULE . '"')[0] === 0;
    }

    /**
     * Make the firewall's ban rules hold exactly these addresses.
     *
     * @param string[] $ips Checked addresses.
     * @return bool
     */
    static function SetRules(array $ips)
    {
        $ips = array_values(array_unique(array_filter(array_map(array('ph_bans', 'Ip'), $ips))));
        // (taking away a rule that is not there says so: not an error)
        ph_daemon::Run('netsh advfirewall firewall delete rule name="' . self::RULE . '"');
        $ok = true;
        foreach (array_chunk($ips, self::PER_RULE) as $part) {
            $rc = ph_daemon::Run('netsh advfirewall firewall add rule name="' . self::RULE . '" dir=in action=block enable=yes profile=any protocol=any'
                . ' description="Server Admin, Web Hardening, Bans (written by the panel; changes here are replaced)" remoteip=' . implode(',', $part))[0];
            $ok = $ok && $rc === 0;
        }
        return $ok;
    }

    // ----- flood protection -----

    /**
     * One line of a website's access log: the address and the minute (Unix time / 60) of a request that counts,
     * or null (a picture, a style, a script or a font, or not a request line).
     *
     * @param string $line
     * @return array{0: string, 1: int}|null
     */
    static function Counted($line)
    {
        if (!preg_match('#^(\S+) \S+ \S+ \[(\d{2})/([A-Za-z]{3})/(\d{4}):(\d{2}):(\d{2}):\d{2} ([+-]\d{4})\] "([A-Z]+) ([^ "]*)#', $line, $m)) {
            return null;
        }
        if (($m[8] === 'GET' || $m[8] === 'HEAD') && preg_match('#^[^?]+\.(?:css|js|mjs|png|jpe?g|gif|svg|webp|avif|ico|bmp|woff2?|ttf|otf|eot|map)(?:\?.*)?$#i', $m[9])) {
            return null;
        }
        $ip = ph_bans::Ip($m[1]);
        $t = DateTime::createFromFormat('d/M/Y:H:i O', $m[2] . '/' . $m[3] . '/' . $m[4] . ':' . $m[5] . ':' . $m[6] . ' ' . $m[7]);
        return $ip === '' || !$t ? null : array($ip, intdiv($t->getTimestamp(), 60));
    }

    /**
     * Read the websites' logs from where the last look stopped, count the requests per address and minute, and ban
     * the addresses over the limit.
     *
     * @param int $now
     * @param string[] $never Never banned (the server's own and the never-ban list).
     * @return string[] Lines for the log.
     */
    static function Scan($now, array $never)
    {
        $log = array();
        $flood = ph_bans::Flood();
        $pos = json_decode(ph::Get('wflood_pos'), true);
        $pos = is_array($pos) ? $pos : array();
        $count = json_decode(ph::Get('wflood_count'), true);
        $count = is_array($count) ? $count : array();
        $newPos = array();
        foreach (ph_bans::AccessLogs() as $f) {
            clearstatcache(true, $f);
            $size = (int) @filesize($f);
            $at = isset($pos[$f]) ? (int) $pos[$f] : -1;
            if ($at < 0 || $at > $size) {
                // (a log seen for the first time, or a new one after a clean-up: from its end, or from its start)
                $at = $at < 0 ? $size : 0;
            }
            if ($flood['on'] && $at < $size) {
                $fh = @fopen($f, 'rb');
                if ($fh) {
                    fseek($fh, $at);
                    $chunk = (string) fread($fh, self::CHUNK);
                    fclose($fh);
                    // only whole lines; the rest next time (a long one that fills the whole chunk is passed over)
                    $end = strrpos($chunk, "\n");
                    $used = $end === false ? (strlen($chunk) >= self::CHUNK ? strlen($chunk) : 0) : $end + 1;
                    foreach (explode("\n", substr($chunk, 0, $used)) as $line) {
                        $c = self::Counted($line);
                        if ($c !== null) {
                            $k = $c[0] . ' ' . $c[1];
                            $count[$k] = (isset($count[$k]) ? $count[$k] : 0) + 1;
                        }
                    }
                    $at += $used;
                }
            } else {
                $at = $size;
            }
            $newPos[$f] = $at;
        }
        ph::Set('wflood_pos', json_encode($newPos));
        // the minutes still being written are kept for the next look; older ones are done
        $bans = self::FloodBans();
        $minute = intdiv($now, 60);
        foreach ($count as $k => $n) {
            list($ip, $m) = explode(' ', $k, 2);
            if ($flood['on'] && $n > $flood['limit'] && !isset($bans[$ip]) && (int) $m >= $minute - 10) {
                $kept = false;
                foreach ($never as $net) {
                    $kept = $kept || ph_bans::InNet($ip, $net);
                }
                if (!$kept) {
                    $bans[$ip] = array('since' => $now, 'until' => $now + $flood['minutes'] * 60);
                    $log[] = 'Web Hardening, flood protection: banned ' . $ip . ' for ' . $flood['minutes'] . ' minute(s) (' . (int) $n . ' requests in a minute)';
                }
            }
            if ((int) $m < $minute - 2 || isset($bans[$ip])) {
                unset($count[$k]);
            }
        }
        if (count($count) > 50000) {
            $count = array();
        }
        if (count($bans) > self::MAX_FLOOD) {
            uasort($bans, function ($a, $b) { return $a['since'] <=> $b['since']; });
            $bans = array_slice($bans, -self::MAX_FLOOD, null, true);
        }
        ph::Set('wflood_count', json_encode($count));
        ph::Set('wflood_bans', json_encode($bans));
        return $log;
    }

    /**
     * The scheduled task that looks for floods every minute: there while flood protection is on, gone otherwise.
     *
     * @param bool $on
     * @return string A line for the log ('' when nothing changed).
     */
    static function Task($on)
    {
        $has = ph_daemon::Run('schtasks /Query /TN "' . self::TASK . '"')[0] === 0;
        if (!$on) {
            if ($has) {
                ph_daemon::Run('schtasks /Delete /TN "' . self::TASK . '" /F');
                return 'Web Hardening, flood protection: its every-minute task is gone';
            }
            return '';
        }
        $phpPath = (string) ctrl_options::GetSystemOption('php_exer');
        $iniPath = dirname($phpPath) . '/php.ini';
        $scriptPath = (string) realpath(dirname(__FILE__) . '/winflood.php');
        // (the command as Windows takes it: backslashes, each path in quotes)
        $win = function ($p) { return '\\"' . str_replace('/', '\\', $p) . '\\"'; };
        $php = str_replace('/', '\\', $phpPath);
        $run = $win($phpPath) . ' -c ' . $win($iniPath) . ' -q ' . $win($scriptPath);
        if ($phpPath === '' || !is_file($phpPath) || !is_file($iniPath) || $scriptPath === '' || strlen($run) > 250 || strpos($phpPath . $iniPath . $scriptPath, '"') !== false) {
            return 'Web Hardening, flood protection: its every-minute task could not be set up (php_exer: ' . $php . ')';
        }
        if ($has && ph::Get('wflood_task') === $run) {
            return '';
        }
        list($rc, $out) = ph_daemon::Run('schtasks /Create /TN "' . self::TASK . '" /SC MINUTE /MO 1 /RU SYSTEM /RL HIGHEST /F /TR "' . $run . '"');
        if ($rc !== 0) {
            return 'Web Hardening, flood protection: its every-minute task could not be set up (' . substr(trim($out), 0, 200) . ')';
        }
        ph::Set('wflood_task', $run);
        return 'Web Hardening, flood protection: it looks at the websites\' logs every minute (task "' . self::TASK . '")';
    }

    // ----- each run -----

    /**
     * Everything on a run: what the page asked, the bans that ran out, floods, the firewall's rules, the state for
     * the page. The daemon and the every-minute task both run it, one at a time.
     *
     * @global db_driver $zdbh The panel's database connection.
     * @param int|null $now
     * @param bool $minute The every-minute task (no changes to the task itself).
     * @return string[] Lines for the log.
     */
    static function DaemonRun($now = null, $minute = false)
    {
        global $zdbh;
        $now = $now === null ? time() : (int) $now;
        $log = array();
        // (one at a time: the daemon and the every-minute task; MySQL's named lock)
        try {
            $q = $zdbh->query("SELECT GET_LOCK('sentora_web_hardening_bans', 50)");
            $lock = $q ? (string) $q->fetchColumn() : '';
        } catch (Exception $e) {
            $lock = '';
        }
        if ($lock === '0') {
            return $log;
        }
        try {
            $flood = ph_bans::Flood();
            if (!$minute) {
                $line = self::Task($flood['on']);
                if ($line !== '') {
                    $log[] = $line;
                }
            }
            $never = array_merge(ph_bans::OwnIgnored(), ph_bans::Never());
            $manual = ph_bans::Manual();
            // 1. what the page asked, in order
            foreach (ph_bans::Asked() as $a) {
                $ip = ph_bans::Ip(isset($a['ip']) ? $a['ip'] : '');
                if ($ip === '') {
                    continue;
                }
                if ((isset($a['do']) ? $a['do'] : '') === 'unban') {
                    unset($manual[$ip]);
                    $fb = self::FloodBans();
                    unset($fb[$ip]);
                    ph::Set('wflood_bans', json_encode($fb));
                    $log[] = 'Web Hardening, bans: unbanned ' . $ip . (!empty($a['by']) ? ' (by ' . $a['by'] . ')' : '');
                    continue;
                }
                $kept = false;
                foreach ($never as $n) {
                    $kept = $kept || ph_bans::InNet($ip, $n);
                }
                if ($kept) {
                    $log[] = 'Web Hardening, bans: ' . $ip . ' is on the never-ban list, not banned';
                    continue;
                }
                $hours = (int) (isset($a['hours']) ? $a['hours'] : 0);
                $manual[$ip] = array('why' => (string) (isset($a['why']) ? $a['why'] : ''), 'by' => (string) (isset($a['by']) ? $a['by'] : ''), 'at' => $now,
                    'until' => $hours > 0 ? $now + $hours * 3600 : 0);
                $log[] = 'Web Hardening, bans: banned ' . $ip . ($hours > 0 ? ' for ' . $hours . ' hour(s)' : ' until unbanned') . (!empty($a['by']) ? ' (by ' . $a['by'] . ')' : '');
            }
            ph::Set('ban_asked', '[]');
            // 2. floods
            $log = array_merge($log, self::Scan($now, $never));
            // 3. bans whose time is up (and any address now on the never-ban list)
            foreach ($manual as $ip => $m) {
                if ((int) $m['until'] > 0 && (int) $m['until'] <= $now) {
                    unset($manual[$ip]);
                    $log[] = 'Web Hardening, bans: ' . $ip . '\'s ban by hand ran out';
                }
            }
            $fb = self::FloodBans();
            foreach ($fb as $ip => $b) {
                $kept = false;
                foreach ($never as $n) {
                    $kept = $kept || ph_bans::InNet((string) $ip, $n);
                }
                if ((int) $b['until'] <= $now || $kept) {
                    unset($fb[$ip]);
                }
            }
            ph::Set('wflood_bans', json_encode($fb));
            ph::Set('ban_manual', json_encode($manual));
            // 4. the firewall: written again when its addresses are not the ones banned now
            $want = array_values(array_unique(array_merge(array_map('strval', array_keys($manual)), array_map('strval', array_keys($fb)))));
            sort($want);
            $wantText = implode(',', $want);
            // (what was written last time is kept; the rules are written again when that changes or they went missing)
            if ($wantText !== ph::Get('wban_rules') || ($want !== array()) !== self::HasRules()) {
                if (self::SetRules($want)) {
                    ph::Set('wban_rules', $wantText);
                } else {
                    ph::Set('wban_rules', '-');
                    $log[] = 'Web Hardening, bans: Windows Firewall did not take every ban';
                }
            }
            // 5. the state for the page
            $jails = array(ph_bans::MANUAL => array(), ph_bans::FLOOD => array());
            foreach ($manual as $ip => $m) {
                $jails[ph_bans::MANUAL][] = array('ip' => (string) $ip, 'since' => (int) $m['at'], 'until' => (int) $m['until']);
            }
            foreach ($fb as $ip => $b) {
                $jails[ph_bans::FLOOD][] = array('ip' => (string) $ip, 'since' => (int) $b['since'], 'until' => (int) $b['until']);
            }
            $fw = self::FirewallOn();
            $state = array('at' => $now, 'running' => $fw, 'problem' => $fw ? '' : 'Windows Firewall is off for a network profile, so the bans do nothing there (Windows Security > Firewall & network protection).',
                'version' => 'Windows Firewall', 'jails' => $jails, 'flood_logs' => count(ph_bans::AccessLogs()),
                'reqtimeout' => $minute ? ph_bans::State()['reqtimeout'] : strpos(ph_modsec::Modules(), 'reqtimeout_module') !== false);
            ph::Set('ban_state', json_encode($state));
        } finally {
            if ($lock === '1') {
                $zdbh->query("SELECT RELEASE_LOCK('sentora_web_hardening_bans')");
            }
        }
        return $log;
    }

    /**
     * The remove step: the ban rules and the every-minute task go.
     *
     * @return string[]
     */
    static function AllOff()
    {
        $log = array();
        if (self::HasRules()) {
            ph_daemon::Run('netsh advfirewall firewall delete rule name="' . self::RULE . '"');
            $log[] = 'Web Hardening: its Windows Firewall bans are gone';
        }
        ph::Set('wban_rules', '');
        $line = self::Task(false);
        if ($line !== '') {
            $log[] = $line;
        }
        return $log;
    }
}
