<?php
/**
 * Apps, every daemon run: collect the installs and removals that finished, start queued ones (as
 * each account's own user: apps_jobs; on a Windows panel, as each account's own PHP: apps_win).
 *
 * @package Sentora
 * @license GPL-3.0 https://www.gnu.org/licenses/gpl-3.0.html
 *
 * Written by RusTus, 2026-11-09
 */
require_once dirname(__FILE__) . '/../code/apps.php';
require_once dirname(__FILE__) . '/../code/jobs.php';
if (ui_module::CheckModuleEnabled('Apps')) {
    try {
        // (a Windows panel: Apps' scripts in each account's .apps folder, which its own PHP runs)
        if (apps_win::On()) {
            foreach (apps_win::Sync() as $appsLine) {
                echo $appsLine . fs_filehandler::NewLine();
            }
        }
        foreach (apps_jobs::Run() as $appsLine) {
            echo $appsLine . fs_filehandler::NewLine();
        }
    } catch (Exception $e) {
        echo "Apps: tasks not run (" . $e->getMessage() . ")" . fs_filehandler::NewLine();
    }
}
