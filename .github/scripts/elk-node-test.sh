#!/bin/bash
# Elk node test, the whole way: a real Sentora panel (the Docker image, Debian 13) gets Log Forwarder with its
# Elk node part (addons/log_forwarder); a fresh Ubuntu 26.04 in a container with systemd is made its Elk node with
# elk-node/sentora2027-elk-node as a person does (the panel's address: its certificate fetched from the panel,
# the panel's code checked; the node key and the Kibana login at the end); the panel pairs with that key, its
# own rsyslog then sends its real logs, and they are read back from Elasticsearch. Also: real log lines of
# every kind from the runner with the panel's certificate, and what the node must refuse.
#   .github/scripts/elk-node-test.sh <results folder>
set -uo pipefail
OUT=${1:?results folder}; SYS=${2:-ubuntu26.04}
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
REPO=$(cd "$(dirname "$0")/../.." && pwd)
case "$SYS" in
    ubuntu26.04) IMAGE=docker.io/library/ubuntu:26.04; PKGS=apt ;;
    debian13) IMAGE=docker.io/library/debian:13; PKGS=apt ;;
    alma10) IMAGE=quay.io/almalinuxorg/almalinux:10; PKGS=dnf ;;
    rocky10) IMAGE=quay.io/rockylinux/rockylinux:10; PKGS=dnf ;;
    fedora45) IMAGE=quay.io/fedora/fedora:45; PKGS=dnf ;;
    *) echo "unknown system $SYS"; exit 2 ;;
esac
NAME=sentora-elk-test
PNAME=sentora-elk-panel
PANEL_IMAGE=${PANEL_IMAGE:-ghcr.io/rustus/sentora2027:latest}
FAILS=0
say() { printf '\n=== %s  (%s)\n' "$1" "$(date '+%H:%M:%S')"; }
ok() { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; FAILS=$((FAILS + 1)); echo "::error::$1"; }
# (the whole output first, then in one write: with pipefail, "in_box X | grep -q Y" would otherwise fail whenever grep
# found Y and stopped reading while X was still writing)
in_box() { local o rc; o=$(docker exec "$NAME" bash -c "$1"); rc=$?; [ -z "$o" ] || printf '%s\n' "$o"; return $rc; }
in_panel() { docker exec "$PNAME" bash -c "$1"; }
pphp() { docker exec "$PNAME" php -r "chdir('/etc/sentora/panel'); require 'dryden/loader.inc.php'; require 'cnf/db.php'; require 'inc/dbc.inc.php'; require 'modules/log_forwarder/code/logforwarder.php'; require 'modules/log_forwarder/code/elk.php'; $1"; }
es() { in_box "curl -sS --cacert /etc/sentora-elk/http_ca.crt -u elastic:\$(cat /etc/sentora-elk/elastic.pw) -H 'Content-Type: application/json' $*"; }
W=$(mktemp -d)
cleanup() {
    docker exec "$NAME" cat /var/log/sentora2027-elk-node.log > "$OUT/install.log" 2>&1
    for s in elasticsearch logstash kibana; do docker exec "$NAME" journalctl -u $s --no-pager > "$OUT/$s.log" 2>&1; done
    docker exec "$NAME" sh -c 'cat /var/log/logstash/logstash-plain.log' > "$OUT/logstash-plain.log" 2>&1
    docker logs "$PNAME" > "$OUT/panel-first-start.log" 2>&1
    docker exec "$PNAME" sh -c 'cat /etc/rsyslog.d/60-sentora-logforward.conf; journalctl -u rsyslog --no-pager | tail -40' > "$OUT/panel-rsyslog.txt" 2>&1
    [ -n "${TEST_KEEP:-}" ] || { docker rm -f "$NAME" "$PNAME" elk-vcsim elk-snmpsim elk-fb-dc elk-fb-dns elk-fb-wrongip elk-fb-other > /dev/null 2>&1; rm -rf "$W"; }
}
trap cleanup EXIT

# (a quick look first: a single quote inside a Logstash ruby block would stop the install ten minutes in)
python3 -I "$REPO/tests/elk/conf-quotes.py" "$REPO"/elk-node/logstash/*.conf "$REPO"/elk-node/company/*.conf || { echo "ELK NODE TEST: Logstash rules have a single quote inside a ruby block"; exit 1; }
say "A Sentora panel ($PANEL_IMAGE), installing itself on its first start"
docker run -d --name "$PNAME" --cgroupns=private --security-opt writable-cgroups=true --tmpfs /run --tmpfs /run/lock --cap-add NET_ADMIN \
    -h panel.elktest.example -e SENTORA_EMAIL=admin@elktest.example "$PANEL_IMAGE" > /dev/null || { echo "::error::the panel image did not start"; exit 1; }

say "A fresh $IMAGE with systemd"
# (Elasticsearch needs more memory maps than a default kernel allows; a container takes the host's)
sudo sysctl -w vm.max_map_count=262144 > /dev/null 2>&1 || sysctl -w vm.max_map_count=262144 > /dev/null 2>&1
if [ "$PKGS" = apt ]; then
    RUNLINE='apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y install systemd systemd-sysv dbus procps hostname iproute2 tzdata curl ca-certificates openssh-server && rm -rf /var/lib/apt/lists/*'
else
    RUNLINE='dnf -y install systemd procps-ng hostname iproute tzdata curl ca-certificates openssh-server && dnf clean all'
fi
printf 'FROM %s\nRUN %s\nSTOPSIGNAL SIGRTMIN+3\nCMD ["/sbin/init"]\n' "$IMAGE" "$RUNLINE" > "$W/Dockerfile"
docker build -q -t sentora-elk-test "$W" > "$OUT/image-build.log" 2>&1 || { tail -20 "$OUT/image-build.log"; echo "::error::image did not build"; exit 1; }
docker run -d --name "$NAME" --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock -h elk1.example.test sentora-elk-test > /dev/null
for _ in $(seq 1 60); do in_box 'systemctl is-system-running 2> /dev/null' | grep -qE 'running|degraded' && break; sleep 2; done
# (test container only: RHEL 10's rsyslog cannot drop the capabilities of this runner's newer kernel, which it does not
#  know, and exits (its config check too): dropping is switched off here; on a real AlmaLinux / Rocky server its own kernel matches and nothing is set: the VM test shows it)
case "$SYS" in alma10|rocky10) in_box 'mkdir -p /etc/rsyslog.d && echo "global(libcapng.enable=\"off\")" > /etc/rsyslog.d/00-test-runner-kernel.conf' ;; esac
IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$NAME")
GW=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')

say "The panel: installed, with Log Forwarder (its Elk node part)"
# (up to 40 minutes: it installs while the node's own box is built, on a runner shared with nothing else but slower some days)
for _ in $(seq 1 240); do docker logs "$PNAME" 2>&1 | grep -q '^sentora: Sentora is installed\|did not finish' && break; sleep 10; done
docker logs "$PNAME" 2>&1 | grep -q '^sentora: Sentora is installed' && ok "the panel installed itself" || { bad "the panel did not install"; docker logs "$PNAME" 2>&1 | tail -20; exit 1; }
PIP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$PNAME")
docker cp "$REPO/sentora-repo/log_forwarder.zpp" "$PNAME:/root/log_forwarder.zpp"; docker cp "$REPO/tests/elk/localinstall.php" "$PNAME:/root/localinstall.php"
in_panel 'php /root/localinstall.php log_forwarder /root/log_forwarder.zpp' > "$OUT/addon-install.txt" 2>&1 && grep -q installed "$OUT/addon-install.txt" && ok "Log Forwarder installed (as zppy does)" || bad "add-on install: $(tail -3 "$OUT/addon-install.txt")"
# zGod too: its lines (zgod.log in the panel's log folder) go to the node with the panel's logs
docker cp "$REPO/sentora-repo/zgod.zpp" "$PNAME:/root/zgod.zpp"
in_panel 'php /root/localinstall.php zgod /root/zgod.zpp' > "$OUT/zgod-install.txt" 2>&1 && grep -q installed "$OUT/zgod-install.txt" && ok "zGod installed" || bad "zGod install: $(tail -3 "$OUT/zgod-install.txt")"
zgphp() { docker exec "$PNAME" php -r "chdir('/etc/sentora/panel'); require 'dryden/loader.inc.php'; require 'cnf/db.php'; require 'inc/dbc.inc.php'; require 'modules/zgod/code/zgod.php'; \$f = rtrim(ctrl_options::GetSystemOption('log_dir'), '/') . '/zgod.log'; $1"; }
zgphp 'echo zgod::ElkRun($f), "\n"; echo substr(sprintf("%o", fileperms($f)), -3), "\n";' > "$OUT/zgod-run.txt" 2>&1
grep -q "lines for the Elk node" "$OUT/zgod-run.txt" && grep -qx 640 "$OUT/zgod-run.txt" && ok "zGod wrote its lines (zgod.log, 640)" || bad "zGod's lines: $(cat "$OUT/zgod-run.txt")"
pphp 'foreach (elk::Prepare() as $l) echo $l, "\n";' > "$OUT/prepare.txt" 2>&1
in_panel 'test "$(stat -c %a /etc/sentora/elk)" = 750 && test "$(stat -c %a /etc/sentora/elk/panel.key)" = 640 && test "$(stat -c %U /etc/sentora/elk/panel.key)" = root' && ok "the panel's key is root's" || bad "the panel's key is open: $(in_panel 'ls -la /etc/sentora/elk')"
curl -sk "https://$PIP/modules/log_forwarder/code/node.php?cert=1" -o "$W/panel-served.crt"
openssl x509 -in "$W/panel-served.crt" -noout 2> /dev/null && ok "the panel serves its certificate at modules/log_forwarder/code/node.php?cert=1" || bad "node.php?cert=1: $(head -c 200 "$W/panel-served.crt")"
[ "$(curl -sk -o /dev/null -w '%{http_code}' "https://$PIP/modules/log_forwarder/code/node.php")" = 400 ] && ok "node.php answers nothing else" || bad "node.php without ?cert answered"
PCODE=$(pphp 'echo elk::PanelCode();')
echo "  the panel's page shows the code $PCODE"
docker cp "$PNAME:/etc/sentora/elk/panel.crt" "$W/panel.crt"; docker cp "$PNAME:/etc/sentora/elk/panel.key" "$W/panel.key"
cmp -s "$W/panel.crt" "$W/panel-served.crt" && ok "the certificate served is the panel's own" || bad "node.php serves another certificate"

say "Another certificate (a stranger's) and the codes"
for c in other; do
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$W/$c.key" -out "$W/$c.crt" -days 3650 -subj "/CN=sentora-panel" \
        -addext "basicConstraints=critical,CA:FALSE" -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=clientAuth" 2> /dev/null
done
# the codes as every node computes them (the block from NODES.md, the same in the installer)
eval "$(sed -n '/^# BEGIN node codes/,/^# END node codes/p' "$REPO/elk-node/sentora2027-elk-node")"
cmp -s <(sed -n '/^# BEGIN node codes/,/^# END node codes/p' "$REPO/NODES.md") <(sed -n '/^# BEGIN node codes/,/^# END node codes/p' "$REPO/elk-node/sentora2027-elk-node") \
    && ok "the installer's node codes are NODES.md's" || bad "the installer's node codes differ from NODES.md's"
spki() { openssl x509 -in "$1" -noout -pubkey | openssl pkey -pubin -outform DER | base64 -w0; }
CODE=$(panel_code sentora-elk "$(spki "$W/panel.crt")")
[ "$CODE" = "$PCODE" ] && ok "the installer's code for the panel ($CODE) is the code on the panel's page" || bad "the installer computes $CODE, the panel shows $PCODE"

say "Installing the Elk node"
docker cp "$REPO/elk-node" "$NAME:/root/elk-node"
START=$(date +%s)
WRONG=$(panel_code sentora-elk "$(spki "$W/other.crt")")
if in_box "cd /root && bash elk-node/sentora2027-elk-node --panel https://$PIP --panel-code $WRONG --files elk-node" > "$OUT/wrong-code.txt" 2>&1; then
    bad "the installer went on with the wrong panel code"
else
    grep -q "not the panel you meant" "$OUT/wrong-code.txt" && ! in_box 'test -e /etc/sentora-elk/ca.crt' && ok "a wrong panel code stops it before anything is changed" || bad "wrong code: $(tail -2 "$OUT/wrong-code.txt")"
fi
in_box "cd /root && bash elk-node/sentora2027-elk-node --panel https://$PIP --panel-code $CODE --files elk-node" > "$OUT/install-screen.txt" 2>&1
RC=$?
echo "  install: rc $RC in $(( $(date +%s) - START )) s"; tail -16 "$OUT/install-screen.txt" | sed 's/^/  | /'
[ $RC -eq 0 ] && ok "the installer finished" || { bad "the installer stopped (rc $RC)"; tail -40 "$OUT/install-screen.txt"; exit 1; }
grep -q "WARNING" "$OUT/install-screen.txt" && bad "the installer warned: $(grep WARNING "$OUT/install-screen.txt" | head -3 | tr '\n' ' ')" || ok "no warnings"
NODEKEY=$(grep -o 'SE1-[A-Z2-9]\{4\}-[A-Z2-9]\{4\}-[A-Z2-9]\{4\}-[A-Z2-9]\{4\}' "$OUT/install-screen.txt" | head -1)
ADMINPW=$(sed -n 's/.*password: *\([A-Za-z0-9]\{20,\}\).*/\1/p' "$OUT/install-screen.txt" | head -1)
docker cp "$NAME:/etc/sentora-elk/ca.crt" "$W/node-ca.crt"
c=$(b32hex "$(openssl x509 -in "$W/node-ca.crt" -noout -pubkey | openssl pkey -pubin -outform DER | sha256sum | cut -c1-20)" 16)
[ "$NODEKEY" = "SE1-${c:0:4}-${c:4:4}-${c:8:4}-${c:12:4}" ] && ok "the node key shown ($NODEKEY) is its certificate authority's" || bad "node key $NODEKEY is not the authority's (SE1-$c)"
[ "$(in_box 'sentora-elk-node key' | head -1)" = "$NODEKEY" ] && ok "sentora-elk-node key shows it again" || bad "sentora-elk-node key: $(in_box 'sentora-elk-node key')"
[ -n "$ADMINPW" ] && ok "Kibana's login was shown" || bad "no Kibana password on the screen"
for s in elasticsearch logstash kibana; do in_box "systemctl is-active --quiet $s" && ok "$s runs" || bad "$s does not run"; done
in_box 'ss -ltn' > "$OUT/listening.txt"
grep -qE '127\.0\.0\.1:9200|\[::ffff:127\.0\.0\.1\]:9200' "$OUT/listening.txt" && ! grep -qE '(0\.0\.0\.0|\*|\[::\]):9200' "$OUT/listening.txt" && ok "Elasticsearch listens on the machine itself only" || bad "Elasticsearch listens elsewhere: $(grep 9200 "$OUT/listening.txt")"
in_box 'test "$(stat -c %a /etc/sentora-elk)" = 700 && test "$(stat -c %a /etc/sentora-elk/elastic.pw)" = 600 && test "$(stat -c %a /etc/sentora-elk/ca.key)" = 600' && ok "the node's keys and passwords are root's alone" || bad "/etc/sentora-elk is open: $(in_box 'ls -la /etc/sentora-elk')"
in_box 'grep -q "^xpack.security.enabled: true" /etc/elasticsearch/elasticsearch.yml' && ok "Elasticsearch has its logins on" || bad "Elasticsearch's security is not on"

