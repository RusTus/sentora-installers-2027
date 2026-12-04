<?php

/**
 * Apps on a Windows panel: everything that touches an account's files runs as the account's own PHP
 * (NT SERVICE\SentoraPHP-NAME), reached the way Apache reaches it: a FastCGI request to its php-cgi
 * with its key (both in the account's part of Apache's settings, configs/apache/php-accounts/NAME.conf,
 * which Apache's account reads anyway).
 *
 * The daemon (SYSTEM) keeps Apps' two scripts in the account's folder, in .apps, a folder only
 * Administrators and SYSTEM change and the account's PHP and Apache read: helper.php (the same
 * checks as on Linux) and worker.php. An install or a removal is a FastCGI request to worker.php,
 * which starts itself again as a background PHP process (as the account, since the account's PHP
 * starts it), its settings and passwords on its input, never on a command line; it writes what it
 * does and its exit code in the account's tmp folder, where the daemon reads them.
 *
 * WordPress and OpenCart are offered on Windows; Snipe-IT and Git deploy are not (they need git,
 * ssh and Composer as the account).
 *
 * @package Sentora
 * @license GPL-3.0 https://www.gnu.org/licenses/gpl-3.0.html
 *
 * Written by RusTus, 2026-12-04
 */
class apps_win
{
    /** The folder in the account's own that holds Apps' scripts. */
    const DIR = '.apps';

    /** The apps a Windows panel offers. */
    const APPS = array('wordpress', 'opencart');

    /**
     * Is this a Windows panel?
     *
     * @return bool
     */
    static function On()
    {
        return class_exists('sys_versions') && method_exists('sys_versions', 'IsWindows') && sys_versions::IsWindows();
    }

    /**
     * The account's name for its own PHP (the panel's user name, as phpaccount.ps1 takes it).
     *
     * @param int $uid
     * @return string '' when it can have none.
     */
    static function Name($uid)
    {
        $u = ctrl_users::GetUserDetail((int) $uid);
        $n = strtolower(trim((string) $u['username']));
        return preg_match('/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/', $n) ? $n : '';
    }

    /**
     * The server's own folder (C:/zpanel), above the panel's.
     *
     * @return string
     */
    static function Root()
    {
        return dirname(rtrim(str_replace('\\', '/', (string) ctrl_options::GetSystemOption('sentora_root')), '/'));
    }

    /**
     * How Apache reaches the account's own PHP: its php-cgi ports and its key.
     *
     * @param string $name
     * @return array{ports:int[], key:string}|null
     */
    static function AccountPhp($name)
    {
        if ($name === '') {
            return null;
        }
        $conf = @file_get_contents(self::Root() . '/configs/apache/php-accounts/' . $name . '.conf');
        if (!is_string($conf) || !preg_match('#<Proxy "balancer://php-' . preg_quote($name, '#') . '">(.*?)</Proxy>#s', $conf, $b)
            || !preg_match('#ProxyFCGISetEnvIf "true" SENTORA_KEY "([0-9a-f]{64})"#', $conf, $k)
            || !preg_match_all('#fcgi://127\.0\.0\.1:(\d{4,5})#', $b[1], $p)) {
            return null;
        }
        return array('ports' => array_map('intval', $p[1]), 'key' => $k[1]);
    }

    /**
     * The account's folder, with / between the folders (realpath), or false.
     *
     * @param int $uid
     * @return string|false
     */
    static function Home($uid)
    {
        $home = realpath(apps::Home($uid));
        if ($home === false || is_link($home)) {
            return false;
        }
        $home = rtrim(str_replace('\\', '/', $home), '/');
        return preg_match('#^[A-Za-z]:/[A-Za-z0-9_./-]+$#', $home) ? $home : false;
    }

    /**
     * A file's real path, with / between the folders ('' when it is not there).
     *
     * @param string $p
     * @return string
     */
    static function Real($p)
    {
        $r = realpath($p);
        return $r === false ? '' : rtrim(str_replace('\\', '/', $r), '/');
    }

