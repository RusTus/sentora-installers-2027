<?php

/**
 * Log Forwarder on Windows (218): Windows has no rsyslog, so the module follows the log files itself.
 *
 * - The daemon (SYSTEM, every run) writes what to follow and where to send it into plan.json in the module's state
 *   folder (Plan()), and keeps the scheduled task "Sentora Log Forwarder" (SYSTEM, every minute) while there is
 *   something to send (Task()).
 * - The task runs code/winship.php: for about 55 seconds it reads the new lines of each file every second, writes each
 *   line, as it will be sent, into a queue file per destination (spool\<id>.q; the Elk node's: spool\elk.q) and sends
 *   the queues over TLS. While a receiver is away the lines wait in its queue (100 MB for a client, 1 GB for an
 *   administrator, as rsyslog's queues on Linux) and follow when it answers; a line is sent at least once.
 * - The same lines as on Linux: RFC 5424 syslog with Sentora's structured data, octet-counted or one per line, checked
 *   against the destination's own CA or the CA bundle PHP uses (openssl.cafile); the Elk node gets JSON lines with the
 *   panel's certificate, its authority pinned.
 * - The folders with the queues and the panel's key are Administrators' and SYSTEM's only; Apache's account may read
 *   the state folder (the page shows it), never the queues or the key.
 *
 * @package Sentora
 * @license GPL-3.0 https://www.gnu.org/licenses/gpl-3.0.html
 *
 * Written by RusTus, 2026-12-05
 */
class lf_win
{
    const TASK = 'Sentora Log Forwarder';
    /** The module's state folder (the page reads status.json there) and its closed folders. */
    const DIR = '/var/lib/sentora/logforward';
    const SPOOL = '/var/lib/sentora/logforward/spool';
    const CA_DIR = '/var/lib/sentora/logforward/ca';
    /** The panel's certificate and key for the Elk node, and the node's pinned authority. */
    const KEYS = '/var/lib/sentora/elk-keys';
    /** The queue's size: a client's destination, an administrator's (and the Elk node's). */
    const MAX_CLIENT = 104857600;
    const MAX_ADMIN = 1073741824;
    /** Wait this long after a failed connection before trying again (seconds). */
    const RETRY = 30;

    /**
     * Is this a Windows panel?
     *
     * @return bool
     */
    static function Win()
    {
        return class_exists('sys_versions') && method_exists('sys_versions', 'IsWindows') && sys_versions::IsWindows();
    }

    /**
     * Do we run as root (Linux) or as the daemon or one of root's jobs (Windows: SYSTEM, from the command line)?
     *
     * @return bool
     */
    static function Root()
    {
        if (self::Win()) {
            return PHP_SAPI === 'cli';
        }
        return function_exists('posix_geteuid') && posix_geteuid() === 0;
    }

    /**
     * A path as Windows' own programs take it.
     *
     * @param string $p
     * @return string
     */
    static function WinPath($p)
    {
        return str_replace('/', '\\', (string) $p);
    }

    /**
     * Make a folder that only Administrators and SYSTEM may use (and, when asked, Apache's account may read).
     *
     * @param string $dir
     * @param bool $apacheReads
     * @return void
     */
    static function Lock($dir, $apacheReads = false)
    {
        if (!is_dir($dir)) {
            @mkdir($dir, 0750, true);
        }
        $cmd = 'icacls.exe "' . self::WinPath($dir) . '" /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F';
        $svc = preg_replace('/[^A-Za-z0-9_.-]/', '', (string) ctrl_options::GetSystemOption('apache_sn'));
        if ($apacheReads && $svc !== '') {
            $cmd .= ' "NT SERVICE\\' . $svc . ':(OI)(CI)RX"';
        }
        exec($cmd . ' 2>&1', $o, $rc);
    }

    /**
     * Root: the module's folders, made and closed (every daemon run: a folder someone opened is closed again).
     *
     * @return void
     */
    static function Setup()
    {
        self::Lock(self::DIR, true);
        self::Lock(self::SPOOL);
        self::Lock(self::CA_DIR);
        self::Lock(self::KEYS);
        if (!is_dir(elk::STATE_DIR)) {
            @mkdir(elk::STATE_DIR, 0750, true);
        }
        self::Lock(elk::STATE_DIR, true);
    }

