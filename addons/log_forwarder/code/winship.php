<?php
/**
 * Log Forwarder on Windows, every minute: the scheduled task "Sentora Log Forwarder" (SYSTEM; set up and taken away by
 * the daemon, lf_win::Task) runs this. For about 55 seconds it follows the forwarded log files and sends their new
 * lines to the destinations and the Elk node (lf_win::Ship).
 *
 * @package Sentora
 * @license GPL-3.0 https://www.gnu.org/licenses/gpl-3.0.html
 *
 * Written by RusTus, 2026-12-05
 */
// (the task's only: never from a browser asking for this file)
if (PHP_SAPI !== 'cli') {
    http_response_code(404);
    exit;
}
set_time_limit(120);
// the panel's folder: modules/<this add-on>/code -> the panel
chdir(dirname(__FILE__, 4));
require_once 'dryden/loader.inc.php';
require_once 'cnf/db.php';
require_once 'inc/dbc.inc.php';
require_once dirname(__FILE__) . '/logforwarder.php';
require_once dirname(__FILE__) . '/elk.php';
require_once dirname(__FILE__) . '/win.php';

if (!lf_win::Win()) {
    exit(0);
}
$lfQ = $GLOBALS['zdbh']->prepare("SELECT mo_enabled_en FROM x_modules WHERE mo_folder_vc = :f");
$lfQ->execute(array(':f' => basename(dirname(dirname(__FILE__)))));
if ($lfQ->fetchColumn() !== 'true') {
    // (switched off: the daemon takes the task away on its next run)
    exit(0);
}
// (the database is not needed while it sends)
$GLOBALS['zdbh'] = null;
$zdbh = null;
$secs = isset($argv[1]) && ctype_digit($argv[1]) ? min(55, max(5, (int) $argv[1])) : 55;
echo date('Y-m-d H:i:s') . ' ' . lf_win::Ship($secs) . "\n";
