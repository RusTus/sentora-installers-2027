<?php

/**
 * Apps' worker on a Windows panel (kept by the daemon in the account's .apps folder as worker.php).
 *
 * Asked by the daemon as the account's own PHP (a FastCGI request with the account's key: see
 * apps_win::Call), it checks the task and starts itself again as a command-line PHP in the
 * background, as the same account, the task (passwords too) on that PHP's input, never on a command
 * line; it answers {"started": true} at once. The background PHP does the task's steps (WordPress
 * with WP-CLI, OpenCart with its own installer, or a removal), writing what it does to
 * tmp\apps-task-ID.out in the account's folder and its exit code to tmp\apps-task-ID.rc, where the
 * daemon reads them. It stays in the account's folder (open_basedir) and Apps' public packages.
 *
 * @package Sentora
 * @license GPL-3.0 https://www.gnu.org/licenses/gpl-3.0.html
 *
 * Written by RusTus, 2026-12-04
 */
if (DIRECTORY_SEPARATOR !== '\\' || basename(__DIR__) !== '.apps'
    || !(PHP_SAPI === 'cli' || (PHP_SAPI === 'cgi-fcgi' && ($_SERVER['REQUEST_METHOD'] ?? '') === 'POST'))) {
    if (PHP_SAPI !== 'cli') {
        http_response_code(404);
    }
    exit(1);
}

/**
 * A path with / between its folders, without the last one.
 *
 * @param string $p
 * @return string
 */
function aw_slash($p)
{
    return rtrim(str_replace('\\', '/', (string) $p), '/');
}

/**
 * Is a path inside the account's folder (and not the folder itself), with no .. in it?
 *
 * @param string $p
 * @param string $home
 * @return bool
 */
function aw_inside($p, $home)
{
    $p = aw_slash($p);
    return $p !== '' && !preg_match('#(^|/)\.\.?(/|$)#', substr($p, 3)) && preg_match('#^[A-Za-z]:/[A-Za-z0-9_./ -]+$#', $p)
        && stripos($p . '/', $home . '/') === 0 && strlen($p) > strlen($home) + 1;
}

/**
 * The task, checked: its kind, the account's folder (this one's), its paths inside it.
 *
 * @param mixed $t
 * @return array|string The task, or why not.
 */
function aw_check($t)
{
    $home = aw_slash(dirname(__DIR__));
    if (!is_array($t) || !isset($t['kind'], $t['id'], $t['home'], $t['seconds']) || !in_array($t['kind'], array('wordpress', 'opencart', 'remove'), true)) {
        return 'No task.';
    }
    if (strtolower(aw_slash($t['home'])) !== strtolower($home) || (int) $t['id'] < 1 || (int) $t['seconds'] < 60 || (int) $t['seconds'] > 3600) {
        return 'Not this account\'s task.';
    }
    $t['home'] = $home;
    foreach (array('target', 'store', 'empty') as $k) {
        if (isset($t[$k]) && !aw_inside($t[$k], $home)) {
            return 'A folder of the task is not in the account\'s folder.';
        }
    }
    foreach (isset($t['delete']) ? (array) $t['delete'] : array() as $d) {
        if (!aw_inside($d, $home)) {
            return 'A folder of the task is not in the account\'s folder.';
        }
    }
    if ($t['kind'] !== 'remove' && !isset($t['target'], $t['package'])) {
        return 'No task.';
    }
    return $t;
}