    /**
     * Ask one of Apps' scripts in the account's .apps folder, as the account's own PHP.
     *
     * @param int $uid
     * @param string $script helper.php or worker.php.
     * @param array $req The request (JSON in the body).
     * @param int $timeout Seconds.
     * @return array The answer ('error' => text on failure).
     */
    static function Call($uid, $script, array $req, $timeout = 35)
    {
        $home = self::Home($uid);
        if ($home === false) {
            return array('error' => 'Your hosting folder does not exist yet.');
        }
        $php = self::AccountPhp(self::Name($uid));
        $file = $home . '/' . self::DIR . '/' . $script;
        if ($php === null || !is_file($file) || @sha1_file($file) !== @sha1_file(dirname(__FILE__) . '/' . ($script === 'worker.php' ? 'winworker.php' : $script))) {
            return array('error' => 'Apps is being made ready for your account: try again in a few minutes.');
        }
        $body = json_encode($req);
        $params = array('GATEWAY_INTERFACE' => 'CGI/1.1', 'SERVER_PROTOCOL' => 'HTTP/1.1', 'REQUEST_METHOD' => 'POST',
            'SCRIPT_FILENAME' => $file, 'SCRIPT_NAME' => '/' . self::DIR . '/' . $script, 'REQUEST_URI' => '/' . self::DIR . '/' . $script,
            'DOCUMENT_ROOT' => $home, 'REDIRECT_STATUS' => '200', 'CONTENT_TYPE' => 'application/json', 'CONTENT_LENGTH' => (string) strlen($body),
            'SERVER_NAME' => 'apps', 'REMOTE_ADDR' => '127.0.0.1', 'SENTORA_KEY' => $php['key']);
        $ports = $php['ports'];
        shuffle($ports);
        foreach ($ports as $port) {
            $s = @stream_socket_client('tcp://127.0.0.1:' . $port, $errno, $errstr, 3);
            if ($s === false) {
                continue;
            }
            $out = self::FastCgi($s, $params, $body, $timeout);
            fclose($s);
            if ($out === null) {
                return array('error' => 'The Apps worker gave no answer.');
            }
            if (preg_match('#^Status:\s*403#mi', $out[0])) {
                return array('error' => 'Your account\'s PHP refused the Apps worker.');
            }
            $a = json_decode($out[1], true);
            return is_array($a) ? $a : array('error' => 'The Apps worker gave no answer.');
        }
        return array('error' => 'Your account\'s PHP is not running.');
    }

    /**
     * One FastCGI request (responder role) on an open connection.
     *
     * @param resource $s
     * @param array $params
     * @param string $body
     * @param int $timeout
     * @return array{0:string, 1:string}|null The headers and the body.
     */
    static function FastCgi($s, array $params, $body, $timeout)
    {
        $rec = function ($type, $content) {
            return pack('CCnnCx', 1, $type, 1, strlen($content), 0) . $content;
        };
        $len = function ($n) {
            return $n < 128 ? chr($n) : pack('N', $n | 0x80000000);
        };
        $p = '';
        foreach ($params as $k => $v) {
            $p .= $len(strlen($k)) . $len(strlen($v)) . $k . $v;
        }
        $req = $rec(1, pack('nCx5', 1, 0));
        foreach (str_split($p, 65535) as $part) {
            $req .= $rec(4, $part);
        }
        $req .= $rec(4, '');
        foreach ($body === '' ? array() : str_split($body, 65535) as $part) {
            $req .= $rec(5, $part);
        }
        $req .= $rec(5, '');
        stream_set_timeout($s, $timeout);
        if (@fwrite($s, $req) !== strlen($req)) {
            return null;
        }
        $out = '';
        $until = time() + $timeout;
        while (time() <= $until) {
            $h = self::ReadAll($s, 8);
            if ($h === null) {
                return null;
            }
            $r = unpack('Cversion/Ctype/nid/nlen/Cpad', $h);
            $c = $r['len'] + $r['pad'] > 0 ? self::ReadAll($s, $r['len'] + $r['pad']) : '';
            if ($c === null) {
                return null;
            }
            if ($r['type'] === 6) {
                $out .= substr($c, 0, $r['len']);
                if (strlen($out) > 4194304) {
                    return null;
                }
            } elseif ($r['type'] === 3) {
                $cut = strpos($out, "\r\n\r\n");
                return $cut === false ? array('', $out) : array(substr($out, 0, $cut), substr($out, $cut + 4));
            }
        }
        return null;
    }

    /**
     * Read exactly $n bytes.
     *
     * @param resource $s
     * @param int $n
     * @return string|null
     */
    static function ReadAll($s, $n)
    {
        $b = '';
        while (strlen($b) < $n) {
            $c = @fread($s, $n - strlen($b));
            if ($c === false || ($c === '' && (feof($s) || stream_get_meta_data($s)['timed_out']))) {
                return null;
            }
            $b .= $c;
        }
        return $b;
    }