    /**
     * Write a file whole: a temporary file beside it, then renamed over it.
     *
     * @param string $file
     * @param string $data
     * @return bool
     */
    static function Put($file, $data)
    {
        $tmp = $file . '.new';
        if (@file_put_contents($tmp, $data) === false) {
            return false;
        }
        @unlink($file);
        return @rename($tmp, $file);
    }

    /**
     * The panel's certificate for the Elk node (EC P-256, client authentication only), made with PHP's own OpenSSL.
     *
     * @param string $key
     * @param string $crt
     * @return string '' or what went wrong.
     */
    static function MakeCert($key, $crt)
    {
        $host = preg_replace('/[^A-Za-z0-9.-]/', '', (string) ctrl_options::GetSystemOption('sentora_domain'));
        $cnf = self::KEYS . '/openssl.cnf';
        // (default_bits: PHP checks it even for an EC key when a settings file is given; Windows' PHP needs one)
        @file_put_contents($cnf, "[req]\ndefault_bits = 2048\ndistinguished_name = dn\n[dn]\n[ext]\nbasicConstraints = critical,CA:FALSE\n"
            . "keyUsage = critical,digitalSignature\nextendedKeyUsage = clientAuth\n");
        $cfg = array('config' => $cnf, 'digest_alg' => 'sha256', 'x509_extensions' => 'ext');
        $pk = @openssl_pkey_new(array('config' => $cnf, 'private_key_type' => OPENSSL_KEYTYPE_EC, 'curve_name' => 'prime256v1'));
        if ($pk === false) {
            @unlink($cnf);
            return 'no key (' . openssl_error_string() . ')';
        }
        $csr = @openssl_csr_new(array('commonName' => 'sentora-panel', 'organizationName' => $host !== '' ? $host : 'Sentora panel'), $pk, $cfg);
        $x = $csr === false ? false : @openssl_csr_sign($csr, null, $pk, 7300, $cfg, random_int(1, PHP_INT_MAX));
        $ok = $x !== false && openssl_x509_export($x, $pem) && openssl_pkey_export($pk, $kpem, null, array('config' => $cnf));
        @unlink($cnf);
        if (!$ok) {
            return 'no certificate (' . openssl_error_string() . ')';
        }
        return self::Put($key, $kpem) && self::Put($crt, $pem) ? '' : 'could not write them';
    }

    // ---------------------------------------------------------------------------------------------
    // The daemon's side
    // ---------------------------------------------------------------------------------------------

    /**
     * Root: what the task follows and where it sends it, from the destinations and the Elk node's plan.
     *
     * @param array $files path => array(src, dests) (log_forwarder::Apply).
     * @param array $active id => array(d, target, ca, admin).
     * @param array|null $elk elk::Plan().
     * @return bool Whether there is anything to send.
     */
    static function Plan(array $files, array $active, $elk)
    {
        $host = preg_replace('/[^A-Za-z0-9.-]/', '', (string) gethostname());
        $plan = array('host' => $host !== '' ? $host : 'sentora', 'panel' => preg_replace('/[^A-Za-z0-9.-]/', '', (string) ctrl_options::GetSystemOption('sentora_domain')),
            'dests' => array(), 'files' => array(), 'elk' => null);
        foreach ($active as $id => $x) {
            $plan['dests'][(string) (int) $id] = array('host' => $x['d']['host'], 'target' => $x['target'], 'port' => (int) $x['d']['port'],
                'framing' => $x['d']['framing'], 'ca' => $x['ca'], 'max' => $x['admin'] ? self::MAX_ADMIN : self::MAX_CLIENT);
        }
        $elkFiles = $elk ? $elk['files'] : array();
        if ($elk) {
            $plan['elk'] = array('addr' => $elk['addr'], 'port' => elk::PORT, 'name' => elk::NODE_NAME,
                'cert' => elk::Dir() . '/panel.crt', 'key' => elk::Dir() . '/panel.key', 'ca' => elk::Dir() . '/node-ca.crt', 'max' => self::MAX_ADMIN);
        }
        $all = array_unique(array_merge($active ? array_keys($files) : array(), array_keys($elkFiles)));
        sort($all);
        foreach ($all as $path) {
            $f = array('path' => $path, 'dests' => array(), 'elk' => null);
            if ($active && isset($files[$path])) {
                $s = $files[$path]['src'];
                $f['type'] = $s['type'];
                $f['account'] = $s['account'];
                $f['domain'] = $s['domain'];
                $f['sev'] = in_array($s['type'], array('error', 'panel-error'), true) ? 3 : 6;
                foreach (array_unique($files[$path]['dests']) as $id) {
                    if (isset($active[$id])) {
                        $f['dests'][] = (string) (int) $id;
                    }
                }
            }
            if (isset($elkFiles[$path])) {
                $f['elk'] = array_values($elkFiles[$path]);
            }
            if ($f['dests'] || $f['elk']) {
                $plan['files'][] = $f;
            }
        }
        $json = json_encode($plan, JSON_UNESCAPED_SLASHES | JSON_PRETTY_PRINT);
        if (@file_get_contents(self::SPOOL . '/plan.json') !== $json) {
            self::Put(self::SPOOL . '/plan.json', $json);
        }
        // queues of destinations that are gone
        foreach ((array) glob(self::SPOOL . '/*.q') as $q) {
            $n = basename($q, '.q');
            if ($n !== 'elk' && !isset($plan['dests'][$n]) || $n === 'elk' && !$plan['elk']) {
                @unlink($q);
                @unlink(self::SPOOL . '/' . $n . '.pos');
            }
        }
        return (bool) $plan['files'];
    }