// ---------------------------------------------------------------------------------------------------
// The FastCGI request (the daemon, as the account's own PHP): start the task in the background
// ---------------------------------------------------------------------------------------------------
if (PHP_SAPI !== 'cli') {
    @ini_set('display_errors', '0');
    header('Content-Type: application/json');
    header('Cache-Control: no-store');
    $req = json_decode((string) file_get_contents('php://input', false, null, 0, 262144), true);
    $t = is_array($req) && ($req['op'] ?? '') === 'start' ? aw_check($req['task'] ?? null) : 'No request.';
    if (!is_array($t)) {
        echo json_encode(array('error' => $t));
        exit;
    }
    $tmp = $t['home'] . '/tmp';
    if (is_link($tmp) || (!is_dir($tmp) && !@mkdir($tmp, 0755)) || !is_dir($tmp)) {
        echo json_encode(array('error' => 'The account\'s tmp folder could not be made.'));
        exit;
    }
    $base = $tmp . '/apps-task-' . (int) $t['id'];
    foreach (array('.rc', '.rc.new', '.out') as $x) {
        if (file_exists($base . $x) || is_link($base . $x)) {
            @unlink($base . $x);
        }
    }
    $php = dirname(PHP_BINARY) . '\\php.exe';
    $ini = (string) php_ini_loaded_file();
    $root = getenv('SystemRoot') ?: 'C:\\Windows';
    $env = array('SystemRoot' => $root, 'SystemDrive' => getenv('SystemDrive') ?: 'C:', 'WINDIR' => $root,
        'PATH' => $root . '\\System32;' . $root . ';' . dirname(PHP_BINARY), 'PATHEXT' => '.COM;.EXE;.BAT;.CMD',
        'TEMP' => str_replace('/', '\\', $tmp), 'TMP' => str_replace('/', '\\', $tmp), 'HOME' => str_replace('/', '\\', $tmp),
        'USERPROFILE' => str_replace('/', '\\', $tmp), 'LANG' => 'C.UTF-8');
    // the background PHP: the account's php.ini without its web guard, in the account's folder and Apps' packages
    // (in quotes on the command line: PHP cuts a -d value such as C:/a/;C:/b/ at its first ;)
    $allow = $t['home'] . '/';
    foreach (array('package', 'wpcli') as $k) {
        if (isset($t[$k])) {
            $allow .= ';' . dirname(aw_slash($t[$k])) . '/';
        }
    }
    // (and MySQL's public key, which PHP reads for a user's first login after MySQL starts; not a secret)
    $key = aw_slash(ini_get('mysqlnd.sha256_server_public_key'));
    if (preg_match('#^[A-Za-z]:/[A-Za-z0-9_./ -]+\.pem$#', $key)) {
        $allow .= ';' . $key;
    }
    $cmd = array_merge(array($php), $ini !== '' ? array('-c', $ini) : array(), array('-d', 'auto_prepend_file=', '-d', 'auto_append_file=',
        '-d', 'open_basedir="' . $allow . '"', '-d', 'max_execution_time=' . (int) $t['seconds'], '-d', 'memory_limit=512M', '-d', 'output_buffering=0',
        '-d', 'display_errors=stderr', '-d', 'log_errors=0', '-d', 'sys_temp_dir=' . $tmp, '-d', 'upload_tmp_dir=' . $tmp, __FILE__));
    $p = @proc_open($cmd, array(0 => array('pipe', 'r'), 1 => array('file', $base . '.out', 'a'), 2 => array('file', $base . '.out', 'a')),
        $pipes, $t['home'], $env, array('bypass_shell' => true, 'create_process_group' => true));
    if (!is_resource($p)) {
        echo json_encode(array('error' => 'The task\'s PHP could not be started.'));
        exit;
    }
    fwrite($pipes[0], json_encode($t));
    fclose($pipes[0]);
    // (not waited for: it runs on by itself and writes its exit code when it is done)
    echo json_encode(array('started' => true));
    exit;
}

// ---------------------------------------------------------------------------------------------------
// The background PHP: the task's steps
// ---------------------------------------------------------------------------------------------------
$AW = aw_check(json_decode((string) stream_get_contents(STDIN, 262144), true));
if (!is_array($AW)) {
    fwrite(STDERR, $AW . "\n");
    exit(1);
}
$AW['out'] = $AW['home'] . '/tmp/apps-task-' . (int) $AW['id'] . '.out';
$AW['rc'] = $AW['home'] . '/tmp/apps-task-' . (int) $AW['id'] . '.rc';
$AW['until'] = time() + (int) $AW['seconds'];
$AW['proc'] = null;
$AW['done'] = null;
register_shutdown_function(function () {
    global $AW;
    if (is_resource($AW['proc'])) {
        @proc_terminate($AW['proc']);
    }
    $code = $AW['done'];
    if ($code === null) {
        $e = error_get_last();
        $code = $e !== null && strpos((string) $e['message'], 'Maximum execution time') !== false ? 124 : 1;
    }
    @file_put_contents($AW['rc'] . '.new', $code . "\n");
    @rename($AW['rc'] . '.new', $AW['rc']);
});