say "Kibana"
for _ in $(seq 1 40); do curl -sk -o /dev/null -w '%{http_code}' "https://$IP/login" | grep -q 200 && break; sleep 3; done
[ "$(curl -sk -o /dev/null -w '%{http_code}' "https://$IP/login")" = 200 ] && ok "Kibana's login page answers on https://$IP/" || bad "Kibana does not answer on 443"
echo | openssl s_client -connect "$IP:443" -CAfile "$W/node-ca.crt" -verify_return_error > /dev/null 2>&1 && ok "Kibana's certificate is signed by the node's own authority" || bad "Kibana's certificate is not the node's"
KB() { local p=$1; shift; curl -sk -u "sentora-admin:$ADMINPW" -H 'elastic-api-version: 2023-10-31' "$@" "https://$IP$p"; }
D=$(KB '/api/dashboards?per_page=50')
for d in sentora-overview sentora-worldmap sentora-uptime sentora-websites sentora-mail sentora-delivery sentora-security sentora-firewall sentora-panel sentora-health sentora-speed sentora-fortigate sentora-vpn sentora-threats sentora-blocked sentora-wan sentora-webfilter sentora-winservers sentora-veeam sentora-m365 sentora-shop sentora-today sentora-funnel sentora-attackers sentora-internet sentora-coverage sentora-backupwall sentora-serverwall sentora-netwall sentora-m365wall sentora-secwall sentora-saleswall sentora-week sentora-flows sentora-adwall sentora-ad sentora-vswall sentora-vsphere sentora-wifi sentora-wifihealth sentora-wifiwall sentora-switches sentora-zgod; do echo "$D" | grep -q "\"id\":\"$d\"" && ok "dashboard $d" || bad "dashboard $d missing"; done
KB '/api/saved_objects/dashboard/sentora-worldmap' | grep -q 'sentora-world-map' && ok "the world map is on its dashboard" || bad "the world map is not on the World map dashboard"
[ "$(KB '/api/saved_objects/dashboard/sentora-flows' | grep -o '"id":"sentora-flow-[a-z]*"' | sort -u | wc -l)" = 5 ] && ok "the five flow charts are on the Flows dashboard" || bad "the flow charts are not on the Flows dashboard"
KB '/api/saved_objects/visualization/sentora-flow-attacks' | grep -q 'vega.github.io/schema' && ok "the flow charts are Vega charts" || bad "the attacks flow chart is not a Vega chart"
curl -sk -u "sentora-admin:$ADMINPW" -H 'x-elastic-internal-origin: kibana' "https://$IP/api/kibana/settings" | grep -q 'sentora-overview' && ok "Kibana opens on the overview" || bad "Kibana's start page was not set"
[ "$(curl -sk -u "sentora-admin:wrong-password" -o /dev/null -w '%{http_code}' "https://$IP/api/spaces/space")" = 401 ] && ok "a wrong password is refused" || bad "a wrong Kibana password was not refused"

say "The panel pairs with the node, and its own logs arrive"
grep -qE "6514( and alerts 6515)? from $PIP" "$OUT/install-screen.txt" && ok "the firewall lets only the panel ($PIP) reach 6514" || bad "the firewall's panel address: $(grep 6514 "$OUT/install-screen.txt")"
pphp 'echo elk::AddNode("'"$IP"'", "SE1-AAAA-BBBB-CCCC-DDDD"), "\n"; foreach (elk::Prepare() as $l) echo $l, "\n"; foreach (log_forwarder::Apply() as $l) echo $l, "\n"; foreach (elk::After(log_forwarder::$installed) as $l) echo $l, "\n";' > "$OUT/pair-wrong.txt" 2>&1
grep -q "does not have that key" "$OUT/pair-wrong.txt" && ! in_panel 'grep -q sentora_elk_out /etc/rsyslog.d/60-sentora-logforward.conf 2> /dev/null' && ok "a wrong node key: not paired, nothing sent" || bad "wrong node key: $(cat "$OUT/pair-wrong.txt")"
pphp 'echo elk::AddNode("'"$IP"'", "'"$NODEKEY"'"), "\n"; foreach (elk::Prepare() as $l) echo $l, "\n"; foreach (log_forwarder::Apply() as $l) echo $l, "\n"; foreach (elk::After(log_forwarder::$installed) as $l) echo $l, "\n"; echo json_encode(elk::State()), "\n";' > "$OUT/pair.txt" 2>&1
grep -q "Paired with the Elk node" "$OUT/pair.txt" && ok "paired with the node's key" || bad "pairing: $(cat "$OUT/pair.txt")"
grep -q "rsyslog forwards with the new settings" "$OUT/pair.txt" && ok "the panel's rsyslog took Sentora's settings (rsyslog installed by Log Forwarder)" || bad "rsyslog: $(cat "$OUT/pair.txt")"
grep -q '"reachable":true' "$OUT/pair.txt" && ok "the panel reaches the node (checked against the pinned authority)" || bad "the panel does not reach the node: $(tail -1 "$OUT/pair.txt")"
# real activity on the panel: its own pages, a mail refused, a failed SSH login, a ban
in_panel 'for i in 1 2 3 4 5; do curl -sk -o /dev/null --resolve panel.elktest.example:443:127.0.0.1 https://panel.elktest.example/; done
    logger -t postfix/smtpd -i "NOQUEUE: reject: RCPT from unknown[198.51.100.77]: 554 5.7.1 <x@y.test>: Relay access denied; from=<a@b.test> to=<x@y.test> proto=ESMTP helo=<x>"
    logger -t sshd -i "Failed password for invalid user elk-e2e from 203.0.113.77 port 4242 ssh2"
    echo "$(date "+%F %T"),123 fail2ban.actions        [99]: NOTICE  [sshd] Ban 203.0.113.77" >> /var/log/fail2ban.log'
for k in panel-access mail auth fail2ban; do
    n=0
    for _ in $(seq 1 30); do
        es -X POST https://127.0.0.1:9200/logs-sentora-*/_refresh > /dev/null 2>&1
        n=$(es "'https://127.0.0.1:9200/logs-sentora-*/_count' -d '{\"query\":{\"bool\":{\"filter\":[{\"term\":{\"sentora.panel\":\"panel.elktest.example\"}},{\"term\":{\"sentora.log\":\"$k\"}}]}}}'" | sed -n 's/.*"count":\([0-9]*\).*/\1/p')
        [ "${n:-0}" -gt 0 ] && break; sleep 3
    done
    [ "${n:-0}" -gt 0 ] && ok "the panel's own $k lines arrived ($n)" || bad "no $k lines from the panel's rsyslog"
done
# the uptime checks: the panel's list of websites -> the node's Heartbeat, which checks them from outside
in_box 'systemctl is-active --quiet heartbeat-elastic' && ok "Heartbeat runs" || bad "Heartbeat does not run"
for _ in $(seq 1 20); do in_box 'test -s /var/lib/logstash/sentora/sites.json' && break; sleep 3; done
in_box 'grep -q panel.elktest.example /var/lib/logstash/sentora/sites.json' && ok "the node got the panel's list of websites" || bad "no list of websites on the node: $(in_box 'cat /var/lib/logstash/sentora/sites.json 2>&1' | head -c 200)"
# (a website no DNS knows is not in use yet and is left out: the test panel's name is in no DNS, so first not checked,
#  then named in the node's /etc/hosts as an administrator can; checked at the panel's own address, an inside one)
# (asked with sites-at dns: the test panel's own DNS gives an error answer, which rightly keeps a website in)
in_box 'sentora-elk-node sites-at dns > /dev/null; grep -qx panel.elktest.example /etc/sentora-elk/heartbeat/not-in-dns && ! grep -q "panel.elktest.example" /etc/heartbeat/monitors.d/sentora-sites.yml' \
    && ok "a website no DNS knows is left out of the checks" || bad "unknown website: $(in_box 'cat /etc/sentora-elk/heartbeat/not-in-dns /etc/sentora-elk/heartbeat/resolv.conf' | head -c 300)"
in_box 'sentora-elk-node sites-at auto > /dev/null'
in_box "echo '$PIP panel.elktest.example' >> /etc/hosts"
in_box 'sentora-elk-node monitors > /dev/null; grep -q "\"name\": \"panel.elktest.example\"" /etc/heartbeat/monitors.d/sentora-sites.yml' && ok "the list became Heartbeat checks" || bad "no Heartbeat checks: $(in_box 'cat /etc/heartbeat/monitors.d/sentora-sites.yml 2>&1' | head -c 300)"
sleep 3; in_box 'p=$(systemctl show -p MainPID --value heartbeat-elastic); grep -q "sites-at" /proc/$p/root/etc/hosts && ! grep -q "sites-at" /etc/hosts' \
    && ok "Heartbeat alone sees its hosts file (the panel's websites at the panel's own address)" || bad "Heartbeat's hosts: $(in_box 'cat /etc/sentora-elk/heartbeat/at; systemctl cat heartbeat-elastic | tail -4')"
n=0; for _ in $(seq 1 40); do n=$(es "'https://127.0.0.1:9200/heartbeat-*/_count?q=monitor.name:panel.elktest.example'" 2> /dev/null | sed -n 's/.*"count":\([0-9]*\).*/\1/p'); [ "${n:-0}" -gt 0 ] && break; sleep 5; done
[ "${n:-0}" -gt 0 ] && ok "Heartbeat checked the panel's website ($n)" || bad "Heartbeat stored no check of the panel's website"
es "'https://127.0.0.1:9200/logs-sentora-*/_count?q=sentora.log:sites'" | grep -q '"count":0' && ok "the list of websites is not stored among the logs" || bad "the list of websites was stored among the logs"
# zGod: a new hour's figures and an action, sent by the panel's rsyslog with its other logs
zgphp 'global $zdbh; $id = (int) $zdbh->query("SELECT ac_id_pk FROM x_accounts WHERE ac_group_fk = 1 ORDER BY ac_id_pk LIMIT 1")->fetchColumn(); zgod::Log($id, "Account suspended: elkdemo (did not pay)"); zgod::Set("elk_hour", ""); echo zgod::ElkRun($f), "\n";' > "$OUT/zgod-run2.txt" 2>&1
grep -q "lines for the Elk node" "$OUT/zgod-run2.txt" && ok "zGod wrote a new hour and the action" || bad "zGod's second run: $(cat "$OUT/zgod-run2.txt")"
zg() { es "'https://127.0.0.1:9200/logs-sentora-*/_count' -d '{\"query\":{\"bool\":{\"filter\":[{\"term\":{\"sentora.log\":\"zgod\"}},$1]}}}'" | sed -n 's/.*"count":\([0-9]*\).*/\1/p'; }
n=0; for _ in $(seq 1 30); do es -X POST https://127.0.0.1:9200/logs-sentora-*/_refresh > /dev/null 2>&1; n=$(zg '{"term":{"sentora.zgod.action":"suspend"}}'); [ "${n:-0}" -gt 0 ] && break; sleep 3; done
[ "${n:-0}" -gt 0 ] && ok "zGod's action arrived on the node" || bad "no zGod lines on the node: $(es "'https://127.0.0.1:9200/logs-sentora-*/_search?q=sentora.log:zgod&size=2'" | head -c 600)"
[ "$(zg '{"term":{"sentora.zgod.type":"account"}},{"exists":{"field":"sentora.zgod.disk"}},{"exists":{"field":"sentora.zgod.user"}}')" -gt 0 ] && ok "each account's figures arrived" || bad "no zGod account figures"
[ "$(zg '{"term":{"sentora.zgod.type":"server"}},{"range":{"sentora.zgod.accounts":{"gte":1}}}')" -gt 0 ] && ok "the server's figures arrived" || bad "no zGod server figures"
[ "$(zg '{"term":{"sentora.zgod.reason":"did not pay"}},{"term":{"sentora.zgod.user":"elkdemo"}},{"term":{"event.action":"zgod-suspend"}}')" -gt 0 ] && ok "the action: who and why" || bad "the zGod action lost its account or reason"
es "'https://127.0.0.1:9200/logs-sentora-*/_mapping/field/sentora.zgod.disk'" | grep -q '"type":"double"' && ok "zGod's figures are numbers (double)" || bad "sentora.zgod.disk is not a double"
[ "$(zg '{"exists":{"field":"tags"}}')" = 0 ] && ok "every zGod line was understood" || bad "zGod lines not understood: $(zg '{"exists":{"field":"tags"}}')"
# server health: two runs (the second has the rates: CPU, network, queries); then the figures on the node
pphp 'require_once "modules/log_forwarder/code/health.php"; @unlink(elk::STATE_DIR . "/health-last.json"); echo elk_health::Run(), "\n"; $f = elk::STATE_DIR . "/health-last.json"; $j = json_decode(file_get_contents($f), true); $j["t"] -= 300; file_put_contents($f, json_encode($j)); echo elk_health::Run(), "\n";' > "$OUT/health.txt" 2>&1
[ "$(grep -c 'server health sent' "$OUT/health.txt")" = 2 ] && ok "the panel sent its health twice" || bad "server health: $(cat "$OUT/health.txt")"
n=0; for _ in $(seq 1 30); do es -X POST https://127.0.0.1:9200/logs-sentora-*/_refresh > /dev/null 2>&1; n=$(es "'https://127.0.0.1:9200/logs-sentora-*/_count' -d '{\"query\":{\"bool\":{\"filter\":[{\"term\":{\"sentora.panel\":\"panel.elktest.example\"}},{\"exists\":{\"field\":\"sentora.health.cpu_pct\"}},{\"exists\":{\"field\":\"sentora.health.mem_used_pct\"}},{\"exists\":{\"field\":\"sentora.health.mysql_threads\"}}]}}}'" | sed -n 's/.*"count":\([0-9]*\).*/\1/p'); [ "${n:-0}" -gt 0 ] && break; sleep 3; done
[ "${n:-0}" -gt 0 ] && ok "the panel's CPU, memory and MySQL figures arrived" || bad "no health figures on the node: $(es "'https://127.0.0.1:9200/logs-sentora-*/_search?q=sentora.log:health&size=2'" | head -c 600)"
es "'https://127.0.0.1:9200/logs-sentora-*/_mapping/field/sentora.health.cpu_pct'" | grep -q '"type":"double"' && ok "the figures are numbers (double)" || bad "sentora.health.cpu_pct is not a double"
in_box 'sentora-elk-node panel-from '"$PIP $GW" > /dev/null 2>&1 && ok "panel-from takes two addresses (the runner sends test lines too)" || bad "panel-from with two addresses"
pphp 'elk::Prepare(); echo "timing:", elk::Setting("apache_timing_log"), "\n";' | grep -q "timing:true" && ok "the panel's Apache is asked to note how long each page takes" || bad "apache_timing_log is not on"
# alerts: the node's service on 6515 (the panel's certificate only); a low disk limit makes one, the panel shows it, then it clears
in_box 'systemctl is-active --quiet sentora-elk-alerts' && ok "the alerts service runs" || bad "the alerts service does not run: $(in_box 'journalctl -u sentora-elk-alerts -n 20 --no-pager' | tail -5)"
in_box 'echo "{\"disk_pct\": 1}" > /etc/sentora-elk-alerts/limits.json; sentora-elk-node alerts' > "$OUT/alerts-check.txt" 2>&1
grep -q "disk is" "$OUT/alerts-check.txt" && ok "a low disk limit makes an alert on the node" || bad "no disk alert: $(cat "$OUT/alerts-check.txt" | head -5)"
pphp 'require_once "modules/log_forwarder/code/alerts.php"; echo elk_alerts::Run(), "\n"; global $zdbh; echo "notices:", $zdbh->query("SELECT COUNT(*) FROM x_notices WHERE nt_key_vc = \"elk-alerts\" AND nt_deleted_ts IS NULL")->fetchColumn(), "\n";' > "$OUT/alerts-panel.txt" 2>&1
grep -q "alerts: [1-9]" "$OUT/alerts-panel.txt" && ! grep -q "notices:0" "$OUT/alerts-panel.txt" && ok "the panel fetched the alert and shows it in its one notice" || bad "panel alerts: $(cat "$OUT/alerts-panel.txt")"
# the administrators' choices: the same alerts again keep the notice's version (a closed one stays closed), a muted one
# and a kind switched off leave the notice, and both come back when undone
pphp 'require_once "modules/log_forwarder/code/alerts.php"; global $zdbh; $n = function () use ($zdbh) { return (string) $zdbh->query("SELECT CONCAT(COUNT(*), \"/\", COALESCE(MAX(nt_updated_ts), 0)) FROM x_notices WHERE nt_key_vc = \"elk-alerts\" AND nt_deleted_ts IS NULL")->fetchColumn(); };
  $st = elk_alerts::State(); $ids = array_map(function ($a) { return $a["id"]; }, $st["alerts"]); $v1 = $n(); sleep(2); elk_alerts::Run(); echo "same:", ($n() === $v1 ? 1 : 0), "\n";
  $r = elk_alerts::Rules(); foreach ($ids as $id) { $r["mute"][$id] = array("t" => time(), "title" => "test"); } elk_alerts::SaveRules($r); elk_alerts::Run(); echo "muted:", $n(), "\n";
  $r["mute"] = array(); foreach ($ids as $id) { $r["kinds"][strstr($id, ":", true)] = "off"; } elk_alerts::SaveRules($r); elk_alerts::Run(); echo "off:", $n(), " (", implode(" ", $ids), ")\n";
  elk_alerts::SaveRules(array("kinds" => array(), "mute" => array())); elk_alerts::Run(); echo "back:", $n(), "\n";' > "$OUT/alerts-rules.txt" 2>&1
grep -q "same:1" "$OUT/alerts-rules.txt" && ok "the same alerts again keep the notice as it was (closed stays closed)" || bad "alert notice version: $(cat "$OUT/alerts-rules.txt")"
grep -q "muted:0/" "$OUT/alerts-rules.txt" && grep -q "off:0/" "$OUT/alerts-rules.txt" && grep -q "back:1/" "$OUT/alerts-rules.txt" \
  && ok "a muted alert and a kind switched off leave the notice; undone, it is back" || bad "alert choices: $(cat "$OUT/alerts-rules.txt")"
in_box 'rm -f /etc/sentora-elk-alerts/limits.json; sentora-elk-node alerts' > /dev/null 2>&1
pphp 'require_once "modules/log_forwarder/code/alerts.php"; echo elk_alerts::Run(), "\n"; global $zdbh; echo "notices:", $zdbh->query("SELECT COUNT(*) FROM x_notices WHERE nt_key_vc = \"elk-alerts\" AND nt_deleted_ts IS NULL")->fetchColumn(), "\n";' > "$OUT/alerts-clear.txt" 2>&1
grep -q "notices:0" "$OUT/alerts-clear.txt" && ok "the notice went when the alert cleared" || bad "alerts did not clear: $(cat "$OUT/alerts-clear.txt")"
( sleep 3 ) | timeout 15 openssl s_client -connect "$IP:6515" -CAfile "$W/node-ca.crt" -cert "$W/other.crt" -key "$W/other.key" -quiet > "$OUT/alerts-stranger.txt" 2>&1
grep -q '"alerts"' "$OUT/alerts-stranger.txt" && bad "6515 answered another certificate" || ok "6515 turns away another certificate"

say "Other sources: a FortiGate, Veeam, Microsoft 365, an online store"
fw_has() { # port address [proto]: a rule lets that address (only) reach that port
    if [ "$PKGS" = apt ]; then in_box "ufw status | grep -qE \"^$1/${3:-tcp} +ALLOW( IN)? +$2( |\$)\""
    else in_box "firewall-cmd --list-rich-rules | grep -q 'source address=\"$2\" port port=\"$1\" protocol=\"${3:-tcp}\" accept'"; fi
}
cnt() { es "'https://127.0.0.1:9200/$1/_count' -d '$2'" 2> /dev/null | sed -n 's/.*"count":\([0-9]*\).*/\1/p'; }
waitcnt() { # index query want
    local n=0; for _ in $(seq 1 30); do es -X POST "https://127.0.0.1:9200/$1/_refresh" > /dev/null 2>&1; n=$(cnt "$1" "$2"); [ "${n:-0}" -ge "$3" ] && break; sleep 3; done; echo "${n:-0}"
}
# FortiGate: switched on for the runner's address (the runner plays the FortiGate), its certificate from the .p12 made for it
in_box "sentora-elk-node fortigate $GW" > "$OUT/fortigate-on.txt" 2>&1 && ok "sentora-elk-node fortigate: switched on" || bad "fortigate on: $(tail -5 "$OUT/fortigate-on.txt")"
in_box 'cat /etc/sentora-elk/rsyslog-check.txt; ls -la /etc/rsyslog.d /etc/rsyslog.d/sentora-sources; journalctl -u rsyslog --no-pager | tail -30' > "$OUT/rsyslog-node.txt" 2>&1
P12PW=$(sed -n "s/.*import password (shown only now): \([A-Za-z0-9]*\).*/\1/p" "$OUT/fortigate-on.txt")
grep -q "set certificate \"sentora-fortigate\"" "$OUT/fortigate-on.txt" && [ -n "$P12PW" ] && ok "it shows the FortiGate's steps and the certificate's password" || bad "fortigate steps: $(head -20 "$OUT/fortigate-on.txt")"
if in_box "openssl pkcs12 -in /root/sentora-fortigate.p12 -passin 'pass:$P12PW' -nokeys -clcerts -out /root/fgt-test.crt && openssl pkcs12 -in /root/sentora-fortigate.p12 -passin 'pass:$P12PW' -nocerts -nodes -out /root/fgt-test.key" > "$OUT/p12.txt" 2>&1; then
    ok "the .p12 opens with that password"
    in_box "openssl pkcs12 -in /root/sentora-fortigate.p12 -passin 'pass:$P12PW' -info -noout" > "$OUT/p12-info.txt" 2>&1
    grep -q "MAC: sha1" "$OUT/p12-info.txt" && grep -q "Shrouded Keybag: pbeWithSHA1And3-KeyTripleDES-CBC" "$OUT/p12-info.txt" \
        && ok "the .p12 is in the form FortiOS reads (3DES, SHA-1 MAC)" || bad "the .p12's form: $(head -5 "$OUT/p12-info.txt")"
else
    bad "the FortiGate's .p12 does not open with [$P12PW]: $(head -3 "$OUT/p12.txt")"
    # (the rest of the FortiGate's checks go on with the node's own copy of its certificate)
    in_box 'cp /etc/sentora-elk/sources/fortigate.crt /root/fgt-test.crt; cp /etc/sentora-elk/sources/fortigate.key /root/fgt-test.key'
fi
docker cp "$NAME:/root/fgt-test.crt" "$W/fgt.crt"; docker cp "$NAME:/root/fgt-test.key" "$W/fgt.key"
for _ in $(seq 1 60); do in_box 'ss -ltn | grep -q ":6516 " && ss -ltn | grep -q "127.0.0.1:5516 "' && break; sleep 3; done
fw_has 6516 "$GW" && ok "the firewall lets only the FortiGate reach 6516" || bad "no 6516 rule for $GW: $(in_box 'ufw status 2> /dev/null | grep 651; firewall-cmd --list-all 2> /dev/null')"
python3 -I "$REPO/tests/elk/srcsend.py" "$IP" 6516 "$W/node-ca.crt" "$W/fgt.crt" "$W/fgt.key" "$REPO/tests/elk/fortigate.txt" > "$OUT/fgt-send.txt" 2>&1
n=$(waitcnt 'logs-fortigate-*' '{"query":{"match_all":{}}}' 15)
[ "$n" = 15 ] && ok "the FortiGate's 15 lines arrived" || bad "FortiGate lines: $n of 15 ($(cat "$OUT/fgt-send.txt"); $(in_box 'journalctl -u rsyslog -n 5 --no-pager' | tail -3))"
[ "$(cnt 'logs-fortigate-*' '{"query":{"term":{"tags":"fortigate_unparsed"}}}')" = 0 ] && ok "all of them understood" || bad "FortiGate lines not understood"
[ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"url.domain":"freegames.example"}},{"term":{"event.outcome":"failure"}},{"term":{"fortigate.category":"Games"}},{"term":{"user.name":"jsmith"}}]}}}')" = 1 ] \
    && ok "a blocked site with its category and person" || bad "the blocked site was not read"
[ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"event.category":"vpn"}},{"term":{"user.name":"tgarcia"}},{"term":{"event.action":"tunnel-up"}}]}}}')" = 1 ] \
    && ok "a FortiClient VPN user" || bad "the FortiClient user was not read"
[ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"fortigate.vpn.kind":"site-to-site"}},{"term":{"fortigate.vpn.name":"OfficeToBranch"}}],"must_not":[{"exists":{"field":"user.name"}}]}}}')" = 1 ] \
    && ok "a tunnel to another site is a tunnel, not a person" || bad "the site-to-site tunnel was read as a person"
[ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"fortigate.hour_n":9}},{"term":{"fortigate.weekday":"5 Fri"}}]}}}')" -ge 1 ] \
    && ok "the FortiGate's hour and weekday (for the heat map)" || bad "no hour and weekday on the FortiGate's lines"
python3 -I "$REPO/tests/elk/srcsend.py" "$IP" 6516 "$W/node-ca.crt" "$W/other.crt" "$W/other.key" "$REPO/tests/elk/fortigate.txt" > /dev/null 2>&1
python3 -I "$REPO/tests/elk/srcsend.py" "$IP" 6516 "$W/node-ca.crt" - - "$REPO/tests/elk/fortigate.txt" > /dev/null 2>&1
sleep 8; es -X POST 'https://127.0.0.1:9200/logs-fortigate-*/_refresh' > /dev/null 2>&1
[ "$(cnt 'logs-fortigate-*' '{"query":{"match_all":{}}}')" = 15 ] && ok "6516 takes nothing without the FortiGate's certificate" || bad "6516 took lines from another certificate or none"
# a second FortiGate (a branch office): both addresses taken, each let through the firewall, the first still heard (the
# alert lines below come from it)
in_box 'sentora-elk-node fortigate 192.0.2.77' > "$OUT/fortigate-2.txt" 2>&1 && grep -q "FortiGates taken now: $GW 192.0.2.77" "$OUT/fortigate-2.txt" \
    && ok "sentora-elk-node fortigate: a second FortiGate added, the first kept" || bad "second FortiGate: $(tail -5 "$OUT/fortigate-2.txt")"
in_box 'sentora-elk-node sources' > "$OUT/sources-2.txt" 2>&1
fw_has 6516 192.0.2.77 && fw_has 6516 "$GW" && [ "$(grep -c '^fortigate  *on' "$OUT/sources-2.txt")" = 2 ] \
    && ok "both FortiGates listed and let through the firewall on 6516" || bad "two FortiGates: $(grep fortigate "$OUT/sources-2.txt") $(in_box 'ufw status 2> /dev/null | grep 6516; firewall-cmd --list-rich-rules 2> /dev/null | grep 6516')"
for _ in $(seq 1 60); do in_box 'ss -ltn | grep -q ":6516 " && ss -ltn | grep -q "127.0.0.1:5516 "' && break; sleep 3; done
# the security alerts on FortiGate lines from the last hour: a VPN login right after 5 failures for that name (from a
# country outside the company's), an admin login that worked from outside, a settings change; the company's lists set
# with sentora-elk-node alerts set, and a bad value refused
python3 -I -c 'import datetime, sys
now = datetime.datetime.now(datetime.timezone.utc)
for line in open(sys.argv[1]):
    m = int(line.split(" time=AGO", 1)[1].split(" ", 1)[0])
    t = now - datetime.timedelta(minutes=m)
    sys.stdout.write(line.replace("date=TODAY", "date=" + t.strftime("%Y-%m-%d")).replace("time=AGO%d " % m, "time=" + t.strftime("%H:%M:%S") + " "))' \
    "$REPO/tests/elk/fortigate-alerts.txt" > "$W/fgt-alerts.txt"