    /**
     * Root: the scheduled task that follows the files every minute: there while there is something to send.
     *
     * @param bool $on
     * @return string A line for the log ('' when nothing changed).
     */
    static function Task($on)
    {
        exec('schtasks /Query /TN "' . self::TASK . '" 2>&1', $o, $rc);
        $has = $rc === 0;
        $mark = self::SPOOL . '/task.txt';
        if (!$on) {
            if ($has) {
                exec('schtasks /Delete /TN "' . self::TASK . '" /F 2>&1');
                @unlink($mark);
                return 'its every-minute task is gone (nothing to send)';
            }
            return '';
        }
        $phpPath = (string) ctrl_options::GetSystemOption('php_exer');
        $iniPath = dirname($phpPath) . '/php.ini';
        $scriptPath = (string) realpath(dirname(__FILE__) . '/winship.php');
        $win = function ($p) { return '\\"' . str_replace('/', '\\', $p) . '\\"'; };
        $run = $win($phpPath) . ' -c ' . $win($iniPath) . ' -q ' . $win($scriptPath);
        if ($phpPath === '' || !is_file($phpPath) || !is_file($iniPath) || $scriptPath === '' || strlen($run) > 250 || strpos($phpPath . $iniPath . $scriptPath, '"') !== false) {
            return 'its every-minute task could not be set up (php_exer: ' . self::WinPath($phpPath) . ')';
        }
        if ($has && @file_get_contents($mark) === $run) {
            return '';
        }
        $o = array();
        exec('schtasks /Create /TN "' . self::TASK . '" /SC MINUTE /MO 1 /RU SYSTEM /RL HIGHEST /F /TR "' . $run . '" 2>&1', $o, $rc);
        if ($rc !== 0) {
            return 'its every-minute task could not be set up (' . substr(trim(implode(' ', $o)), 0, 200) . ')';
        }
        @file_put_contents($mark, $run);
        // (the first minute need not wait)
        exec('schtasks /Run /TN "' . self::TASK . '" 2>&1');
        return 'the logs are followed every minute (task "' . self::TASK . '")';
    }

    /**
     * Bytes waiting in a queue ('elk' or a destination's ID).
     *
     * @param string|int $id
     * @return int
     */
    static function Queued($id)
    {
        $q = self::SPOOL . '/' . $id . '.q';
        clearstatcache(true, $q);
        $size = is_file($q) ? (int) filesize($q) : 0;
        $pos = (int) @file_get_contents(self::SPOOL . '/' . $id . '.pos');
        return max(0, $size - $pos);
    }

    /**
     * What the task last said about each queue (for the page): id => array(time, ok, text).
     *
     * @return array
     */
    static function Sent()
    {
        $j = json_decode((string) @file_get_contents(self::SPOOL . '/sent.json'), true);
        return is_array($j) ? $j : array();
    }

    /**
     * Root, when the module is removed or switched off: the task, the queues and the plan go.
     *
     * @return void
     */
    static function Remove()
    {
        self::Task(false);
        foreach (array_merge((array) glob(self::SPOOL . '/*'), (array) glob(self::CA_DIR . '/*')) as $f) {
            if (is_file($f)) {
                @unlink($f);
            }
        }
    }