/**
 * Write a line to the task's output.
 *
 * @param string $text
 * @return void
 */
function aw_say($text)
{
    global $AW;
    @file_put_contents($AW['out'], $text . "\n", FILE_APPEND);
}

/**
 * Stop: the task's exit code.
 *
 * @param int $code
 * @param string $why
 * @return void
 */
function aw_end($code, $why = '')
{
    global $AW;
    if ($why !== '') {
        aw_say($why);
    }
    $AW['done'] = (int) $code;
    exit((int) $code);
}

/**
 * The environment of the task's commands (as the background PHP's own, plus WP-CLI's cache).
 *
 * @param array $more
 * @return array
 */
function aw_env(array $more = array())
{
    global $AW;
    $env = array();
    foreach (array('SystemRoot', 'SystemDrive', 'WINDIR', 'PATH', 'PATHEXT', 'TEMP', 'TMP', 'HOME', 'USERPROFILE', 'LANG') as $k) {
        if (getenv($k) !== false) {
            $env[$k] = getenv($k);
        }
    }
    $env['WP_CLI_CACHE_DIR'] = str_replace('/', '\\', $AW['home'] . '/tmp/.wp-cli-cache');
    return $more + $env;
}

/**
 * Run a command (no shell), its output added to the task's, its input given; stopped at the task's time.
 *
 * @param array $cmd
 * @param string|null $input
 * @param array $env More environment.
 * @param bool $quiet Its standard output not kept (its errors are).
 * @return int Its exit code.
 */
function aw_run(array $cmd, $input = null, array $env = array(), $quiet = false)
{
    global $AW;
    // (its output goes to a file of its own, added to the task's after: a file handle a child gets on Windows
    // does not keep writing at the end; output not kept goes to another, deleted after: open_basedir refuses NUL)
    $base = $AW['home'] . '/tmp/apps-task-' . (int) $AW['id'];
    $drop = $base . '.drop';
    $step = $base . '.step';
    @unlink($step);
    $d = array(0 => array('pipe', 'r'), 1 => $quiet ? array('file', $drop, 'w') : array('file', $step, 'w'), 2 => $quiet ? array('file', $step, 'w') : array('redirect', 1));
    $p = @proc_open($cmd, $d, $pipes, $AW['cwd'], aw_env($env), array('bypass_shell' => true));
    if (!is_resource($p)) {
        aw_say(basename((string) $cmd[0]) . ' could not be started.');
        return 127;
    }
    $AW['proc'] = $p;
    if ($input !== null) {
        fwrite($pipes[0], $input);
    }
    fclose($pipes[0]);
    $rc = 1;
    while (true) {
        $s = proc_get_status($p);
        if (!$s['running']) {
            $rc = (int) $s['exitcode'];
            break;
        }
        if (time() > $AW['until']) {
            proc_terminate($p);
            $AW['proc'] = null;
            aw_keep($step);
            aw_end(124);
        }
        usleep(200000);
    }
    proc_close($p);
    $AW['proc'] = null;
    if (is_file($AW['home'] . '/tmp/apps-trace')) {
        // (a trace, asked for by a file of that name in the account's tmp folder: each command, its exit code, its output's size)
        aw_say('[trace] ' . implode(' ', array_map('basename', array_slice($cmd, 0, 1))) . ' ' . implode(' ', array_slice($cmd, 1))
            . ' (cwd ' . $AW['cwd'] . ') = ' . $rc . ', ' . (int) @filesize($step) . ' bytes' . ($quiet ? ' (+' . (int) @filesize($drop) . ' dropped)' : ''));
    }
    aw_keep($step);
    if ($quiet) {
        @unlink($drop);
    }
    return $rc;
}

/**
 * Add a command's output file to the task's output (then delete it).
 *
 * @param string $f
 * @return void
 */