    /**
     * Where a task's output and exit code are: the account's tmp folder (the task runs as the account).
     *
     * @param array $a The x_apps row.
     * @return array{0:string, 1:string}|null The exit code's file and the output's file.
     */
    static function JobFiles(array $a)
    {
        $home = self::Home((int) $a['ap_acc_fk']);
        if ($home === false) {
            return null;
        }
        // (the account can change its tmp folder: never read through a link)
        if (is_link($home . '/tmp') || strtolower(self::Real($home . '/tmp')) !== strtolower($home . '/tmp')) {
            return null;
        }
        $base = $home . '/tmp/apps-task-' . (int) $a['ap_id_pk'];
        return array($base . '.rc', $base . '.out');
    }

    /**
     * Read a file the account's task wrote (a plain file, at most $max bytes from its end).
     *
     * @param string $f
     * @param int $max
     * @return string|false
     */
    static function ReadTaskFile($f, $max = 65536)
    {
        if (!is_file($f) || is_link($f)) {
            return false;
        }
        $size = (int) filesize($f);
        return (string) @file_get_contents($f, false, null, max(0, $size - $max), $max);
    }

    /**
     * Start a task as the account: the worker's FastCGI request, which starts it in the background.
     *
     * @global db_driver $zdbh The panel's database connection.
     * @param array $a The x_apps row.
     * @param array $task What the worker does (kind and its settings, passwords too).
     * @param string|null $loginPath The app's admin address.
     * @return string '' when started, else why not.
     */
    static function Launch(array $a, array $task, $loginPath = null)
    {
        global $zdbh;
        $files = self::JobFiles($a);
        if ($files === null) {
            return 'The hosting folder is missing.';
        }
        $home = self::Home((int) $a['ap_acc_fk']);
        $task += array('id' => (int) $a['ap_id_pk'], 'home' => $home, 'seconds' => apps_jobs::SECONDS);
        $r = self::Call((int) $a['ap_acc_fk'], 'worker.php', array('op' => 'start', 'task' => $task));
        if (empty($r['started'])) {
            return isset($r['error']) ? (string) $r['error'] : 'The task could not be started.';
        }
        $running = apps_jobs::RUNNING[$a['ap_state_vc']] ?? 'installing';
        $zdbh->prepare("UPDATE x_apps SET ap_state_vc = :s, ap_started_in = :t" . ($loginPath !== null ? ", ap_login_vc = :l" : "") . " WHERE ap_id_pk = :id")
            ->execute(array(':s' => $running, ':t' => time(), ':id' => (int) $a['ap_id_pk']) + ($loginPath !== null ? array(':l' => $loginPath) : array()));
        return '';
    }