    // ---------------------------------------------------------------------------------------------
    // The task (code/winship.php)
    // ---------------------------------------------------------------------------------------------

    /**
     * Follow the files and send the queues for a while (the every-minute task).
     *
     * @param int $seconds
     * @return string What it did.
     */
    static function Ship($seconds = 55)
    {
        $lock = @fopen(self::SPOOL . '/ship.lock', 'c');
        if ($lock === false || !flock($lock, LOCK_EX | LOCK_NB)) {
            return 'already running';
        }
        $plan = json_decode((string) @file_get_contents(self::SPOOL . '/plan.json'), true);
        if (!is_array($plan) || empty($plan['files'])) {
            return 'nothing to send';
        }
        $state = json_decode((string) @file_get_contents(self::SPOOL . '/state.json'), true);
        $state = is_array($state) ? $state : array();
        $state += array('files' => array(), 'globs' => array());
        $conns = array();
        $sent = self::Sent();
        $lines = 0;
        $bytes = 0;
        $end = time() + max(5, (int) $seconds);
        do {
            $n = self::Follow($plan, $state);
            $lines += $n;
            if ($n > 0) {
                self::Put(self::SPOOL . '/state.json', json_encode($state, JSON_UNESCAPED_SLASHES));
            }
            foreach ($plan['dests'] as $id => $d) {
                $bytes += self::Flush((string) $id, $d, false, $conns, $sent);
            }
            if (!empty($plan['elk'])) {
                $bytes += self::Flush('elk', $plan['elk'], true, $conns, $sent);
            }
            if (time() < $end) {
                sleep(1);
            }
        } while (time() < $end);
        foreach ($conns as $c) {
            if (is_resource($c)) {
                @fclose($c);
            }
        }
        self::Put(self::SPOOL . '/state.json', json_encode($state, JSON_UNESCAPED_SLASHES));
        self::Put(self::SPOOL . '/sent.json', json_encode($sent, JSON_UNESCAPED_SLASHES));
        flock($lock, LOCK_UN);
        fclose($lock);
        return $lines . ' new line(s) read, ' . $bytes . ' byte(s) sent';
    }

    /**
     * The files a planned path stands for: itself, or (a path with *) the matching files changed in the last two days
     * (Stalwart starts a new log every day).
     *
     * @param string $path
     * @return string[]
     */
    static function Expand($path)
    {
        if (strpos($path, '*') === false) {
            return is_file($path) ? array($path) : array();
        }
        $out = array();
        foreach ((array) glob($path) as $f) {
            if (is_file($f) && (int) @filemtime($f) > time() - 2 * 86400) {
                $out[] = $f;
            }
        }
        sort($out);
        return $out;
    }

