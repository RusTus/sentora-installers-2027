#!/bin/bash
# The SOGo update path, inside an installed test server (AlmaLinux, Rocky, Fedora: Sentora's own SOGo build).
# Run by install-test.sh with the bundle the server was installed from at /root/sogo.tar.gz. It checks:
#  1. the installer noted the build (BUNDLE-SHA256), and the same build again changes nothing;
#  2. an older build is replaced (settings kept), SOGo answers, the old copy is gone;
#  3. a build that does not answer is taken out again: the old one is back and answers;
#  4. the panel's way: the daily check finds a different build (a notice for the administrators), the
#     Update button's request makes the daemon update it, and the next check finds it current.
# Prints SOGO-UPDATE: PASSED or SOGO-UPDATE: FAILED at the end.
P=/opt/sentora-sogo
B=/root/sogo.tar.gz
ok=1
bad() { echo "  NO: $*"; ok=0; }
yes() { echo "  ok: $*"; }
answers() { for _ in $(seq 1 30); do curl -s -o /dev/null -m 5 http://127.0.0.1:20000/SOGo/ && return 0; sleep 2; done; return 1; }
panel() { (cd /etc/sentora/panel && php -r 'require "dryden/loader.inc.php"; require "cnf/db.php"; require "inc/dbc.inc.php"; '"$1"); }

[ -x "$P/sbin/sogod" ] && [ -f "$B" ] || { echo "SOGo is not installed here (or no bundle): nothing to test."; echo "SOGO-UPDATE: FAILED"; exit 0; }
SUM=$(sha256sum "$B" | cut -d' ' -f1)
sha_conf() { sha256sum /etc/sogo/sogo.conf | cut -d' ' -f1; }
CONF=$(sha_conf)

echo "1. The installer's note, and the same build again"
[ "$(cat $P/BUNDLE-SHA256 2> /dev/null)" = "$SUM" ] && yes "BUNDLE-SHA256 is the bundle's" || bad "BUNDLE-SHA256 is '$(cat $P/BUNDLE-SHA256 2> /dev/null)', the bundle is $SUM"
out=$(sentora-sogo-install "$B" --yes 2>&1); rc=$?
echo "$out" | sed 's/^/     /'
[ $rc -eq 0 ] && echo "$out" | grep -q "already this build" && yes "the same build: nothing changed" || bad "the same build gave $rc"

echo "2. An older build is replaced"
echo "note=pretend-older" >> $P/BUILD-INFO
printf '%064d\n' 0 > $P/BUNDLE-SHA256
out=$(sentora-sogo-install "$B" --yes 2>&1); rc=$?
echo "$out" | sed 's/^/     /'
[ $rc -eq 0 ] && echo "$out" | grep -q "^Updated: SOGo" && yes "updated" || bad "the update gave $rc"
answers && yes "SOGo answers" || bad "SOGo does not answer"
[ "$(cat $P/BUNDLE-SHA256)" = "$SUM" ] && yes "BUNDLE-SHA256 noted" || bad "BUNDLE-SHA256 not noted"
grep -q "pretend-older" $P/BUILD-INFO && bad "the old BUILD-INFO is still there" || yes "the release's BUILD-INFO"
[ ! -e $P.old ] && [ ! -e $P.new ] && yes "no old or half copy left" || bad "$P.old or $P.new left behind"
[ "$(sha_conf)" = "$CONF" ] && yes "SOGo's settings untouched" || bad "/etc/sogo/sogo.conf changed"
[ "$(stat -c %U $P/sbin/sogod)" = root ] && yes "owned by root" || bad "sogod is owned by $(stat -c %U $P/sbin/sogod)"

echo "3. A build that does not answer is taken out again"
T=$(mktemp -d)
mkdir -p $T/opt/sentora-sogo/sbin
printf '#!/bin/sh\nexit 1\n' > $T/opt/sentora-sogo/sbin/sogod; chmod 755 $T/opt/sentora-sogo/sbin/sogod
printf 'system=test\nsogo=0.0.1\nbuilt=2000-01-01 00:00 UTC\n' > $T/opt/sentora-sogo/BUILD-INFO
: > $T/opt/sentora-sogo/RUNTIME-LIBS
tar -C $T -czf /root/sogo-broken.tar.gz opt
out=$(sentora-sogo-install /root/sogo-broken.tar.gz --yes 2>&1); rc=$?
echo "$out" | sed 's/^/     /'
[ $rc -ne 0 ] && echo "$out" | grep -q "the old one is back" && yes "refused and put back" || bad "the broken build gave $rc"
cmp -s $P/sbin/sogod <(tar -xzOf "$B" opt/sentora-sogo/sbin/sogod) && yes "the real sogod is back" || bad "sogod is not the real one"
answers && yes "SOGo answers again" || bad "SOGo does not answer after the roll-back"
[ "$(cat $P/BUNDLE-SHA256)" = "$SUM" ] && yes "BUNDLE-SHA256 kept" || bad "BUNDLE-SHA256 changed"
rm -rf $T /root/sogo-broken.tar.gz
echo "   (a file that is not a SOGo bundle)"
echo x | gzip > /root/not-sogo.tar.gz
sentora-sogo-install /root/not-sogo.tar.gz --yes > /dev/null 2>&1 && bad "a file that is not a bundle was taken" || yes "a file that is not a bundle is refused"
rm -f /root/not-sogo.tar.gz

echo "4. The panel's way: daily check, notice, Update button, daemon"
echo "note=pretend-older" >> $P/BUILD-INFO
printf '%064d\n' 0 > $P/BUNDLE-SHA256
r=$(panel 'echo sys_sogobundle::Check();')
echo "     check: $r"
if echo "$r" | grep -q "could not be read"; then
    echo "  (GitHub's release list could not be read from here: steps 4 skipped, 1 to 3 count)"
else
    echo "$r" | grep -q "a new build is ready" && yes "the check finds a different build" || bad "the check did not find it"
    n=$(panel 'global $zdbh; echo (int) $zdbh->query("SELECT COUNT(*) FROM x_notices WHERE nt_key_vc = '"'"'sogo-bundle-update'"'"' AND nt_deleted_ts IS NULL")->fetchColumn();' 2> /dev/null)
    [ "${n:-0}" -ge 1 ] && yes "the administrators have a notice" || bad "no notice for the administrators (${n:-?})"
    panel 'echo sys_sogobundle::Request() ? "requested" : "refused";' | grep -q requested && yes "the Update button's request is taken" || bad "the request was refused"
    php -q /etc/sentora/panel/bin/daemon.php > /var/sentora/logs/daemon-last-run.log 2>&1
    sed -n '/START SOGo updates/,/END SOGo updates/p' /var/sentora/logs/daemon-last-run.log | sed 's/^/     /'
    # (a daemon run already busy, which this one waits for, may be the one that does it: the pretend-older
    # build's mark is gone then, as the update puts the real build's BUILD-INFO in place)
    if grep -q "^SOGo update: done" /var/sentora/logs/daemon-last-run.log; then
        yes "the daemon updated SOGo"
    elif grep -q "^Another daemon run is busy" /var/sentora/logs/daemon-last-run.log && ! grep -q "note=pretend-older" $P/BUILD-INFO; then
        yes "the daemon updated SOGo (the run that was already busy did it)"
    else
        bad "the daemon did not update SOGo"
    fi
    answers && yes "SOGo answers" || bad "SOGo does not answer"
    st=$(panel '$s = sys_sogobundle::State(); echo $s["state"];')
    [ "$st" = current ] && yes "the next check finds it current" || bad "the state after the update is '$st'"
    panel 'echo sys_sogobundle::Request() ? "requested" : "refused";' | grep -q refused && yes "no request taken while current" || bad "a request was taken while current"
fi
[ "$(sha_conf)" = "$CONF" ] && yes "SOGo's settings untouched" || bad "/etc/sogo/sogo.conf changed"

[ $ok -eq 1 ] && echo "SOGO-UPDATE: PASSED" || echo "SOGO-UPDATE: FAILED"