python3 -I "$REPO/tests/elk/srcsend.py" "$IP" 6516 "$W/node-ca.crt" "$W/fgt.crt" "$W/fgt.key" "$W/fgt-alerts.txt" > "$OUT/fgt-alerts-send.txt" 2>&1
n=$(waitcnt 'logs-fortigate-*' '{"query":{"match_all":{}}}' 31)
[ "$n" = 31 ] && ok "the FortiGate's 16 lines for the alerts arrived" || bad "FortiGate alert lines: $n of 31 ($(cat "$OUT/fgt-alerts-send.txt"))"
# (internet lines: SD-WAN SLA information with its figures, a percent sign too, and a link monitor going dead)
[ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"event.category":"wan-health"}},{"term":{"fortigate.wan.line":"FGT-OFFICE wan1"}},{"range":{"fortigate.wan.loss_pct":{"gte":18}}},{"range":{"fortigate.wan.latency_ms":{"gt":38}}},{"exists":{"field":"fortigate.wan.mos"}},{"term":{"fortigate.wan.check":"Internet"}}]}}}')" = 4 ] \
    && [ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"fortigate.wan.line":"FGT-OFFICE wan2"}},{"term":{"fortigate.wan.loss_pct":0}},{"term":{"fortigate.wan.status":"up"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"fortigate.wan.line":"FGT-OFFICE wan3"}},{"term":{"fortigate.wan.status":"down"}},{"term":{"fortigate.wan.loss_pct":100}}]}}}')" = 1 ] \
    && ok "internet lines: loss, latency, jitter and MOS per line; a link monitor going dead" || bad "SD-WAN lines: $(es "'https://127.0.0.1:9200/logs-fortigate-*/_search?q=event.category:wan-health&size=6&filter_path=hits.hits._source.fortigate.wan'")"
# ("Admin login disabled": a lockout after too many tries, not a login)
[ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"event.category":"admin-login"}},{"term":{"event.action":"admin-lockout"}},{"term":{"event.outcome":"failure"}}]}}}')" = 1 ] \
    && ok "an admin lockout is read as a failure" || bad "the admin lockout was not read as a failure"
# (the "blocked at the door" board: a local-in deny with its port and where it came from)
[ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"fortigate.subtype":"local"}},{"term":{"event.action":"deny"}},{"term":{"destination.port":10443}},{"term":{"source.ip":"77.88.8.9"}}]}}}')" = 1 ] \
    && ok "a deny at the FortiGate's own door, with its port (for the blocked-at-the-door board)" || bad "the local-in deny was not read with its port"
in_box 'sentora-elk-node alerts set countries US IN && sentora-elk-node alerts set vpn_skip 64.207.243.158' > "$OUT/alerts-set.txt" 2>&1
in_box 'sentora-elk-node alerts set countries USA' >> "$OUT/alerts-set.txt" 2>&1 && bad "alerts set took a bad country" || true
in_box 'sentora-elk-node alerts settings' > "$OUT/alerts-settings.txt" 2>&1
grep -q "^countries *US IN" "$OUT/alerts-settings.txt" && grep -q "^vpn_skip *64.207.243.158" "$OUT/alerts-settings.txt" && grep -q "two letters" "$OUT/alerts-set.txt" \
    && ok "sentora-elk-node alerts set: the company's lists kept, a bad value refused" || bad "alerts set: $(cat "$OUT/alerts-set.txt" "$OUT/alerts-settings.txt" | head -8)"
in_box 'sentora-elk-node alerts' > "$OUT/fgt-alerts.txt" 2>&1
grep -q "VPN: rwilson logged in after 5 failures" "$OUT/fgt-alerts.txt" && grep -q "FortiGate admin login: fwadmin from 8.8.4.4 (outside)" "$OUT/fgt-alerts.txt" \
    && grep -q "FortiGate settings changed by fwadmin: firewall.policy" "$OUT/fgt-alerts.txt" \
    && ok "a VPN login after a run of failures, an admin login from outside and a settings change are alerts" || bad "FortiGate security alerts: $(grep -i -e vpn -e fortigate "$OUT/fgt-alerts.txt" | head -6)"
if [ "$(cnt 'logs-fortigate-*' '{"query":{"bool":{"filter":[{"term":{"user.name":"rwilson"}},{"term":{"event.action":"tunnel-up"}},{"exists":{"field":"source.geo.country_iso_code"}}]}}}')" = 1 ]; then
    grep -q "VPN: rwilson logged in from RU" "$OUT/fgt-alerts.txt" && ok "a VPN login from outside the company's countries is an alert" || bad "no alert for the VPN login from Russia: $(grep -i rwilson "$OUT/fgt-alerts.txt" | head -3)"
else
    echo "  note the address's country was not found (no GeoIP database here): the outside-country alert not checked"
fi
grep -q "Internet line FGT-OFFICE wan1: 20% packet loss" "$OUT/fgt-alerts.txt" && ! grep -q -e "FGT-OFFICE wan2" -e "FGT-OFFICE wan3" "$OUT/fgt-alerts.txt" \
    && ok "an internet line losing 20% over 15 minutes is an alert; a good line and an old outage are not" || bad "line loss alert: $(grep -i "internet line" "$OUT/fgt-alerts.txt")"
grep -q -e "admin login: admin from 45.155.205.3" -e "45.155.205.4" "$OUT/fgt-alerts.txt" && bad "a failed admin login or a lockout made an alert" || ok "failed admin logins and lockouts make no alert (the admin page faces the internet)"
in_box 'sentora-elk-node fortigate off 192.0.2.77 > /dev/null; sentora-elk-node sources' > "$OUT/sources-1.txt" 2>&1
[ "$(grep -c '^fortigate  *on' "$OUT/sources-1.txt")" = 1 ] && grep -q "^fortigate  *on ($GW)" "$OUT/sources-1.txt" && ! fw_has 6516 192.0.2.77 \
    && ok "sentora-elk-node fortigate off ADDRESS: that one gone, the other kept" || bad "fortigate off ADDRESS: $(grep fortigate "$OUT/sources-1.txt")"
in_box 'rm -f /etc/sentora-elk-alerts/watch.json'
# Veeam: its events over TLS on 6517 (no certificate of its own); a failed job becomes an alert
in_box "sentora-elk-node veeam $GW" > "$OUT/veeam-on.txt" 2>&1 && grep -q "Event Forwarding" "$OUT/veeam-on.txt" && ok "sentora-elk-node veeam: switched on, with Veeam's steps" || bad "veeam on: $(tail -5 "$OUT/veeam-on.txt")"
for _ in $(seq 1 60); do in_box 'ss -ltn | grep -q ":6517 " && ss -ltn | grep -q "127.0.0.1:5517 "' && break; sleep 3; done
# (the lines dated today: the failed-job alert looks at the last 26 hours)
sed "s/ 2026-11-20T/ $(date -u +%Y-%m-%d)T/" "$REPO/tests/elk/veeam.txt" > "$W/veeam-today.txt"
python3 -I "$REPO/tests/elk/srcsend.py" "$IP" 6517 "$W/node-ca.crt" - - "$W/veeam-today.txt" > "$OUT/veeam-send.txt" 2>&1
n=$(waitcnt 'logs-veeam-*' '{"query":{"match_all":{}}}' 7)
[ "$n" = 7 ] && ok "Veeam's 7 events arrived" || bad "Veeam events: $n of 7 ($(cat "$OUT/veeam-send.txt"))"
[ "$(cnt 'logs-veeam-*' '{"query":{"bool":{"filter":[{"term":{"veeam_job.name":"Offsite Copy"}},{"term":{"veeam_job.result":"Failed"}}]}}}')" = 1 ] && ok "a failed job with its name and result" || bad "the failed job was not read"
in_box 'sentora-elk-node alerts' | grep -q "Veeam: Offsite Copy failed" && ok "the failed Veeam job is an alert" || bad "no alert for the failed Veeam job"
# a malware scan starting and finishing (42200, 42210) is not a finding, and not a job; 41600 is
sed "s/ 2026-11-20T/ $(date -u +%Y-%m-%d)T/" "$REPO/tests/elk/veeam-scan.txt" > "$W/veeam-scan.txt"
python3 -I "$REPO/tests/elk/srcsend.py" "$IP" 6517 "$W/node-ca.crt" - - "$W/veeam-scan.txt" > /dev/null 2>&1
waitcnt 'logs-veeam-*' '{"query":{"match_all":{}}}' 9 > /dev/null
[ "$(cnt 'logs-veeam-*' '{"query":{"term":{"event.action":"malware-detected"}}}')" = 1 ] && [ "$(cnt 'logs-veeam-*' '{"query":{"terms":{"event.action":["malware-scan-started","malware-scan-finished"]}}}')" = 2 ] \
    && ! in_box 'sentora-elk-node alerts' | grep -q -e "malware: VBR01" -e "Veeam: VBR01" \
    && ok "a malware scan starting or ending is no alert; the finding is" || bad "Veeam malware events: $(es "'https://127.0.0.1:9200/logs-veeam-*/_search?size=20&filter_path=hits.hits._source.event' -d '{\"query\":{\"match\":{\"message\":\"malware\"}}}'" | head -c 600)"
# Aruba: the runner plays the controller and two switches over TLS on 6519 (its address only), then one device over UDP
in_box "sentora-elk-node aruba $GW" > "$OUT/aruba-on.txt" 2>&1 && grep -q "logging .* dest-port 6519 tls" "$OUT/aruba-on.txt" && grep -q "tls 6519 auth-mode certificate" "$OUT/aruba-on.txt" \
    && ok "sentora-elk-node aruba: switched on, with the controller's and the switches' steps" || bad "aruba on: $(tail -5 "$OUT/aruba-on.txt")"
for _ in $(seq 1 60); do in_box 'ss -ltn | grep -q ":6519 " && ss -ltn | grep -q "127.0.0.1:5520 "' && break; sleep 3; done
fw_has 6519 "$GW" && ok "the firewall lets only that device reach 6519" || bad "no 6519 rule for $GW"
python3 -I "$REPO/tests/elk/srcsend.py" "$IP" 6519 "$W/node-ca.crt" - - "$REPO/tests/elk/aruba.txt" > "$OUT/aruba-send.txt" 2>&1
n=$(waitcnt 'logs-aruba-*' '{"query":{"match_all":{}}}' 18)
[ "$n" = 18 ] && ok "Aruba's 18 lines arrived (controller and switches)" || bad "Aruba lines: $n of 18 ($(cat "$OUT/aruba-send.txt"))"
[ "$(cnt 'logs-aruba-*' '{"query":{"term":{"tags":"aruba_unparsed"}}}')" = 0 ] && ok "all of them understood" || bad "Aruba lines not understood"
[ "$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"sign-in"}},{"term":{"user.name":"jsmith"}},{"term":{"aruba.ssid":"HEMSAW-Corp"}},{"term":{"aruba.ap":"AP-Office-1"}},{"term":{"client.mac":"a4:83:e7:11:22:33"}}]}}}')" = 1 ] \
    && ok "a Wi-Fi sign-in with the person, network, access point and device" || bad "the Wi-Fi sign-in was not read"
[ "$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"sign-in-failed"}},{"term":{"user.name":"bob"}},{"term":{"event.outcome":"failure"}}]}}}')" = 1 ] && ok "a failed Wi-Fi sign-in" || bad "the failed sign-in was not read"
[ "$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"channel-change"}},{"term":{"aruba.reason":"interference"}},{"term":{"aruba.band":"2.4 GHz"}},{"term":{"aruba.channel":6}}]}}}')" = 1 ] \
    && ok "a channel change with its reason and band" || bad "the channel change was not read"
[ "$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"terms":{"event.action":["roam","weak-signal","interference","radar"]}}]}}}')" = 4 ] && ok "roaming, weak signal, interference and radar are told apart" || bad "the radio events were not told apart"
[ "$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"term":{"aruba.device":"switch"}},{"term":{"event.action":"port-down"}}]}}}')" = 2 ] && ok "ports going down on an AOS-CX and an ArubaOS-Switch" || bad "switch port events were not read"
in_box "sentora-elk-node aruba $GW udp" > "$OUT/aruba-udp.txt" 2>&1 && grep -q "UDP port 6519" "$OUT/aruba-udp.txt" && ok "a device that can not do TLS: UDP, from its address only" || bad "aruba udp: $(tail -3 "$OUT/aruba-udp.txt")"
for _ in $(seq 1 30); do in_box 'ss -lun | grep -q ":6519 "' && break; sleep 2; done
fw_has 6519 "$GW" udp && ! fw_has 6519 "$GW" && ok "its firewall rule is UDP now (and the TLS one gone)" || bad "6519/udp rule for $GW: $(in_box 'ufw status 2> /dev/null | grep 6519; firewall-cmd --list-rich-rules 2> /dev/null | grep 6519')"
# (UDP has no answer: a packet sent while the firewall or rsyslog is still taking the change is simply lost, so the
# line is sent every 3 seconds, as a device keeps sending, until one is stored; the change also restarted Logstash,
# which takes minutes here, and rsyslog keeps the lines until it is back)
n=0
for _ in $(seq 1 100); do
    python3 -I -c 'import socket,sys; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.sendto(b"<190>Dec  5 10:30:00 SW-OLD-3 00076 ports: port 7 is now off-line", (sys.argv[1], 6519))' "$IP"
    sleep 3
    n=$(cnt 'logs-aruba-*' '{"query":{"term":{"observer.name":"SW-OLD-3"}}}'); [ "${n:-0}" -ge 1 ] && break
done
[ "${n:-0}" -ge 1 ] && ok "a line over UDP arrived" || bad "the UDP line did not arrive ($(in_box 'ss -lun | grep 6519; firewall-cmd --list-rich-rules 2> /dev/null | grep 6519; ufw status 2> /dev/null | grep 6519; journalctl -u rsyslog -n 5 --no-pager' | tail -8))"
# a group of switches (sentora-elk-node switches): addresses and a range in one go, UDP on 514 as well (a ProCurve 2610 and
# an HP 2920 can only send there), an Arista core switch and a ProCurve line without its number read as switches
in_box 'sentora-elk-node switches add lab 10.0.0.0/16' > "$OUT/sw-bad.txt" 2>&1 && bad "switches add took a /16" || { grep -q "256 at most" "$OUT/sw-bad.txt" && ok "switches add refuses more than 256 at a time" || bad "switches add /16: $(cat "$OUT/sw-bad.txt")"; }
in_box "sentora-elk-node switches add lab $GW 192.0.2.10-12" > "$OUT/sw-add.txt" 2>&1 && grep -q "Group lab: 4 switch(es)" "$OUT/sw-add.txt" && grep -q "logging host " "$OUT/sw-add.txt" \
    && ok "sentora-elk-node switches add: 4 switches from an address and a range, with the switches' steps" || bad "switches add: $(tail -5 "$OUT/sw-add.txt")"
for _ in $(seq 1 30); do in_box 'ss -lun | grep -q ":514 "' && break; sleep 2; done
fw_has 514 "$GW" udp && fw_has 514 192.0.2.11 udp && fw_has 6519 192.0.2.12 udp && ok "the firewall lets each switch of the group reach UDP 514 and 6519" || bad "switch group rules: $(in_box 'ufw status 2> /dev/null | grep -e 514 -e 6519; firewall-cmd --list-rich-rules 2> /dev/null | grep -e 514 -e 6519')"
n=0; m=0
for _ in $(seq 1 100); do
    python3 -I -c 'import socket,sys; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
for l in (b"<14>Dec  5 10:31:00 NVRSWITCH18 ports: port 21 is now off-line", b"<189>Dec  5 10:31:01 CORE-7160 Ebra: 4021: %LINEPROTO-5-UPDOWN: Line protocol on Interface Ethernet12, changed state to down"):
    s.sendto(l, (sys.argv[1], 514))' "$IP"
    sleep 3
    n=$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"term":{"observer.name":"NVRSWITCH18"}},{"term":{"aruba.device":"switch"}},{"term":{"event.action":"port-down"}}]}}}')
    m=$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"term":{"observer.name":"CORE-7160"}},{"term":{"aruba.os":"EOS"}},{"term":{"aruba.port":"Ethernet12"}},{"term":{"event.action":"port-down"}}]}}}')
    [ "${n:-0}" -ge 1 ] && [ "${m:-0}" -ge 1 ] && break
done
[ "${n:-0}" -ge 1 ] && [ "${m:-0}" -ge 1 ] && ok "over UDP 514: a ProCurve port down and an Arista port down, read as switches" || bad "switch lines on 514: ProCurve $n, Arista $m ($(in_box 'ss -lun | grep 514; journalctl -u rsyslog -n 5 --no-pager' | tail -6))"
in_box 'sentora-elk-node switches' > "$OUT/sw-list.txt" 2>&1
grep -q "^lab: 4 switch(es)" "$OUT/sw-list.txt" && grep -q "192.0.2.11" "$OUT/sw-list.txt" && grep -q "AOS-Switch\|EOS" "$OUT/sw-list.txt" \
    && ok "sentora-elk-node switches: the group, each switch and what it last sent" || bad "switches list: $(head -6 "$OUT/sw-list.txt")"
in_box 'sentora-elk-node switches remove lab 192.0.2.10-12' > "$OUT/sw-rm.txt" 2>&1 && grep -q "Group lab: 1 switch(es) left" "$OUT/sw-rm.txt" && ! fw_has 514 192.0.2.11 udp && fw_has 514 "$GW" udp \
    && ok "sentora-elk-node switches remove: those three gone, the rest kept" || bad "switches remove: $(cat "$OUT/sw-rm.txt")"
# sFlow from a core switch (sentora-elk-node sflow on): UDP 6343 from its address only, decoded and summed per minute by
# the collector, then through the sflow pipeline into logs-sflow-default, which has its own keeping time and size cap
in_box "sentora-elk-node sflow on $GW" > "$OUT/sflow-on.txt" 2>&1 && grep -q "sflow destination .* 6343" "$OUT/sflow-on.txt" && grep -q "sflow sample 16384" "$OUT/sflow-on.txt" \
    && ok "sentora-elk-node sflow on: switched on, with the switch's lines" || bad "sflow on: $(tail -5 "$OUT/sflow-on.txt")"
for _ in $(seq 1 30); do in_box 'ss -lun | grep -q ":6343 "' && break; sleep 2; done
in_box 'systemctl is-active sentora-elk-sflow' | grep -qx active && in_box 'systemctl is-enabled sentora-elk-sflow-trim.timer' | grep -qx enabled \
    && ok "the collector runs, the size cap's timer is on" || bad "sflow service: $(in_box 'systemctl status sentora-elk-sflow --no-pager -n 8' | tail -8)"
fw_has 6343 "$GW" udp && ok "the firewall lets only that switch reach UDP 6343" || bad "no 6343/udp rule for $GW"
# (one datagram from inside the node itself, 127.0.0.1, which is not listed: refused)
docker cp "$REPO/tests/elk/sflowsend.py" "$NAME:/root/sflowsend.py"
in_box 'python3 -I /root/sflowsend.py 127.0.0.1 6343 1' > /dev/null 2>&1
# (the sums go once a minute, and Logstash was restarted: the switch keeps sending, as a real one does)
n=0
for _ in $(seq 1 60); do
    python3 -I "$REPO/tests/elk/sflowsend.py" "$IP" 6343 4 > /dev/null 2>&1
    sleep 5
    n=$(cnt 'logs-sflow-*' '{"query":{"bool":{"filter":[{"term":{"source.ip":"172.16.0.50"}},{"term":{"destination.port":443}},{"term":{"network.service":"tcp/443"}},{"term":{"observer.ip":"'"$GW"'"}},{"term":{"sflow.sampling_rate":16384}},{"term":{"network.vlan.id":"10"}}]}}}')
    [ "${n:-0}" -ge 1 ] && break
done
[ "${n:-0}" -ge 1 ] && ok "sFlow samples arrive summed per minute: from, to, service, VLAN, the switch's rate" || bad "no sFlow record ($(in_box 'cat /var/lib/sentora-elk-sflow/status.json; journalctl -u sentora-elk-sflow -n 5 --no-pager' | tail -6))"
b=$(es "'https://127.0.0.1:9200/logs-sflow-*/_search?size=1' -d '{\"query\":{\"term\":{\"network.service\":\"tcp/443\"}}}'" | sed -n 's/.*"bytes":\([0-9]*\).*/\1/p' | head -1)
[ -n "$b" ] && [ $((b % (1514 * 16384))) = 0 ] && ok "bytes are the sampled frames times the rate ($b)" || bad "sFlow bytes: $b"
[ "$(cnt 'logs-sflow-*' '{"query":{"bool":{"filter":[{"term":{"network.type":"ipv6"}},{"term":{"destination.port":53}},{"term":{"network.transport":"udp"}}]}}}')" -ge 1 ] \
    && ok "IPv6 in an expanded flow sample is read too" || bad "the IPv6 sample was not read"
es 'https://127.0.0.1:9200/logs-sflow-default/_settings' | grep -q '"name":"sentora-sflow"' && ok "sFlow has its own keeping time" || bad "logs-sflow-default is not under sentora-sflow"
in_box 'sentora-elk-node sflow' > "$OUT/sflow.txt" 2>&1
grep -q "$GW .*last sample: 20" "$OUT/sflow.txt" && grep -q "refused (not in the list): 127.0.0.1" "$OUT/sflow.txt" && grep -q "stored: [1-9]" "$OUT/sflow.txt" \
    && ok "sentora-elk-node sflow: the switch's last sample, what is stored, and the address it refused" || bad "sflow status: $(cat "$OUT/sflow.txt")"