    /**
     * Read the new whole lines of every planned file and put each, as it will be sent, into the queues that want it.
     *
     * @param array $plan
     * @param array $state files: path => array(created, position); globs: pattern => true once followed.
     * @return int Lines read.
     */
    static function Follow(array $plan, array &$state)
    {
        $count = 0;
        $seenFiles = array();
        foreach ($plan['files'] as $f) {
            $isGlob = strpos($f['path'], '*') !== false;
            $globNew = $isGlob && empty($state['globs'][$f['path']]);
            foreach (self::Expand($f['path']) as $path) {
                $seenFiles[$path] = true;
                clearstatcache(true, $path);
                $st = @stat($path);
                if ($st === false) {
                    continue;
                }
                $size = (int) $st['size'];
                // (which file this is: Windows' ctime is when the file was made; elsewhere the inode)
                $born = self::Win() ? (int) $st['ctime'] : (int) $st['ino'];
                $prev = isset($state['files'][$path]) ? $state['files'][$path] : null;
                if ($prev === null) {
                    // first seen: from its end (as rsyslog's freshStartTail); a file that appeared after its pattern was
                    // already followed (a new day's mail log) from its start
                    $from = ($isGlob && !$globNew) ? 0 : $size;
                } elseif ((int) $prev[0] !== $born || (int) $prev[1] > $size) {
                    $from = 0;  // (a new file under the same name, or emptied)
                } else {
                    $from = (int) $prev[1];
                }
                $state['files'][$path] = array($born, $from);
                if ($size <= $from) {
                    continue;
                }
                $fh = @fopen($path, 'rb');
                if ($fh === false) {
                    continue;
                }
                fseek($fh, $from);
                $chunk = (string) fread($fh, min(4194304, $size - $from));
                fclose($fh);
                $cut = strrpos($chunk, "\n");
                if ($cut === false) {
                    // (a line not finished yet waits; one longer than the chunk is sent in pieces)
                    if (strlen($chunk) < 4194304) {
                        continue;
                    }
                    $cut = strlen($chunk) - 1;
                }
                $chunk = substr($chunk, 0, $cut + 1);
                $state['files'][$path][1] = $from + strlen($chunk);
                $out = array();
                foreach (preg_split('/\r?\n/', rtrim($chunk, "\r\n")) as $line) {
                    if ($line === '') {
                        continue;
                    }
                    $count++;
                    foreach ($f['dests'] as $id) {
                        if (isset($plan['dests'][$id])) {
                            $out[$id] = (isset($out[$id]) ? $out[$id] : '') . self::Syslog($plan, $f, $plan['dests'][$id]['framing'], $line);
                        }
                    }
                    if (!empty($f['elk']) && !empty($plan['elk'])) {
                        $out['elk'] = (isset($out['elk']) ? $out['elk'] : '') . self::Json($plan, $f['elk'], $line);
                    }
                }
                foreach ($out as $id => $data) {
                    self::Queue((string) $id, $data, $id === 'elk' ? (int) $plan['elk']['max'] : (int) $plan['dests'][$id]['max']);
                }
            }
            if ($isGlob) {
                $state['globs'][$f['path']] = true;
            }
        }
        foreach (array_keys($state['files']) as $p) {
            if (!isset($seenFiles[$p])) {
                unset($state['files'][$p]);
            }
        }
        foreach (array_keys($state['globs']) as $g) {
            $still = false;
            foreach ($plan['files'] as $f) {
                $still = $still || $f['path'] === $g;
            }
            if (!$still) {
                unset($state['globs'][$g]);
            }
        }
        return $count;
    }

    /**
     * One line as syslog (RFC 5424, as Log Forwarder's rsyslog template on Linux).
     *
     * @param array $plan
     * @param array $f The planned file.
     * @param string $framing 'octet' or 'line'.
     * @param string $line
     * @return string
     */
    static function Syslog(array $plan, array $f, $framing, $line)
    {
        $sd = function ($v) { return str_replace(array('\\', '"', ']'), array('\\\\', '\\"', '\\]'), (string) $v); };
        $msg = '<' . (22 * 8 + (int) $f['sev']) . '>1 ' . (new DateTime())->format('Y-m-d\TH:i:s.uP') . ' ' . $plan['host'] . ' sentora - ' . $f['type']
            . ' [' . log_forwarder::SDID . ' account="' . $sd($f['account']) . '" domain="' . $sd($f['domain']) . '" log="' . $sd($f['type']) . '"] '
            . str_replace("\n", ' ', $line);
        return $framing === 'line' ? $msg . "\n" : strlen($msg) . ' ' . $msg;
    }

    /**
     * One line for the Elk node (JSON, as its rsyslog template on Linux).
     *
     * @param array $plan
     * @param array $e array(kind, account, domain).
     * @param string $line
     * @return string
     */
    static function Json(array $plan, array $e, $line)
    {
        $j = json_encode(array('@timestamp' => (new DateTime())->format('Y-m-d\TH:i:s.vP'), 'sentora_host' => $plan['panel'], 'sentora_log' => (string) $e[0],
            'sentora_account' => (string) $e[1], 'sentora_domain' => (string) $e[2], 'message' => $line), JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE);
        return $j === false ? '' : $j . "\n";
    }

    /**
     * Add to a queue (up to its size: beyond it new lines are left out, as rsyslog does with a full queue).
     *
     * @param string $id
     * @param string $data
     * @param int $max
     * @return void
     */
    static function Queue($id, $data, $max)
    {
        if ($data === '' || self::Queued($id) + strlen($data) > $max) {
            return;
        }
        @file_put_contents(self::SPOOL . '/' . $id . '.q', $data, FILE_APPEND | LOCK_EX);
    }

