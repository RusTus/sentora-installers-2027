<?php
/**
 * Web Hardening on Windows, every minute while flood protection is on: the scheduled task "Sentora Web Hardening"
 * (SYSTEM; set up and taken away by the daemon, ph_winbans::Task) runs this. It looks for floods in the websites' logs,
 * does what the Bans page asked, ends the bans whose time is up and brings Windows Firewall's ban rules in line.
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
set_time_limit(55);
// the panel's folder: modules/<this add-on>/code -> the panel
chdir(dirname(__FILE__, 4));
require_once 'dryden/loader.inc.php';
require_once 'cnf/db.php';
require_once 'inc/dbc.inc.php';
require_once dirname(__FILE__) . '/ph.php';
require_once dirname(__FILE__) . '/daemon.php';
require_once dirname(__FILE__) . '/modsec.php';
require_once dirname(__FILE__) . '/bans.php';
require_once dirname(__FILE__) . '/winbans.php';

if (!ph::Win()) {
    exit(0);
}
$phQ = $GLOBALS['zdbh']->prepare("SELECT mo_enabled_en FROM x_modules WHERE mo_folder_vc = :f");
$phQ->execute(array(':f' => basename(dirname(dirname(__FILE__)))));
if ($phQ->fetchColumn() !== 'true' || !ph_bans::Flood()['on']) {
    // (switched off or disabled: the daemon takes the task away on its next run)
    exit(0);
}
foreach (ph_winbans::DaemonRun(null, true) as $line) {
    echo $line . "\n";
}