in_box 'sentora-elk-node sources' | grep -q "^sflow  *on ($GW)   last sample: 20" && ok "sentora-elk-node sources lists sFlow with its last sample" || bad "sources has no sflow line"
in_box 'sentora-elk-node sflow keep 7' | grep -q "kept 7 days" && es 'https://127.0.0.1:9200/_ilm/policy/sentora-sflow' | grep -q '"min_age":"7d"' \
    && ok "sentora-elk-node sflow keep 7: its own keeping time changed" || bad "sflow keep did not change the policy"
in_box 'sentora-elk-node sflow cap 5' | grep -q "at most 5 GB" && [ "$(cnt 'logs-sflow-*' '{"query":{"match_all":{}}}')" -ge 1 ] \
    && ok "sentora-elk-node sflow cap 5: set, nothing deleted below it" || bad "sflow cap"
in_box 'sentora-elk-node sflow off' > /dev/null 2>&1; sleep 3
! in_box 'systemctl is-active sentora-elk-sflow' | grep -qx active && ! fw_has 6343 "$GW" udp && ok "sentora-elk-node sflow off: the collector stopped, the port closed" || bad "sflow off left it running or open"

# Switch MAC tables (sentora-elk-node mac-tables): a simulated switch (snmpsim, SNMPv3 SHA/AES, context "public") answers
# on UDP 1161; the reader learns its table on the first read, then a device appears and another moves; both are written,
# the new one alerts, and sentora-elk-node mac finds a device by MAC and by address
say "Switch MAC tables over SNMPv3"
mkdir -p "$W/snmp"; cp "$REPO/tests/elk/switch.snmprec" "$W/snmp/public.snmprec"; chmod 755 "$W/snmp"; chmod 644 "$W/snmp/public.snmprec"
docker rm -f elk-snmpsim > /dev/null 2>&1
docker run -d --name elk-snmpsim -v "$W/snmp:/data:ro" docker.io/library/python:3.13-slim sh -c 'pip install -q --no-cache-dir --root-user-action=ignore snmpsim==1.3.0 pysnmp==7.1.36 cryptography==51.0.1 && exec snmpsim-command-responder --process-user nobody --process-group nogroup --v3-engine-id auto --v3-user sentora-mac --v3-auth-key authpass123 --v3-auth-proto SHA --v3-priv-key privpass123 --v3-priv-proto AES --data-dir /data --cache-dir /tmp/snmpsim --agent-udpv4-endpoint=0.0.0.0:1161' > /dev/null
for _ in $(seq 1 60); do docker logs elk-snmpsim 2>&1 | grep -q "Listening at UDP/IPv4" && break; sleep 3; done
SW=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' elk-snmpsim)
in_box "printf 'x\nx\n' | sentora-elk-node mac-tables on sentora-mac auth=MD5 $SW" > "$OUT/mac-md5.txt" 2>&1
grep -q "MD5 and DES are not safe" "$OUT/mac-md5.txt" && ! in_box 'test -s /etc/sentora-elk/sources/mactable' && ok "mac-tables refuses MD5 authentication" || bad "mac-tables MD5: $(cat "$OUT/mac-md5.txt")"
in_box "printf 'short\nshort\n' | sentora-elk-node mac-tables on sentora-mac $SW" > "$OUT/mac-short.txt" 2>&1; grep -q "8 to 128 characters" "$OUT/mac-short.txt" && ok "mac-tables refuses a passphrase SNMPv3 can not use" || bad "mac-tables took a short passphrase"
in_box "printf 'authpass123\nprivpass123\n' | sentora-elk-node mac-tables on sentora-mac auth=SHA priv=AES context=public port=1161 $SW" > "$OUT/mac-on.txt" 2>&1
grep -q "^mac $SW .*MAC addresses (sw-edge-1)" "$OUT/mac-on.txt" && grep -q "snmpv3 user sentora-mac auth sha PASSPHRASE priv aes PASSPHRASE" "$OUT/mac-on.txt" \
    && ok "sentora-elk-node mac-tables on: the switch read over SNMPv3, with its lines for the switch" || bad "mac-tables on: $(cat "$OUT/mac-on.txt"; docker logs elk-snmpsim 2>&1 | tail -5)"
in_box 'stat -c "%a %U:%G" /etc/sentora-elk-reader/snmp.json; ls /var/lib/sentora-elk-reader/snmp/' > "$OUT/mac-files.txt" 2>&1
grep -qx "640 root:sentora-elk-reader" "$OUT/mac-files.txt" && ! grep -q "snmp.conf" "$OUT/mac-files.txt" && ! in_box 'ps -eo args' | grep -q "authpass123" \
    && ok "the passphrases: in a file of root and the reader alone, net-snmp's copy deleted after each read, never on a command line" || bad "snmp files: $(cat "$OUT/mac-files.txt")"
n=$(waitcnt 'logs-mactable-*' '{"query":{"match_all":{}}}' 19)
[ "${n:-0}" = 19 ] && [ "$(cnt 'logs-mactable-*' '{"query":{"term":{"mac.new":true}}}')" = 0 ] && ok "the first read learns 19 devices, none of them counted as new" || bad "first read: $n records"
[ "$(cnt 'logs-mactable-*' '{"query":{"bool":{"filter":[{"term":{"source.mac":"02-11-22-33-44-01"}},{"term":{"source.ip":"172.16.5.40"}},{"term":{"observer.name":"sw-edge-1"}},{"term":{"observer.ingress.interface.name":"1"}},{"term":{"observer.ingress.interface.alias":"office 1"}},{"term":{"observer.ingress.vlan.id":"10"}},{"term":{"mac.uplink":false}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-mactable-*' '{"query":{"bool":{"filter":[{"term":{"observer.ingress.interface.name":"24"}},{"term":{"mac.uplink":true}}]}}}')" = 15 ] \
    && [ "$(cnt 'logs-mactable-*' '{"query":{"bool":{"filter":[{"term":{"source.mac":"02-11-22-33-44-03"}},{"term":{"observer.ingress.vlan.id":"20"}}]}}}')" = 1 ] \
    && ok "each device: switch, port and its name, VLAN, its address from ARP; the link to the core marked as one" || bad "mactable fields: $(es "'https://127.0.0.1:9200/logs-mactable-*/_search?size=2'" | head -c 900)"
# (a device plugged in on port 5, and 02-11-22-33-44-02 moved from port 2 to port 4)
sed -i 's/^\(1.3.6.1.2.1.17.7.1.2.2.1.2.10.2.17.34.51.68.2\)|2|2$/\1|2|4/' "$W/snmp/public.snmprec"
printf '%s\n' '1.3.6.1.2.1.17.7.1.2.2.1.2.10.2.170.187.204.221.238|2|5' >> "$W/snmp/public.snmprec"
sort -t'|' -k1,1V "$W/snmp/public.snmprec" -o "$W/snmp/public.snmprec"
in_box 'sentora-elk-node mac-tables' > "$OUT/mac-status.txt" 2>&1
grep -q "^mac $SW .*20 MAC addresses" "$OUT/mac-status.txt" && grep -q "SNMPv3 user: sentora-mac (SHA, AES, context public)" "$OUT/mac-status.txt" \
    && ok "sentora-elk-node mac-tables: the user, each switch and a fresh read" || bad "mac-tables status: $(cat "$OUT/mac-status.txt")"
n=$(waitcnt 'logs-mactable-*' '{"query":{"bool":{"must_not":{"term":{"event.action":"mac-seen"}}}}}' 2)
[ "$(cnt 'logs-mactable-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"mac-new"}},{"term":{"source.mac":"02-AA-BB-CC-DD-EE"}},{"term":{"observer.ingress.interface.name":"5"}},{"term":{"mac.new":true}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-mactable-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"mac-moved"}},{"term":{"source.mac":"02-11-22-33-44-02"}},{"term":{"mac.moved_from":"2"}},{"term":{"observer.ingress.interface.name":"4"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-mactable-*' '{"query":{"match_all":{}}}')" = 21 ] \
    && ok "a new device and a moved one are written; the 18 that stayed are not written again" || bad "second read: $n changes, $(cnt 'logs-mactable-*' '{"query":{"match_all":{}}}') records"
in_box 'sentora-elk-node mac 02:11:22:33:44:02' > "$OUT/mac-find.txt" 2>&1; in_box 'sentora-elk-node mac 172.16.5.40' >> "$OUT/mac-find.txt" 2>&1
grep -q 'now:   sw-edge-1 (.*) port 4 "office 4" VLAN 10' "$OUT/mac-find.txt" && grep -q 'before: sw-edge-1 (.*) port 2 "office 2" VLAN 10' "$OUT/mac-find.txt" \
    && grep -q '^02-11-22-33-44-01  (172.16.5.40)' "$OUT/mac-find.txt" && ok "sentora-elk-node mac: where a device is now and was before, by MAC or by address" || bad "mac lookup: $(cat "$OUT/mac-find.txt")"
in_box 'sentora-elk-node alerts' > "$OUT/mac-alerts.txt" 2>&1
grep -q "New device 02-AA-BB-CC-DD-EE on sw-edge-1 port 5 (office 5)" "$OUT/mac-alerts.txt" && ! grep -q "New device 02-11-22-33-44" "$OUT/mac-alerts.txt" \
    && ok "alert: the device never seen before (and none for the ones learnt on the first read)" || bad "mac alert: $(grep -i "device" "$OUT/mac-alerts.txt" | head -5)"
in_box 'sentora-elk-node alerts set mac_skip 02-aa-bb' > /dev/null 2>&1
! in_box 'sentora-elk-node alerts' | grep -q "New device 02-AA-BB-CC-DD-EE" && ok "alerts set mac_skip 02-aa-bb leaves that maker's devices out" || bad "mac_skip did not leave it out"
in_box 'sentora-elk-node alerts set mac_skip' > /dev/null 2>&1
in_box 'sentora-elk-node sources' | grep -q "^mac-tables on (1 switch(es))   read every 15 minutes, last change: 20" && ok "sentora-elk-node sources lists the MAC tables" || bad "sources has no mac-tables line"
in_box 'sentora-elk-node mac-tables off' > /dev/null 2>&1
! in_box 'test -s /etc/sentora-elk/sources/mactable || test -s /etc/sentora-elk-reader/snmp.json' && in_box 'sentora-elk-node sources' | grep -q "^mac-tables off" \
    && ok "sentora-elk-node mac-tables off: the user and passphrases gone" || bad "mac-tables off left its settings"
docker rm -f elk-snmpsim > /dev/null 2>&1
# Active Directory: a domain controller's Winlogbeat on 6518 (TLS both ways); Filebeat stands in for it (the same protocol)
in_box "sentora-elk-node windows $GW" > "$OUT/windows-on.txt" 2>&1 && grep -q "sentora-dc-$GW.ps1" "$OUT/windows-on.txt" && ok "sentora-elk-node windows: switched on, with the setup script" || bad "windows on: $(tail -5 "$OUT/windows-on.txt")"
in_box "stat -c %a /root/sentora-dc-$GW.ps1" | grep -qx 600 && in_box "grep -q 'BEGIN PRIVATE KEY' /root/sentora-dc-$GW.ps1 && grep -q ':6518' /root/sentora-dc-$GW.ps1" \
    && ok "the setup script holds the DC's key and is root's alone" || bad "the setup script: $(in_box "ls -la /root/sentora-dc-$GW.ps1")"
in_box "cat /root/sentora-dc-$GW.ps1" > "$W/dc.ps1"
if command -v pwsh > /dev/null; then
    pwsh -NoProfile -Command "\$e=\$null; \$t=\$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$W/dc.ps1',[ref]\$t,[ref]\$e); if(\$e){\$e | ForEach-Object { \$_.Message }; exit 1}" > "$OUT/ps1-parse.txt" 2>&1 \
        && ok "the setup script is valid PowerShell" || bad "PowerShell: $(head -3 "$OUT/ps1-parse.txt")"
fi
fw_has 6518 "$GW" && ok "the firewall lets only that DC reach 6518" || bad "no 6518 rule for $GW"
in_box "cat /etc/sentora-elk/sources/dc-$GW.crt" > "$W/dc.crt"; in_box "cat /etc/sentora-elk/sources/dc-$GW.key" > "$W/dc.key"
# (a certificate of the DCs' own authority, but made for another address)
in_box 'cd /root && openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout dcx.key -out dcx.csr -subj /CN=sentora-dc-192.0.2.77 2> /dev/null && printf "extendedKeyUsage=clientAuth\n" > dcx.ext && openssl x509 -req -in dcx.csr -CA /etc/sentora-elk/sources/windows-ca.crt -CAkey /etc/sentora-elk/sources/windows-ca.key -CAcreateserial -out dcx.crt -days 2 -extfile dcx.ext 2> /dev/null'
in_box 'cat /root/dcx.crt' > "$W/dcx.crt"; in_box 'cat /root/dcx.key' > "$W/dcx.key"
python3 -I "$REPO/tests/elk/winevents.py" > "$W/winevents.ndjson"
fbsend() { # name cert key [events]: Filebeat on the runner (the node sees the gateway's address), sending the test events to 6518
    mkdir -p "$W/fb-$1"; cp "$W/node-ca.crt" "$W/fb-$1/"; cp "${4:-$W/winevents.ndjson}" "$W/fb-$1/winevents.ndjson"; cp "$2" "$W/fb-$1/c.crt"; cp "$3" "$W/fb-$1/c.key"
    printf 'filebeat.inputs:\n  - type: filestream\n    id: dc\n    paths: ["/data/winevents.ndjson"]\n    parsers:\n      - ndjson: {target: "", overwrite_keys: true}\noutput.logstash:\n  hosts: ["%s:6518"]\n  ssl.enabled: true\n  ssl.verification_mode: full\n  ssl.certificate_authorities: ["/data/node-ca.crt"]\n  ssl.certificate: "/data/c.crt"\n  ssl.key: "/data/c.key"\nlogging.level: warning\n' "$IP" > "$W/fb-$1/fb.yml"
    chmod 644 "$W/fb-$1"/*
    docker rm -f "elk-fb-$1" > /dev/null 2>&1
    docker run -d --name "elk-fb-$1" --network host --user root -v "$W/fb-$1:/data" docker.elastic.co/beats/filebeat:9.5.6 filebeat -c /data/fb.yml --strict.perms=false --path.data /tmp/fbd > /dev/null
}
for _ in $(seq 1 60); do in_box 'ss -ltn | grep -q ":6518 "' && break; sleep 3; done
fbsend dc "$W/dc.crt" "$W/dc.key"
n=$(waitcnt 'logs-windows-*' '{"query":{"match_all":{}}}' 24)
[ "$n" = 24 ] && ok "the domain controller's 24 events arrived" || bad "windows events: $n of 24 ($(docker logs elk-fb-dc 2>&1 | grep -i -m3 -e error -e fail))"
docker rm -f elk-fb-dc > /dev/null 2>&1
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"locked-out"}},{"term":{"user.name":"mlee"}},{"term":{"windows.from":"PC-31"}}]}}}')" = 1 ] && ok "a lockout with its account and computer" || bad "the lockout was not read"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"group.name":"Domain Admins"}},{"term":{"windows.member":"Eve Example"}},{"term":{"windows.admin_group":true}},{"term":{"user.name":"admin.rb"}}]}}}')" = 1 ] && ok "a change to Domain Admins: who, whom, an admin group" || bad "the admin group change was not read"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"logon-failed"}},{"term":{"windows.reason":"wrong password"}},{"term":{"source.ip":"203.0.113.9"}}]}}}')" = 3 ] && ok "failed logons with why and from where" || bad "failed logons not read"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"windows.logon_kind":"remote desktop"}},{"term":{"windows.off_hours":true}},{"term":{"windows.weekday":"7 Sun"}},{"term":{"windows.hour_n":3}}]}}}')" = 1 ] && ok "a remote desktop logon on Sunday at 3, outside working hours" || bad "the office time was not worked out"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"user.name":"dwm-1"}},{"term":{"windows.system_account":true}}]}}}')" = 1 ] \
  && [ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"user.name":"akhan"}},{"term":{"windows.system_account":false}}]}}}')" = 2 ] \
  && ok "Windows' own DWM-1 is marked as a system account, a person (akhan: a keyboard logon and a Kerberos ticket) is not" || bad "system accounts: $(es "'https://127.0.0.1:9200/logs-windows-*/_search?q=user.name:dwm-1&filter_path=hits.hits._source.windows'")"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"gpo-changed"}}]}}}')" = 1 ] && [ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"log-cleared"}},{"term":{"user.name":"admin.rb"}}]}}}')" = 1 ] && ok "a Group Policy change and a cleared log" || bad "GPO change or cleared log not read"
# (processes with their command line, services, a scheduled task, PowerShell, admin rights at logon)
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"process-started"}},{"term":{"process.name":"ntdsutil.exe"}},{"wildcard":{"process.command_line":"*ifm*"}},{"term":{"process.parent.name":"cmd.exe"}},{"term":{"process.pid":6700}}]}}}')" = 1 ] \
    && ok "a process with its command line and parent" || bad "4688: $(es "'https://127.0.0.1:9200/logs-windows-*/_search?q=event.code:4688&filter_path=hits.hits._source.process'")"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"service-installed"}},{"term":{"service.name":"PSEXESVC"}},{"term":{"user.name":"admin.rb"}},{"term":{"windows.service_account":"LocalSystem"}}]}}}')" = 2 ] \
    && ok "a service installed, from the Security and the System log, with who and its account" || bad "4697/7045: $(es "'https://127.0.0.1:9200/logs-windows-*/_search?q=event.action:service-installed&filter_path=hits.hits._source'")"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"task-created"}},{"wildcard":{"windows.task_command":"*cmd.exe /c*x.bat*"}}]}}}')" = 1 ] \
    && ok "a scheduled task with the command it runs" || bad "4698: $(es "'https://127.0.0.1:9200/logs-windows-*/_search?q=event.code:4698&filter_path=hits.hits._source.windows'")"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"powershell-script"}},{"term":{"powershell.suspicious":true}},{"wildcard":{"powershell.file.script_block_text":"*DownloadString*"}},{"term":{"user.name":"admin.rb"}}]}}}')" = 1 ] \
    && ok "a suspicious PowerShell script block, searchable" || bad "4104: $(es "'https://127.0.0.1:9200/logs-windows-*/_search?q=event.code:4104&filter_path=hits.hits._source'")"
[ "$(cnt 'logs-windows-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"admin-logon"}},{"term":{"user.name":"admin.rb"}},{"term":{"windows.system_account":false}}]}}}')" = 1 ] \
    && ok "admin rights at logon (4672)" || bad "4672 not read"
in_box 'sentora-elk-node alerts set rdp_from 10.0.1.0/24' | grep -q "rdp_from = 10.0.1.0/24" && ok "sentora-elk-node alerts set rdp_from: where remote desktop may come from" || bad "alerts set rdp_from"
in_box 'sentora-elk-node alerts' > "$OUT/ad-alerts.txt" 2>&1
grep -q "mlee is locked out" "$OUT/ad-alerts.txt" && grep -q "Eve Example was added to Domain Admins" "$OUT/ad-alerts.txt" && grep -q "security log of dc01 was cleared" "$OUT/ad-alerts.txt" \
    && ok "a lockout, a new Domain Admin and a cleared log are alerts" || bad "AD alerts: $(grep -i -e ad- -e locked "$OUT/ad-alerts.txt" | head -5)"
grep -q "audit policy of dc01 was changed" "$OUT/ad-alerts.txt" && grep -q "Remote desktop to dc01 from 172.16.9.44" "$OUT/ad-alerts.txt" && ! grep -q "from 10.0.1.25" "$OUT/ad-alerts.txt" \
    && ! grep -q "olduser is locked out" "$OUT/ad-alerts.txt" \
    && ok "an audit policy change and remote desktop from elsewhere alert; a switched-off account's lockout does not" || bad "new AD alerts: $(grep -i -e audit -e remote -e olduser "$OUT/ad-alerts.txt" | head -5)"
fbsend wrongip "$W/dcx.crt" "$W/dcx.key"; fbsend other "$W/other.crt" "$W/other.key"
sleep 30; docker rm -f elk-fb-wrongip elk-fb-other > /dev/null 2>&1; es -X POST 'https://127.0.0.1:9200/logs-windows-*/_refresh' > /dev/null 2>&1
[ "$(cnt 'logs-windows-*' '{"query":{"match_all":{}}}')" = 24 ] && ok "6518 takes nothing with another address's or another authority's certificate" || bad "6518 took events it should not have"
# The DC's DNS questions (sentora-elk-node windows-dns): Filebeat with the very settings of the DC's script (its paths made
# Linux ones), reading a DNS debug log; then the DNS server starts its full log again, which must send nothing twice
say "Active Directory: a DC's DNS questions"
in_box 'sentora-elk-node windows-dns 192.0.2.99' > "$OUT/dcdns-nodc.txt" 2>&1; R=$?
in_box "sentora-elk-node windows-dns $GW 'C:\\x'\"'\"';evil'" > "$OUT/dcdns-badpath.txt" 2>&1; R2=$?
[ $R -ne 0 ] && grep -q "is not a domain controller here yet" "$OUT/dcdns-nodc.txt" && [ $R2 -ne 0 ] && grep -q "a plain Windows path" "$OUT/dcdns-badpath.txt" \
    && ok "windows-dns refuses an address that is not a DC here, and a path that is not a plain one" || bad "windows-dns refusals: $(cat "$OUT/dcdns-nodc.txt" "$OUT/dcdns-badpath.txt" | head -4)"