    /**
     * Send what waits in a queue; an emptied queue starts again from nothing.
     *
     * @param string $id
     * @param array $d The destination (or the Elk node).
     * @param bool $elk
     * @param array $conns Open connections.
     * @param array $sent The state for the page.
     * @return int Bytes sent.
     */
    static function Flush($id, array $d, $elk, array &$conns, array &$sent)
    {
        $q = self::SPOOL . '/' . $id . '.q';
        $pf = self::SPOOL . '/' . $id . '.pos';
        if (self::Queued($id) === 0) {
            if (is_file($q) && filesize($q) > 0) {
                @file_put_contents($q, '', LOCK_EX);
                @file_put_contents($pf, '0');
            }
            return 0;
        }
        $s = isset($conns[$id]) ? $conns[$id] : null;
        if (!is_resource($s)) {
            $last = isset($sent[$id]) ? $sent[$id] : array();
            if (empty($last['ok']) && isset($last['tried']) && time() - (int) $last['tried'] < self::RETRY) {
                return 0;
            }
            list($s, $why) = self::Connect($d, $elk);
            $sent[$id] = array('tried' => time(), 'ok' => $s !== false, 'text' => $why, 'time' => isset($last['time']) ? (int) $last['time'] : 0);
            if ($s === false) {
                return 0;
            }
            $conns[$id] = $s;
        }
        $pos = (int) @file_get_contents($pf);
        $fh = @fopen($q, 'rb');
        if ($fh === false) {
            return 0;
        }
        $done = 0;
        fseek($fh, $pos);
        while (!feof($fh) && $done < 8388608) {
            $buf = (string) fread($fh, 65536);
            if ($buf === '') {
                break;
            }
            $w = 0;
            while ($w < strlen($buf)) {
                $n = @fwrite($s, substr($buf, $w));
                if ($n === false || $n === 0) {
                    fclose($fh);
                    @fclose($s);
                    unset($conns[$id]);
                    $pos += $w;
                    @file_put_contents($pf, (string) $pos);
                    $sent[$id] = array('tried' => time(), 'ok' => false, 'text' => 'The connection was closed while sending; the rest follows.', 'time' => isset($sent[$id]['time']) ? (int) $sent[$id]['time'] : 0);
                    return $done + $w;
                }
                $w += $n;
            }
            $pos += $w;
            $done += $w;
        }
        fclose($fh);
        @file_put_contents($pf, (string) $pos);
        $sent[$id] = array('tried' => time(), 'ok' => true, 'text' => '', 'time' => time());
        return $done;
    }

    /**
     * A TLS connection to a destination (its name checked against its certificate) or to the Elk node (the panel's
     * certificate shown, the node's authority pinned).
     *
     * @param array $d
     * @param bool $elk
     * @return array{0: resource|false, 1: string}
     */
    static function Connect(array $d, $elk)
    {
        if ($elk) {
            $ssl = array('local_cert' => $d['cert'], 'local_pk' => $d['key'], 'cafile' => $d['ca'], 'peer_name' => $d['name']);
            $target = $d['addr'];
        } else {
            $ssl = array('peer_name' => $d['host']);
            if ($d['ca'] !== '') {
                $ssl['cafile'] = $d['ca'];
            }
            $target = $d['target'];
        }
        $ssl += array('verify_peer' => true, 'verify_peer_name' => true, 'allow_self_signed' => false, 'SNI_enabled' => true,
            'crypto_method' => STREAM_CRYPTO_METHOD_TLSv1_2_CLIENT | (defined('STREAM_CRYPTO_METHOD_TLSv1_3_CLIENT') ? STREAM_CRYPTO_METHOD_TLSv1_3_CLIENT : 0));
        $err = '';
        set_error_handler(function ($no, $str) use (&$err) { $err = $err === '' ? $str : $err; return true; });
        $host = filter_var($target, FILTER_VALIDATE_IP, FILTER_FLAG_IPV6) !== false ? '[' . $target . ']' : $target;
        $s = stream_socket_client('tls://' . $host . ':' . (int) $d['port'], $no, $str, 10, STREAM_CLIENT_CONNECT, stream_context_create(array('ssl' => $ssl)));
        restore_error_handler();
        if ($s === false) {
            $why = $str !== '' ? $str : $err;
            return array(false, 'No connection to ' . $target . ':' . (int) $d['port'] . ' (' . trim(preg_replace('/^stream_socket_client\(\): /', '', $why)) . '); the lines wait here.');
        }
        stream_set_timeout($s, 20);
        return array($s, '');
    }
}