function aw_keep($f)
{
    global $AW;
    $t = @file_get_contents($f);
    if (is_string($t) && $t !== '') {
        @file_put_contents($AW['out'], substr($t, -262144), FILE_APPEND);
    }
    @unlink($f);
}

/**
 * Run a command; a failure stops the task (as set -e does).
 *
 * @param array $cmd
 * @param string|null $input
 * @param array $env
 * @param bool $quiet
 * @return void
 */
function aw_must(array $cmd, $input = null, array $env = array(), $quiet = false)
{
    $rc = aw_run($cmd, $input, $env, $quiet);
    if ($rc !== 0) {
        aw_end($rc === 124 ? 124 : 1);
    }
}

/**
 * The PHP that runs the app's own steps: this one's, with its settings.
 *
 * @param array $more More -d settings.
 * @return array
 */
function aw_php(array $more = array())
{
    $cmd = array(PHP_BINARY);
    if (php_ini_loaded_file()) {
        $cmd[] = '-c';
        $cmd[] = php_ini_loaded_file();
    }
    foreach (array('auto_prepend_file' => '', 'auto_append_file' => '', 'open_basedir' => ini_get('open_basedir'), 'memory_limit' => '512M',
        'display_errors' => 'stderr', 'log_errors' => '0', 'sys_temp_dir' => ini_get('sys_temp_dir'), 'upload_tmp_dir' => ini_get('upload_tmp_dir')) + $more as $k => $v) {
        $cmd[] = '-d';
        // (in quotes: PHP cuts a -d value such as C:/a/;C:/b/ at its first ;)
        $cmd[] = $k . '=' . (strpos((string) $v, ';') !== false ? '"' . str_replace('"', '', (string) $v) . '"' : (string) $v);
    }
    return $cmd;
}

/**
 * Run PHP code of the task's own as a script (in the account's tmp folder, deleted after), with its arguments.
 *
 * @param string $code
 * @param array $args
 * @param string|null $input
 * @return void
 */
function aw_script($code, array $args = array(), $input = null)
{
    global $AW;
    $f = $AW['home'] . '/tmp/apps-task-' . (int) $AW['id'] . '-step.php';
    @unlink($f);
    if (@file_put_contents($f, "<?php\n" . $code . "\n") === false) {
        aw_end(1, 'A step could not be written.');
    }
    $rc = aw_run(array_merge(aw_php(array('memory_limit' => '256M')), array($f), $args), $input);
    @unlink($f);
    if ($rc !== 0) {
        aw_end($rc === 124 ? 124 : 1);
    }
}

/**
 * Unpack a .tar.gz into the folder, its first folder left out (Windows' own tar).
 *
 * @param string $package
 * @param string $into
 * @return void
 */
function aw_untar($package, $into)
{
    $tar = (getenv('SystemRoot') ?: 'C:\\Windows') . '\\System32\\tar.exe';
    aw_must(array($tar, '-xzf', str_replace('/', '\\', $package), '-C', str_replace('/', '\\', $into), '--strip-components=1'));
}

/**
 * Is a path a link that leads out of the account's folder? (open_basedir hides where it leads: it
 * looks missing, but its folder lists it.)
 *
 * @param string $p
 * @return bool
 */
function aw_hidden($p)
{
    return !@file_exists($p) && !@is_link($p) && in_array(basename($p), (array) @scandir(dirname($p)), true);
}

/**
 * Delete a folder and what is in it, never following a link (a link is removed itself; one that
 * leads out of the account's folder is left alone, and the removal says so).
 *
 * @param string $d
 * @return bool
 */
function aw_remove($d)
{
    if (aw_hidden($d)) {
        aw_say($d . ' is a link out of your folder: left alone.');
        return false;
    }
    if (@is_link($d)) {
        return @rmdir($d) || @unlink($d);
    }
    if (!is_dir($d)) {
        @chmod($d, 0666);
        return !file_exists($d) || @unlink($d);
    }
    $ok = true;
    foreach ((array) @scandir($d) as $f) {
        if ($f !== '.' && $f !== '..' && $f !== false) {
            $ok = aw_remove($d . '/' . $f) && $ok;
        }
    }
    return @rmdir($d) && $ok;
}