    /**
     * The daemon (SYSTEM): put helper.php and worker.php in each account's .apps folder, and let the
     * accounts' PHP read the packages and WP-CLI (public downloads) in Apps' own folder, which Apache
     * may not change.
     *
     * An account can change its own folder, so a .apps it made itself (or a link there) is never used:
     * Apps keeps the list of the folders it made (closed, the account can not delete them), a .apps not
     * on it is renamed aside, and a new one is closed (icacls on the folder itself, never through a
     * link) before it is checked and written in.
     *
     * @global db_driver $zdbh The panel's database connection.
     * @return string[] What happened (for the daemon's log).
     */
    static function Sync()
    {
        global $zdbh;
        $log = array();
        $sn = (string) ctrl_options::GetSystemOption('apache_sn');
        if (!preg_match('/^[A-Za-z0-9-]{1,40}$/', $sn)) {
            return array('Apps: Apache\'s service name (apache_sn) is not set: nothing done.');
        }
        $own = apps::DIR;
        if (!is_file($own . '/win-closed')) {
            @mkdir($own . '/packages', 0755, true);
            // (Apps' folder: Administrators and SYSTEM change it; Apache and the accounts' PHP (the group
            // SentoraPHP) read it: the versions, WordPress's and OpenCart's packages and WP-CLI, all public)
            if (self::Real($own) !== '' && self::Icacls(self::Real($own), array('/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F',
                'NT SERVICE\\' . $sn . ':(OI)(CI)RX', 'SentoraPHP:(OI)(CI)RX'))) {
                @file_put_contents($own . '/win-closed', date('c'));
            }
        }
        $madeFile = $own . '/win-made.json';
        $made = is_file($madeFile) ? json_decode((string) file_get_contents($madeFile), true) : array();
        $made = is_array($made) ? $made : array();
        $code = array('helper.php' => (string) file_get_contents(dirname(__FILE__) . '/helper.php'),
            'worker.php' => (string) file_get_contents(dirname(__FILE__) . '/winworker.php'));
        $changed = false;
        foreach ($zdbh->query("SELECT ac_id_pk FROM x_accounts WHERE ac_enabled_in = 1 AND ac_deleted_ts IS NULL")->fetchAll(PDO::FETCH_COLUMN) as $uid) {
            $name = self::Name((int) $uid);
            if ($name === '' || self::AccountPhp($name) === null) {
                continue;
            }
            $home = self::Home((int) $uid);
            if ($home === false) {
                continue;
            }
            $dir = $home . '/' . self::DIR;
            $want = strtolower($dir);
            if (file_exists($dir) || is_link($dir)) {
                $real = realpath($dir);
                $ok = isset($made[$name]) && $made[$name] === $want && !is_link($dir) && is_dir($dir) && $real !== false
                    && strtolower(str_replace('\\', '/', $real)) === $want;
                if (!$ok) {
                    @rename($dir, $dir . '-set-aside-' . date('YmdHis'));
                    unset($made[$name]);
                    $changed = true;
                    $log[] = 'Apps: ' . $name . '\'s ' . self::DIR . ' was not Apps\' own folder: renamed aside';
                    continue;
                }
            } else {
                if (!@mkdir($dir)) {
                    continue;
                }
                self::Icacls($dir, array('/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F',
                    'NT SERVICE\\SentoraPHP-' . $name . ':(OI)(CI)RX', 'NT SERVICE\\' . $sn . ':(OI)(CI)RX'), true);
                $real = realpath($dir);
                if (is_link($dir) || !is_dir($dir) || $real === false || strtolower(str_replace('\\', '/', $real)) !== $want) {
                    @rename($dir, $dir . '-set-aside-' . date('YmdHis'));
                    $log[] = 'Apps: ' . $name . '\'s ' . self::DIR . ' changed while it was made: renamed aside';
                    continue;
                }
                $made[$name] = $want;
                $changed = true;
            }
            foreach ($code as $file => $text) {
                $f = $dir . '/' . $file;
                if (!is_file($f) || is_link($f) || (string) @file_get_contents($f) !== $text) {
                    @unlink($f);
                    if (@file_put_contents($f, $text, LOCK_EX) === strlen($text)) {
                        $log[] = 'Apps: ' . $file . ' is ready for ' . $name;
                    }
                }
            }
        }
        if ($changed) {
            @file_put_contents($madeFile, json_encode($made), LOCK_EX);
        }
        return $log;
    }

    /**
     * icacls on a path (on the path itself, not where a link leads, with $itself).
     *
     * @param string $path
     * @param string[] $args
     * @param bool $itself
     * @return bool
     */
    static function Icacls($path, array $args, $itself = false)
    {
        $cmd = 'icacls ' . escapeshellarg(str_replace('/', '\\', $path));
        foreach ($args as $a) {
            $cmd .= ' ' . escapeshellarg($a);
        }
        exec($cmd . ($itself ? ' /L' : '') . ' 2>&1', $out, $rc);
        return $rc === 0;
    }

    /**
     * Pack a folder's sub-folder as .tar.gz (Windows' own tar.exe).
     *
     * @param string $file
     * @param string $dir
     * @param string $sub
     * @return bool
     */
    static function Tar($file, $dir, $sub)
    {
        $tar = rtrim((string) getenv('SystemRoot'), '\\/') . '\\System32\\tar.exe';
        if (!is_file($tar)) {
            return false;
        }
        exec(escapeshellarg($tar) . ' -czf ' . escapeshellarg(str_replace('/', '\\', $file)) . ' -C ' . escapeshellarg(str_replace('/', '\\', $dir)) . ' ' . escapeshellarg($sub) . ' 2>&1', $o, $rc);
        return $rc === 0 && is_file($file);
    }

    /**
     * Delete a folder and what is in it, never following a link (a link is removed itself).
     *
     * @param string $d
     * @return void
     */
    static function RemoveTree($d)
    {
        if (is_link($d)) {
            @rmdir($d) || @unlink($d);
            return;
        }
        if (!is_dir($d)) {
            @unlink($d);
            return;
        }
        foreach ((array) @scandir($d) as $f) {
            if ($f !== '.' && $f !== '..' && $f !== false) {
                self::RemoveTree($d . '/' . $f);
            }
        }
        @rmdir($d);
    }
}