in_box "sentora-elk-node windows-dns $GW" > "$OUT/dcdns-on.txt" 2>&1
in_box "stat -c %a /root/sentora-dcdns-$GW.ps1" | grep -qx 600 && grep -q "sentora-dcdns-$GW.ps1" "$OUT/dcdns-on.txt" \
    && ok "sentora-elk-node windows-dns: switched on, with the DC's Filebeat script (root's alone)" || bad "windows-dns on: $(tail -5 "$OUT/dcdns-on.txt")"
in_box "cat /root/sentora-dcdns-$GW.ps1" > "$W/dcdns.ps1"
if command -v pwsh > /dev/null; then
    pwsh -NoProfile -Command "\$e=\$null; \$t=\$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$W/dcdns.ps1',[ref]\$t,[ref]\$e); if(\$e){\$e | ForEach-Object { \$_.Message }; exit 1}" > "$OUT/ps1-dns-parse.txt" 2>&1 \
        && ok "the DNS setup script is valid PowerShell" || bad "PowerShell (DNS): $(head -3 "$OUT/ps1-dns-parse.txt")"
fi
mkdir -p "$W/fb-dns"; cp "$W/node-ca.crt" "$W/fb-dns/sentora-elk-ca.crt"; cp "$W/dc.crt" "$W/fb-dns/sentora-dc.crt"; cp "$W/dc.key" "$W/fb-dns/sentora-dc.key"
sed -n "/^\$yml = @'\$/,/^'@\$/p" "$W/dcdns.ps1" | sed -e '1d;$d' -e 's#SENTORA_DIR\\#/data/#g' -e 's#C:\\DNSLogs\\dns.log#/data/dns.log#' -e 's#C:\\ProgramData\\filebeat\\logs#/tmp/fblogs#' > "$W/fb-dns/fb.yml"
dnslog() { # the DNS server's own header (more than 1 KB, its first line with the time), then the lines given
    printf 'DNS Server log file creation at %s\r\nLog file wrap at %s\r\n\r\nMessage logging key (for packets - other items use a subset of these fields):\r\n' "$1" "$1"
    for i in $(seq 1 30); do printf '\tField #  Information         Values\r\n\t-------  -----------         ------\r\n'; done
    printf '\r\n'; shift; printf '%s\r\n' "$@"
}
T1="12/14/2026 12:23:18 PM"
dnslog "$T1" "$T1 1DE0 PACKET  000001BDFD0DFDC0 UDP Rcv 172.16.1.55     c8a8   Q [0001   D   NOERROR] A      (5)fonts(7)gstatic(3)com(0)" \
    "$T1 1DE0 PACKET  000001BDFD0DFDC0 UDP Snd 172.16.1.55     c8a8 R Q [8081   DR  NOERROR] A      (5)fonts(7)gstatic(3)com(0)" \
    "$T1 0F14 PACKET  000001BDFD0D1230 TCP Rcv 172.16.1.61     1a2b   Q [0001   D   NOERROR] AAAA   (9)lcs-ulecs(5)adobe(2)io(0)" \
    "$T1 0F14 PACKET  000001BDFD0D1230 UDP Rcv 172.16.1.62     1a2c   Q [0001   D   NOERROR] 65     (3)www(6)google(3)com(0)" \
    "$T1 0F14 PACKET  000001BDFD0D1230 UDP Rcv $GW     1a2d   Q [0001   D   NOERROR] A      (3)www(7)example(3)com(0)" \
    "$T1 0F14 EVENT   The DNS server has started." > "$W/fb-dns/dns.log"
chmod 755 "$W/fb-dns"; chmod 644 "$W/fb-dns"/*
docker rm -f elk-fb-dns > /dev/null 2>&1
docker run -d --name elk-fb-dns --hostname HEMDC1 --network host --user root -v "$W/fb-dns:/data" docker.elastic.co/beats/filebeat:9.5.6 filebeat -c /data/fb.yml --strict.perms=false --path.data /tmp/fbd > /dev/null
n=$(waitcnt 'logs-dnsquery-*' '{"query":{"match_all":{}}}' 4)
[ "$n" = 4 ] && ok "the DC's 4 questions arrived (the answers it sent and its other lines left on the DC)" || bad "DNS questions: $n of 4 ($(docker logs elk-fb-dns 2>&1 | grep -i -m3 -e error -e fail))"
[ "$(cnt 'logs-dnsquery-*' '{"query":{"bool":{"filter":[{"wildcard":{"dns.question.name":"*gstatic.com"}},{"term":{"source.ip":"172.16.1.55"}},{"term":{"dns.question.type":"A"}},{"term":{"network.transport":"udp"}},{"term":{"observer.name":"hemdc1"}},{"term":{"observer.ip":"'"$GW"'"}},{"term":{"dns.question.registered_domain":"gstatic.com"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-dnsquery-*' '{"query":{"bool":{"filter":[{"term":{"dns.question.name":"lcs-ulecs.adobe.io"}},{"term":{"network.transport":"tcp"}},{"term":{"dns.question.type":"AAAA"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-dnsquery-*' '{"query":{"bool":{"filter":[{"term":{"dns.question.type":"65"}},{"term":{"source.ip":"172.16.1.62"}}]}}}')" = 1 ] \
    && ok "dns.question.name:*gstatic.com finds the PC (172.16.1.55): its name rebuilt, its type, UDP or TCP, which DC" || bad "DNS fields: $(es "'https://127.0.0.1:9200/logs-dnsquery-*/_search?size=2'" | head -c 900)"
[ "$(cnt 'logs-dnsquery-*' '{"query":{"bool":{"filter":[{"term":{"tags":"forwarded"}},{"term":{"source.ip":"'"$GW"'"}}]}}}')" = 1 ] && [ "$(cnt 'logs-dnsquery-*' '{"query":{"term":{"tags":"forwarded"}}}')" = 1 ] \
    && ok "a question from a DC is kept, tagged forwarded" || bad "forwarded: $(cnt 'logs-dnsquery-*' '{"query":{"term":{"tags":"forwarded"}}}')"
[ "$(cnt 'logs-dnsquery-*' '{"query":{"range":{"@timestamp":{"gte":"2026-12-14T12:23:18Z","lte":"2026-12-14T12:23:18Z"}}}}')" = 4 ] && [ "$(cnt 'logs-windows-*' '{"query":{"match_all":{}}}')" = 24 ] \
    && ok "each question at the DC's own time (Filebeat says its zone), none among Active Directory's events" || bad "DNS time: $(es "'https://127.0.0.1:9200/logs-dnsquery-*/_search?size=1&_source=@timestamp'" | head -c 300)"
es 'https://127.0.0.1:9200/logs-dnsquery-default/_settings' | grep -q '"name":"sentora-dnsquery"' && es 'https://127.0.0.1:9200/_ilm/policy/sentora-dnsquery' | grep -q '"min_age":"14d"' \
    && ok "the DNS questions are kept 14 days" || bad "DNS keeping time"
# (the log is full: the DNS server starts it again, with its header and new lines only)
T2="12/14/2026 12:40:02 PM"
dnslog "$T2" "$T2 1DE0 PACKET  000001BDFD0DFDC0 UDP Rcv 172.16.1.70     d001   Q [0001   D   NOERROR] A      (4)mail(6)google(3)com(0)" \
    "$T2 1DE0 PACKET  000001BDFD0DFDC0 UDP Rcv 172.16.1.71     d002   Q [0001   D   NOERROR] A      (3)www(9)wikipedia(3)org(0)" > "$W/dns-new.log"
cat "$W/dns-new.log" > "$W/fb-dns/dns.log"
n=$(waitcnt 'logs-dnsquery-*' '{"query":{"match_all":{}}}' 6); sleep 20; es -X POST 'https://127.0.0.1:9200/logs-dnsquery-*/_refresh' > /dev/null 2>&1
[ "$(cnt 'logs-dnsquery-*' '{"query":{"match_all":{}}}')" = 6 ] && [ "$(cnt 'logs-dnsquery-*' '{"query":{"term":{"source.ip":"172.16.1.70"}}}')" = 1 ] && [ "$(cnt 'logs-dnsquery-*' '{"query":{"term":{"source.ip":"172.16.1.55"}}}')" = 1 ] \
    && ok "the log started again: its new questions read, nothing sent twice" || bad "DNS log started again: $(cnt 'logs-dnsquery-*' '{"query":{"match_all":{}}}') questions, expected 6"
in_box 'sentora-elk-node sources' | grep -q "^dc-dns  *on ($GW)   last: 2026-12-14T12:40" && ok "sentora-elk-node sources lists the DC's DNS questions" || bad "sources has no dc-dns line: $(in_box 'sentora-elk-node sources' | grep dc-dns)"
in_box "sentora-elk-node windows-dns off $GW" > /dev/null 2>&1; sleep 20
printf '%s\r\n' "$T2 1DE0 PACKET  000001BDFD0DFDC0 UDP Rcv 172.16.1.72     d003   Q [0001   D   NOERROR] A      (3)www(3)off(4)test(0)" >> "$W/fb-dns/dns.log"
sleep 30; docker rm -f elk-fb-dns > /dev/null 2>&1; es -X POST 'https://127.0.0.1:9200/logs-dnsquery-*/_refresh' > /dev/null 2>&1
[ "$(cnt 'logs-dnsquery-*' '{"query":{"match_all":{}}}')" = 6 ] && in_box 'sentora-elk-node sources' | grep -q '^dc-dns  *off' && fw_has 6518 "$GW" \
    && in_box 'grep -q "dns = \[\]" /etc/logstash/sources.d/windows.conf' \
    && ok "windows-dns off: that DC's questions are no longer taken (its events still are)" || bad "windows-dns off: $(cnt 'logs-dnsquery-*' '{"query":{"match_all":{}}}') questions"
# The web filter's searches of the DNS questions (sentora-elk-node dnsquery-api): the runner plays the web filter, through
# the door on 6522 with the key made for it (read logs-dnsquery-* only), checking the node's certificate with its authority
say "DNS questions for the web filter (sentora-elk-node dnsquery-api: a door on 6522, a key that reads logs-dnsquery-* only)"
in_box 'sentora-elk-node dnsquery-api 192.0.2.300' > "$OUT/dqa-bad.txt" 2>&1; R=$?
in_box "sentora-elk-node dnsquery-api $GW 0" > "$OUT/dqa-bad2.txt" 2>&1; R2=$?
[ "$R" = 2 ] && [ "$R2" = 2 ] && ok "dnsquery-api refuses a wrong address and a wrong number of days" || bad "dnsquery-api refusals: $R $R2"
in_box "sentora-elk-node dnsquery-api $GW 30" > "$OUT/dqa-on.txt" 2>&1
K1=$(grep -E '^        [A-Za-z0-9+/=_-]{20,400}$' "$OUT/dqa-on.txt" | tr -d ' ' | head -1)
[ -n "$K1" ] && grep -q "URL:  https://$IP:6522" "$OUT/dqa-on.txt" && grep -q "Check (through the door, with this key): " "$OUT/dqa-on.txt" \
    && ok "sentora-elk-node dnsquery-api: the URL, the node's authority and the key, and its own check through the door" || bad "dnsquery-api on: $(grep -v -E '^        [A-Za-z0-9+/=_-]{20,}$' "$OUT/dqa-on.txt" | tail -6)"
fw_has 6522 "$GW" && ok "the firewall lets only that web filter reach 6522" || bad "no 6522 rule for $GW"
dq() { # METHOD PATH [BODY] [KEY]: the web filter's request (TLS checked with the node's authority); prints the body then the code
    curl -sS -m 20 --cacert "$W/node-ca.crt" -X "$1" -H "Authorization: ApiKey ${4:-$K1}" -H 'Content-Type: application/json' ${3:+-d "$3"} -w '\n%{http_code}' "https://$IP:6522$2" 2>&1
}
r=$(dq GET '/logs-dnsquery-*/_count')
[ "$(printf '%s' "$r" | tail -1)" = 200 ] && printf '%s' "$r" | grep -q '"count":6' && ok "the web filter's key counts the 6 DNS questions through the door" || bad "door count: $(printf '%s' "$r" | head -c 300)"
r=$(dq POST '/logs-dnsquery-*/_search?size=5' '{"query":{"bool":{"filter":[{"wildcard":{"dns.question.name":"*gstatic.com"}},{"range":{"@timestamp":{"gte":"2026-12-14T12:00:00Z"}}}]}},"_source":["source.ip","observer.ip","dns.question.name"]}')
printf '%s' "$r" | grep -q '"ip":"172.16.1.55"' && printf '%s' "$r" | grep -q "\"ip\":\"$GW\"" \
    && ok "its search finds the PC behind *gstatic.com (172.16.1.55) and which DC it asked (observer.ip)" || bad "door search: $(printf '%s' "$r" | head -c 400)"
r1=$(dq POST '/logs-windows-*/_search' '{}' | tail -1); r2=$(dq GET '/logs-dnsquery-*/_search/../../_security/_authenticate' | tail -1)
r3=$(dq POST '/logs-dnsquery-*/_delete_by_query' '{"query":{"match_all":{}}}' | tail -1); r4=$(dq DELETE '/logs-dnsquery-*/_search' | tail -1)
r5=$(curl -sS -m 20 --cacert "$W/node-ca.crt" -u "elastic:$(in_box 'cat /etc/sentora-elk/elastic.pw')" -w '\n%{http_code}' "https://$IP:6522/logs-dnsquery-*/_count" 2>&1 | tail -1)
r6=$(dq GET '/logs-dnsquery-*,logs-windows-default/_search' | tail -1)
[ "$r1" = 403 ] && [ "$r2" = 403 ] && [ "$r3" = 403 ] && [ "$r4" = 405 ] && [ "$r5" = 401 ] && [ "$r6" = 403 ] && [ "$(cnt 'logs-dnsquery-*' '{"query":{"match_all":{}}}')" = 6 ] \
    && ok "the door passes nothing else: other data, other paths, deleting, a password, a second index with the key" || bad "door refusals: $r1 $r2 $r3 $r4 $r5 $r6"
in_box "curl -sS -m 10 --cacert /etc/sentora-elk/ca.crt -H 'Authorization: ApiKey $K1' https://$IP:6522/logs-dnsquery-*/_count" > "$OUT/dqa-other.txt" 2>&1
grep -q '"count"' "$OUT/dqa-other.txt" && bad "the door answered an address that is not allowed" || ok "the door does not answer another address (even past the firewall)"
in_box "curl -sS -m 10 --cacert /etc/sentora-elk/http_ca.crt -H 'Authorization: ApiKey $K1' -w '\n%{http_code}' https://127.0.0.1:9200/_cat/indices" | tail -1 | grep -qx 403 \
    && es "'https://127.0.0.1:9200/_security/api_key?name=sentora-dnsquery-read-*'" | grep -q '"cluster":\[\],"indices":\[{"names":\["logs-dnsquery-\*"\],"privileges":\["read"\]' \
    && ok "the key itself reads logs-dnsquery-* only, with no cluster rights" || bad "key rights: $(es "'https://127.0.0.1:9200/_security/api_key?name=sentora-dnsquery-read-*'" | head -c 400)"
in_box 'sentora-elk-node sources' | grep -qE "^dnsq-api  *on \($GW\)   key until: $(date -u -d '+30 days' +%Y-%m-%d)" && ok "sentora-elk-node sources lists the door and until when its key works" || bad "sources: $(in_box 'sentora-elk-node sources' | grep dnsq)"
in_box "sentora-elk-node dnsquery-api $GW" > "$OUT/dqa-again.txt" 2>&1
K2=$(grep -E '^        [A-Za-z0-9+/=_-]{20,400}$' "$OUT/dqa-again.txt" | tr -d ' ' | head -1)
[ -n "$K2" ] && [ "$K2" != "$K1" ] && [ "$(dq GET '/logs-dnsquery-*/_count' '' "$K2" | tail -1)" = 200 ] && [ "$(dq GET '/logs-dnsquery-*/_count' '' "$K1" | tail -1)" = 401 ] \
    && ok "running it again makes a new key and takes the old one back" || bad "new key: $(dq GET '/logs-dnsquery-*/_count' '' "$K1" | tail -1)"