/**
 * Is a folder on the way from the account's folder to $p a link (there, or not a folder)?
 *
 * @param string $p
 * @return bool
 */
function aw_linked($p)
{
    global $AW;
    $path = $AW['home'];
    foreach (explode('/', substr(aw_slash($p), strlen($AW['home']) + 1)) as $part) {
        $path .= '/' . $part;
        if (@is_link($path) || aw_hidden($path) || (@file_exists($path) && !is_dir($path))) {
            return true;
        }
    }
    return false;
}

$AW['cwd'] = $AW['home'];

// a removal: the app's own folders (or what is in the website's folder: then its welcome page again)
if ($AW['kind'] === 'remove') {
    if (!empty($AW['say'])) {
        aw_say((string) $AW['say']);
    }
    foreach (isset($AW['delete']) ? (array) $AW['delete'] : array() as $d) {
        $d = aw_slash($d);
        if (aw_linked(dirname($d))) {
            aw_end(1, 'A folder on the way to ' . $d . ' is a link: nothing there is touched.');
        }
        if ((@file_exists($d) || @is_link($d) || aw_hidden($d)) && !aw_remove($d)) {
            aw_end(1, $d . ' could not be removed completely.');
        }
        if (basename(dirname($d)) === 'opencart-storage') {
            @rmdir(dirname($d));
        }
    }
    if (isset($AW['empty'])) {
        $t = aw_slash($AW['empty']);
        if (aw_linked($t) || !is_dir($t)) {
            aw_end(1, 'The website\'s folder is a link or gone: nothing in it is touched.');
        }
        foreach ((array) @scandir($t) as $f) {
            if ($f !== '.' && $f !== '..' && $f !== false && $f !== '_errorpages' && $f !== '.well-known' && !aw_remove($t . '/' . $f)) {
                aw_end(1, $t . '/' . $f . ' could not be removed completely.');
            }
        }
        if (isset($AW['welcome_html']) && (string) $AW['welcome_html'] !== '') {
            @file_put_contents($t . '/index.html', (string) $AW['welcome_html']);
        }
        aw_end(0, 'The app\'s files are removed; the site shows the welcome page.');
    }
    aw_end(0, isset($AW['done_say']) ? (string) $AW['done_say'] : '');
}

// an install: the folder (made if missing, its welcome page taken away), then the app's own steps
$target = aw_slash($AW['target']);
if (aw_linked($target) || (!is_dir($target) && !@mkdir($target, 0755, true))) {
    aw_end(1, 'The folder ' . $target . ' could not be made (or a folder on its way is a link).');
}
$AW['cwd'] = $target;
if (!empty($AW['welcome']) && is_file($target . '/index.html') && !is_link($target . '/index.html')) {
    @unlink($target . '/index.html');
}

if ($AW['kind'] === 'wordpress') {
    $wp = array_merge(aw_php(array('error_reporting' => 'E_ALL & ~E_WARNING & ~E_DEPRECATED')), array(aw_slash($AW['wpcli']), '--path=' . $target, '--no-color'));
    aw_say('== Unpacking WordPress ' . $AW['version'] . ' (downloaded from wordpress.org, SHA-1 checked)');
    aw_untar($AW['package'], $target);
    aw_say('== Checking its files against wordpress.org');
    aw_must(array_merge($wp, array('core', 'verify-checksums')));
    aw_say('== wp-config.php');
    aw_must(array_merge($wp, array('config', 'create', '--dbname=' . $AW['db'][0], '--dbuser=' . $AW['db'][1], '--dbhost=' . $AW['dbhost'],
        '--dbcharset=utf8mb4', '--prompt=dbpass', '--skip-check')), (string) $AW['db'][2] . "\n", array(), true);
    if (!is_file($target . '/wp-config.php')) {
        aw_end(1, 'wp-config.php was not written.');
    }
    aw_say('Success: wp-config.php written.');
    aw_say('== Checking the database');
    $dbCheck = '$l = json_decode(stream_get_contents(STDIN), true); mysqli_report(MYSQLI_REPORT_OFF); $h = explode(":", (string) $l["host"]);'
        . ' $m = @mysqli_connect($h[0], (string) $l["user"], (string) $l["pass"], (string) $l["db"], isset($h[1]) ? (int) $h[1] : 3306);'
        . ' if (!$m) { $k = (string) ini_get("mysqlnd.sha256_server_public_key"); fwrite(STDERR, "The database could not be reached: " . mysqli_connect_error()'
        . ' . ($k !== "" && !@is_readable($k) ? " (PHP may not read MySQL\'s public key, " . $k . ")" : "") . "\n"); exit(1); } echo "The database answers.\n";';
    aw_script($dbCheck, array(), json_encode(array('host' => $AW['dbhost'], 'user' => $AW['db'][1], 'pass' => $AW['db'][2], 'db' => $AW['db'][0])));
    aw_say('== Installing');
    aw_must(array_merge($wp, array('core', 'install', '--url=' . $AW['url'], '--title=' . $AW['title'], '--admin_user=' . $AW['admin'],
        '--admin_email=' . $AW['email'], '--skip-email')));
    $setHash = 'global $wpdb; $h = getenv("APPS_ADMIN_HASH"); $u = get_user_by("login", getenv("APPS_ADMIN"));'
        . ' if (!$u || strpos($h, "\$wp\$2y\$") !== 0) { fwrite(STDERR, "The admin password could not be set.\n"); exit(1); }'
        . ' $wpdb->update($wpdb->users, array("user_pass" => $h), array("ID" => $u->ID)); clean_user_cache($u->ID); echo "The admin\'s password is the one you chose.\n";';
    aw_must(array_merge($wp, array('eval', $setHash)), null, array('APPS_ADMIN_HASH' => (string) $AW['hash'], 'APPS_ADMIN' => (string) $AW['admin']));
    aw_run(array_merge($wp, array('plugin', 'delete', 'hello')), null, array(), true);
    $v = @file_get_contents($target . '/wp-includes/version.php');
    aw_end(0, '== Done: WordPress ' . (is_string($v) && preg_match('/\$wp_version\s*=\s*\'([0-9][0-9A-Za-z.-]{0,20})\'/', $v, $m) ? $m[1] : $AW['version']));
}

if ($AW['kind'] === 'opencart') {
    $store = aw_slash($AW['store']);
    $admin = (string) $AW['admin_dir'];
    if (!preg_match('/^admin[0-9a-f]{6}$/', $admin)) {
        aw_end(1, 'No admin folder name.');
    }
    if (file_exists($store) || is_link($store)) {
        aw_end(1, $store . ' is there already.');
    }
    aw_say('== Unpacking OpenCart ' . $AW['version'] . ' (its release from GitHub, SHA-256 checked)');
    aw_untar($AW['package'], $target);
    if (!@copy($target . '/config-dist.php', $target . '/config.php') || !@copy($target . '/admin/config-dist.php', $target . '/admin/config.php')) {
        aw_end(1, 'config.php could not be made.');
    }
    aw_say('== Installing');
    aw_script((string) $AW['install_code'], array(), (string) $AW['settings'] . "\n");
    aw_say('== Making it safe: install/ removed, storage/ moved out of the website, admin/ renamed');
    if (!aw_remove($target . '/install')) {
        aw_end(1, 'install/ could not be removed.');
    }
    if ((!is_dir(dirname($store)) && !@mkdir(dirname($store), 0755, true)) || aw_linked(dirname($store))
        || !@rename($target . '/system/storage', $store) || !@rename($target . '/admin', $target . '/' . $admin)) {
        aw_end(1, 'storage/ or admin/ could not be moved.');
    }
    aw_script((string) $AW['config_code'], array($store, $admin, rtrim((string) $AW['url'], '/') . '/'));
    aw_must(array_merge(aw_php(), array('-l', $target . '/config.php')), null, array(), true);
    aw_must(array_merge(aw_php(), array('-l', $target . '/' . $admin . '/config.php')), null, array(), true);
    aw_end(0, '== Done: OpenCart ' . $AW['version'] . ', its admin at ' . $admin . '/');
}

aw_end(1, 'Not a task the worker knows.');