in_box 'sentora-elk-node dnsquery-api off' > /dev/null 2>&1
! fw_has 6522 "$GW" && ! in_box 'systemctl is-active --quiet sentora-elk-dnsapi' && [ "$(in_box "curl -sS -m 10 --cacert /etc/sentora-elk/http_ca.crt -H 'Authorization: ApiKey $K2' -o /dev/null -w '%{http_code}' https://127.0.0.1:9200/logs-dnsquery-*/_count")" = 401 ] \
    && in_box 'sentora-elk-node sources' | grep -q '^dnsq-api  *off' && ok "dnsquery-api off: the door shut, its rule gone, its key taken back" || bad "dnsquery-api off"
# Windows member servers: the same Winlogbeat and port, their own certificate (sentora-srv-), stored apart from the DCs'
# (the runner has one address: the DC is switched off for this and on again after)
in_box "sentora-elk-node windows-server $GW" > "$OUT/srv-dc.txt" 2>&1; R=$?
[ $R -ne 0 ] && grep -q "is a domain controller here" "$OUT/srv-dc.txt" \
    && ok "windows-server refuses an address that is a DC here" || bad "windows-server on a DC: $(cat "$OUT/srv-dc.txt")"
in_box "sentora-elk-node windows off $GW" > /dev/null 2>&1
in_box "sentora-elk-node windows-server $GW" > "$OUT/srv-on.txt" 2>&1 && grep -q "sentora-srv-$GW.ps1" "$OUT/srv-on.txt" && in_box "stat -c %a /root/sentora-srv-$GW.ps1" | grep -qx 600 \
    && in_box "grep -q 'event_id: 7031, 7034, 7011, 7045, 41, 6008, 1001' /root/sentora-srv-$GW.ps1 && grep -q 'LogonType: \"3\"' /root/sentora-srv-$GW.ps1 && grep -q 'on this server' /root/sentora-srv-$GW.ps1" \
    && ok "sentora-elk-node windows-server: switched on, with its setup script (the servers' events)" || bad "windows-server on: $(tail -5 "$OUT/srv-on.txt")"
if command -v pwsh > /dev/null; then
    in_box "cat /root/sentora-srv-$GW.ps1" > "$W/srv.ps1"
    pwsh -NoProfile -Command "\$e=\$null; \$t=\$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$W/srv.ps1',[ref]\$t,[ref]\$e); if(\$e){\$e | ForEach-Object { \$_.Message }; exit 1}" > "$OUT/srv-ps1-parse.txt" 2>&1 \
        && ok "the server's setup script is valid PowerShell" || bad "PowerShell: $(head -3 "$OUT/srv-ps1-parse.txt")"
fi
fw_has 6518 "$GW" && ok "the firewall lets the server reach 6518" || bad "no 6518 rule for the server $GW"
in_box "cat /etc/sentora-elk/sources/srv-$GW.crt" > "$W/srv.crt"; in_box "cat /etc/sentora-elk/sources/srv-$GW.key" > "$W/srv.key"
python3 -I "$REPO/tests/elk/srvevents.py" > "$W/srvevents.ndjson"
for _ in $(seq 1 60); do in_box 'ss -ltn | grep -q ":6518 "' && break; sleep 3; done
fbsend srv "$W/srv.crt" "$W/srv.key" "$W/srvevents.ndjson"
n=$(waitcnt 'logs-winserver-*' '{"query":{"match_all":{}}}' 14)
[ "$n" = 14 ] && [ "$(cnt 'logs-windows-*' '{"query":{"match_all":{}}}')" = 24 ] && ok "the server's 14 events arrived, apart from Active Directory's" || bad "server events: $n of 14 ($(docker logs elk-fb-srv 2>&1 | grep -i -m3 -e error -e fail))"
docker rm -f elk-fb-srv > /dev/null 2>&1
[ "$(cnt 'logs-winserver-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"blue-screen"}},{"term":{"windows.bugcheck":"0x000000d1"}},{"term":{"host.name":"fs01"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-winserver-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"unexpected-restart"}},{"term":{"windows.bugcheck":"0x000000d1"}}]}}}')" = 1 ] \
    && ok "an unexpected restart and a blue screen with its stop code" || bad "41/1001: $(es "'https://127.0.0.1:9200/logs-winserver-*/_search?q=event.category:host&filter_path=hits.hits._source'")"
[ "$(cnt 'logs-winserver-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"service-crashed"}},{"term":{"service.name":"SQL Server (MSSQLSERVER)"}},{"term":{"windows.times":2}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-winserver-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"service-timeout"}},{"term":{"service.name":"Windows Update"}}]}}}')" = 1 ] \
    && ok "services that crashed (with how often) or did not answer" || bad "7031/7034/7011: $(es "'https://127.0.0.1:9200/logs-winserver-*/_search?q=event.code:70*&filter_path=hits.hits._source.service'")"
[ "$(cnt 'logs-winserver-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"program-crashed"}},{"term":{"windows.app":"w3wp.exe"}},{"term":{"windows.module":"ntdll.dll"}},{"term":{"windows.exception":"0xc0000374"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-winserver-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"program-hung"}},{"term":{"windows.app":"explorer.exe"}}]}}}')" = 1 ] \
    && ok "programs that crashed (where, which code) or hung" || bad "1000/1002: $(es "'https://127.0.0.1:9200/logs-winserver-*/_search?q=event.code:100*&filter_path=hits.hits._source.windows'")"
[ "$(cnt 'logs-winserver-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"logon"}},{"term":{"windows.logon_type":3}},{"term":{"user.name":"jsmith"}}]}}}')" = 1 ] \
    && ok "a network logon (a file share) is kept on a server" || bad "the server's type 3 logon"
in_box 'sentora-elk-node alerts' > "$OUT/srv-alerts.txt" 2>&1
grep -q "fs01 restarted unexpectedly (blue screen 0x000000d1)" "$OUT/srv-alerts.txt" && grep -q "Service SQL Server (MSSQLSERVER) on fs01 crashed" "$OUT/srv-alerts.txt" \
    && ! grep -q "Remote desktop to fs01" "$OUT/srv-alerts.txt" \
    && ok "a server's blue screen and a crashed service are alerts; its remote desktop logons are not Active Directory's" || bad "server alerts: $(grep -i -e fs01 "$OUT/srv-alerts.txt" | head -5)"
in_box 'sentora-elk-node sources' | grep -q "^winserver  *on ($GW, fs01)   last: 20" && ok "sentora-elk-node sources lists the server by name" || bad "sources has no winserver line"
in_box "sentora-elk-node windows-server off $GW" > /dev/null 2>&1
in_box 'sentora-elk-node sources' | grep -q '^winserver  *off' && ! in_box "test -e /etc/sentora-elk/sources/srv-$GW.key" && ok "windows-server off: gone, its key too" || bad "windows-server off"
in_box "sentora-elk-node windows $GW" > /dev/null 2>&1 && fw_has 6518 "$GW" || bad "the DC did not come back on"
# The web filter: its SIEM export on 6520 (TLS both ways); the runner plays the filter: its own key and request, signed by the node
say "Web filter (sentora-elk-node webfilter: the filter's request signed, its events on 6520)"
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$W/wf.key" -out "$W/wf.csr" -subj "/CN=hemwebfilter" 2> /dev/null
echo "not a request" | docker exec -i "$NAME" sentora-elk-node webfilter "$GW" > "$OUT/wf-junk.txt" 2>&1 && bad "webfilter took a non-request" || true
openssl req -newkey rsa:1024 -nodes -keyout "$W/wf-short.key" -out "$W/wf-short.csr" -subj "/CN=x" 2> /dev/null
docker exec -i "$NAME" sentora-elk-node webfilter "$GW" < "$W/wf-short.csr" > "$OUT/wf-short.txt" 2>&1 && bad "webfilter signed a 1024-bit RSA key" || true
grep -q "not a valid certificate request" "$OUT/wf-junk.txt" && grep -q "too short" "$OUT/wf-short.txt" && ! in_box 'test -s /etc/sentora-elk/sources/webfilter' \
    && ok "webfilter refuses a non-request and a short key, and switches nothing on" || bad "webfilter refusals: $(cat "$OUT/wf-junk.txt" "$OUT/wf-short.txt" | head -4)"
docker exec -i "$NAME" sentora-elk-node webfilter "$GW" < "$W/wf.csr" > "$OUT/wf-on.txt" 2>&1
awk '/BEGIN CERTIFICATE/ {n++} n == 1 {print} /END CERTIFICATE/ && n == 1 {exit}' "$OUT/wf-on.txt" > "$W/wf.crt"
openssl x509 -in "$W/wf.crt" -noout -subject 2> /dev/null | grep -q "CN *= *sentora-wf-$GW" && openssl verify -CAfile <(in_box 'cat /etc/sentora-elk/sources/webfilter-ca.crt') -purpose sslclient "$W/wf.crt" > /dev/null 2>&1 \
    && [ "$(openssl x509 -in "$W/wf.crt" -noout -pubkey | sha256sum)" = "$(openssl pkey -in "$W/wf.key" -pubout | sha256sum)" ] && grep -q "port 6520" "$OUT/wf-on.txt" \
    && ok "webfilter: the request is signed for that address (its own key kept), with the node's authority shown" || bad "webfilter on: $(head -5 "$OUT/wf-on.txt")"
fw_has 6520 "$GW" && ok "the firewall lets only that web filter reach 6520" || bad "no 6520 rule for $GW"
for _ in $(seq 1 60); do in_box 'ss -ltn | grep -q ":6520 "' && break; sleep 3; done
python3 -I "$REPO/tests/elk/wfsend.py" "$IP" 6520 "$W/node-ca.crt" "$W/wf.crt" "$W/wf.key" "$IP" > "$OUT/wf-send.txt" 2>&1
n=$(waitcnt 'logs-webfilter*' '{"query":{"match_all":{}}}' 66)
[ "$n" = 66 ] && ok "the web filter's 66 events arrived (checking the node's certificate by its address)" || bad "web filter events: $n of 66 ($(cat "$OUT/wf-send.txt"))"
[ "$(cnt 'logs-webfilter.dns-*' '{"query":{"match_all":{}}}')" = 43 ] && [ "$(cnt 'logs-webfilter.flows-*' '{"query":{"match_all":{}}}')" = 1 ] && [ "$(cnt 'logs-webfilter-default' '{"query":{"match_all":{}}}')" = 22 ] \
    && ok "lookups let through, connections and the rest each in their own stream" || bad "web filter streams: $(es "'https://127.0.0.1:9200/_cat/indices/.ds-logs-webfilter*?h=index,docs.count'")"
es 'https://127.0.0.1:9200/logs-webfilter.dns-default/_settings' | grep -q '"name":"sentora-webdns"' && es 'https://127.0.0.1:9200/logs-webfilter.flows-default/_settings' | grep -q '"name":"sentora-webflows"' \
    && es 'https://127.0.0.1:9200/_ilm/policy/sentora-webdns' | grep -q '"min_age":"14d"' && es 'https://127.0.0.1:9200/_ilm/policy/sentora-webflows' | grep -q '"min_age":"7d"' \
    && ok "lookups are kept 14 days, connections 7" || bad "web filter keeping times"
[ "$(cnt 'logs-webfilter*' '{"query":{"match_phrase":{"message":"routing attempt"}}}')" = 1 ] && [ "$(cnt 'logs-sentora-*' '{"query":{"match_phrase":{"message":"routing attempt"}}}')" = 0 ] \
    && ok "a line can not choose where it is stored" || bad "a web filter line went elsewhere"
[ "$(cnt 'logs-webfilter*' '{"query":{"bool":{"filter":[{"term":{"webfilter.dns.random":true}},{"term":{"webfilter.dns.base":"tunnel-test.example"}}]}}}')" = 40 ] \
    && [ "$(cnt 'logs-webfilter*' '{"query":{"bool":{"filter":[{"term":{"webfilter.dns.random":true}}]}}}')" = 40 ] \
    && [ "$(cnt 'logs-webfilter*' '{"query":{"bool":{"filter":[{"term":{"webfilter.dns.base":"example.co.uk"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-webfilter*' '{"query":{"bool":{"filter":[{"term":{"webfilter.dns.newly":true}}]}}}')" = 5 ] \
    && ok "lookups: the registered domain, random-looking names and newly registered domains marked" || bad "web filter lookups: $(es "'https://127.0.0.1:9200/logs-webfilter*/_search?size=0' -d '{\"aggs\":{\"b\":{\"terms\":{\"field\":\"webfilter.dns.base\"}}}}'")"
[ "$(cnt 'logs-webfilter*' '{"query":{"bool":{"filter":[{"term":{"webfilter.kind":"guard"}},{"term":{"cynthology.guard.hold":30}},{"term":{"observer.ip":"'"$GW"'"}}]}}}')" = 3 ] \
    && [ "$(cnt 'logs-webfilter*' '{"query":{"bool":{"filter":[{"term":{"source.mac":"02-11-22-33-44-55"}},{"term":{"cynthology.device.vendor":"Example Corp"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-webfilter*' '{"query":{"bool":{"filter":[{"range":{"cynthology.stats.cpu_pct":{"gt":12.4,"lt":12.6}}}]}}}')" = 1 ] \
    && ok "relay switches, new devices and stats with their fields" || bad "web filter fields: $(es "'https://127.0.0.1:9200/logs-webfilter-default/_search?size=2'" | head -c 600)"
# (no certificate; and one of the filters' own authority made for another address)
python3 -I "$REPO/tests/elk/wfsend.py" "$IP" 6520 "$W/node-ca.crt" - - > /dev/null 2>&1
in_box 'cd /root && openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout wfx.key -out wfx.csr -subj /CN=sentora-wf-192.0.2.77 2> /dev/null && printf "extendedKeyUsage=clientAuth\n" > wfx.ext && openssl x509 -req -in wfx.csr -CA /etc/sentora-elk/sources/webfilter-ca.crt -CAkey /etc/sentora-elk/sources/webfilter-ca.key -CAcreateserial -out wfx.crt -days 2 -extfile wfx.ext 2> /dev/null'
in_box 'cat /root/wfx.crt' > "$W/wfx.crt"; in_box 'cat /root/wfx.key' > "$W/wfx.key"
python3 -I "$REPO/tests/elk/wfsend.py" "$IP" 6520 "$W/node-ca.crt" "$W/wfx.crt" "$W/wfx.key" > /dev/null 2>&1
python3 -I "$REPO/tests/elk/wfsend.py" "$IP" 6520 "$W/node-ca.crt" "$W/other.crt" "$W/other.key" > /dev/null 2>&1
sleep 15; es -X POST 'https://127.0.0.1:9200/logs-webfilter*/_refresh' > /dev/null 2>&1
[ "$(cnt 'logs-webfilter*' '{"query":{"match_all":{}}}')" = 66 ] && ok "6520 takes nothing without the filter's certificate, or with another address's" || bad "6520 took events it should not have"
in_box 'sentora-elk-node alerts' > "$OUT/wf-alerts.txt" 2>&1
grep -q "switched its relay 3 times in an hour" "$OUT/wf-alerts.txt" && grep -q "wsa-proxy crashed" "$OUT/wf-alerts.txt" && grep -q "wsa-dns ran out of open files" "$OUT/wf-alerts.txt" \
    && grep -q "wsa-dns has 950 of 1024 files open" "$OUT/wf-alerts.txt" \
    && ok "web filter alerts: the relay switching, a crash, out of open files, close to the limit" || bad "web filter alerts: $(grep -i -e "web filter" "$OUT/wf-alerts.txt" | head -5)"
grep -q "Intrusion alert: ET MALWARE Test beacon (172.16.5.20)" "$OUT/wf-alerts.txt" && ! grep -q "ET INFO Test info" "$OUT/wf-alerts.txt" \
    && grep -q "172.16.5.66 looked up 40 random names under tunnel-test.example" "$OUT/wf-alerts.txt" && grep -q "172.16.5.31 looked up 5 newly registered domains" "$OUT/wf-alerts.txt" \
    && ok "web filter alerts: a severity 1 intrusion alert with an own device, a DNS tunnel, newly registered domains" || bad "web filter alerts: $(grep -i -e intrusion -e "looked up" "$OUT/wf-alerts.txt" | head -5)"
in_box 'sentora-elk-node sources' | grep -q "^webfilter  *on ($GW)   last: 20.*certificate until: " && ok "sentora-elk-node sources lists the web filter with its last event and certificate" || bad "sources has no webfilter line"
in_box "sentora-elk-node webfilter off $GW" > "$OUT/wf-off.txt" 2>&1; sleep 3
! fw_has 6520 "$GW" && ! in_box 'test -e /etc/logstash/sources.d/webfilter.conf' && in_box 'sentora-elk-node sources' | grep -q '^webfilter  *off' \
    && ok "webfilter off: the port closed, the pipeline gone" || bad "webfilter off left it open: $(cat "$OUT/wf-off.txt"; in_box 'cat /etc/sentora-elk/rsyslog-check.txt; ls /etc/logstash/sources.d; ufw status 2> /dev/null | grep 6520; firewall-cmd --list-rich-rules 2> /dev/null | grep 6520; sentora-elk-node sources | grep webfilter' 2>&1 | head -20)"
# 3CX (sentora-elk-node 3cx): the runner plays the 3CX server. Its data connector's part: a PostgreSQL client over TLS,
# checking the node's certificate, makes tables and writes rows as 3CX does; the reader copies them. Its Remote Syslog
# part: lines over TLS on 6521. Plain connections, other users and other databases are refused.
say "3CX: its database on the node, and its syslog"
in_box "sentora-elk-node 3cx $GW" > "$OUT/3cx-on.txt" 2>&1
TPW=$(sed -n 's/.*Password (shown only now): \([A-Za-z0-9]*\).*/\1/p' "$OUT/3cx-on.txt")
[ "${#TPW}" = 28 ] && grep -q "Database name: threecx" "$OUT/3cx-on.txt" && grep -q "Port: 6521   Transport Protocol: TLS" "$OUT/3cx-on.txt" \
    && ok "sentora-elk-node 3cx: PostgreSQL set up, with 3CX's steps and its password shown once" || bad "3cx on: $(tail -15 "$OUT/3cx-on.txt"; in_box 'tail -5 /etc/sentora-elk/postgresql-install.log' 2>&1)"
fw_has 5432 "$GW" && fw_has 6521 "$GW" && ok "the firewall lets only the 3CX server reach 5432 and 6521" || bad "no 5432/6521 rules for $GW"
tcx_psql() { # sslmode user database sql
    docker run --rm --network host -v "$W/node-ca.crt:/ca.crt:ro" -e PGPASSWORD="$TPW" -e PGCONNECT_TIMEOUT=10 docker.io/library/postgres:17-alpine \
        psql "host=$IP port=5432 sslmode=$1 sslrootcert=/ca.crt user=$2 dbname=$3" -X -A -t -q -v ON_ERROR_STOP=1 -c "$4" 2>&1
}
tcx_psql verify-full threecx threecx "CREATE TABLE cdroutput (cdr_id uuid, cdr_started_at timestamptz, cdr_answered_at timestamptz, cdr_ended_at timestamptz, source_dn_number text, destination_dn_number text, termination_reason text);
  INSERT INTO cdroutput VALUES (gen_random_uuid(), now() - interval '9 min', now() - interval '8 min', now() - interval '5 min', '101', '+15550100', 'dst_participant_terminated'),
    (gen_random_uuid(), now() - interval '7 min', NULL, now() - interval '6 min', '102', '103', 'cancelled'),
    (gen_random_uuid(), now() - interval '40 days', NULL, now() - interval '40 days', '104', '105', 'cancelled');
  CREATE TABLE cl_quality (call_id text, time_end timestamp, a_mos real, a_jitter real, a_loss real);
  INSERT INTO cl_quality VALUES ('a1', now() at time zone 'utc', 3.1, 41, 2.5);
  CREATE TABLE public_temptable_pbx_recording_participant (a int); SELECT 'made'" > "$OUT/3cx-psql.txt"
grep -qx made "$OUT/3cx-psql.txt" && ok "3CX's side: logs in over TLS (the node's certificate checked by its address) and makes its tables" || bad "3CX's login: $(cat "$OUT/3cx-psql.txt")"
tcx_psql disable threecx threecx "SELECT 1" > "$OUT/3cx-plain.txt"; tcx_psql verify-full threecx postgres "SELECT 1" > "$OUT/3cx-otherdb.txt"; tcx_psql verify-full postgres threecx "SELECT 1" > "$OUT/3cx-pguser.txt"
grep -q "rejects connection" "$OUT/3cx-plain.txt" && grep -q "rejects connection" "$OUT/3cx-otherdb.txt" && grep -q "rejects connection" "$OUT/3cx-pguser.txt" \
    && ok "refused: without TLS, another database, the postgres user" || bad "PostgreSQL let in: $(cat "$OUT/3cx-plain.txt" "$OUT/3cx-otherdb.txt" "$OUT/3cx-pguser.txt" | head -3)"
in_box 'sentora-elk-node 3cx tables' > "$OUT/3cx-tables.txt" 2>&1
grep -q "^public.cdroutput .*cdr_ended_at timestamp with time zone" "$OUT/3cx-tables.txt" && ok "sentora-elk-node 3cx tables lists what 3CX made" || bad "3cx tables: $(cat "$OUT/3cx-tables.txt")"
in_box 'runuser -u sentora-elk-reader -- /usr/bin/python3 -I /usr/local/lib/sentora-elk-reader/sentora-elk-reader.py check' > "$OUT/3cx-read.txt" 2>&1
n=$(waitcnt 'logs-3cx-*' '{"query":{"bool":{"must_not":{"term":{"event.dataset":"3cx.syslog"}}}}}' 3)
grep -q "^3cx .*3 rows copied (cdroutput 2 new, cl_quality 1 new)" "$OUT/3cx-read.txt" && [ "$n" = 3 ] \
    && [ "$(cnt 'logs-3cx-*' '{"query":{"bool":{"filter":[{"term":{"event.dataset":"3cx.cdroutput"}},{"term":{"threecx.db.cdroutput.source_dn_number":"101"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-3cx-*' '{"query":{"bool":{"filter":[{"term":{"event.dataset":"3cx.cl_quality"}},{"range":{"threecx.db.cl_quality.a_mos":{"gt":3,"lt":3.2}}}]}}}')" = 1 ] \
    && ok "the reader copies the calls and their audio quality (the last 31 days; 3CX's staging tables left out)" || bad "3cx reader: $n rows; $(cat "$OUT/3cx-read.txt")"
in_box 'runuser -u sentora-elk-reader -- /usr/bin/python3 -I /usr/local/lib/sentora-elk-reader/sentora-elk-reader.py check' > "$OUT/3cx-read2.txt" 2>&1
grep -q "^3cx .*0 rows copied" "$OUT/3cx-read2.txt" && ok "a second read copies nothing twice" || bad "3cx second read: $(grep ^3cx "$OUT/3cx-read2.txt")"
# (sent once Logstash takes them, as for Veeam: a line rsyslog has to try again could arrive twice)
for _ in $(seq 1 60); do in_box 'ss -ltn | grep -q ":6521 " && ss -ltn | grep -q "127.0.0.1:5521 "' && break; sleep 3; done
printf '%s\n' "<12>1 $(date -u +%Y-%m-%dT%H:%M:%SZ) pbx 3CXPhoneSystem - ALERT [a@1 code=\"12\" trunk=\"10000\"] Trunk 10000 lost its registration" \
    "<14>1 $(date -u +%Y-%m-%dT%H:%M:%SZ) pbx 3CXPhoneSystem - AUDIT - Audit: extension 205 changed by user: admin@example.test" > "$W/3cx-lines.txt"
python3 -I "$REPO/tests/elk/srcsend.py" "$IP" 6521 "$W/node-ca.crt" - - "$W/3cx-lines.txt" > "$OUT/3cx-syslog.txt" 2>&1
n=$(waitcnt 'logs-3cx-*' '{"query":{"term":{"event.dataset":"3cx.syslog"}}}' 2)
[ "$n" = 2 ] && [ "$(cnt 'logs-3cx-*' '{"query":{"bool":{"filter":[{"term":{"threecx.kind":"alert"}},{"term":{"threecx.about":"trunk"}},{"term":{"event.kind":"alert"}}]}}}')" = 1 ] \
    && [ "$(cnt 'logs-3cx-*' '{"query":{"bool":{"filter":[{"term":{"threecx.kind":"audit"}},{"term":{"user.name":"admin@example.test"}}]}}}')" = 1 ] \
    && ok "3CX's syslog over TLS on 6521: an alert about a trunk and an audit line with who did it" || bad "3cx syslog: $n lines ($(cat "$OUT/3cx-syslog.txt"); $(es "'https://127.0.0.1:9200/logs-3cx-*/_search?q=event.dataset:3cx.syslog&size=5&_source=message,threecx'" | head -c 900))"
in_box 'sentora-elk-node sources' | grep -q "^3cx  *on ($GW)   syslog last: 20.*newest call data: 20" && ok "sentora-elk-node sources lists 3CX" || bad "sources has no 3cx line"
in_box "sentora-elk-node 3cx $GW" > "$OUT/3cx-again.txt" 2>&1
grep -q "Password: as before" "$OUT/3cx-again.txt" && grep -qx 3 <(tcx_psql verify-full threecx threecx "SELECT count(*) FROM cdroutput") \
    && ok "run again: the password and 3CX's rows stay" || bad "3cx again: $(tail -5 "$OUT/3cx-again.txt")"
in_box 'sentora-elk-node 3cx off' > "$OUT/3cx-off.txt" 2>&1; sleep 3
! fw_has 5432 "$GW" && ! fw_has 6521 "$GW" && ! in_box 'test -e /etc/logstash/sources.d/threecx.conf || test -e /etc/sentora-elk-reader/3cx.on' \
    && ! in_box 'systemctl is-active postgresql' | grep -qx active && in_box 'sentora-elk-node sources' | grep -q '^3cx  *off' \
    && ok "3cx off: the ports closed, PostgreSQL stopped, the pipeline gone" || bad "3cx off: $(cat "$OUT/3cx-off.txt"; in_box 'ls /etc/logstash/sources.d; systemctl is-active postgresql' 2>&1)"
# VMware vCenter: Metricbeat on the node reads it (VMware's own simulator, vcsim, stands in: 4 hosts, 12 VMs, 2 datastores)
docker rm -f elk-vcsim > /dev/null 2>&1
docker run -d --name elk-vcsim vmware/vcsim:latest -l 0.0.0.0:443 -cluster 1 -host 3 -vm 6 -ds 2 > /dev/null
VC=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' elk-vcsim)
for _ in $(seq 1 20); do in_box "timeout 3 bash -c '</dev/tcp/$VC/443'" 2> /dev/null && break; sleep 2; done
printf 'no\n' | docker exec -i "$NAME" sentora-elk-node vsphere "$VC" user > "$OUT/vsphere-no.txt" 2>&1
grep -q "Not accepted" "$OUT/vsphere-no.txt" && in_box '! test -e /etc/sentora-elk/sources/vsphere' && ok "a vCenter certificate not confirmed changes nothing" || bad "vsphere without yes: $(tail -3 "$OUT/vsphere-no.txt")"
printf 'yes\npass\n' | docker exec -i "$NAME" sentora-elk-node vsphere "$VC" user > "$OUT/vsphere-on.txt" 2>&1
grep -q "SHA-256" "$OUT/vsphere-on.txt" && grep -q "vCenter answers:.*host" "$OUT/vsphere-on.txt" && ok "sentora-elk-node vsphere: certificate shown, vCenter answers" || bad "vsphere on: $(tail -6 "$OUT/vsphere-on.txt")"
in_box 'systemctl is-active --quiet sentora-vsphere && ps -o user= -C metricbeat | grep -qx sentora-vsphere' && ok "Metricbeat reads vCenter as its own user" || bad "sentora-vsphere: $(in_box 'systemctl status sentora-vsphere --no-pager 2>&1 | tail -5')"
in_box "grep -q '^$VC example.com # sentora-vsphere\$' /etc/hosts && grep -q 'https://example.com/sdk' /etc/sentora-elk-vsphere/metricbeat.yml && grep -q 'insecure: false' /etc/sentora-elk-vsphere/metricbeat.yml" \
    && ok "it connects by the certificate's own name, checking it (insecure: false)" || bad "vsphere name or check: $(in_box 'grep sentora-vsphere /etc/hosts; grep -E "hosts|insecure" /etc/sentora-elk-vsphere/metricbeat.yml')"
in_box 'stat -c "%U:%G %a" /etc/sentora-elk-vsphere/metricbeat.yml' | grep -q "^root:sentora-vsphere 640$" && ! grep -q "pass" <(in_box 'cat /etc/sentora-elk-vsphere/../sentora-elk/sources/vsphere') && ok "vCenter's password is root's and Metricbeat's only" || bad "metricbeat.yml is open"
vsn() { es "'https://127.0.0.1:9200/logs-vsphere-*/_search?size=0' -d '{\"query\":{\"term\":{\"vmw.kind\":\"$1\"}},\"aggs\":{\"n\":{\"cardinality\":{\"field\":\"vmw.name\"}}}}'" 2> /dev/null | sed -n 's/.*"n":{"value":\([0-9]*\)}.*/\1/p'; }
for _ in $(seq 1 30); do [ "$(vsn vm)" = 12 ] && break; sleep 5; done
[ "$(vsn host)" = 4 ] && [ "$(vsn vm)" = 12 ] && [ "$(vsn datastore)" = 2 ] && ok "vCenter's 4 hosts, 12 VMs and 2 datastores arrived" || bad "vsphere: hosts $(vsn host), VMs $(vsn vm), datastores $(vsn datastore)"
[ "$(cnt 'logs-vsphere-*' '{"query":{"bool":{"filter":[{"term":{"vmw.kind":"host"}},{"exists":{"field":"vmw.cpu_pct"}},{"exists":{"field":"vmw.mem_pct"}}]}}}')" -ge 4 ] && ok "hosts with their CPU and memory" || bad "hosts without CPU or memory"
in_box 'echo "{\"vs_ds_pct\": 1}" > /etc/sentora-elk-alerts/limits.json; sentora-elk-node alerts' > "$OUT/vs-alerts.txt" 2>&1; in_box 'rm -f /etc/sentora-elk-alerts/limits.json'
grep -q "Datastore LocalDS_0 is" "$OUT/vs-alerts.txt" && ok "a datastore over its limit is an alert" || bad "no datastore alert: $(grep -i vsphere "$OUT/vs-alerts.txt" | head -3)"
in_box 'sentora-elk-node sources' > "$OUT/sources.txt" 2>&1; grep -q "^fortigate *on" "$OUT/sources.txt" && grep -q "^veeam *on" "$OUT/sources.txt" && grep -q "^windows *on ($GW)" "$OUT/sources.txt" && grep -q "^vsphere *on ($VC)" "$OUT/sources.txt" && grep -q "^aruba *on ($GW, udp" "$OUT/sources.txt" && ok "sentora-elk-node sources lists them" || bad "sources: $(cat "$OUT/sources.txt")"
# Microsoft 365: the reader against the test's stand-in for Microsoft (login, Graph, reports)
docker cp "$REPO/tests/elk/fakegraph.py" "$NAME:/root/fakegraph.py"
in_box 'cd /root && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout fg.key -out fg.crt -subj /CN=localhost -addext subjectAltName=DNS:localhost -days 2 2> /dev/null; install -m 644 fg.crt /usr/local/share/fg-test.crt; (python3 -I fakegraph.py 18443 fg.crt fg.key > /dev/null 2>&1 &)'
printf 'test-secret\n' | docker exec -i "$NAME" sentora-elk-node m365 11111111-2222-3333-4444-555555555555 66666666-7777-8888-9999-000000000000 > "$OUT/m365-on.txt" 2>&1
in_box 'systemctl stop sentora-elk-reader; runuser -u sentora-elk-reader -- env SENTORA_TEST_LOGIN=https://localhost:18443 SENTORA_TEST_GRAPH=https://localhost:18443 SENTORA_TEST_CA=/usr/local/share/fg-test.crt /usr/bin/python3 -I /usr/local/lib/sentora-elk-reader/sentora-elk-reader.py check' > "$OUT/m365-check.txt" 2>&1
grep -q "2 sign-in(s) read, 2 new" "$OUT/m365-check.txt" && grep -q "6 row(s), 6 new" "$OUT/m365-check.txt" && grep -q "1 open, 4 service(s)" "$OUT/m365-check.txt" && ok "the reader read sign-ins, Teams and mail reports, service health" || bad "m365: $(cat "$OUT/m365-on.txt" "$OUT/m365-check.txt" | tail -6)"
n=$(waitcnt 'logs-m365-*' '{"query":{"match_all":{}}}' 14)
[ "$n" = 13 ] && ok "Microsoft 365's 13 documents are in" || bad "m365 documents: $n of 13"
[ "$(cnt 'logs-m365-*' '{"query":{"bool":{"filter":[{"term":{"m365.kind":"service-health"}},{"term":{"m365.health":0}}]}}}')" = 1 ] && ok "a service down shows as down (health 0)" || bad "service health tiles: no service at 0"
[ "$(cnt 'logs-m365-*' '{"query":{"bool":{"filter":[{"term":{"m365.kind":"signin"}},{"term":{"event.outcome":"failure"}},{"exists":{"field":"source.geo.location"}}]}}}')" = 1 ] && ok "a failed sign-in with its place" || bad "the failed sign-in was not read"
in_box 'stat -c "%U:%G %a" /etc/sentora-elk-reader/m365.json' | grep -q "^root:sentora-elk-reader 640$" && ok "the app's secret is root's and the reader's only" || bad "m365.json: $(in_box 'stat -c "%U:%G %a" /etc/sentora-elk-reader/m365.json')"
in_box 'cat /etc/sentora-elk-reader/m365.json' | grep -q test-secret && ! grep -q test-secret "$OUT/m365-on.txt" && ok "the secret is kept and never shown" || bad "the secret was shown or not kept"
# Veeam's API (backup coverage): the stand-in on 9419 with its own certificate; the fingerprint accepted, the password given
docker cp "$REPO/tests/elk/fakeveeam.py" "$NAME:/root/fakeveeam.py"
in_box 'cd /root && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout fv.key -out fv.crt -subj /CN=VBR01 -days 2 2> /dev/null; (python3 -I fakeveeam.py 9419 fv.crt fv.key > /dev/null 2>&1 &)'
for _ in $(seq 1 20); do in_box 'ss -ltn | grep -q ":9419 "' && break; sleep 1; done
printf 'yes\nveeam-test\n' | docker exec -i "$NAME" sentora-elk-node veeam-api 127.0.0.1 'OFFICE\viewer' > "$OUT/veeam-api.txt" 2>&1
grep -q "SHA-256" "$OUT/veeam-api.txt" && grep -q "4 machine(s) with backups, 2 job(s), 2 repositories" "$OUT/veeam-api.txt" && ok "Veeam's API: fingerprint shown and pinned, machines and jobs read" || bad "veeam-api: $(tail -6 "$OUT/veeam-api.txt")"
in_box 'stat -c "%U:%G %a" /etc/sentora-elk-reader/veeam.json' | grep -q "^root:sentora-elk-reader 640$" && ok "Veeam's password is root's and the reader's only" || bad "veeam.json is open"
printf 'no\n' | docker exec -i "$NAME" sentora-elk-node veeam-api 127.0.0.1 'OFFICE\viewer' > "$OUT/veeam-api-no.txt" 2>&1
# Aruba's controller API: the stand-in on 4343 with its own certificate; access points, radios, clients and their signal
docker cp "$REPO/tests/elk/fakearuba.py" "$NAME:/root/fakearuba.py"
in_box 'cd /root && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout fa.key -out fa.crt -subj /CN=MC7205 -days 2 2> /dev/null; (python3 -I fakearuba.py 4343 fa.crt fa.key > /dev/null 2>&1 &)'
for _ in $(seq 1 20); do in_box 'ss -ltn | grep -q ":4343 "' && break; sleep 1; done
printf 'yes\naruba-test\n' | docker exec -i "$NAME" sentora-elk-node aruba-api 127.0.0.1 sentora-ro > "$OUT/aruba-api.txt" 2>&1
grep -q "SHA-256" "$OUT/aruba-api.txt" && grep -q "4 AP(s) (3 up), 4 radio(s), 3 client(s) (1 with a weak signal)" "$OUT/aruba-api.txt" && ok "Aruba's API: fingerprint pinned; access points, radios and clients read" || bad "aruba-api: $(tail -8 "$OUT/aruba-api.txt")"
in_box 'stat -c "%U:%G %a" /etc/sentora-elk-reader/aruba.json' | grep -q "^root:sentora-elk-reader 640$" && ok "the controller's password is root's and the reader's only" || bad "aruba.json is open"
# a second controller (each runs its own access points): 127.0.0.2 reaches the same stand-in; both are read, and one can
# be taken off without the other
printf 'yes\naruba-test\n' | docker exec -i "$NAME" sentora-elk-node aruba-api 127.0.0.2 sentora-ro > "$OUT/aruba-api2.txt" 2>&1
in_box 'sentora-elk-node sources' > "$OUT/aruba-api-src.txt" 2>&1
in_box 'runuser -u sentora-elk-reader -- /usr/bin/python3 -I /usr/local/lib/sentora-elk-reader/sentora-elk-reader.py check' > "$OUT/aruba-api-both.txt" 2>&1
grep -q "^aruba 127.0.0.2 4 AP(s) (3 up)" "$OUT/aruba-api2.txt" && grep -q "^aruba 127.0.0.1 4 AP(s)" "$OUT/aruba-api-both.txt" && grep -q "^aruba 127.0.0.2 4 AP(s)" "$OUT/aruba-api-both.txt" \
    && [ "$(grep -c '^aruba-api *on' "$OUT/aruba-api-src.txt")" = 2 ] && ok "two controllers' APIs, each read on its own" || bad "two controllers: $(tail -4 "$OUT/aruba-api2.txt") / $(grep '^aruba' "$OUT/aruba-api-both.txt" "$OUT/aruba-api-src.txt")"
in_box 'sentora-elk-node aruba-api off 127.0.0.2' > /dev/null 2>&1
in_box 'sentora-elk-node sources' | grep '^aruba-api' > "$OUT/aruba-api-src.txt" 2>&1
grep -q "on (127.0.0.1)" "$OUT/aruba-api-src.txt" && ! grep -q "127.0.0.2" "$OUT/aruba-api-src.txt" && ! in_box 'grep -q -F 127.0.0.2 /etc/sentora-elk-reader/aruba.json' \
    && ok "one controller taken off, the other still read" || bad "aruba-api off 127.0.0.2: $(cat "$OUT/aruba-api-src.txt")"
[ "$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"client"}},{"term":{"user.name":"mjones"}},{"range":{"aruba.snr":{"lt":15}}},{"term":{"aruba.problem":true}},{"term":{"aruba.band":"2.4 GHz"}}]}}}')" -ge 1 ] \
    && ok "a phone with a weak signal and many resends is marked" || bad "the weak client was not marked"
[ "$(cnt 'logs-aruba-*' '{"query":{"bool":{"filter":[{"term":{"event.action":"radio"}},{"term":{"aruba.ap":"AP-Lobby"}},{"term":{"aruba.channel":6}},{"term":{"aruba.util_pct":81}},{"term":{"aruba.interference_pct":62}},{"term":{"aruba.noise_floor":-82}},{"term":{"aruba.clients":1}}]}}}')" -ge 1 ] \
    && ok "a radio with its channel (from Mode, as ArubaOS 8.12 gives it), channel use, interference, noise and clients" || bad "the radio figures were not read"
# (the controller's wireless threat is an alert for 15 minutes: sent again now, as the steps since took longer than that)
# (over UDP: the device was switched to UDP above)
n0=$(cnt 'logs-aruba-*' '{"query":{"term":{"event.action":"wireless-threat"}}}')
grep 'wms\[' "$REPO/tests/elk/aruba.txt" | head -1 | tr -d '\n' > /dev/udp/"$IP"/6519
waitcnt 'logs-aruba-*' '{"query":{"term":{"event.action":"wireless-threat"}}}' $((${n0:-0} + 1)) > /dev/null
in_box 'sentora-elk-node alerts' > "$OUT/aruba-alerts.txt" 2>&1
grep -q "Access point AP-Warehouse is down" "$OUT/aruba-alerts.txt" && grep -q "AP-Lobby's 2.4 GHz radio is 81% busy" "$OUT/aruba-alerts.txt" && grep -q "Wireless threat seen by MC7205" "$OUT/aruba-alerts.txt" \
    && ok "an AP down, a busy radio and a rogue AP are alerts" || bad "Aruba alerts: $(grep -i -e aruba -e "access point" -e radio "$OUT/aruba-alerts.txt" | head -5)"
grep -q "Not accepted" "$OUT/veeam-api-no.txt" && ok "a fingerprint not accepted changes nothing" || bad "veeam-api without yes: $(tail -3 "$OUT/veeam-api-no.txt")"
in_box 'sentora-elk-node alerts' | grep -q "OLDAPP02 has no backup" && ok "a machine without a recent backup is an alert" || bad "no alert for the stale backup"
# the panel sees which are on (with the alerts)
pphp 'require_once "modules/log_forwarder/code/alerts.php"; elk_alerts::Run(); echo json_encode(elk_alerts::State()["sources"] ?? null), "\n";' > "$OUT/panel-sources.txt" 2>&1
grep -q '"fortigate":"on"' "$OUT/panel-sources.txt" && ok "the panel's page knows the FortiGate is on" || bad "panel sources: $(cat "$OUT/panel-sources.txt")"
# an online store on the panel: orders, products and Magento's searches, without customers' names, e-mail or addresses
docker cp "$REPO/tests/elk/fakeshop.php" "$PNAME:/root/fakeshop.php"; docker exec "$PNAME" php /root/fakeshop.php > "$OUT/fakeshop.txt" 2>&1
pphp 'require_once "modules/log_forwarder/code/shop.php"; print_r(array_keys(elk_shop::Stores())); elk::Save(elk_shop::S_SITE, "shop.test"); echo elk_shop::Run(), "\n"; echo "[", elk_shop::Run(), "]\n";' > "$OUT/shop.txt" 2>&1
grep -q "store shop.test: 40 order(s), 7 search(es) sent" "$OUT/shop.txt" && grep -q "^\[\]$" "$OUT/shop.txt" && ok "the store's 40 orders and 7 searches were sent once" || bad "store: $(cat "$OUT/fakeshop.txt" "$OUT/shop.txt" | tail -8)"
n=$(waitcnt 'sentora-shop' '{"query":{"match_all":{}}}' 87)
[ "$n" = 87 ] && ok "the node keeps 40 orders, 40 product lines, 7 searches" || bad "store documents: $n of 87"
[ "$(cnt 'sentora-shop' '{"query":{"query_string":{"query":"*example.com* OR *Main*"}}}')" = 0 ] && ok "no customer e-mail or street address on the node" || bad "customer details reached the node"
[ "$(cnt 'sentora-shop' '{"query":{"bool":{"filter":[{"term":{"sentora.shop.kind":"search"}},{"term":{"sentora.shop.results":0}}]}}}')" = 3 ] && ok "the searches that found nothing" || bad "no searches that found nothing"

[ "$(cnt 'sentora-shop' '{"query":{"bool":{"filter":[{"term":{"sentora.shop.term":"wp admin"}},{"term":{"sentora.shop.term_class":"noise"}}]}}}')" = 1 ] \
  && [ "$(cnt 'sentora-shop' '{"query":{"bool":{"filter":[{"term":{"sentora.shop.term":"by model blade"}},{"term":{"sentora.shop.term_class":"old"}}]}}}')" = 1 ] \
  && [ "$(cnt 'sentora-shop' '{"query":{"bool":{"filter":[{"term":{"sentora.shop.term_class":"customer"}}]}}}')" = 5 ] \
  && ok "searches sorted: customers, a bot probe (noise), an old address (old)" || bad "search sorting: $(es "'https://127.0.0.1:9200/sentora-shop/_search?q=sentora.shop.kind:search&size=10&filter_path=hits.hits._source.sentora.shop.term,hits.hits._source.sentora.shop.term_class'")"
[ "$(cnt 'sentora-shop' '{"query":{"bool":{"filter":[{"term":{"sentora.shop.kind":"item"}},{"exists":{"field":"sentora.shop.number"}}]}}}')" = 40 ] \
  && ok "every product line carries its order number" || bad "product lines without their order number"

say "The panel's lines (every kind, over TLS with the panel's certificate)"
SENT=$(python3 -I "$REPO/tests/elk/send.py" "$IP" "$W/node-ca.crt" "$W/panel.crt" "$W/panel.key" "$REPO/tests/elk/lines.tsv" panel1.example.test)
echo "  sent $SENT"
N=0
for _ in $(seq 1 40); do
    es -X POST https://127.0.0.1:9200/logs-sentora-*/_refresh > /dev/null 2>&1
    N=$(es "'https://127.0.0.1:9200/logs-sentora-*/_count' -d '{\"query\":{\"term\":{\"sentora.panel\":\"panel1.example.test\"}}}'" 2> /dev/null | sed -n 's/.*"count":\([0-9]*\).*/\1/p')
    [ "${N:-0}" -ge "${SENT:-1}" ] && break; sleep 3
done
[ "${N:-0}" = "$SENT" ] && ok "all $SENT lines are in Elasticsearch" || bad "$N of $SENT lines arrived"
es "'https://127.0.0.1:9200/logs-sentora-*/_search?size=0' -d '{\"query\":{\"term\":{\"sentora.panel\":\"panel1.example.test\"}},\"aggs\":{\"k\":{\"terms\":{\"field\":\"sentora.log\",\"size\":40}},\"u\":{\"filter\":{\"term\":{\"tags\":\"sentora_unparsed\"}},\"aggs\":{\"k\":{\"terms\":{\"field\":\"sentora.log\"}}}}}}'" > "$OUT/kinds.json"
python3 -I - "$OUT/kinds.json" "$REPO/tests/elk/lines.tsv" <<'PY_EOF' > "$OUT/kinds.txt"
import json, sys, collections
d = json.load(open(sys.argv[1]))
want = collections.Counter(l.split('\t', 1)[0] for l in open(sys.argv[2]) if l.strip() and not l.startswith('#'))
got = {b['key']: b['doc_count'] for b in d['aggregations']['k']['buckets']}
unp = {b['key']: b['doc_count'] for b in d['aggregations']['u']['k']['buckets']}
for k in sorted(want):
    print('%s %s sent %d, stored %d, not understood %d' % ('ok' if got.get(k) == want[k] and not unp.get(k) else 'FAIL', k, want[k], got.get(k, 0), unp.get(k, 0)))
PY_EOF
while read -r r k rest; do [ "$r" = ok ] && ok "$k: $rest" || bad "$k: $rest"; done < "$OUT/kinds.txt"
# a few fields the dashboards count on
chk() { # what query-json
    local n; n=$(es "'https://127.0.0.1:9200/logs-sentora-*/_count' -d '{\"query\":$2}'" | sed -n 's/.*"count":\([0-9]*\).*/\1/p')
    [ "${n:-0}" -gt 0 ] && ok "$1 ($n)" || bad "$1: none"
}
chk "failed SSH logins with their address" '{"bool":{"filter":[{"term":{"event.action":"ssh-login"}},{"term":{"event.outcome":"failure"}},{"exists":{"field":"source.ip"}}]}}'
chk "fail2ban bans with jail and address" '{"bool":{"filter":[{"term":{"event.action":"ban"}},{"exists":{"field":"rule.name"}},{"exists":{"field":"source.ip"}}]}}'
chk "mail sent, with the recipient" '{"bool":{"filter":[{"term":{"sentora.mail.status":"sent"}},{"exists":{"field":"email.to.address"}}]}}'
chk "website requests with status, page and website" '{"bool":{"filter":[{"term":{"sentora.log":"web-access"}},{"exists":{"field":"http.response.status_code"}},{"exists":{"field":"url.path"}},{"term":{"sentora.domain":"vmx6a3b07.test"}}]}}'
chk "panel login failures with name and address" '{"bool":{"filter":[{"term":{"event.action":"panel-login"}},{"exists":{"field":"user.name"}},{"exists":{"field":"source.ip"}}]}}'
chk "visitors' countries" '{"exists":{"field":"source.geo.country_iso_code"}}'
chk "web firewall: a stopped request with its score" '{"bool":{"filter":[{"term":{"event.action":"waf-blocked"}},{"exists":{"field":"sentora.waf.score"}}]}}'
chk "web firewall: rules with their kind of attack" '{"bool":{"filter":[{"term":{"event.action":"waf-rule"}},{"exists":{"field":"sentora.waf.attack"}},{"exists":{"field":"rule.id"}}]}}'
chk "spam scores" '{"bool":{"filter":[{"term":{"sentora.mail.status":"spam"}},{"exists":{"field":"sentora.mail.spam_score"}}]}}'
chk "receiving domains of mail" '{"exists":{"field":"email.to.domain"}}'
chk "search words read from the visits (Magento and WordPress)" '{"terms":{"sentora.search.term":["band saw blade","cold saw"]}}'
chk "a Magento buying step read from the visits" '{"term":{"sentora.store.step":"search"}}'

say "What it must refuse"
printf '# marker\nother\t\t\tline from a stranger\n' > "$W/stranger.tsv"
python3 -I "$REPO/tests/elk/send.py" "$IP" "$W/node-ca.crt" "$W/other.crt" "$W/other.key" "$W/stranger.tsv" > "$OUT/stranger.txt" 2>&1
sleep 8; es -X POST https://127.0.0.1:9200/logs-sentora-*/_refresh > /dev/null 2>&1
N2=$(es "'https://127.0.0.1:9200/logs-sentora-*/_count' -d '{\"query\":{\"term\":{\"sentora.panel\":\"panel1.example.test\"}}}'" | sed -n 's/.*"count":\([0-9]*\).*/\1/p')
[ "$N2" = "$N" ] && ok "another certificate's lines were turned away" || bad "a stranger's line got in ($N -> $N2)"
# (a line sent, and a moment for the node's answer: it turns the connection away once it sees there is no certificate)
( printf '{"message":"no certificate"}\n'; sleep 4 ) | timeout 15 openssl s_client -connect "$IP:6514" -CAfile "$W/node-ca.crt" -quiet > "$OUT/nocert.txt" 2>&1
grep -qiE 'alert|certificate required' "$OUT/nocert.txt" && ok "no certificate: turned away" || bad "a connection without a certificate was not turned away"
[ "$(KB '/api/spaces/space' -o /dev/null -w '%{http_code}')" = 200 ] && ok "the Kibana login works" || bad "the Kibana login does not work"
[ "$(KB '/api/console/proxy?path=/_data_stream/logs-sentora-default&method=DELETE' -X POST -H 'kbn-xsrf: x' -o /dev/null -w '%{http_code}')" != 200 ] && \
    [ "$(es '-o /dev/null -w %{http_code} https://127.0.0.1:9200/_data_stream/logs-sentora-default')" = 200 ] && ok "the Kibana login can not delete the logs" || bad "the Kibana login could delete the logs"
# the firewall: who may reach Kibana
in_box 'sentora-elk-node kibana-from 192.0.2.1' > "$OUT/kibana-from.txt" 2>&1
[ "$(curl -sk -m 6 -o /dev/null -w '%{http_code}' "https://$IP/login")" = 000 ] && ok "kibana-from: others can not reach Kibana" || bad "kibana-from did not close Kibana: $(cat "$OUT/kibana-from.txt")"
in_box 'sentora-elk-node kibana-from any' > /dev/null 2>&1
[ "$(curl -sk -m 10 -o /dev/null -w '%{http_code}' "https://$IP/login")" = 200 ] && ok "kibana-from any: open again" || bad "kibana-from any did not open Kibana again"
in_box 'sentora-elk-node kibana-from "1.2.3.4; rm -rf /"' > /dev/null 2>&1 && bad "kibana-from took a command" || ok "kibana-from takes addresses only"

say "A dashboard someone made (sentora-elk-node dashboard)"
printf '%s\n' '{"type":"index-pattern","id":"test-dv","attributes":{"title":"logs-sentora-*","timeFieldName":"@timestamp","name":"Test logs"},"references":[]}' \
    '{"type":"dashboard","id":"test-dash","attributes":{"title":"A shared dashboard","panelsJSON":"[]","optionsJSON":"{}","kibanaSavedObjectMeta":{"searchSourceJSON":"{}"}},"references":[]}' \
    '{"exportedCount":2,"missingRefCount":0,"missingReferences":[]}' > "$W/shared.ndjson"
printf '%s\n' '{"type":"action","id":"test-conn","attributes":{"actionTypeId":".webhook","name":"out"},"references":[]}' \
    '{"type":"dashboard","id":"test-dash2","attributes":{"title":"x","panelsJSON":"[]"},"references":[]}' > "$W/connector.ndjson"
printf '%s\n' '{"type":"dashboard","id":"sentora-overview","attributes":{"title":"Mine now","panelsJSON":"[]"},"references":[]}' > "$W/takeover.ndjson"
printf 'not a kibana export\n' > "$W/junk.ndjson"
for f in shared connector takeover junk; do docker cp "$W/$f.ndjson" "$NAME:/root/$f.ndjson"; done
KBA() { in_box "curl -sS --resolve sentora-elk-node:443:127.0.0.1 --cacert /etc/sentora-elk/ca.crt -u elastic:\$(cat /etc/sentora-elk/elastic.pw) -H 'elastic-api-version: 2023-10-31' $*"; }
in_box 'sentora-elk-node dashboard install /root/shared.ndjson' > "$OUT/dashboard-install.txt" 2>&1 && grep -q "Added 'shared': 2 object" "$OUT/dashboard-install.txt" \
    && ok "dashboard install: a Kibana export added" || bad "dashboard install: $(cat "$OUT/dashboard-install.txt")"
KBA https://sentora-elk-node/api/saved_objects/dashboard/test-dash | grep -q '"title":"A shared dashboard"' && ok "it is in Kibana" || bad "the added dashboard is not in Kibana"
in_box 'sentora-elk-node dashboard list' | grep -q "^shared .*2 object(s)  dashboards: A shared dashboard" && ok "dashboard list shows it" || bad "dashboard list: $(in_box 'sentora-elk-node dashboard list')"
[ "$(in_box 'stat -c %a /etc/sentora-elk/dashboards')" = 700 ] && ok "what was added is kept for root only" || bad "the dashboards folder is open to others"
in_box 'sentora-elk-node dashboard install /root/connector.ndjson' > "$OUT/dashboard-connector.txt" 2>&1; grep -q "Refused: it holds a 'action'" "$OUT/dashboard-connector.txt" \
    && [ "$(KBA "-o /dev/null -w %{http_code} https://sentora-elk-node/api/saved_objects/dashboard/test-dash2")" = 404 ] && ok "a file with a connector is refused, nothing of it added" || bad "connector: $(cat "$OUT/dashboard-connector.txt")"
in_box 'sentora-elk-node dashboard install /root/takeover.ndjson' > "$OUT/dashboard-takeover.txt" 2>&1; grep -q "Refused: it would replace Sentora's own" "$OUT/dashboard-takeover.txt" \
    && ! KBA https://sentora-elk-node/api/saved_objects/dashboard/sentora-overview | grep -q '"title":"Mine now"' && ok "Sentora's own dashboards can not be replaced" || bad "takeover: $(cat "$OUT/dashboard-takeover.txt")"
in_box 'sentora-elk-node dashboard install /root/junk.ndjson' > "$OUT/dashboard-junk.txt" 2>&1; grep -q "is not JSON" "$OUT/dashboard-junk.txt" && ok "a file that is not an export is refused" || bad "junk: $(cat "$OUT/dashboard-junk.txt")"
in_box 'sentora-elk-node dashboard install http://example.com/a.ndjson' > "$OUT/dashboard-http.txt" 2>&1; grep -q "Only a file here or an https" "$OUT/dashboard-http.txt" && ok "plain http addresses are refused" || bad "http: $(cat "$OUT/dashboard-http.txt")"
in_box 'sentora-elk-node dashboard remove "../x"' > /dev/null 2>&1 && bad "dashboard remove took a path" || ok "dashboard remove takes names only"

say "View-only logins (sentora-elk-node viewer)"
in_box 'sentora-elk-node viewer add kiosk1' > "$OUT/viewer-add.txt" 2>&1
VPW=$(sed -n 's/.*login: kiosk1   password: \([A-Za-z0-9]*\).*/\1/p' "$OUT/viewer-add.txt")
VK() { local p=$1 pw=$2; shift 2; curl -sk -u "kiosk1:$pw" -H 'elastic-api-version: 2023-10-31' -H 'kbn-xsrf: x' -H 'Content-Type: application/json' -o /dev/null -w '%{http_code}' "$@" "https://$IP$p"; }
[ -n "$VPW" ] && [ "$(VK /api/spaces/space "$VPW")" = 200 ] && ok "viewer add: kiosk1 can log in to Kibana" || bad "viewer add: $(cat "$OUT/viewer-add.txt")"
[ "$(VK /api/dashboards/sentora-overview "$VPW")" = 200 ] && ok "a viewer opens the dashboards" || bad "a viewer can not open a dashboard ($(VK /api/dashboards/sentora-overview "$VPW"))"
c=$(curl -sk -u "kiosk1:$VPW" -H 'Content-Type: application/json' -o /dev/null -w '%{http_code}' "https://$IP/api/console/proxy?path=/logs-sentora-*/_count&method=GET" -X POST -H 'kbn-xsrf: x')
[ "$c" = 200 ] && ok "a viewer reads the logs" || echo "        (the logs through Kibana's console answered $c for a viewer)"
c=$(VK /api/saved_objects/dashboard/sentora-overview "$VPW" -X PUT -d '{"attributes":{"title":"changed by a viewer"}}')
[ "$c" = 403 ] && ok "a viewer can not change a dashboard ($c)" || bad "a viewer changed a dashboard ($c)"
c=$(VK /api/saved_objects/dashboard/viewer-made "$VPW" -X POST -d '{"attributes":{"title":"made by a viewer"}}')
[ "$c" = 403 ] && ok "a viewer can not make a dashboard ($c)" || bad "a viewer made a dashboard ($c)"
c=$(VK '/api/console/proxy?path=/_data_stream/logs-sentora-default&method=DELETE' "$VPW" -X POST)
[ "$c" != 200 ] && ok "a viewer can not delete the logs ($c)" || bad "a viewer could delete the logs"
in_box 'sentora-elk-node viewer list' | grep -qx kiosk1 && ok "viewer list shows it" || bad "viewer list: $(in_box 'sentora-elk-node viewer list')"
for n in sentora-admin elastic 'Kiosk' 'a;b' ab; do
    in_box "sentora-elk-node viewer add '$n'" > /dev/null 2>&1 && bad "viewer add took '$n'" || true
done
ok "names refused: sentora-admin, elastic, capitals, other characters, too short"
# (refused by its name, or as not a viewer: either way the login is still there)
in_box 'sentora-elk-node viewer remove sentora-admin' > "$OUT/viewer-notviewer.txt" 2>&1; R=$?
[ $R -ne 0 ] && grep -qE 'not a viewer|NAME: ' "$OUT/viewer-notviewer.txt" && es "https://127.0.0.1:9200/_security/user/sentora-admin" | grep -q '"sentora-admin"' \
    && ok "viewer remove leaves logins that are not viewers alone (sentora-admin is still there)" || bad "viewer remove sentora-admin: $(cat "$OUT/viewer-notviewer.txt")"
in_box 'sentora-elk-node viewer password kiosk1' > "$OUT/viewer-pw.txt" 2>&1
VPW2=$(sed -n 's/.*login: kiosk1   password: \([A-Za-z0-9]*\).*/\1/p' "$OUT/viewer-pw.txt")
[ -n "$VPW2" ] && [ "$(VK /api/spaces/space "$VPW2")" = 200 ] && [ "$(VK /api/spaces/space "$VPW")" = 401 ] && ok "viewer password: the new one works, the old one no more" || bad "viewer password: $(cat "$OUT/viewer-pw.txt")"
in_box 'sentora-elk-node viewer remove kiosk1' > "$OUT/viewer-rm.txt" 2>&1
[ "$(VK /api/spaces/space "$VPW2")" = 401 ] && ok "viewer remove: the login works no more" || bad "viewer remove: $(cat "$OUT/viewer-rm.txt")"

say "Read-only access (an API key that only searches the logs, the elkread SSH account)"
in_box 'sentora-elk-node apikey create readonly 1' > "$OUT/apikey.txt" 2>&1
AK=$(sed -n '2s/^ *//p' "$OUT/apikey.txt"); AKID=$(sed -n 's/.*revoke ID): *\([A-Za-z0-9_-]*\).*/\1/p' "$OUT/apikey.txt")
AKC() { in_box "curl -s -o /dev/null -w %{http_code} --cacert /usr/local/share/sentora-elk/http_ca.crt -H 'Authorization: ApiKey $AK' -H 'Content-Type: application/json' $*"; }
[ -n "$AK" ] && [ -n "$AKID" ] && [ "$(AKC "'https://127.0.0.1:9200/logs-*/_search?size=1'")" = 200 ] && ok "apikey create readonly: the key searches the logs" || bad "apikey create: $(cat "$OUT/apikey.txt")"
[ "$(AKC "-X POST https://127.0.0.1:9200/logs-sentora-default/_doc -d '{\"a\":1}'")" = 403 ] && [ "$(AKC "-X PUT https://127.0.0.1:9200/_cluster/settings -d '{\"persistent\":{\"cluster.routing.allocation.enable\":\"all\"}}'")" = 403 ] \
    && [ "$(AKC https://127.0.0.1:9200/_security/user)" = 403 ] && [ "$(AKC "'https://127.0.0.1:9200/sentora-shop/_search'")" = 403 ] \
    && ok "the key can not write, change settings, see users or read beyond logs-*" || bad "the read-only key can do more than search the logs"
in_box 'sentora-elk-node apikey list' | grep -q "^$AKID .* works" && ok "apikey list shows it" || bad "apikey list: $(in_box 'sentora-elk-node apikey list')"
in_box "sentora-elk-node apikey revoke $AKID" | grep -q "works no more" && [ "$(AKC "'https://127.0.0.1:9200/logs-*/_search?size=1'")" = 401 ] \
    && ok "apikey revoke: the key works no more" || bad "apikey revoke"
rm -f "$W/er" "$W/er.pub"; ssh-keygen -q -t ed25519 -N '' -C tester@runner -f "$W/er"
in_box "sentora-elk-node elkread add-key '$(cat "$W/er.pub")'" > "$OUT/elkread.txt" 2>&1 && grep -q "elkread can log in" "$OUT/elkread.txt" && ok "elkread add-key: the account is made" || bad "elkread add-key: $(cat "$OUT/elkread.txt")"
in_box 'getent shadow elkread | cut -d: -f2' | grep -q '^!' && in_box 'head -1 ~elkread/.ssh/authorized_keys' | grep -q '^restrict,pty ssh-ed25519 ' \
    && ok "elkread: no password login, its key restricted (no forwarding)" || bad "elkread: password or key options"
in_box 'runuser -u elkread -- sudo -n /usr/local/sbin/sentora-elk-node status' > "$OUT/elkread-status.txt" 2>&1; in_box 'runuser -u elkread -- sudo -n /usr/local/sbin/sentora-elk-node sources' > "$OUT/elkread-sources.txt" 2>&1
grep -q '^elasticsearch' "$OUT/elkread-status.txt" && grep -q '^windows' "$OUT/elkread-sources.txt" \
    && ok "elkread: sudo sentora-elk-node status and sources work" || bad "elkread can not run status/sources: $(head -3 "$OUT/elkread-status.txt") / $(head -3 "$OUT/elkread-sources.txt")"
! in_box 'runuser -u elkread -- sudo -n /usr/local/sbin/sentora-elk-node password' > /dev/null 2>&1 && ! in_box 'runuser -u elkread -- sudo -n /usr/local/sbin/sentora-elk-node sflow off' > /dev/null 2>&1 \
    && ! in_box 'runuser -u elkread -- sudo -n /bin/bash -c id' > /dev/null 2>&1 && ! in_box 'runuser -u elkread -- sudo -n /usr/local/sbin/sentora-elk-node status x' > /dev/null 2>&1 \
    && ok "elkread: nothing else with sudo (password, sflow off, a shell, other arguments)" || bad "elkread can run more than the four commands"
in_box 'runuser -u elkread -- ls /var/log/elasticsearch' > /dev/null 2>&1 && in_box 'id -nG elkread' | grep -qw systemd-journal \
    && ! in_box 'runuser -u elkread -- cat /var/log/sentora2027-elk-node.log' > /dev/null 2>&1 && ! in_box 'runuser -u elkread -- touch /var/log/elkread-test' > /dev/null 2>&1 \
    && ok "elkread: reads /var/log and the journal, not the install log, writes nothing there" || bad "elkread's reading: $(in_box 'id elkread; getfacl -p /var/log/elasticsearch 2>&1 | head -8')"
! in_box 'grep -q "write it down" /var/log/sentora2027-elk-node.log' && ok "Kibana's first password is not in the install log" || bad "the install log holds Kibana's password"
in_box 'sentora-elk-node elkread off' > /dev/null 2>&1; ! in_box 'id elkread' > /dev/null 2>&1 && ! in_box 'test -e /etc/sudoers.d/sentora-elkread' \
    && ok "elkread off: account and sudo rule gone" || bad "elkread off left something"

say "Settings and update"
in_box 'sentora-elk-node retention 7' > /dev/null && es https://127.0.0.1:9200/_ilm/policy/sentora-logs | grep -q '"min_age":"7d"' && ok "retention 7: logs kept 7 days" || bad "retention did not change"
in_box 'sentora-elk-node status' > "$OUT/status.txt" 2>&1; grep -q "Logs kept: *7 days" "$OUT/status.txt" && ok "status shows it" || bad "status: $(cat "$OUT/status.txt")"
in_box 'sentora-elk-node password' > "$OUT/password.txt" 2>&1
NEWPW=$(sed -n 's/.*password: \([A-Za-z0-9]*\).*/\1/p' "$OUT/password.txt")
[ -n "$NEWPW" ] && [ "$(curl -sk -u "sentora-admin:$NEWPW" -o /dev/null -w '%{http_code}' "https://$IP/api/spaces/space")" = 200 ] && ok "a new Kibana password works" || bad "sentora-elk-node password: $(cat "$OUT/password.txt")"
in_box "cd /root && bash elk-node/sentora2027-elk-node --panel https://$PIP --panel-code $CODE --files elk-node" > "$OUT/again.txt" 2>&1 && bad "a second install went on" || { grep -q "already an Elk node" "$OUT/again.txt" && ok "a second install is refused (use --update)" || bad "second install: $(tail -2 "$OUT/again.txt")"; }
in_box "cd /root && bash elk-node/sentora2027-elk-node --update --files elk-node" > "$OUT/update.txt" 2>&1 && ok "--update finished" || bad "--update stopped: $(tail -5 "$OUT/update.txt")"
[ "$(in_box 'sentora-elk-node key' | head -1)" = "$NODEKEY" ] && ok "the node key is the same after the update" || bad "the update changed the node key"
! grep -q -e "Bad source address" -e "On: .* \." "$OUT/update.txt" && ok "the update's sources step is clean (no firewall error, no stray dot)" || bad "update's sources step: $(grep -e "Bad source" -e "On: " "$OUT/update.txt" | head -3)"
es https://127.0.0.1:9200/_ilm/policy/sentora-logs | grep -q '"min_age":"7d"' && ok "the update kept the retention" || bad "the update reset the retention"
[ "$(curl -sk -u "sentora-admin:$NEWPW" -o /dev/null -w '%{http_code}' "https://$IP/api/spaces/space")" = 200 ] && ok "the update kept the Kibana login" || bad "the update broke the Kibana login"
N3=$(es "'https://127.0.0.1:9200/logs-sentora-*/_count' -d '{\"query\":{\"term\":{\"sentora.panel\":\"panel1.example.test\"}}}'" | sed -n 's/.*"count":\([0-9]*\).*/\1/p'); [ "$N3" = "$N" ] && ok "the update kept the logs" || bad "logs after the update: $N3 (were $N)"
SENT2=$(python3 -I "$REPO/tests/elk/send.py" "$IP" "$W/node-ca.crt" "$W/panel.crt" "$W/panel.key" "$REPO/tests/elk/lines.tsv" panel1.example.test)
for _ in $(seq 1 30); do es -X POST https://127.0.0.1:9200/logs-sentora-*/_refresh > /dev/null 2>&1; N4=$(es "'https://127.0.0.1:9200/logs-sentora-*/_count' -d '{\"query\":{\"term\":{\"sentora.panel\":\"panel1.example.test\"}}}'" | sed -n 's/.*"count":\([0-9]*\).*/\1/p'); [ "${N4:-0}" -ge $((N + SENT2)) ] && break; sleep 3; done
[ "${N4:-0}" = $((N + SENT2)) ] && ok "lines arrive after the update" || bad "after the update $N4, expected $((N + SENT2))"
KBA https://sentora-elk-node/api/saved_objects/dashboard/test-dash | grep -q '"title":"A shared dashboard"' && ok "the update kept the added dashboard" || bad "the update lost the added dashboard"
in_box 'sentora-elk-node dashboard remove shared' > "$OUT/dashboard-remove.txt" 2>&1 && grep -q "Removed 'shared': 2 object" "$OUT/dashboard-remove.txt" \
    && [ "$(KBA "-o /dev/null -w %{http_code} https://sentora-elk-node/api/saved_objects/dashboard/test-dash")" = 404 ] \
    && [ "$(KBA "-o /dev/null -w %{http_code} https://sentora-elk-node/api/saved_objects/index-pattern/test-dv")" = 404 ] \
    && KBA https://sentora-elk-node/api/saved_objects/dashboard/sentora-overview | grep -q '"id":"sentora-overview"' \
    && ok "dashboard remove: exactly what it added is gone, Sentora's stay" || bad "dashboard remove: $(cat "$OUT/dashboard-remove.txt")"

echo; echo "ELK NODE TEST: $FAILS FAIL"
[ "$FAILS" -eq 0 ]
