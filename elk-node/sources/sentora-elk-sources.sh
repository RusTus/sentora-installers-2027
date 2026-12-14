#!/bin/bash
# Sentora Elk node: other sources than the panel (sentora-elk-node fortigate | veeam | m365 | sources).
#
#   sentora-elk-node fortigate ADDRESS   a FortiGate's logs: over TLS on 6516, from ADDRESS only, with the certificate
#                                        made here for it (/root/sentora-fortigate.p12, its password shown once);
#                                        run once for each FortiGate (they all show the same certificate)
#   sentora-elk-node fortigate off [ADDRESS]   stop taking that FortiGate (or all of them)
#   sentora-elk-node veeam ADDRESS       Veeam Backup & Replication's events: over TLS on 6517, from ADDRESS only
#   sentora-elk-node m365 TENANT-ID APP-ID   Microsoft 365 / Entra: sign-ins, Teams and mail activity, service health,
#                                        read with an app registered in Entra (its secret asked for, never shown)
#   sentora-elk-node veeam-api ADDRESS USER   Veeam's REST API (read only): each machine's newest backup, each job's state
#   sentora-elk-node windows ADDRESS     an Active Directory domain controller (run once per DC): its security events
#                                        through Winlogbeat over TLS on 6518, its own certificate, from ADDRESS only;
#                                        makes /root/sentora-dc-ADDRESS.ps1, the setup to run on that DC
#   sentora-elk-node windows off [ADDRESS]   stop taking that DC (or all of them)
#   sentora-elk-node windows-dns ADDRESS [LOG]   that DC's DNS questions, who asked what: Filebeat reads its DNS server's
#                                        debug log (C:\DNSLogs\dns.log, or LOG) and sends it as Winlogbeat does (its
#                                        certificate, 6518); logs-dnsquery-*, 14 days; makes /root/sentora-dcdns-ADDRESS.ps1
#   sentora-elk-node windows-dns off [ADDRESS]   stop taking that DC's DNS questions (or all of them)
#   sentora-elk-node windows-server ADDRESS   a member server (run once per server): logons, processes, services that crash,
#                                        unexpected restarts, programs that crash; Winlogbeat over TLS on 6518 like a DC,
#                                        its own certificate, kept apart (logs-winserver-*); makes /root/sentora-srv-ADDRESS.ps1
#   sentora-elk-node windows-server off [ADDRESS]   stop taking that server (or all of them)
#   sentora-elk-node vsphere ADDRESS USER   VMware vCenter (or one ESXi host): hosts, VMs, datastores each minute,
#                                        read by Metricbeat with a read-only user; vCenter's certificate pinned
#   sentora-elk-node aruba ADDRESS [udp]   an Aruba device (the Mobility Controller, or a switch; run once for each):
#                                        its syslog over TLS on 6519 (or UDP 6519 for one that can not do TLS), from ADDRESS only
#   sentora-elk-node aruba off [ADDRESS]   stop taking that device (or all of them)
#   sentora-elk-node switches add GROUP ADDRESS...   a group of switches (e.g. aruba, arista), added and kept together:
#                                        addresses, ranges (172.16.0.132-135) or networks (172.16.32.0/27, at most 256);
#                                        plain syslog over UDP, on 514 (what every switch can send) and 6519, from those
#                                        addresses only
#   sentora-elk-node switches remove GROUP [ADDRESS...]   drop those switches (or the whole group)
#   sentora-elk-node switches            each group, its switches and when each last sent something
#   sentora-elk-node sflow on ADDRESS... a switch's sFlow (a core switch; run again to add more): UDP 6343, from those
#                                        addresses only, summed per minute; kept 14 days and at most 20 GB (sflow keep DAYS,
#                                        sflow cap GB); sentora-elk-node sflow off [ADDRESS] stops it, sflow shows what came
#   sentora-elk-node aruba-api ADDRESS USER   a Mobility Controller's REST API (a read-only user), every 5 minutes (run once
#                                        for each controller): access points, radios (channel, how busy, noise), each
#                                        phone's signal and retries
#   sentora-elk-node aruba-api off [ADDRESS]   stop reading that controller (or all of them)
#   sentora-elk-node webfilter ADDRESS   the web filter (its SIEM export, ECS over TLS on 6520, from ADDRESS only): reads
#                                        the filter's certificate request (CSR), signs it for that address and prints the
#                                        certificate and this node's authority to paste into the filter
#   sentora-elk-node webfilter off [ADDRESS]   stop taking that web filter (or all of them)
#   sentora-elk-node dnsquery-api ADDRESS [DAYS]   lets the web filter at ADDRESS search the DCs' DNS questions
#                                        (logs-dnsquery-*, nothing else) through a door on 6522 (TLS, that address only):
#                                        makes its API key (read logs-dnsquery-* only, for DAYS days, 365 if not given;
#                                        shown once, here; a new one takes the old one back); dnsquery-api off
#   sentora-elk-node mac-tables on USER [auth=SHA-256] [priv=AES-256] [context=NAME] SWITCH...   the switches' MAC tables
#                                        over SNMPv3 (read only), every 15 minutes: which device is on which port and VLAN;
#                                        mac-tables add|remove SWITCH..., mac-tables off, mac-tables (what is read)
#   sentora-elk-node mac MAC|ADDRESS     which switch port a device is on now, and where it was before
#   sentora-elk-node 3cx ADDRESS         the 3CX phone system: its data connector (call history, audio quality) into this
#                                        node's PostgreSQL (TLS, its own user, from ADDRESS only) and its Remote Syslog over
#                                        TLS on 6521; 3cx tables (what it made there), 3cx password, 3cx off
#   sentora-elk-node SOURCE off          stop taking it (what came in stays until the keeping time ends)
#   sentora-elk-node sources             what is on, and when each last sent something
#
# A FortiGate or Veeam server sends syslog; the node's rsyslog takes it (TLS, firewall: that address only) and hands
# each line to its own Logstash pipeline on 127.0.0.1 (5516, 5517). Microsoft 365 is read by the service
# sentora-elk-reader (its own user, read-only app). Each goes to its own data stream (logs-fortigate-*, logs-veeam-*,
# logs-m365-*) with its own Kibana dashboards. Written by RusTus, 2026-11-20. GPL-3.0.
set -u
umask 077
C=/etc/sentora-elk
SRC=$C/sources
RS=/etc/rsyslog.d/sentora-sources
LIB=/usr/local/lib/sentora-elk
TCX_DB=threecx
[ "$(id -u)" -eq 0 ] || { echo "Run this as root."; exit 1; }
mkdir -p "$SRC"; chmod 700 "$SRC"

say() { printf '%s\n' "$*"; }
# the system's own packages (the installer notes which kind: deb or rpm)
FAMILY=$(cat $C/family 2> /dev/null); FAMILY=${FAMILY:-deb}
pkg_has() { if [ "$FAMILY" = deb ]; then dpkg -s "$1" > /dev/null 2>&1; else rpm -q "$1" > /dev/null 2>&1; fi; }
pkg_add() { if [ "$FAMILY" = deb ]; then DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o Dpkg::Options::=--force-confold "$@"; else dnf -y -q install "$@"; fi; }
ip_ok() { [[ "$1" =~ ^[0-9a-fA-F:.]+$ ]] && python3 -I -c 'import ipaddress,sys; ipaddress.ip_address(sys.argv[1])' "$1" 2> /dev/null; }
# addresses, ranges (172.16.0.132-135) and networks (172.16.32.0/27), each checked, one per line (at most 256)
addr_list() { python3 -I -c '
import ipaddress, sys
out = []
for a in sys.argv[1:]:
    for x in a.replace(",", " ").split():
        try:
            if "/" in x:
                n = ipaddress.ip_network(x, strict=False)
                if n.num_addresses > 256: sys.exit("Too big (256 at most): " + x)
                out += list(n.hosts()) if n.num_addresses > 2 else list(n)
            elif "-" in x:
                f, t = x.split("-", 1)
                f = ipaddress.ip_address(f)
                t = ipaddress.ip_address(t) if "." in t or ":" in t else ipaddress.ip_address(str(f).rsplit(".", 1)[0] + "." + t)
                if not 0 <= int(t) - int(f) < 256: sys.exit("Not a range (256 at most): " + x)
                out += [ipaddress.ip_address(i) for i in range(int(f), int(t) + 1)]
            else:
                out.append(ipaddress.ip_address(x))
        except ValueError:
            sys.exit("Not an address, range or network: " + x)
seen = []
[seen.append(str(i)) for i in out if str(i) not in seen]
if len(seen) > 256: sys.exit("256 addresses at a time at most")
print("\n".join(seen))' "$@"; }
es() { curl -sS --cacert $C/http_ca.crt -u "elastic:$(cat $C/elastic.pw)" -H 'Content-Type: application/json' "$@"; }

# rsyslog's own user and group (Ubuntu drops to syslog:syslog after start)
rs_group() {
    local g
    g=$(grep -hE '^\s*\$PrivDropToGroup\s' /etc/rsyslog.conf /etc/rsyslog.d/*.conf 2> /dev/null | awk '{print $2}' | tail -1)
    [ -n "$g" ] && getent group "$g" > /dev/null && echo "$g" || echo root
}

# Logstash: Sentora's pipeline, and one per source that is on
pipelines() {
    mkdir -p /etc/logstash/sources.d; chown root:logstash /etc/logstash/sources.d; chmod 750 /etc/logstash/sources.d
    {
        echo "# Sentora Elk node: one pipeline for the panel, one per other source (sentora-elk-node sources)."
        echo "- pipeline.id: sentora"
        echo "  path.config: \"/etc/logstash/conf.d/sentora.conf\""
        local s
        if { [ -s "$SRC/windows" ] || [ -s "$SRC/winserver" ]; } && [ -f "$C/files/windows.conf" ]; then
            windows_certs
            # (the domain controllers' and the member servers' addresses are written into the pipeline's check)
            list=$(grep -hE '^[0-9a-fA-F:.]+$' "$SRC/windows" 2> /dev/null | sed 's/.*/"&"/' | paste -sd, -)
            slist=$(grep -hE '^[0-9a-fA-F:.]+$' "$SRC/winserver" 2> /dev/null | sed 's/.*/"&"/' | paste -sd, -)
            dlist=$(grep -hE '^[0-9a-fA-F:.]+$' "$SRC/windows-dns" 2> /dev/null | sed 's/.*/"&"/' | paste -sd, -)
            sed -e "s/SENTORA_DC_LIST/$list/g" -e "s/SENTORA_SRV_LIST/$slist/" -e "s/SENTORA_DNS_LIST/$dlist/" "$C/files/windows.conf" > /etc/logstash/sources.d/windows.conf.new
            chown root:logstash /etc/logstash/sources.d/windows.conf.new; chmod 640 /etc/logstash/sources.d/windows.conf.new
            mv /etc/logstash/sources.d/windows.conf.new /etc/logstash/sources.d/windows.conf
            echo "- pipeline.id: windows"
            echo "  path.config: \"/etc/logstash/sources.d/windows.conf\""
        else
            rm -f /etc/logstash/sources.d/windows.conf
        fi
        if [ -s "$SRC/webfilter" ] && [ -f "$C/files/webfilter.conf" ]; then
            webfilter_certs
            # (the web filters' addresses are written into the pipeline's check)
            list=$(grep -E '^[0-9a-fA-F:.]+$' "$SRC/webfilter" | sed 's/.*/"&"/' | paste -sd, -)
            sed "s/SENTORA_WF_LIST/$list/" "$C/files/webfilter.conf" > /etc/logstash/sources.d/webfilter.conf.new
            chown root:logstash /etc/logstash/sources.d/webfilter.conf.new; chmod 640 /etc/logstash/sources.d/webfilter.conf.new
            mv /etc/logstash/sources.d/webfilter.conf.new /etc/logstash/sources.d/webfilter.conf
            echo "- pipeline.id: webfilter"
            echo "  path.config: \"/etc/logstash/sources.d/webfilter.conf\""
        else
            rm -f /etc/logstash/sources.d/webfilter.conf
        fi
        if [ -s "$SRC/3cx" ] && [ -f "$C/files/threecx.conf" ]; then
            install -m 640 -o root -g logstash "$C/files/threecx.conf" /etc/logstash/sources.d/threecx.conf
            echo "- pipeline.id: threecx"
            echo "  path.config: \"/etc/logstash/sources.d/threecx.conf\""
        else
            rm -f /etc/logstash/sources.d/threecx.conf
        fi
        for s in fortigate veeam vsphere aruba sflow; do
            if [ -s "$SRC/$s" ] && [ -f "$C/files/$s.conf" ]; then
                install -m 640 -o root -g logstash "$C/files/$s.conf" "/etc/logstash/sources.d/$s.conf"
                echo "- pipeline.id: $s"
                echo "  path.config: \"/etc/logstash/sources.d/$s.conf\""
            else
                rm -f "/etc/logstash/sources.d/$s.conf"
            fi
        done
    } > /etc/logstash/pipelines.yml.new
    chown root:logstash /etc/logstash/pipelines.yml.new; chmod 640 /etc/logstash/pipelines.yml.new
    mv /etc/logstash/pipelines.yml.new /etc/logstash/pipelines.yml
}

# the domain controllers' own authority (it signs only their certificates) and what Logstash needs for port 6518
windows_ca() {
    [ -s "$SRC/windows-ca.crt" ] && return 0
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -keyout "$SRC/windows-ca.key" -out "$SRC/windows-ca.crt" \
        -subj "/CN=Sentora Elk node: domain controllers" -days 7300 -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -addext subjectKeyIdentifier=hash 2> /dev/null
}
windows_certs() {
    local d=/etc/logstash/sentora/windows
    mkdir -p "$d"; chown root:logstash "$d"; chmod 750 "$d"
    # (the node shows the certificate with its addresses, as for Veeam: Winlogbeat checks the address it connects to)
    cat $C/web.crt $C/ca.crt > "$d/node.crt.new"; install -m 640 -o root -g logstash "$d/node.crt.new" "$d/node.crt"; rm -f "$d/node.crt.new"
    openssl pkcs8 -topk8 -nocrypt -in $C/web.key -out "$d/node.key.new" && install -m 640 -o root -g logstash "$d/node.key.new" "$d/node.key"; rm -f "$d/node.key.new"
    install -m 640 -o root -g logstash "$SRC/windows-ca.crt" "$d/dc-ca.crt"
}

# the web filters' own authority (it signs only their certificates) and what Logstash needs for port 6520
webfilter_ca() {
    [ -s "$SRC/webfilter-ca.crt" ] && return 0
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -keyout "$SRC/webfilter-ca.key" -out "$SRC/webfilter-ca.crt" \
        -subj "/CN=Sentora Elk node: web filters" -days 7300 -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -addext subjectKeyIdentifier=hash 2> /dev/null
}
webfilter_certs() {
    local d=/etc/logstash/sentora/webfilter
    mkdir -p "$d"; chown root:logstash "$d"; chmod 750 "$d"
    # (the node shows the certificate with its addresses: the filter checks the address it connects to)
    cat $C/web.crt $C/ca.crt > "$d/node.crt.new"; install -m 640 -o root -g logstash "$d/node.crt.new" "$d/node.crt"; rm -f "$d/node.crt.new"
    openssl pkcs8 -topk8 -nocrypt -in $C/web.key -out "$d/node.key.new" && install -m 640 -o root -g logstash "$d/node.key.new" "$d/node.key"; rm -f "$d/node.key.new"
    install -m 640 -o root -g logstash "$SRC/webfilter-ca.crt" "$d/wf-ca.crt"
}

# rsyslog: TLS inputs for the syslog sources that are on (and nothing when none is)
rsyslog_conf() {
    local f=/etc/rsyslog.d/40-sentora-sources.conf any=0 s
    for s in fortigate veeam aruba 3cx; do [ -s "$SRC/$s" ] && any=1; done
    if [ "$any" = 0 ]; then
        [ -f "$f" ] && { rm -f "$f"; systemctl restart rsyslog > /dev/null 2>&1; }
        return 0
    fi
    command -v rsyslogd > /dev/null && pkg_has rsyslog-gnutls || \
        pkg_add rsyslog rsyslog-gnutls > /dev/null 2>&1 || { say "Could not install rsyslog's TLS part."; return 1; }
    local g; g=$(rs_group)
    mkdir -p "$RS"; chown root:"$g" "$RS"; chmod 750 "$RS"
    install -m 640 -o root -g "$g" $C/ca.crt "$RS/ca.crt"
    cat $C/node.crt $C/ca.crt > "$RS/node.crt.new"; install -m 640 -o root -g "$g" "$RS/node.crt.new" "$RS/node.crt"; rm -f "$RS/node.crt.new"
    install -m 640 -o root -g "$g" $C/node.key "$RS/node.key"
    # (Veeam's Windows checks the name it connects to: the certificate with this node's addresses, Kibana's)
    cat $C/web.crt $C/ca.crt > "$RS/web.crt.new"; install -m 640 -o root -g "$g" "$RS/web.crt.new" "$RS/web.crt"; rm -f "$RS/web.crt.new"
    install -m 640 -o root -g "$g" $C/web.key "$RS/web.key"
    local imtcp='module(load="imtcp")' imudp='module(load="imudp")'
    # (loaded by another file already? only a line that is not a comment counts: Ubuntu ships it commented out)
    grep -lqsE '^[[:space:]]*(module\(load="imtcp"|\$ModLoad[[:space:]]+imtcp)' /etc/rsyslog.conf $(ls /etc/rsyslog.d/*.conf 2> /dev/null | grep -v 40-sentora-sources) 2> /dev/null && imtcp='# (imtcp is loaded by another file)'
    grep -lqsE '^[[:space:]]*(module\(load="imudp"|\$ModLoad[[:space:]]+imudp)' /etc/rsyslog.conf $(ls /etc/rsyslog.d/*.conf 2> /dev/null | grep -v 40-sentora-sources) 2> /dev/null && imudp='# (imudp is loaded by another file)'
    # (Aruba: the devices' addresses, those that send over TLS and those that can only send UDP)
    local atls='' audp=''
    if [ -s "$SRC/aruba" ]; then
        atls=$(awk '$2 == "tls" && $1 ~ /^[0-9a-fA-F:.]+$/ {printf "%s\"%s\"", (n++ ? ", " : ""), $1}' "$SRC/aruba")
        audp=$(awk '$2 == "udp" && $1 ~ /^[0-9a-fA-F:.]+$/ {printf "%s\"%s\"", (n++ ? ", " : ""), $1}' "$SRC/aruba")
    fi
    {
        echo "# Sentora Elk node: other sources over TLS (sentora-elk-node sources). Made anew by that command."
        echo "$imtcp"
        [ -n "$audp" ] && echo "$imudp"
        echo 'template(name="sentora_src_json" type="list" option.jsonf="on") {'
        echo '    property(outname="message" name="rawmsg" format="jsonf")'
        echo '    property(outname="from" name="fromhost-ip" format="jsonf")'
        echo '}'
        # (FortiGates: each one's address, one to a line; they all show the same certificate)
        local fgt=''
        [ -s "$SRC/fortigate" ] && fgt=$(awk '$1 ~ /^[0-9a-fA-F:.]+$/ {printf "%s\"%s\"", (n++ ? ", " : ""), $1}' "$SRC/fortigate")
        if [ -n "$fgt" ]; then
            # (the FortiGate shows the certificate made for it: signed by this node's authority, named sentora-fortigate)
            echo "input(type=\"imtcp\" port=\"6516\" name=\"fortigate\" ruleset=\"sentora_fortigate\" MaxSessions=\"20\""
            echo "      StreamDriver.Name=\"gtls\" StreamDriver.Mode=\"1\" StreamDriver.AuthMode=\"x509/name\" PermittedPeer=[\"sentora-fortigate\"]"
            echo "      StreamDriver.CAFile=\"$RS/ca.crt\" StreamDriver.CertFile=\"$RS/node.crt\" StreamDriver.KeyFile=\"$RS/node.key\")"
            echo "ruleset(name=\"sentora_fortigate\") {"
            echo "    if \$fromhost-ip == [$fgt] then {"
            echo '        action(type="omfwd" target="127.0.0.1" port="5516" protocol="tcp" template="sentora_src_json"'
            echo '               queue.type="LinkedList" queue.filename="sentora_fortigate" queue.maxDiskSpace="1g" queue.saveOnShutdown="on" action.resumeRetryCount="-1")'
            echo '    }'
            echo '    stop'
            echo '}'
        fi
        if [ -s "$SRC/veeam" ]; then
            # (Veeam offers TLS without a certificate of its own: its address only, here and in the firewall)
            echo "input(type=\"imtcp\" port=\"6517\" name=\"veeam\" ruleset=\"sentora_veeam\" MaxSessions=\"20\""
            echo "      StreamDriver.Name=\"gtls\" StreamDriver.Mode=\"1\" StreamDriver.AuthMode=\"anon\""
            echo "      StreamDriver.CAFile=\"$RS/ca.crt\" StreamDriver.CertFile=\"$RS/web.crt\" StreamDriver.KeyFile=\"$RS/web.key\")"
            echo "ruleset(name=\"sentora_veeam\") {"
            echo "    if \$fromhost-ip == \"$(cat "$SRC/veeam")\" then {"
            echo '        action(type="omfwd" target="127.0.0.1" port="5517" protocol="tcp" template="sentora_src_json"'
            echo '               queue.type="LinkedList" queue.filename="sentora_veeam" queue.maxDiskSpace="1g" queue.saveOnShutdown="on" action.resumeRetryCount="-1")'
            echo '    }'
            echo '    stop'
            echo '}'
        fi
        if [ -s "$SRC/3cx" ]; then
            # (3CX shows no certificate of its own: its address only, here and in the firewall; it checks the node's)
            echo "input(type=\"imtcp\" port=\"6521\" name=\"threecx\" ruleset=\"sentora_threecx\" MaxSessions=\"20\""
            echo "      StreamDriver.Name=\"gtls\" StreamDriver.Mode=\"1\" StreamDriver.AuthMode=\"anon\""
            echo "      StreamDriver.CAFile=\"$RS/ca.crt\" StreamDriver.CertFile=\"$RS/web.crt\" StreamDriver.KeyFile=\"$RS/web.key\")"
            echo "ruleset(name=\"sentora_threecx\") {"
            echo "    if \$fromhost-ip == \"$(cat "$SRC/3cx")\" then {"
            echo '        action(type="omfwd" target="127.0.0.1" port="5521" protocol="tcp" template="sentora_src_json"'
            echo '               queue.type="LinkedList" queue.filename="sentora_threecx" queue.maxDiskSpace="1g" queue.saveOnShutdown="on" action.resumeRetryCount="-1")'
            echo '    }'
            echo '    stop'
            echo '}'
        fi
        if [ -n "$atls" ] || [ -n "$audp" ]; then
            # Aruba: the controller and the switches show no certificate of their own; their addresses only, here and in
            # the firewall (the node shows the certificate with its addresses, as for Veeam: they check it against the node's CA)
            echo 'ruleset(name="sentora_aruba_out") {'
            echo '    action(type="omfwd" target="127.0.0.1" port="5520" protocol="tcp" template="sentora_src_json"'
            echo '           queue.type="LinkedList" queue.filename="sentora_aruba" queue.maxDiskSpace="1g" queue.saveOnShutdown="on" action.resumeRetryCount="-1")'
            echo '}'
        fi
        if [ -n "$atls" ]; then
            echo "input(type=\"imtcp\" port=\"6519\" name=\"aruba\" ruleset=\"sentora_aruba\" MaxSessions=\"50\""
            echo "      StreamDriver.Name=\"gtls\" StreamDriver.Mode=\"1\" StreamDriver.AuthMode=\"anon\""
            echo "      StreamDriver.CAFile=\"$RS/ca.crt\" StreamDriver.CertFile=\"$RS/web.crt\" StreamDriver.KeyFile=\"$RS/web.key\")"
            echo 'ruleset(name="sentora_aruba") {'
            echo "    if \$fromhost-ip == [$atls] then call sentora_aruba_out"
            echo '    stop'
            echo '}'
        fi
        if [ -n "$audp" ]; then
            # (UDP, for a device that can not do TLS: no encryption, so its addresses only; on 6519 and on 514, where
            # an older switch, a ProCurve 2610 or a 2920, can only send; 514 left out when another file already takes it)
            echo 'input(type="imudp" port="6519" name="aruba_udp" ruleset="sentora_aruba_udp")'
            if grep -lqsE '^[^#]*(port="514"|UDPServerRun[[:space:]]+514)' /etc/rsyslog.conf $(ls /etc/rsyslog.d/*.conf 2> /dev/null | grep -v 40-sentora-sources) 2> /dev/null; then
                echo '# (UDP 514 is taken by another rsyslog file: the switches send to 6519)'
            else
                echo 'input(type="imudp" port="514" name="aruba_udp514" ruleset="sentora_aruba_udp")'
            fi
            echo 'ruleset(name="sentora_aruba_udp") {'
            echo "    if \$fromhost-ip == [$audp] then call sentora_aruba_out"
            echo '    stop'
            echo '}'
        fi
    } > "$f.new"
    chmod 644 "$f.new"; mv "$f.new" "$f"
    if ! rsyslogd -N1 > $C/rsyslog-check.txt 2>&1; then
        rm -f "$f"; systemctl restart rsyslog > /dev/null 2>&1
        say "rsyslog refused the settings (see $C/rsyslog-check.txt); nothing was changed."
        grep -v -e 'config validation run' -e 'End of config validation' $C/rsyslog-check.txt | head -5 | sed 's/^/  /'; return 1
    fi
    systemctl enable rsyslog > /dev/null 2>&1; systemctl restart rsyslog
}

# the reader (Microsoft 365): on while it has something to read
reader() {
    if [ -s "$SRC/m365" ] || [ -s "$SRC/veeam-api" ] || [ -s "$SRC/aruba-api" ] || [ -s "$SRC/mactable" ] || [ -s "$SRC/3cx" ]; then
        systemctl enable sentora-elk-reader > /dev/null 2>&1; systemctl restart sentora-elk-reader
    else
        systemctl disable --now sentora-elk-reader > /dev/null 2>&1
    fi
}

# 3CX's data connector writes into the node's own PostgreSQL (sentora-elk-node 3cx): database threecx, its user threecx
# (password, over TLS only, from the 3CX server's address only), the reader through the socket as itself (read only).
# Installed and started only while 3CX is on; the system's own PostgreSQL package and service.
pg() { ( cd / && runuser -u postgres -- psql -X -A -t -q -v ON_ERROR_STOP=1 "$@" ); }
pg_setup() {
    local a=$1 fresh=0 d hba tls n
    if { [ "$FAMILY" = deb ] && ! pkg_has postgresql; } || { [ "$FAMILY" != deb ] && ! pkg_has postgresql-server; }; then
        say "Installing PostgreSQL..."
        if [ "$FAMILY" = deb ]; then pkg_add postgresql > $C/postgresql-install.log 2>&1; else pkg_add postgresql-server > $C/postgresql-install.log 2>&1; fi \
            || { say "Could not install PostgreSQL (see $C/postgresql-install.log)."; return 1; }
    fi
    # (the RPM systems make the database folder only when asked)
    if [ "$FAMILY" != deb ] && [ ! -s /var/lib/pgsql/data/PG_VERSION ]; then
        postgresql-setup --initdb > $C/postgresql-install.log 2>&1 || { say "PostgreSQL could not make its folder (see $C/postgresql-install.log)."; return 1; }
    fi
    # (installing it can make systemd start itself anew, which it answers only after a moment)
    for _ in $(seq 1 30); do systemctl show -p Version > /dev/null 2>&1 && break; sleep 1; done
    systemctl enable postgresql > /dev/null 2>&1
    for _ in $(seq 1 30); do pg -c 'SELECT 1' > /dev/null 2>&1 && break; systemctl start postgresql > /dev/null 2>&1; sleep 1; done
    pg -c 'SELECT 1' > /dev/null 2>&1 || { say "PostgreSQL did not start (journalctl -u postgresql)."; return 1; }
    d=$(pg -c 'SHOW data_directory'); hba=$(pg -c 'SHOW hba_file')
    [ -d "$d" ] && [ -f "$hba" ] || { say "PostgreSQL's folders were not found."; return 1; }
    # its certificate: the one with this node's addresses (signed by the node's authority, which the 3CX server trusts)
    tls=$d/sentora-tls; install -d -m 700 -o postgres -g postgres "$tls"
    cat $C/web.crt $C/ca.crt > "$tls/server.crt.new"; install -m 600 -o postgres -g postgres "$tls/server.crt.new" "$tls/server.crt"; rm -f "$tls/server.crt.new"
    install -m 600 -o postgres -g postgres $C/web.key "$tls/server.key"
    command -v restorecon > /dev/null && restorecon -R "$tls" 2> /dev/null
    # who may come in: these lines first (the first line that fits decides); everything else as the system had it,
    # which lets no other address in
    {
        echo "# sentora-elk-node 3cx: begin (made anew by that command)"
        echo "local   $TCX_DB   sentora-elk-reader   peer"
        echo "hostssl $TCX_DB   threecx   $a/$([[ "$a" == *:* ]] && echo 128 || echo 32)   scram-sha-256"
        echo "local   all   sentora-elk-reader,threecx   reject"
        echo "host    all   sentora-elk-reader,threecx   all   reject"
        echo "host    all   all   0.0.0.0/0   reject"
        echo "host    all   all   ::/0   reject"
        echo "# sentora-elk-node 3cx: end"
        sed '/^# sentora-elk-node 3cx: begin/,/^# sentora-elk-node 3cx: end/d' "$hba"
    } > "$hba.new"
    chown postgres:postgres "$hba.new"; chmod 640 "$hba.new"; mv "$hba.new" "$hba"
    command -v restorecon > /dev/null && restorecon "$hba" 2> /dev/null
    pg <<'SQL' > /dev/null || { say "PostgreSQL refused the settings."; return 1; }
ALTER SYSTEM SET listen_addresses = '*';
ALTER SYSTEM SET ssl = on;
ALTER SYSTEM SET ssl_cert_file = 'sentora-tls/server.crt';
ALTER SYSTEM SET ssl_key_file = 'sentora-tls/server.key';
ALTER SYSTEM SET ssl_min_protocol_version = 'TLSv1.2';
ALTER SYSTEM SET password_encryption = 'scram-sha-256';
SQL
    if [ "$(pg -c "SELECT 1 FROM pg_roles WHERE rolname = 'threecx'")" != 1 ]; then
        pg -c 'CREATE ROLE threecx LOGIN' > /dev/null || return 1; fresh=1
    fi
    # (3cx off locked it; its password stays, so the data connector goes on as it was set up)
    pg -c 'ALTER ROLE threecx LOGIN' > /dev/null || return 1
    [ "$(pg -c "SELECT 1 FROM pg_roles WHERE rolname = 'sentora-elk-reader'")" = 1 ] || pg -c 'CREATE ROLE "sentora-elk-reader" LOGIN' > /dev/null || return 1
    pg -c 'GRANT pg_read_all_data TO "sentora-elk-reader"' > /dev/null 2>&1
    [ "$(pg -c "SELECT 1 FROM pg_database WHERE datname = '$TCX_DB'")" = 1 ] || pg -c "CREATE DATABASE $TCX_DB OWNER threecx" > /dev/null || return 1
    pg <<SQL > /dev/null
REVOKE ALL ON DATABASE $TCX_DB FROM PUBLIC;
GRANT CONNECT ON DATABASE $TCX_DB TO "sentora-elk-reader";
SQL
    systemctl restart postgresql
    for _ in $(seq 1 30); do pg -c 'SELECT 1' > /dev/null 2>&1 && break; sleep 1; done
    [ "$(pg -c 'SHOW ssl')" = on ] || { say "PostgreSQL did not switch TLS on (journalctl -u postgresql)."; return 1; }
    # (a new user gets its password now; it is shown once)
    [ "$fresh" = 1 ] && pg_password
    return 0
}
pg_password() {
    TCX_PW=$(openssl rand -base64 33 | tr -dc 'A-Za-z0-9' | cut -c1-28)
    printf "ALTER ROLE threecx PASSWORD '%s';\n" "$TCX_PW" | pg > /dev/null || { say "PostgreSQL refused the password."; return 1; }
}
pg_off() {
    command -v psql > /dev/null || return 0
    local hba; hba=$(pg -c 'SHOW hba_file' 2> /dev/null)
    if [ -f "$hba" ]; then sed -i '/^# sentora-elk-node 3cx: begin/,/^# sentora-elk-node 3cx: end/d' "$hba"; fi
    pg -c 'ALTER ROLE threecx NOLOGIN' > /dev/null 2>&1
    systemctl disable --now postgresql > /dev/null 2>&1
}

# vCenter's reader: Metricbeat as its own service and user, trusting only vCenter's certificate (SSL_CERT_FILE)
VS=/etc/sentora-elk-vsphere
vsphere_service() {
    if [ ! -s "$SRC/vsphere" ] || [ ! -s "$VS/metricbeat.yml" ]; then
        systemctl disable --now sentora-vsphere > /dev/null 2>&1; return 0
    fi
    cat > /etc/systemd/system/sentora-vsphere.service <<'UNIT_EOF'
[Unit]
Description=Sentora Elk node: VMware vCenter reader (Metricbeat, read only)
After=network-online.target logstash.service
Wants=network-online.target

[Service]
User=sentora-vsphere
Group=sentora-vsphere
Environment=SSL_CERT_FILE=/etc/sentora-elk-vsphere/vcenter.pem
ExecStart=/usr/share/metricbeat/bin/metricbeat --environment systemd -c /etc/sentora-elk-vsphere/metricbeat.yml --path.home /usr/share/metricbeat --path.config /etc/sentora-elk-vsphere --path.data /var/lib/sentora-vsphere --path.logs /var/log/sentora-vsphere
Restart=always
RestartSec=10
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ReadWritePaths=/var/lib/sentora-vsphere /var/log/sentora-vsphere

[Install]
WantedBy=multi-user.target
UNIT_EOF
    systemctl daemon-reload
    systemctl enable sentora-vsphere > /dev/null 2>&1; systemctl restart sentora-vsphere
}

# which sources are on, for the alerts service (the panel shows it): on or off only, no addresses
publish() {
    local s out='{'
    for s in fortigate veeam m365 windows winserver vsphere aruba sflow webfilter mactable 3cx; do [ -s "$SRC/$s" ] && out="$out\"$s\": \"on\", " || out="$out\"$s\": \"off\", "; done
    out="${out%, }}"
    [ -d /etc/sentora-elk-alerts ] && { printf '%s\n' "$out" > /etc/sentora-elk-alerts/sources.json; chown root:sentora-elk-alerts /etc/sentora-elk-alerts/sources.json; chmod 640 /etc/sentora-elk-alerts/sources.json; }
}

# when the collector last had a datagram from that switch (its status file, written each minute)
sflow_last() {
    python3 -I -c 'import json,sys,time
try:
    g = json.load(open("/var/lib/sentora-elk-sflow/status.json"))["agents"].get(sys.argv[1])
except (OSError, ValueError, KeyError):
    g = None
print(time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime(g["last"])) + " (%d samples since the collector started)" % g["samples"] if g and g.get("last") else "nothing yet")' "$1"
}

# the sFlow collector: its list of switches (root's; its user reads it), on while there is one, and the size cap's timer
sflow_service() {
    if [ -s "$SRC/sflow" ] && [ -f /etc/systemd/system/sentora-elk-sflow.service ]; then
        install -m 640 -o root -g sentora-elk-sflow "$SRC/sflow" /etc/sentora-elk-sflow/agents
        systemctl enable sentora-elk-sflow sentora-elk-sflow-trim.timer > /dev/null 2>&1
        systemctl restart sentora-elk-sflow; systemctl start sentora-elk-sflow-trim.timer
    else
        systemctl disable --now sentora-elk-sflow sentora-elk-sflow-trim.timer > /dev/null 2>&1
        [ -d /etc/sentora-elk-sflow ] && install -m 640 -o root -g sentora-elk-sflow /dev/null /etc/sentora-elk-sflow/agents 2> /dev/null
    fi
    return 0
}

# the web filter's door to the DCs' DNS questions (6522): the allowed address (and this node itself, for the check),
# the node's certificate (its addresses, signed by the node's authority) and Elasticsearch's authority
dnsapi_service() {
    local d=/etc/sentora-elk-dnsapi
    if [ -s "$SRC/dnsquery-api" ] && [ -f /etc/systemd/system/sentora-elk-dnsapi.service ]; then
        { cat "$SRC/dnsquery-api"; echo 127.0.0.1; } > "$d/allowed.new"
        cat $C/web.crt $C/ca.crt > "$d/tls.crt.new"
        install -m 640 -o root -g sentora-elk-dnsapi "$d/allowed.new" "$d/allowed"
        install -m 640 -o root -g sentora-elk-dnsapi "$d/tls.crt.new" "$d/tls.crt"
        install -m 640 -o root -g sentora-elk-dnsapi $C/web.key "$d/tls.key"
        install -m 640 -o root -g sentora-elk-dnsapi $C/http_ca.crt "$d/http_ca.crt"
        rm -f "$d/allowed.new" "$d/tls.crt.new"
        systemctl enable sentora-elk-dnsapi > /dev/null 2>&1; systemctl restart sentora-elk-dnsapi
    else
        systemctl disable --now sentora-elk-dnsapi > /dev/null 2>&1
        [ -d "$d" ] && install -m 640 -o root -g sentora-elk-dnsapi /dev/null "$d/allowed" 2> /dev/null
    fi
    return 0
}

# the door's API keys (made by dnsquery-api, marked {"sentora":"dnsquery"}): their ids, or "id until" with "dates"
dnsapi_keys() {
    es "https://127.0.0.1:9200/_security/api_key?name=sentora-dnsquery-read-*&active_only=true" 2> /dev/null | python3 -I -c 'import json,sys,time
try:
    k = json.load(sys.stdin).get("api_keys", [])
except ValueError:
    k = []
for x in k:
    if (x.get("metadata") or {}).get("sentora") == "dnsquery" and not x.get("invalidated"):
        if x.get("expiration") and x["expiration"] < time.time() * 1000:
            continue
        print(x["id"] + ((" " + (time.strftime("%Y-%m-%d", time.gmtime(x["expiration"] / 1000)) if x.get("expiration") else "never")) if sys.argv[1:] else ""))' "$@"
}
dnsapi_revoke() {
    local i
    for i in $(dnsapi_keys); do
        [[ "$i" =~ ^[A-Za-z0-9_-]{8,64}$ ]] && es -X DELETE https://127.0.0.1:9200/_security/api_key -d "{\"ids\":[\"$i\"]}" > /dev/null
    done
}

apply() {
    local rc=0
    publish
    pipelines
    # (rsyslog refusing its settings still lets the firewall and pipelines follow the list: a port switched off closes)
    rsyslog_conf || rc=1
    # (not during the installer's --update: the node command is put in place after this step, and its firewall step
    # makes the rules with the new one; the older one read a FortiGate list as one address, "Bad source address")
    [ "${SENTORA_NO_FW:-}" = 1 ] || /usr/local/sbin/sentora-elk-node firewall > /dev/null || say "The firewall rules were not made again: sentora-elk-node firewall"
    systemctl restart logstash
    reader
    vsphere_service
    sflow_service
    dnsapi_service
    return $rc
}

case "${1:-sources}" in
    fortigate)
        a=${2:-}
        if [ "$a" = off ]; then
            b=${3:-}
            if [ -n "$b" ]; then awk -v b="$b" '$1 != b' "$SRC/fortigate" > "$SRC/fortigate.new" 2> /dev/null; mv "$SRC/fortigate.new" "$SRC/fortigate"
            else rm -f "$SRC/fortigate"; fi
            [ -s "$SRC/fortigate" ] || rm -f "$SRC/fortigate"
            apply; say "The FortiGate${b:+ $b}'s logs are no longer taken."; exit 0
        fi
        ip_ok "$a" || { say "sentora-elk-node fortigate ADDRESS   (a FortiGate's address as this node sees it; run once for each FortiGate)"; exit 2; }
        touch "$SRC/fortigate"; awk -v b="$a" '$1 != b' "$SRC/fortigate" > "$SRC/fortigate.new"; echo "$a" >> "$SRC/fortigate.new"; mv "$SRC/fortigate.new" "$SRC/fortigate"; chmod 600 "$SRC/fortigate"
        # its certificate (a client certificate signed by this node's authority), for the FortiGate to show
        if [ ! -s "$SRC/fortigate.crt" ]; then
            openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$SRC/fortigate.key" -out "$SRC/fortigate.csr" -subj "/CN=sentora-fortigate" 2> /dev/null
            printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=clientAuth\nsubjectAltName=DNS:sentora-fortigate\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$SRC/fortigate.ext"
            openssl x509 -req -in "$SRC/fortigate.csr" -CA $C/ca.crt -CAkey $C/ca.key -CAcreateserial -out "$SRC/fortigate.crt" -days 3650 -extfile "$SRC/fortigate.ext" 2> /dev/null \
                || { say "Could not make the FortiGate's certificate."; exit 1; }
            rm -f "$SRC/fortigate.csr" "$SRC/fortigate.ext"
        fi
        p=$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | cut -c1-16)
        # (the older PKCS #12 form, 3DES with a SHA-1 MAC: FortiOS 7.4 can not read OpenSSL 3's default, AES with PBKDF2;
        # it only carries the key to the FortiGate, under a random 16-character password, and is deleted after the import)
        openssl pkcs12 -export -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 -inkey "$SRC/fortigate.key" -in "$SRC/fortigate.crt" -certfile $C/ca.crt -name sentora-fortigate -passout "pass:$p" -out /root/sentora-fortigate.p12 2> /dev/null
        install -m 644 $C/ca.crt /root/sentora-elk-ca.crt; chmod 600 /root/sentora-fortigate.p12
        apply || exit 1
        me=$(hostname -I 2> /dev/null | awk '{print $1}')
        say "The node takes the FortiGate's logs from $a on port 6516 (TLS, its certificate only)."
        say "  FortiGates taken now: $(awk '{print $1}' "$SRC/fortigate" | paste -sd' ' -)   (another one: sentora-elk-node fortigate ITS-ADDRESS)"
        say ""
        say "On your PC, copy two files from this node (they are in /root): sentora-fortigate.p12 and sentora-elk-ca.crt"
        say "  The certificate's import password (shown only now): $p"
        say ""
        say "On the FortiGate (web page): System > Certificates > Create/Import > Certificate > Import Certificate:"
        say "  1. Type PKCS #12 Certificate: sentora-fortigate.p12, the password above, name it sentora-fortigate."
        say "     (once every FortiGate has it, delete the .p12 from your PC: it holds the certificate's key)"
        say "  2. Create/Import > CA Certificate > File: sentora-elk-ca.crt (it becomes CA_Cert_1 or similar)."
        say "Then on the FortiGate's CLI:"
        say "  config log syslogd setting"
        say "    set status enable"
        say "    set server \"$me\""
        say "    set mode reliable"
        say "    set port 6516"
        say "    set enc-algorithm high"
        say "    set certificate \"sentora-fortigate\""
        say "    set source-ip \"$a\"   (the address the node knows it by; needed when its logs go through a VPN tunnel)"
        say "  end"
        say "  config log syslogd filter"
        say "    set severity information"
        say "    set forward-traffic enable"
        say "  end"
        say "For the sites people visit: a web filter profile on the LAN-to-internet policy (Security Profiles > Web Filter;"
        say "\"monitor\" logs every site without blocking), and \"Log Allowed Traffic: All Sessions\" on that policy." ;;
    veeam)
        a=${2:-}
        if [ "$a" = off ]; then rm -f "$SRC/veeam"; apply; say "Veeam's events are no longer taken."; exit 0; fi
        ip_ok "$a" || { say "sentora-elk-node veeam ADDRESS   (the Veeam Backup & Replication server's address as this node sees it)"; exit 2; }
        echo "$a" > "$SRC/veeam"
        install -m 644 $C/ca.crt /root/sentora-elk-ca.crt
        apply || exit 1
        me=$(hostname -I 2> /dev/null | awk '{print $1}')
        say "The node takes Veeam's events from $a on port 6517 (TLS)."
        say ""
        say "On the Veeam server: copy /root/sentora-elk-ca.crt from this node and import it into the Windows certificate store"
        say "  (Local Computer > Trusted Root Certification Authorities), so Veeam trusts this node's certificate."
        say "In the Veeam console: menu > Options > Event Forwarding > Syslog server: Add"
        say "  Server: $me   Port: 6517   Transport: TLS   (Veeam Backup & Replication 12.1 or newer)"
        say "  (the node's certificate there carries the address $me; use that address, not another name)" ;;
    m365)
        t=${2:-}; a=${3:-}
        if [ "$t" = off ]; then rm -f "$SRC/m365" "$SRC/m365.secret"; install -m 640 -o root -g sentora-elk-reader /dev/null /etc/sentora-elk-reader/m365.json 2> /dev/null; publish; reader; say "Microsoft 365 is no longer read."; exit 0; fi
        re='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
        [[ "$t" =~ $re ]] && [[ "$a" =~ $re ]] || { say "sentora-elk-node m365 TENANT-ID APP-ID   (both from Entra: the app's Overview page)"; exit 2; }
        read -r -s -p "The app's client secret (Value, not ID): " sec; echo
        [ -n "$sec" ] && [ ${#sec} -le 200 ] && [[ "$sec" != *[[:space:]\"\\]* ]] || { say "That is not a client secret."; exit 2; }
        printf '{"tenant": "%s", "app": "%s", "secret": "%s"}\n' "$t" "$a" "$sec" > /etc/sentora-elk-reader/m365.json.new
        chown root:sentora-elk-reader /etc/sentora-elk-reader/m365.json.new; chmod 640 /etc/sentora-elk-reader/m365.json.new
        mv /etc/sentora-elk-reader/m365.json.new /etc/sentora-elk-reader/m365.json
        echo "$t" > "$SRC/m365"
        publish
        reader
        sleep 5
        runuser -u sentora-elk-reader -- /usr/bin/python3 -I /usr/local/lib/sentora-elk-reader/sentora-elk-reader.py check ;;
    veeam-api)
        a=${2:-}; u=${3:-}
        if [ "$a" = off ]; then rm -f "$SRC/veeam-api"; install -m 640 -o root -g sentora-elk-reader /dev/null /etc/sentora-elk-reader/veeam.json; publish; reader; say "Veeam's API is no longer read."; exit 0; fi
        ip_ok "$a" && [[ "$u" =~ ^[A-Za-z0-9._@\\-]{1,128}$ ]] || { say "sentora-elk-node veeam-api VEEAM-SERVER-ADDRESS USER   (a Veeam user with the Veeam Backup Viewer role is enough)"; exit 2; }
        # Veeam's API has its own certificate: its fingerprint is shown once, to check, and then only that one is accepted
        fp=$(timeout 15 openssl s_client -connect "$a:9419" -servername "$a" < /dev/null 2> /dev/null | openssl x509 -outform DER 2> /dev/null | sha256sum | cut -d' ' -f1)
        [ ${#fp} = 64 ] && [ "$fp" != e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ] || { say "Veeam's API does not answer on $a:9419 (is the Veeam Backup & Replication server there, port 9419 open?)."; exit 1; }
        say "Veeam's API certificate on $a:9419, SHA-256:"
        say "  $(echo "$fp" | sed 's/../&:/g; s/:$//' | tr a-f A-F)"
        say "  (On the Veeam server: the console's menu > Options > Security > certificate > View; its thumbprint there is SHA-1, so"
        say "   compare in PowerShell: Get-ChildItem Cert:\\LocalMachine\\My | ForEach-Object { \$_.GetCertHashString('SHA256') })"
        read -r -p "Is it Veeam's? Type yes to accept it: " ans
        [ "$ans" = yes ] || { say "Not accepted; nothing was changed."; exit 1; }
        read -r -s -p "The password of $u: " vpw; echo
        [ -n "$vpw" ] && [ ${#vpw} -le 200 ] && [[ "$vpw" != *[\"\\]* ]] || { say "That password can not be used here (no quotes or backslashes)."; exit 2; }
        python3 -I -c 'import json,sys; print(json.dumps({"host": sys.argv[1], "port": 9419, "user": sys.argv[2], "password": sys.argv[3], "sha256": sys.argv[4]}))' "$a" "$u" "$vpw" "$fp" > /etc/sentora-elk-reader/veeam.json.new
        chown root:sentora-elk-reader /etc/sentora-elk-reader/veeam.json.new; chmod 640 /etc/sentora-elk-reader/veeam.json.new
        mv /etc/sentora-elk-reader/veeam.json.new /etc/sentora-elk-reader/veeam.json
        echo "$a" > "$SRC/veeam-api"
        publish
        reader
        sleep 3
        runuser -u sentora-elk-reader -- /usr/bin/python3 -I /usr/local/lib/sentora-elk-reader/sentora-elk-reader.py check | grep -E "^veeam" ;;
    windows)
        a=${2:-}
        if [ "$a" = off ]; then
            b=${3:-}
            if [ -n "$b" ]; then grep -vxF "$b" "$SRC/windows" > "$SRC/windows.new" 2> /dev/null; mv "$SRC/windows.new" "$SRC/windows"; rm -f "$SRC/dc-$b.crt" "$SRC/dc-$b.key"
                grep -vxF "$b" "$SRC/windows-dns" > "$SRC/windows-dns.new" 2> /dev/null; mv "$SRC/windows-dns.new" "$SRC/windows-dns"
            else rm -f "$SRC/windows" "$SRC/windows-dns" "$SRC"/dc-*.crt "$SRC"/dc-*.key; fi
            [ -s "$SRC/windows" ] || rm -f "$SRC/windows"; [ -s "$SRC/windows-dns" ] || rm -f "$SRC/windows-dns"
            apply; say "The domain controller${b:+ $b} is no longer taken."; exit 0
        fi
        ip_ok "$a" || { say "sentora-elk-node windows ADDRESS   (a domain controller's address as this node sees it; run once for each)"; exit 2; }
        windows_ca || { say "Could not make the domain controllers' authority."; exit 1; }
        # its own certificate, named after its address (Logstash checks both)
        if [ ! -s "$SRC/dc-$a.crt" ]; then
            openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$SRC/dc-$a.key.tmp" -out "$SRC/dc-$a.csr" -subj "/CN=sentora-dc-$a" 2> /dev/null
            openssl pkcs8 -topk8 -nocrypt -in "$SRC/dc-$a.key.tmp" -out "$SRC/dc-$a.key"; rm -f "$SRC/dc-$a.key.tmp"
            printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=clientAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$SRC/dc.ext"
            openssl x509 -req -in "$SRC/dc-$a.csr" -CA "$SRC/windows-ca.crt" -CAkey "$SRC/windows-ca.key" -CAcreateserial -out "$SRC/dc-$a.crt" -days 3650 -extfile "$SRC/dc.ext" 2> /dev/null \
                || { say "Could not make the domain controller's certificate."; exit 1; }
            rm -f "$SRC/dc-$a.csr" "$SRC/dc.ext"
        fi
        touch "$SRC/windows"; grep -qxF "$a" "$SRC/windows" || echo "$a" >> "$SRC/windows"
        apply || exit 1
        me=$(hostname -I 2> /dev/null | awk '{print $1}')
        out=/root/sentora-dc-$a.ps1
        python3 -I "$LIB/winsetup.py" "$me" "$a" $C/ca.crt "$SRC/dc-$a.crt" "$SRC/dc-$a.key" > "$out.new" && mv "$out.new" "$out" && chmod 600 "$out" \
            || { rm -f "$out.new"; say "Could not write the setup script."; exit 1; }
        say "The node takes the security events of the domain controller $a on port 6518 (TLS both ways, its certificate only)."
        say ""
        say "On your PC, copy this file from the node: $out"
        say "  (it holds that DC's private key: keep it to yourself, delete it once it ran)"
        say "On the domain controller $a, as an administrator, in PowerShell:"
        say "  powershell -ExecutionPolicy Bypass -File .\\sentora-dc-$a.ps1"
        say "  (it looks for winlogbeat.exe in C:\\winlogbeat; another folder: add -Folder 'D:\\path')"
        say "It sets Winlogbeat up for this node, starts its service, checks the connection and shows which audit settings are off."
        say "Then: sentora-elk-node sources" ;;
    windows-dns)
        # a DC's DNS questions: Filebeat on it, with the DC's own certificate (sentora-elk-node windows ADDRESS first)
        a=${2:-}
        if [ "$a" = off ]; then
            b=${3:-}
            if [ -n "$b" ]; then grep -vxF "$b" "$SRC/windows-dns" > "$SRC/windows-dns.new" 2> /dev/null; mv "$SRC/windows-dns.new" "$SRC/windows-dns"
            else rm -f "$SRC/windows-dns"; fi
            [ -s "$SRC/windows-dns" ] || rm -f "$SRC/windows-dns"
            apply; say "The DNS questions of${b:+ the domain controller $b}${b:- every domain controller} are no longer taken (on the DC: Stop-Service filebeat)."; exit 0
        fi
        ip_ok "$a" || { say "sentora-elk-node windows-dns ADDRESS ['C:\\DNSLogs\\dns.log']   (a domain controller already taken with sentora-elk-node windows ADDRESS)"; exit 2; }
        { grep -qxF "$a" "$SRC/windows" 2> /dev/null && [ -s "$SRC/dc-$a.crt" ]; } || { say "$a is not a domain controller here yet: sentora-elk-node windows $a first."; exit 2; }
        log=${3:-'C:\DNSLogs\dns.log'}
        printf '%s' "$log" | grep -qE '^[A-Za-z]:\\[A-Za-z0-9 _().\\-]{1,200}$' && [[ "$log" != *..* ]] || { say "The log's path: a plain Windows path such as C:\\DNSLogs\\dns.log"; exit 2; }
        touch "$SRC/windows-dns"; grep -qxF "$a" "$SRC/windows-dns" || echo "$a" >> "$SRC/windows-dns"; chmod 600 "$SRC/windows-dns"
        apply || exit 1
        me=$(hostname -I 2> /dev/null | awk '{print $1}')
        out=/root/sentora-dcdns-$a.ps1
        python3 -I "$LIB/winsetup.py" "$me" "$a" $C/ca.crt "$SRC/dc-$a.crt" "$SRC/dc-$a.key" dns "$log" > "$out.new" && mv "$out.new" "$out" && chmod 600 "$out" \
            || { rm -f "$out.new"; say "Could not write the setup script."; exit 1; }
        say "The node takes the DNS questions of the domain controller $a (its DNS server's debug log $log) on port 6518,"
        say "with the DC's own certificate, as its Winlogbeat: who asked (source.ip) what (dns.question.name), kept 14 days."
        say ""
        say "On your PC, copy this file from the node: $out"
        say "  (it holds that DC's private key: keep it to yourself, delete it once it ran)"
        say "On the domain controller $a: unzip Filebeat (elastic.co/downloads/beats/filebeat, the Windows ZIP, 9.x) into C:\\filebeat,"
        say "then as an administrator, in PowerShell:"
        say "  powershell -ExecutionPolicy Bypass -File .\\sentora-dcdns-$a.ps1"
        say "  (another folder: add -Folder 'D:\\path')"
        say "Then, in Kibana > Discover, data view \"DNS questions (domain controllers)\": dns.question.name:*gstatic.com"
        say "Questions from another DC (a forwarded one) carry the tag forwarded." ;;
    windows-server)
        a=${2:-}
        if [ "$a" = off ]; then
            b=${3:-}
            if [ -n "$b" ]; then grep -vxF "$b" "$SRC/winserver" > "$SRC/winserver.new" 2> /dev/null; mv "$SRC/winserver.new" "$SRC/winserver"; rm -f "$SRC/srv-$b.crt" "$SRC/srv-$b.key"
            else rm -f "$SRC/winserver" "$SRC"/srv-*.crt "$SRC"/srv-*.key; fi
            [ -s "$SRC/winserver" ] || rm -f "$SRC/winserver"
            apply; say "The server${b:+ $b} is no longer taken."; exit 0
        fi
        ip_ok "$a" || { say "sentora-elk-node windows-server ADDRESS   (a Windows member server's address as this node sees it; run once for each)"; exit 2; }
        grep -qxF "$a" "$SRC/windows" 2> /dev/null && { say "$a is a domain controller here (sentora-elk-node windows): a DC sends as a DC."; exit 2; }
        windows_ca || { say "Could not make the Windows authority."; exit 1; }
        # its own certificate, named after its address (Logstash checks both; sentora-srv-: stored with the servers)
        if [ ! -s "$SRC/srv-$a.crt" ]; then
            openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$SRC/srv-$a.key.tmp" -out "$SRC/srv-$a.csr" -subj "/CN=sentora-srv-$a" 2> /dev/null
            openssl pkcs8 -topk8 -nocrypt -in "$SRC/srv-$a.key.tmp" -out "$SRC/srv-$a.key"; rm -f "$SRC/srv-$a.key.tmp"
            printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=clientAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$SRC/srv.ext"
            openssl x509 -req -in "$SRC/srv-$a.csr" -CA "$SRC/windows-ca.crt" -CAkey "$SRC/windows-ca.key" -CAcreateserial -out "$SRC/srv-$a.crt" -days 3650 -extfile "$SRC/srv.ext" 2> /dev/null \
                || { say "Could not make the server's certificate."; exit 1; }
            rm -f "$SRC/srv-$a.csr" "$SRC/srv.ext"
        fi
        touch "$SRC/winserver"; grep -qxF "$a" "$SRC/winserver" || echo "$a" >> "$SRC/winserver"; chmod 600 "$SRC/winserver"
        apply || exit 1
        me=$(hostname -I 2> /dev/null | awk '{print $1}')
        out=/root/sentora-srv-$a.ps1
        python3 -I "$LIB/winsetup.py" "$me" "$a" $C/ca.crt "$SRC/srv-$a.crt" "$SRC/srv-$a.key" server > "$out.new" && mv "$out.new" "$out" && chmod 600 "$out" \
            || { rm -f "$out.new"; say "Could not write the setup script."; exit 1; }
        say "The node takes the events of the server $a on port 6518 (TLS both ways, its certificate only), kept apart from the DCs'."
        say ""
        say "On your PC, copy this file from the node: $out"
        say "  (it holds that server's private key: keep it to yourself, delete it once it ran)"
        say "On the server $a, as an administrator, in PowerShell:"
        say "  powershell -ExecutionPolicy Bypass -File .\\sentora-srv-$a.ps1"
        say "  (it looks for winlogbeat.exe in C:\\winlogbeat; another folder: add -Folder 'D:\\path')"
        say "It sets Winlogbeat up for this node, starts its service, checks the connection and shows which audit settings are off."
        say "  (network logons, type 3, are every file share access: on a file server they are most of what it sends)"
        say "Then: sentora-elk-node sources" ;;
    webfilter)
        a=${2:-}
        if [ "$a" = off ]; then
            b=${3:-}
            if [ -n "$b" ]; then grep -vxF "$b" "$SRC/webfilter" > "$SRC/webfilter.new" 2> /dev/null; mv "$SRC/webfilter.new" "$SRC/webfilter"; rm -f "$SRC/wf-$b.crt"
            else rm -f "$SRC/webfilter" "$SRC"/wf-*.crt; fi
            [ -s "$SRC/webfilter" ] || rm -f "$SRC/webfilter"
            apply; say "The web filter${b:+ $b} is no longer taken."; exit 0
        fi
        ip_ok "$a" || { say "sentora-elk-node webfilter ADDRESS [CSR-FILE]   (the web filter's address as this node sees it; its certificate request from a file, or pasted)"; exit 2; }
        f=${3:-}
        if [ -n "$f" ]; then
            [ -f "$f" ] && [ "$(stat -c %s "$f")" -le 20000 ] || { say "No certificate request in $f."; exit 2; }
            csr=$(cat "$f")
        else
            [ -t 0 ] && say "Paste the web filter's certificate request (from its SIEM settings: -----BEGIN CERTIFICATE REQUEST----- to the END line):"
            csr=$(sed -n '/-----BEGIN CERTIFICATE REQUEST-----/,/-----END CERTIFICATE REQUEST-----/{p;/-----END CERTIFICATE REQUEST-----/q}' | head -c 20000)
        fi
        tmp=$(mktemp -d); printf '%s\n' "$csr" | sed -n '/-----BEGIN CERTIFICATE REQUEST-----/,/-----END CERTIFICATE REQUEST-----/p' > "$tmp/wf.csr"
        # (a real request, signed by its own key; an EC key (P-256 or P-384) or RSA of 2048 bits or more)
        openssl req -in "$tmp/wf.csr" -noout -verify > /dev/null 2>&1 || { rm -rf "$tmp"; say "That is not a valid certificate request."; exit 2; }
        kt=$(openssl req -in "$tmp/wf.csr" -noout -text 2> /dev/null)
        if printf '%s' "$kt" | grep -q 'id-ecPublicKey'; then
            printf '%s' "$kt" | grep -qE 'NIST CURVE: P-(256|384)|prime256v1|secp384r1' || { rm -rf "$tmp"; say "The request's key must be P-256 or P-384."; exit 2; }
        elif printf '%s' "$kt" | grep -q 'rsaEncryption'; then
            bits=$(printf '%s' "$kt" | sed -n 's/.*Public-Key: (\([0-9]*\) bit).*/\1/p' | head -1)
            [ "${bits:-0}" -ge 2048 ] || { rm -rf "$tmp"; say "The request's RSA key is too short (2048 bits at least)."; exit 2; }
        else rm -rf "$tmp"; say "The request's key must be EC (P-256, P-384) or RSA."; exit 2; fi
        webfilter_ca || { rm -rf "$tmp"; say "Could not make the web filters' authority."; exit 1; }
        # (whatever name the request asks for, the certificate is named after the address: Logstash checks both)
        printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=clientAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$tmp/wf.ext"
        openssl x509 -req -in "$tmp/wf.csr" -CA "$SRC/webfilter-ca.crt" -CAkey "$SRC/webfilter-ca.key" -CAcreateserial -out "$SRC/wf-$a.crt" -days 825 \
            -extfile "$tmp/wf.ext" -subj "/CN=sentora-wf-$a" 2> /dev/null || { rm -rf "$tmp"; say "Could not sign the request."; exit 1; }
        rm -rf "$tmp"
        touch "$SRC/webfilter"; grep -qxF "$a" "$SRC/webfilter" || echo "$a" >> "$SRC/webfilter"; chmod 600 "$SRC/webfilter"
        apply || exit 1
        me=$(hostname -I 2> /dev/null | awk '{print $1}')
        say "The node takes the web filter $a on port 6520 (TLS both ways, its certificate only, from that address only)."
        say ""
        say "In the web filter's SIEM settings: server $me, port 6520, TLS, format ECS; then paste these two:"
        say ""
        say "1. Its certificate (signed now, for 825 days; run this again with a new request before then):"
        cat "$SRC/wf-$a.crt"
        say ""
        say "2. The node's authority (the CA field: the filter then trusts only this node):"
        cat $C/ca.crt
        say ""
        say "Then: sentora-elk-node sources   (the web filter and when it last sent something)" ;;
    dnsquery-api)
        a=${2:-}
        if [ "$a" = off ]; then
            dnsapi_revoke; rm -f "$SRC/dnsquery-api"; apply
            say "The web filter's door to the DNS questions is closed and its key taken back."; exit 0
        fi
        ip_ok "$a" || { say "sentora-elk-node dnsquery-api ADDRESS [DAYS]   (the web filter's address as this node sees it; its key stops working after DAYS days, 1-3650; 365 if not given)"; exit 2; }
        d=${3:-365}
        [[ "$d" =~ ^[0-9]{1,4}$ ]] && [ "$d" -ge 1 ] && [ "$d" -le 3650 ] || { say "DAYS: 1-3650 (the key stops working after that many days)."; exit 2; }
        [ -f /etc/systemd/system/sentora-elk-dnsapi.service ] || { say "This node's installation is older than the door: sentora-elk-node update first."; exit 1; }
        [ -s "$SRC/windows-dns" ] || say "(No domain controller sends its DNS log yet: sentora-elk-node windows-dns DC-ADDRESS)"
        echo "$a" > "$SRC/dnsquery-api"; chmod 600 "$SRC/dnsquery-api"
        apply || exit 1
        # (one key at a time: the one made now; any older one is taken back)
        old=$(dnsapi_keys)
        n="sentora-dnsquery-read-$(date -u +%Y%m%d-%H%M%S)"
        key=$(es -X POST https://127.0.0.1:9200/_security/api_key -d "{\"name\":\"$n\",\"expiration\":\"${d}d\",\"metadata\":{\"sentora\":\"dnsquery\"},\"role_descriptors\":{\"dnsquery_read\":{\"cluster\":[],\"indices\":[{\"names\":[\"logs-dnsquery-*\"],\"privileges\":[\"read\"]}]}}}" \
            | python3 -I -c 'import json,sys
d = json.load(sys.stdin)
print(d.get("encoded") or "")' 2> /dev/null)
        [[ "$key" =~ ^[A-Za-z0-9+/=_-]{20,400}$ ]] || { say "Elasticsearch did not make the key (see sentora-elk-node status)."; exit 1; }
        for i in $old; do [[ "$i" =~ ^[A-Za-z0-9_-]{8,64}$ ]] && es -X DELETE https://127.0.0.1:9200/_security/api_key -d "{\"ids\":[\"$i\"]}" > /dev/null; done
        install -m 644 $C/ca.crt /root/sentora-elk-ca.crt
        me=$(hostname -I 2> /dev/null | awk '{print $1}')
        # (the check: through the door, with the new key, as the web filter will ask)
        ok=""
        for t in 1 2 3 4 5 6 7 8 9 10; do
            r=$(curl -sS -m 20 --cacert $C/ca.crt -H @<(printf 'Authorization: ApiKey %s\n' "$key") -H 'Content-Type: application/json' \
                "https://127.0.0.1:6522/logs-dnsquery-*/_search?size=0" \
                -d '{"track_total_hits":true,"query":{"range":{"@timestamp":{"gte":"now-5m"}}},"aggs":{"dc":{"terms":{"field":"observer.ip","size":20}}}}' 2> /dev/null)
            case "$r" in *'"hits"'*) ok=1; break ;; esac
            sleep 2
        done
        say "The web filter $a may now search the DCs' DNS questions (logs-dnsquery-*, nothing else) on port 6522."
        say ""
        say "In the web filter's settings:"
        say "  URL:  https://$me:6522"
        openssl x509 -in $C/web.crt -noout -checkip "$me" 2> /dev/null | grep -q 'does match' \
            || say "        (this node's certificate does not name $me: use one of its names or addresses: $(openssl x509 -in $C/web.crt -noout -ext subjectAltName 2> /dev/null | tail -n +2 | tr -d ' '))"
        say "  CA:   this node's authority, /root/sentora-elk-ca.crt (copy it from this node; TLS checking stays on):"
        cat $C/ca.crt
        say "  Key (shown only now, here; it reads logs-dnsquery-* only, for $d days; running this again makes a new one"
        say "       and takes this one back):"
        say "        $key"
        unset key
        say ""
        if [ -n "$ok" ]; then
            printf '%s' "$r" | python3 -I -c 'import json,sys
d = json.load(sys.stdin)
dc = ", ".join("%s (%d)" % (b["key"], b["doc_count"]) for b in d.get("aggregations", {}).get("dc", {}).get("buckets", []))
print("Check (through the door, with this key): %d DNS questions in the last 5 minutes%s" % (d["hits"]["total"]["value"], (", from " + dc) if dc else ""))'
        else say "Check: the door did not answer with the new key yet (systemctl status sentora-elk-dnsapi; journalctl -u sentora-elk-dnsapi)."; fi
        say "Then: sentora-elk-node sources   (dnsquery-api: the address and until when the key works)" ;;
    vsphere)
        a=${2:-}; u=${3:-}
        if [ "$a" = off ]; then
            rm -f "$SRC/vsphere"; sed -i '/# sentora-vsphere$/d' /etc/hosts; apply; say "vCenter is no longer read."; exit 0
        fi
        ip_ok "$a" && [[ "$u" =~ ^[A-Za-z0-9._@\\-]{1,128}$ ]] || { say "sentora-elk-node vsphere VCENTER-ADDRESS USER   (a vCenter user with the Read-only role is enough, e.g. sentora@vsphere.local)"; exit 2; }
        pem=$(timeout 15 openssl s_client -connect "$a:443" -servername "$a" < /dev/null 2> /dev/null | openssl x509 2> /dev/null)
        [ -n "$pem" ] || { say "vCenter does not answer on $a:443 (is it there, is port 443 open from this node?)."; exit 1; }
        fp=$(printf '%s\n' "$pem" | openssl x509 -outform DER | sha256sum | cut -d' ' -f1)
        # (the name to connect by: the address when the certificate names it, else its first DNS name, kept for that address)
        san=$(printf '%s\n' "$pem" | openssl x509 -noout -ext subjectAltName 2> /dev/null)
        if printf '%s' "$san" | grep -qE "IP Address:$a(,|\$|[[:space:]])"; then name=$a
        else name=$(printf '%s' "$san" | grep -oE 'DNS:[A-Za-z0-9.-]+' | head -1 | cut -c5-)
             [ -n "$name" ] || name=$(printf '%s\n' "$pem" | openssl x509 -noout -subject -nameopt multiline 2> /dev/null | sed -n 's/^ *commonName *= *//p' | head -1); fi
        [[ "$name" =~ ^[A-Za-z0-9.-]{1,253}$ ]] || { say "vCenter's certificate names no usable host name."; exit 1; }
        say "vCenter's certificate on $a, for $name, SHA-256:"
        say "  $(echo "$fp" | sed 's/../&:/g; s/:$//' | tr a-f A-F)"
        say "  (in a browser on your PC: open https://$a, click the padlock > certificate > details: SHA-256 fingerprint)"
        read -r -p "Is it vCenter's? Type yes to accept it: " ans
        [ "$ans" = yes ] || { say "Not accepted; nothing was changed."; exit 1; }
        read -r -s -p "The password of $u: " vpw; echo
        [ -n "$vpw" ] && [ ${#vpw} -le 200 ] && [[ "$vpw" != *$'\n'* ]] && [[ "$vpw" != *'${'* ]] || { say "That password can not be used here (no \${ in it)."; exit 2; }
        if ! command -v /usr/share/metricbeat/bin/metricbeat > /dev/null; then
            say "Installing Metricbeat (Elastic's, from the same place as the rest of the node)..."
            pkg_add metricbeat > $C/metricbeat-install.log 2>&1 || { say "Could not install Metricbeat (see $C/metricbeat-install.log)."; exit 1; }
        fi
        systemctl disable --now metricbeat > /dev/null 2>&1
        getent passwd sentora-vsphere > /dev/null || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin sentora-vsphere
        install -d -m 750 -o root -g sentora-vsphere "$VS"
        install -d -m 750 -o sentora-vsphere -g sentora-vsphere /var/lib/sentora-vsphere /var/log/sentora-vsphere
        printf '%s\n' "$pem" > "$VS/vcenter.pem.new"; install -m 640 -o root -g sentora-vsphere "$VS/vcenter.pem.new" "$VS/vcenter.pem"; rm -f "$VS/vcenter.pem.new"
        python3 -I -c 'import json,sys; n,u,p=sys.argv[1:4]; print("# Sentora Elk node: vCenter read by Metricbeat (sentora-elk-node vsphere). Made anew by that command.\nmetricbeat.modules:\n  - module: vsphere\n    metricsets: [\"host\", \"virtualmachine\", \"datastore\", \"cluster\", \"datastorecluster\", \"network\", \"resourcepool\"]\n    period: 60s\n    hosts: [%s]\n    username: %s\n    password: %s\n    insecure: false\noutput.logstash:\n  hosts: [\"127.0.0.1:5519\"]\nsetup.ilm.enabled: false\nsetup.template.enabled: false\nhttp.enabled: false\nlogging.level: warning\nlogging.to_files: true\nlogging.files:\n  path: /var/log/sentora-vsphere\n  keepfiles: 5" % (json.dumps("https://" + n + "/sdk"), json.dumps(u), json.dumps(p)))' "$name" "$u" "$vpw" > "$VS/metricbeat.yml.new"
        install -m 640 -o root -g sentora-vsphere "$VS/metricbeat.yml.new" "$VS/metricbeat.yml"; rm -f "$VS/metricbeat.yml.new"; unset vpw
        sed -i '/# sentora-vsphere$/d' /etc/hosts
        [ "$name" = "$a" ] || echo "$a $name # sentora-vsphere" >> /etc/hosts
        echo "$a $name $u" > "$SRC/vsphere"
        apply || exit 1
        say "Reading vCenter (the first figures take about a minute)..."
        n=0
        for _ in $(seq 1 40); do
            n=$(es "https://127.0.0.1:9200/logs-vsphere-*/_count" -d '{"query":{"range":{"@timestamp":{"gte":"now-5m"}}}}' 2> /dev/null | sed -n 's/.*"count":\([0-9]*\).*/\1/p')
            [ "${n:-0}" -gt 0 ] && break; sleep 5
        done
        if [ "${n:-0}" -gt 0 ]; then
            sleep 10
            c=$(es "https://127.0.0.1:9200/logs-vsphere-*/_search?size=0" -d '{"query":{"range":{"@timestamp":{"gte":"now-5m"}}},"aggs":{"k":{"terms":{"field":"vmw.kind"},"aggs":{"n":{"cardinality":{"field":"vmw.name"}}}}}}' 2> /dev/null \
                | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(", ".join("%d %s" % (b["n"]["value"], b["key"]) for b in d["aggregations"]["k"]["buckets"]))' 2> /dev/null)
            say "vCenter answers: ${c:-figures are coming in}."
        else
            say "Nothing from vCenter yet. Look at: journalctl -u sentora-vsphere -n 30   and /var/log/sentora-vsphere"
        fi ;;
    sflow)
        act=${2:-}
        case "$act" in
            on)
                shift 2; [ $# -ge 1 ] || { say "sentora-elk-node sflow on ADDRESS...   (the switch's address as this node sees it: its sFlow source address)"; exit 2; }
                for a in "$@"; do ip_ok "$a" || { say "Not an address: $a"; exit 2; }; done
                touch "$SRC/sflow"
                { cat "$SRC/sflow"; printf '%s\n' "$@"; } | awk 'NF && !seen[$1]++ {print $1}' > "$SRC/sflow.new"; mv "$SRC/sflow.new" "$SRC/sflow"; chmod 600 "$SRC/sflow"
                apply || exit 1
                me=$(hostname -I 2> /dev/null | awk '{print $1}')
                say "The node takes sFlow on UDP 6343 from: $(paste -sd' ' "$SRC/sflow")   (kept $(cat $C/sflow-days 2> /dev/null || echo 14) days, at most $(cat $C/sflow-cap 2> /dev/null || echo 20) GB)"
                say "  (sFlow is plain UDP, not encrypted: keep it on your own network)"
                say ""
                say "On an Arista switch (EOS, config mode):"
                say "       sflow sample 16384"
                say "       sflow destination $me 6343"
                say "       sflow source-interface <the interface or VLAN that has the address above, e.g. Vlan1>"
                say "       sflow run"
                say "       write memory"
                say "  (sflow vrf MGMT destination $me 6343 and sflow vrf MGMT source-interface Management1 when it reaches this node"
                say "   through its management port; sFlow then runs on every Ethernet port, which is what the Flows board wants)"
                say "On an ArubaOS-Switch (2920...):  sflow 1 destination $me 6343   then for its ports: interface 1-48 sflow 1 sampling 16384"
                say ""
                say "Then within a few minutes: sentora-elk-node sflow   (each switch and its last sample)" ;;
            off)
                b=${3:-}
                if [ -n "$b" ]; then awk -v b="$b" '$1 != b' "$SRC/sflow" > "$SRC/sflow.new" 2> /dev/null; mv "$SRC/sflow.new" "$SRC/sflow"; else rm -f "$SRC/sflow"; fi
                [ -s "$SRC/sflow" ] || rm -f "$SRC/sflow"
                apply; say "sFlow${b:+ from $b} is no longer taken (what came in stays until its keeping time ends)." ;;
            keep)
                d=${3:-}; [[ "$d" =~ ^[0-9]{1,3}$ ]] && [ "$d" -ge 1 ] && [ "$d" -le 365 ] || { say "sentora-elk-node sflow keep DAYS (1-365; the logs' own time is sentora-elk-node retention)"; exit 2; }
                es -X PUT https://127.0.0.1:9200/_ilm/policy/sentora-sflow --data-binary "$(sed "s/SFLOW_DAYS/$d/g" $C/files/sflow-ilm.json)" | grep -q acknowledged || { say "Elasticsearch refused it."; exit 1; }
                echo "$d" > $C/sflow-days; say "sFlow is now kept $d days (older days go within a day)." ;;
            cap)
                g=${3:-}; [[ "$g" =~ ^[0-9]{1,4}$ ]] && [ "$g" -ge 1 ] || { say "sentora-elk-node sflow cap GB   (sFlow's most space on disk; the oldest days go first)"; exit 2; }
                echo "$g" > $C/sflow-cap; say "sFlow may take at most $g GB; checked each hour."; exec "$0" sflow trim ;;
            trim)
                # (the timer, each hour: while sFlow takes more than its cap, the oldest day goes; today's part is closed first if it
                # alone is too big, so its data moves on to a new part)
                cap=$(cat $C/sflow-cap 2> /dev/null || echo 20); capb=$((cap * 1024 * 1024 * 1024))
                for _ in $(seq 1 400); do
                    list=$(es "https://127.0.0.1:9200/_cat/indices/.ds-logs-sflow-*?bytes=b&h=index,store.size&s=creation.date" 2> /dev/null | awk 'NF == 2')
                    [ -n "$list" ] || exit 0
                    tot=$(printf '%s\n' "$list" | awk '{t += $2} END {printf "%d", t}')
                    [ "$tot" -gt "$capb" ] || exit 0
                    if [ "$(printf '%s\n' "$list" | wc -l)" -le 1 ]; then
                        es -X POST "https://127.0.0.1:9200/logs-sflow-default/_rollover" > /dev/null 2>&1; exit 0
                    fi
                    old=$(printf '%s\n' "$list" | head -1 | awk '{print $1}')
                    [[ "$old" =~ ^\.ds-logs-sflow-[a-z0-9.-]+$ ]] || exit 1
                    es -X DELETE "https://127.0.0.1:9200/$old" > /dev/null 2>&1 || exit 1
                    say "sFlow above $cap GB: $old deleted."
                done ;;
            '')
                [ -s "$SRC/sflow" ] || { say "sFlow is off. sentora-elk-node sflow on ADDRESS..."; exit 0; }
                say "sFlow: kept $(cat $C/sflow-days 2> /dev/null || echo 14) days, at most $(cat $C/sflow-cap 2> /dev/null || echo 20) GB; the collector is $(systemctl is-active sentora-elk-sflow)."
                while read -r a _; do [ -n "$a" ] && printf '  %-16s last sample: %s\n' "$a" "$(sflow_last "$a")"; done < "$SRC/sflow"
                size=$(es "https://127.0.0.1:9200/_cat/indices/.ds-logs-sflow-*?bytes=b&h=store.size" 2> /dev/null | awk '{t += $1} END {printf "%.2f", t / 1073741824}')
                n=$(es "https://127.0.0.1:9200/logs-sflow-*/_count" 2> /dev/null | sed -n 's/.*"count":\([0-9]*\).*/\1/p')
                say "  stored: ${n:-0} minute sums, ${size:-0} GB"
                python3 -I -c 'import json
try:
    g = json.load(open("/var/lib/sentora-elk-sflow/status.json"))
except (OSError, ValueError):
    g = {}
if g.get("refused"): print("  refused (not in the list): " + ", ".join("%s (%d)" % kv for kv in list(g["refused"].items())[:5]))
if g.get("dropped"): print("  dropped (too many at once, or Logstash away too long): %d" % g["dropped"])
if g.get("waiting"): print("  waiting for Logstash: %d" % g["waiting"])' ;;
            *) say "sentora-elk-node sflow [on ADDRESS... | off [ADDRESS] | keep DAYS | cap GB]"; exit 2 ;;
        esac ;;
    switches)
        # groups of switches, kept in the Aruba list ("ADDRESS udp GROUP"): one command adds or drops a whole batch
        act=${2:-}; grp=${3:-}
        if [ -z "$act" ]; then
            [ -s "$SRC/aruba" ] && awk 'NF >= 3' "$SRC/aruba" | grep -q . || { say "No switch groups. sentora-elk-node switches add GROUP ADDRESS..."; exit 0; }
            for g in $(awk 'NF >= 3 {print $3}' "$SRC/aruba" | sort -u); do
                say "$g: $(awk -v g="$g" '$3 == g' "$SRC/aruba" | wc -l) switch(es)"
                while read -r d _ gg; do
                    [ "$gg" = "$g" ] || continue
                    r=$(es "https://127.0.0.1:9200/logs-aruba-default/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source" -d "{\"_source\":[\"@timestamp\",\"observer.name\",\"aruba.os\"],\"query\":{\"term\":{\"observer.ip\":\"$d\"}}}" 2> /dev/null)
                    last=$(printf '%s' "$r" | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p'); nm=$(printf '%s' "$r" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p'); os=$(printf '%s' "$r" | sed -n 's/.*"os":"\([^"]*\)".*/\1/p')
                    printf '  %-16s %-24s %-11s last: %s\n' "$d" "${nm:--}" "${os:--}" "${last:-nothing yet}"
                done < "$SRC/aruba"
            done
            exit 0
        fi
        [[ "$grp" =~ ^[a-z][a-z0-9-]{0,19}$ ]] || { say "sentora-elk-node switches add|remove GROUP ADDRESS...   (GROUP: a short name in small letters, e.g. aruba or arista)"; exit 2; }
        shift 3
        # (addresses, ranges a.b.c.d-e and networks, each checked; at most 256 at a time)
        list=$(addr_list "$@") || { say "$list"; exit 2; }
        touch "$SRC/aruba"
        case "$act" in
            add)
                [ -n "$list" ] || { say "sentora-elk-node switches add $grp ADDRESS...   (addresses, 172.16.0.132-135 or 172.16.32.0/27)"; exit 2; }
                [ "$(cat "$SRC/aruba" <(printf '%s\n' "$list") | awk '{print $1}' | sort -u | wc -l)" -le 1000 ] || { say "1000 devices at most."; exit 2; }
                printf '%s\n' "$list" | awk -v g="$grp" 'NR == FNR {n[$1] = 1; next} !($1 in n)' - "$SRC/aruba" > "$SRC/aruba.new"
                printf '%s\n' "$list" | awk -v g="$grp" '{print $1 " udp " g}' >> "$SRC/aruba.new"
                mv "$SRC/aruba.new" "$SRC/aruba"; chmod 600 "$SRC/aruba"
                apply || exit 1
                me=$(hostname -I 2> /dev/null | awk '{print $1}')
                say "Group $grp: $(awk -v g="$grp" '$3 == g' "$SRC/aruba" | wc -l) switch(es). The node takes their syslog over UDP (514 and 6519), from those addresses only."
                say "  (UDP is not encrypted and its sender can be faked: keep the switches and this node on your own network)"
                say ""
                say "On each switch (config mode), so it sends its log to this node:"
                say "  ArubaOS-Switch / ProCurve (2920, 2930, 2610, 2530...):"
                say "       logging $me"
                say "       logging severity info"
                say "       write memory"
                say "  Arista EOS:"
                say "       logging host $me"
                say "       logging trap informational"
                say "       write memory"
                say "       (add  vrf MGMT  after the address when the switch reaches this node through its management port)"
                say "  AOS-CX:"
                say "       logging $me udp 514 severity info      (add  vrf mgmt  for its management port)"
                say ""
                say "Then: sentora-elk-node switches   (each switch, its name and when it last sent something)" ;;
            remove)
                if [ -n "$list" ]; then printf '%s\n' "$list" | awk -v g="$grp" 'NR == FNR {n[$1] = 1; next} !($1 in n && $3 == g)' - "$SRC/aruba" > "$SRC/aruba.new"
                else awk -v g="$grp" '$3 != g' "$SRC/aruba" > "$SRC/aruba.new"; fi
                mv "$SRC/aruba.new" "$SRC/aruba"; chmod 600 "$SRC/aruba"
                [ -s "$SRC/aruba" ] || rm -f "$SRC/aruba"
                apply; say "Group $grp: $( [ -s "$SRC/aruba" ] && awk -v g="$grp" '$3 == g' "$SRC/aruba" | wc -l || echo 0) switch(es) left." ;;
            *) say "sentora-elk-node switches [add|remove GROUP ADDRESS...]"; exit 2 ;;
        esac ;;
    aruba)
        a=${2:-}; how=${3:-tls}
        if [ "$a" = off ]; then
            b=${3:-}
            if [ -n "$b" ]; then awk -v b="$b" '$1 != b' "$SRC/aruba" > "$SRC/aruba.new" 2> /dev/null; mv "$SRC/aruba.new" "$SRC/aruba"
            else rm -f "$SRC/aruba"; fi
            [ -s "$SRC/aruba" ] || rm -f "$SRC/aruba"
            apply; say "The Aruba device${b:+ $b} is no longer taken."; exit 0
        fi
        ip_ok "$a" && { [ "$how" = tls ] || [ "$how" = udp ]; } || { say "sentora-elk-node aruba ADDRESS [udp]   (the Aruba controller's or a switch's address as this node sees it; run once for each; udp only for a device that can not send over TLS)"; exit 2; }
        touch "$SRC/aruba"; awk -v b="$a" '$1 != b' "$SRC/aruba" > "$SRC/aruba.new"; echo "$a $how" >> "$SRC/aruba.new"; mv "$SRC/aruba.new" "$SRC/aruba"; chmod 600 "$SRC/aruba"
        install -m 644 $C/ca.crt /root/sentora-elk-ca.crt
        apply || exit 1
        me=$(hostname -I 2> /dev/null | awk '{print $1}')
        if [ "$how" = udp ]; then
            say "The node takes the syslog of $a on UDP port 6519, from that address only."
            say "  (UDP is not encrypted and its sender can be faked: use it only for a device that can not send over TLS, on your own network)"
        else
            say "The node takes the syslog of $a on port 6519 over TLS, from that address only."
        fi
        say ""
        say "On your PC, copy this node's authority from /root: sentora-elk-ca.crt (the device checks the node's certificate with it)."
        say ""
        say "If $a is the Mobility Controller (ArubaOS 8; TLS needs 8.9 or newer):"
        say "  1. Its web page: Configuration > System > Certificates > Import Certificates: sentora-elk-ca.crt as Trusted CA, named sentora-elk-ca."
        say "  2. Its CLI (config mode):"
        if [ "$how" = udp ]; then say "       logging $me dest-port 6519"; else say "       logging $me dest-port 6519 tls"; fi
        say "       logging level informational user"
        say "       logging level informational wireless"
        say "       logging level informational security"
        say "       logging level warnings network"
        say "       logging level warnings system"
        say "       write memory"
        say "  For the radios and each phone's signal as well: sentora-elk-node aruba-api $a USER   (a read-only management user)"
        say ""
        say "If $a is an AOS-CX switch:"
        say "       crypto pki ta-profile sentora-elk-ca"
        say "         ta-certificate import terminal      (paste sentora-elk-ca.crt, then a line with only END_OF_CERTIFICATE)"
        say "         exit"
        if [ "$how" = udp ]; then say "       logging $me udp 6519 severity info"; else say "       logging $me tls 6519 auth-mode certificate severity info"; fi
        say "       (add  vrf mgmt  when the switch reaches this node through its management port)"
        say "If $a is an older ArubaOS-Switch (2530, 2930, 3810...):"
        if [ "$how" = udp ]; then say "       logging $me udp 6519"; else say "       crypto pki ta-profile sentora-elk-ca   then load sentora-elk-ca.crt into it (copy tftp ta-certificate sentora-elk-ca ...)"
                                 say "       logging $me tls 6519"; fi
        say "       logging severity info"
        say ""
        say "Then: sentora-elk-node sources   (each device is listed with when it last sent something)" ;;
    aruba-api)
        a=${2:-}; u=${3:-}
        # (/etc/sentora-elk-reader/aruba.json: {"controllers": [...]}, one per controller; the first version's single
        # controller is read as one; $SRC/aruba-api: "ADDRESS USER", one line per controller)
        AJ=/etc/sentora-elk-reader/aruba.json
        aj_write() { # python that turns the old list into the new one (reads $AJ, writes $AJ.new)
            python3 -I -c "$1" "$AJ" "${@:2}" > "$AJ.new" || { rm -f "$AJ.new"; say "Could not write $AJ."; exit 1; }
            chown root:sentora-elk-reader "$AJ.new"; chmod 640 "$AJ.new"; mv "$AJ.new" "$AJ"
        }
        AJ_LOAD='import json,sys
try: c = json.load(open(sys.argv[1]))
except Exception: c = {}
l = c.get("controllers") if isinstance(c, dict) and isinstance(c.get("controllers"), list) else ([c] if isinstance(c, dict) and c.get("host") else [])
'
        if [ "$a" = off ]; then
            b=${3:-}
            if [ -n "$b" ]; then
                aj_write "$AJ_LOAD"'print(json.dumps({"controllers": [x for x in l if x.get("host") != sys.argv[2]]}))' "$b"
                awk -v b="$b" '$1 != b' "$SRC/aruba-api" > "$SRC/aruba-api.new" 2> /dev/null; mv "$SRC/aruba-api.new" "$SRC/aruba-api"
                [ -s "$SRC/aruba-api" ] || rm -f "$SRC/aruba-api"
            else
                rm -f "$SRC/aruba-api"; aj_write 'print("{\"controllers\": []}")'
            fi
            publish; reader; say "The Aruba controller${b:+ $b}'s API is no longer read."; exit 0
        fi
        ip_ok "$a" && [[ "$u" =~ ^[A-Za-z0-9._@\\-]{1,64}$ ]] || { say "sentora-elk-node aruba-api CONTROLLER-ADDRESS USER   (a read-only user: on the controller, mgmt-user USER read-only)"; exit 2; }
        # the controller's own certificate: its fingerprint is shown once, to check, and then only that one is accepted
        fp=$(timeout 15 openssl s_client -connect "$a:4343" -servername "$a" < /dev/null 2> /dev/null | openssl x509 -outform DER 2> /dev/null | sha256sum | cut -d' ' -f1)
        [ ${#fp} = 64 ] && [ "$fp" != e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ] || { say "The controller does not answer on $a:4343 (is it there, is port 4343 open from this node?)."; exit 1; }
        say "The controller's certificate on $a:4343, SHA-256:"
        say "  $(echo "$fp" | sed 's/../&:/g; s/:$//' | tr a-f A-F)"
        say "  (in a browser on your PC: open https://$a:4343, click the padlock > certificate > details: SHA-256 fingerprint)"
        read -r -p "Is it the controller's? Type yes to accept it: " ans
        [ "$ans" = yes ] || { say "Not accepted; nothing was changed."; exit 1; }
        read -r -s -p "The password of $u: " vpw; echo
        [ -n "$vpw" ] && [ ${#vpw} -le 200 ] && [[ "$vpw" != *$'\n'* ]] || { say "That password can not be used here."; exit 2; }
        # (added to the controllers already read, or in place of this one's earlier entry; the password goes through
        # standard input, not the command line)
        printf '%s' "$vpw" | aj_write "$AJ_LOAD"'l = [x for x in l if x.get("host") != sys.argv[2]]
l.append({"host": sys.argv[2], "port": 4343, "user": sys.argv[3], "password": sys.stdin.read(), "sha256": sys.argv[4]})
print(json.dumps({"controllers": l}))' "$a" "$u" "$fp" || exit 1
        unset vpw
        touch "$SRC/aruba-api"; awk -v b="$a" '$1 != b' "$SRC/aruba-api" > "$SRC/aruba-api.new"; echo "$a $u" >> "$SRC/aruba-api.new"; mv "$SRC/aruba-api.new" "$SRC/aruba-api"
        publish
        reader
        sleep 3
        runuser -u sentora-elk-reader -- /usr/bin/python3 -I /usr/local/lib/sentora-elk-reader/sentora-elk-reader.py check | grep -E "^aruba $a " ;;
    mac-tables)
        # the switches' MAC tables over SNMPv3 (authentication and encryption, a read-only user), read by the reader every
        # 15 minutes. /etc/sentora-elk-reader/snmp.json holds the user, its passphrases and the switches; $SRC/mactable the
        # switches alone (one per line)
        MJ=/etc/sentora-elk-reader/snmp.json
        mj_write() { # python that turns the settings into the new ones (reads $MJ, writes $MJ.new)
            python3 -I -c "$1" "$MJ" "${@:2}" > "$MJ.new" || { rm -f "$MJ.new"; exit 1; }
            chown root:sentora-elk-reader "$MJ.new"; chmod 640 "$MJ.new"; mv "$MJ.new" "$MJ"
        }
        MJ_LOAD='import json,sys
try: c = json.load(open(sys.argv[1]))
except Exception: c = {}
c = c if isinstance(c, dict) else {}
l = [x for x in c.get("switches") or [] if isinstance(x, str)]
'
        mj_list() { python3 -I -c "$MJ_LOAD"'print("\n".join(l))' "$MJ" > "$SRC/mactable.new"; mv "$SRC/mactable.new" "$SRC/mactable"; chmod 600 "$SRC/mactable"; [ -s "$SRC/mactable" ] || rm -f "$SRC/mactable"; }
        mj_check() {
            sleep 2
            runuser -u sentora-elk-reader -- /usr/bin/python3 -I /usr/local/lib/sentora-elk-reader/sentora-elk-reader.py check | grep -E "^mac"
        }
        act=${2:-}
        case "$act" in
            "")
                [ -s "$SRC/mactable" ] || { say "The MAC tables are not read. sentora-elk-node mac-tables on USER SWITCH...   (SNMPv3, a read-only user)"; exit 0; }
                say "SNMPv3 user: $(python3 -I -c "$MJ_LOAD"'print("%s (%s, %s%s)" % (c.get("user"), c.get("auth"), c.get("priv"), (", context " + c["context"]) if c.get("context") else ""))' "$MJ")"
                while read -r a; do
                    [ -n "$a" ] || continue
                    r=$(es "https://127.0.0.1:9200/logs-mactable-*/_search?size=0&filter_path=aggregations" -d "{\"query\":{\"bool\":{\"filter\":[{\"term\":{\"observer.ip\":\"$a\"}},{\"range\":{\"@timestamp\":{\"gte\":\"now-7d\"}}}]}},\"aggs\":{\"m\":{\"cardinality\":{\"field\":\"source.mac\"}},\"l\":{\"max\":{\"field\":\"@timestamp\"}},\"n\":{\"terms\":{\"field\":\"observer.name\",\"size\":1}}}}" 2> /dev/null)
                    printf '  %-16s %s\n' "$a" "$(printf '%s' "$r" | python3 -I -c 'import json,sys
try: a = json.load(sys.stdin)["aggregations"]
except Exception: print("nothing read yet"); sys.exit()
n = a["n"]["buckets"]
print("%-22s %d MAC addresses this week, last change: %s" % (n[0]["key"] if n else "-", a["m"]["value"], a["l"].get("value_as_string") or "-"))')"
                done < "$SRC/mactable"
                mj_check; exit 0 ;;
            off)
                rm -f "$SRC/mactable"; install -m 640 -o root -g sentora-elk-reader /dev/null "$MJ"
                publish; reader; say "The MAC tables are no longer read (what was read stays until the keeping time ends)."; exit 0 ;;
            add|remove)
                [ -s "$MJ" ] && [ -s "$SRC/mactable" ] || { say "First: sentora-elk-node mac-tables on USER SWITCH..."; exit 2; }
                shift 2; list=$(addr_list "$@") || { say "$list"; exit 2; }
                [ -n "$list" ] || { say "sentora-elk-node mac-tables $act SWITCH...   (addresses, 172.16.0.132-135 or 172.16.32.0/27)"; exit 2; }
                printf '%s\n' "$list" | mj_write "$MJ_LOAD"'new = sys.stdin.read().split()
l = [x for x in l if x not in new] + (new if sys.argv[2] == "add" else [])
if len(l) > 1000: sys.exit("1000 switches at most")
c["switches"] = l
print(json.dumps(c))' "$act"
                mj_list
                [ -s "$SRC/mactable" ] || { install -m 640 -o root -g sentora-elk-reader /dev/null "$MJ"; say "No switches left: the MAC tables are no longer read."; }
                publish; reader; [ -s "$SRC/mactable" ] && mj_check; exit 0 ;;
            on) ;;
            *) say "sentora-elk-node mac-tables on USER [auth=SHA|SHA-256|SHA-512] [priv=AES|AES-256] [context=NAME] SWITCH...   (or: add|remove SWITCH..., off)"; exit 2 ;;
        esac
        u=${3:-}; shift 3 2> /dev/null || shift $#
        [[ "$u" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || { say "sentora-elk-node mac-tables on USER [auth=SHA-256] [priv=AES-256] [context=NAME] SWITCH...   (the switches' SNMPv3 user, read only)"; exit 2; }
        au=SHA; pr=AES; cx=""; po=161; addrs=()
        for x in "$@"; do
            case "$x" in
                auth=SHA|auth=SHA-224|auth=SHA-256|auth=SHA-384|auth=SHA-512) au=${x#auth=} ;;
                priv=AES|priv=AES-128|priv=AES-192|priv=AES-256) pr=${x#priv=}; [ "$pr" = AES-128 ] && pr=AES ;;
                auth=*|priv=*) say "Not taken: $x (authentication SHA, SHA-224, SHA-256, SHA-384 or SHA-512; encryption AES, AES-192 or AES-256: MD5 and DES are not safe)"; exit 2 ;;
                context=*) cx=${x#context=}; [[ "$cx" =~ ^[A-Za-z0-9._-]{0,32}$ ]] || { say "Not a context name: $cx"; exit 2; } ;;
                port=*) po=${x#port=}; [[ "$po" =~ ^[0-9]{1,5}$ ]] && [ "$po" -ge 1 ] && [ "$po" -le 65535 ] || { say "Not a port: $po"; exit 2; } ;;
                *) addrs+=("$x") ;;
            esac
        done
        list=$(addr_list "${addrs[@]}") || { say "$list"; exit 2; }
        [ -n "$list" ] || { say "Which switches? sentora-elk-node mac-tables on $u SWITCH...   (addresses, 172.16.0.132-135 or 172.16.32.0/27)"; exit 2; }
        # (net-snmp's snmpbulkwalk; the switches answer on UDP 161: nothing comes in, so the firewall stays as it is)
        if ! command -v snmpbulkwalk > /dev/null 2>&1; then
            say "Installing net-snmp's tools..."
            if [ "$FAMILY" = deb ]; then pkg_add snmp > $C/snmp-install.log 2>&1; else pkg_add net-snmp-utils > $C/snmp-install.log 2>&1; fi \
                || { say "Could not install them (see $C/snmp-install.log)."; exit 1; }
        fi
        # (the passphrases from the keyboard, or two lines on standard input; never on the command line)
        read -r -s -p "The authentication passphrase of $u: " ap; echo
        read -r -s -p "The encryption (privacy) passphrase of $u: " pp; echo
        for v in "$ap" "$pp"; do
            [ ${#v} -ge 8 ] && [ ${#v} -le 128 ] && [[ "$v" =~ ^[!-~]+$ ]] && [[ "$v" != *'#'* ]] \
                || { say "A passphrase here is 8 to 128 characters without spaces or # (what SNMPv3 and net-snmp's settings take)."; exit 2; }
        done
        { printf '%s\n%s\n' "$ap" "$pp"; printf '%s\n' "$list"; } | mj_write 'import json,sys
ap = sys.stdin.readline().rstrip("\n"); pp = sys.stdin.readline().rstrip("\n")
l = sys.stdin.read().split()
c = {"user": sys.argv[2], "auth": sys.argv[3], "priv": sys.argv[4], "authpass": ap, "privpass": pp, "switches": l}
if sys.argv[5]: c["context"] = sys.argv[5]
if sys.argv[6] != "161": c["port"] = int(sys.argv[6])
print(json.dumps(c))' "$u" "$au" "$pr" "$cx" "$po"
        unset ap pp
        mj_list
        # (a fresh start: what the reader remembers of earlier switches would make their devices look moved or new)
        rm -f /var/lib/sentora-elk-reader/mactable.json
        publish; reader
        say "Reading $(grep -c . "$SRC/mactable") switch(es) as $u ($au, $pr). The first read only learns what is there; a device"
        say "that appears after it alerts as new (sentora-elk-node alerts). On each switch (read-only; example, ArubaOS-Switch):"
        say "  snmpv3 enable"
        say "  snmpv3 user $u auth $(printf '%s' "$au" | tr -d - | tr A-Z a-z) PASSPHRASE priv $(printf '%s' "$pr" | tr -d - | tr A-Z a-z) PASSPHRASE"
        say "  snmpv3 group operatorauth user $u sec-model ver3"
        mj_check ;;
    mac)
        # which switch port a device is on, from the MAC tables: by MAC (any of : - . or none between) or by IP address
        q=${2:-}
        if ip_ok "$q"; then f=source.ip; v=$q
        else
            v=$(printf '%s' "$q" | tr -d ':.-' | tr a-f A-F)
            [[ "$v" =~ ^[0-9A-F]{12}$ ]] || { say "sentora-elk-node mac MAC-ADDRESS|IP-ADDRESS   (e.g. aa:bb:cc:dd:ee:ff, aabb.ccdd.eeff or 172.16.5.40)"; exit 2; }
            f=source.mac; v=$(printf '%s' "$v" | sed 's/../&-/g; s/-$//')
        fi
        es "https://127.0.0.1:9200/logs-mactable-*/_search" -d "{\"size\":200,\"sort\":[{\"@timestamp\":\"desc\"}],\"_source\":[\"@timestamp\",\"source\",\"observer\",\"mac\",\"event.action\"],\"query\":{\"term\":{\"$f\":\"$v\"}}}" 2> /dev/null | python3 -I -c 'import json,sys
q = sys.argv[1]
try: hits = [h["_source"] for h in json.load(sys.stdin)["hits"]["hits"]]
except Exception: print("The MAC tables could not be searched (sentora-elk-node mac-tables)."); sys.exit(1)
if not hits: print("%s is in no switch MAC table read (in the keeping time)." % q); sys.exit(1)
def where(x):
    o = x.get("observer") or {}; i = (o.get("ingress") or {}).get("interface") or {}; v = ((o.get("ingress") or {}).get("vlan") or {}).get("id")
    return "%s (%s) port %s%s%s" % (o.get("name") or "-", o.get("ip") or "-", i.get("name") or i.get("id") or "?", (" \"%s\"" % i["alias"]) if i.get("alias") else "", (" VLAN %s" % v) if v else "")
for mac in sorted(set((x.get("source") or {}).get("mac") or "?" for x in hits)):
    mine = [x for x in hits if (x.get("source") or {}).get("mac") == mac]
    ips = sorted(set((x.get("source") or {}).get("ip") for x in mine if (x.get("source") or {}).get("ip")))
    edge = [x for x in mine if not (x.get("mac") or {}).get("uplink")]
    now = (edge or mine)[0]
    print("%s%s" % (mac, ("  (" + ", ".join(ips[:5]) + ")") if ips else ""))
    print("  now:   %s   last recorded %s%s" % (where(now), now["@timestamp"], "" if edge else "   (only seen on links between switches)"))
    first = min(x["@timestamp"] for x in mine)
    seen, names = [], [where(now)]
    for x in mine:
        w = where(x)
        if w not in names and not (x.get("mac") or {}).get("uplink"):
            names.append(w); seen.append((w, x["@timestamp"]))
    for w, t in seen[:10]:
        print("  before: %s   (%s)" % (w, t))
    print("  first recorded: %s" % first)
' "$q" ;;
    3cx)
        # the 3CX phone system: its data connector (call history and audio quality) into this node's PostgreSQL, and its
        # Remote Syslog (alerts, audit log) over TLS on 6521; both from its address only
        a=${2:-}; me=$(hostname -I 2> /dev/null | awk '{print $1}')
        case "$a" in
            off)
                rm -f "$SRC/3cx" /etc/sentora-elk-reader/3cx.on; pg_off; apply
                say "3CX is no longer taken (its database stays on this node, closed; what was copied stays until the keeping time ends)."; exit 0 ;;
            tables)
                [ -s "$SRC/3cx" ] || { say "3CX is not on: sentora-elk-node 3cx ADDRESS"; exit 2; }
                n=$(pg -d "$TCX_DB" -c "SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema')")
                [ "${n:-0}" -gt 0 ] || { say "No tables yet: 3CX has not sent anything (in 3CX: Integrations > Data Connectors > Transfer Data Now)."; exit 0; }
                pg -d "$TCX_DB" -F ' ' -c "SELECT n.nspname || '.' || c.relname, CASE WHEN c.reltuples < 0 THEN '(rows not counted yet):' ELSE '(about ' || c.reltuples::bigint || ' rows):' END, string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum)
                    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                    WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\_%'
                    GROUP BY n.nspname, c.relname, c.reltuples ORDER BY 1"
                exit 0 ;;
            password)
                [ -s "$SRC/3cx" ] || { say "3CX is not on: sentora-elk-node 3cx ADDRESS"; exit 2; }
                pg_password || exit 1
                say "The database user threecx has a new password (shown only now): $TCX_PW"
                say "In 3CX: Integrations > Data Connectors > Password: put it there, Save, then TEST."; exit 0 ;;
        esac
        ip_ok "$a" || { say "sentora-elk-node 3cx ADDRESS   (the 3CX server's address as this node sees it; also: 3cx tables | password | off)"; exit 2; }
        old=$(cat "$SRC/3cx" 2> /dev/null)
        echo "$a" > "$SRC/3cx"; chmod 600 "$SRC/3cx"
        TCX_PW=''
        pg_setup "$a" || { [ -n "$old" ] && echo "$old" > "$SRC/3cx" || rm -f "$SRC/3cx"; exit 1; }
        install -m 640 -o root -g sentora-elk-reader /dev/null /etc/sentora-elk-reader/3cx.on
        install -m 644 $C/ca.crt /root/sentora-elk-ca.crt
        apply || exit 1
        say "The node takes the 3CX server $a: its data connector into this node's database (PostgreSQL, port 5432, TLS)"
        say "and its Remote Syslog on port 6521 (TLS). Both from that address only."
        say ""
        say "1. So the 3CX server trusts this node: copy /root/sentora-elk-ca.crt from this node to it and import it"
        say "   (Windows: double-click it > Install Certificate > Local Machine > Trusted Root Certification Authorities;"
        say "   3CX on Linux: as root, cp sentora-elk-ca.crt /usr/local/share/ca-certificates/ && update-ca-certificates)."
        say "2. In 3CX: Integrations > Data Connectors:"
        say "   Select Database: PostgreSQL   Host: $me   Enable SSL Certificate Validation: ticked   Port: 5432"
        say "   Database name: $TCX_DB   Username: threecx"
        if [ -n "$TCX_PW" ]; then say "   Password (shown only now): $TCX_PW"
        else say "   Password: as before (a new one: sentora-elk-node 3cx password)"; fi
        say "   Data types: Call History (CDR) and Call Audio Metrics (System Metrics too, if you like)"
        say "   Frequency: Minutes, every 5   Delete transferred data from 3CX: NOT ticked"
        say "   Save, TEST, then Transfer Data Now."
        say "3. In 3CX: Integrations > Remote Syslog: Custom Syslog Server   Address: $me   Port: 6521   Transport Protocol: TLS"
        say "   Data to Export: System Alerts, 3CX Alerts, Audit Logs. Save, then Test."
        say ""
        say "Then: sentora-elk-node 3cx tables   (what 3CX made in the database)   and   sentora-elk-node sources" ;;
    sources)
        if [ -s "$SRC/fortigate" ]; then
            while read -r d _; do
                [ -n "$d" ] || continue
                last=$(es "https://127.0.0.1:9200/logs-fortigate-default/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" -d "{\"query\":{\"term\":{\"observer.ip\":\"$d\"}}}" 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
                printf '%-10s on (%s)   last: %s\n' "fortigate" "$d" "${last:-nothing yet}"
            done < "$SRC/fortigate"
        else printf '%-10s off\n' "fortigate"; fi
        for s in veeam m365; do
            if [ -s "$SRC/$s" ]; then
                ds=logs-$s-default
                last=$(es "https://127.0.0.1:9200/$ds/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
                printf '%-10s on (%s)   last: %s\n' "$s" "$(cat "$SRC/$s")" "${last:-nothing yet}"
            else
                printf '%-10s off\n' "$s"
            fi
        done
        if [ -s "$SRC/windows" ]; then
            while read -r d; do
                [ -n "$d" ] || continue
                last=$(es "https://127.0.0.1:9200/logs-windows-default/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" -d "{\"query\":{\"term\":{\"observer.ip\":\"$d\"}}}" 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
                printf '%-10s on (%s)   last: %s\n' "windows" "$d" "${last:-nothing yet}"
            done < "$SRC/windows"
        else printf '%-10s off\n' "windows"; fi
        if [ -s "$SRC/windows-dns" ]; then
            while read -r d; do
                [ -n "$d" ] || continue
                last=$(es "https://127.0.0.1:9200/logs-dnsquery-default/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" -d "{\"query\":{\"term\":{\"observer.ip\":\"$d\"}}}" 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
                printf '%-10s on (%s)   last: %s\n' "dc-dns" "$d" "${last:-nothing yet}"
            done < "$SRC/windows-dns"
        else printf '%-10s off\n' "dc-dns"; fi
        if [ -s "$SRC/winserver" ]; then
            while read -r d; do
                [ -n "$d" ] || continue
                r=$(es "https://127.0.0.1:9200/logs-winserver-default/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source" -d "{\"_source\":[\"@timestamp\",\"host.name\"],\"query\":{\"term\":{\"observer.ip\":\"$d\"}}}" 2> /dev/null)
                last=$(printf '%s' "$r" | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p'); nm=$(printf '%s' "$r" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p')
                printf '%-10s on (%s%s)   last: %s\n' "winserver" "$d" "${nm:+, $nm}" "${last:-nothing yet}"
            done < "$SRC/winserver"
        else printf '%-10s off\n' "winserver"; fi
        if [ -s "$SRC/vsphere" ]; then
            last=$(es "https://127.0.0.1:9200/logs-vsphere-default/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
            printf '%-10s on (%s)   last: %s\n' "vsphere" "$(cut -d' ' -f1 "$SRC/vsphere")" "${last:-nothing yet}"
        else printf '%-10s off\n' "vsphere"; fi
        if [ -s "$SRC/veeam-api" ]; then printf '%-10s on (%s)   backup coverage, read every hour\n' "veeam-api" "$(cat "$SRC/veeam-api")"; else printf '%-10s off\n' "veeam-api"; fi
        if [ -s "$SRC/aruba" ]; then
            while read -r d how grp; do
                [ -n "$d" ] || continue
                last=$(es "https://127.0.0.1:9200/logs-aruba-default/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" -d "{\"query\":{\"term\":{\"observer.ip\":\"$d\"}}}" 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
                printf '%-10s on (%s, %s%s)   last: %s\n' "aruba" "$d" "$how" "${grp:+, group $grp}" "${last:-nothing yet}"
            done < "$SRC/aruba"
        else printf '%-10s off\n' "aruba"; fi
        if [ -s "$SRC/aruba-api" ]; then
            while read -r a _; do [ -n "$a" ] && printf '%-10s on (%s)   access points, radios and clients, read every 5 minutes\n' "aruba-api" "$a"; done < "$SRC/aruba-api"
        else printf '%-10s off\n' "aruba-api"; fi
        if [ -s "$SRC/webfilter" ]; then
            while read -r d; do
                [ -n "$d" ] || continue
                last=$(es "https://127.0.0.1:9200/logs-webfilter*/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" -d "{\"query\":{\"term\":{\"observer.ip\":\"$d\"}}}" 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
                until=$(openssl x509 -in "$SRC/wf-$d.crt" -noout -enddate 2> /dev/null | cut -d= -f2)
                printf '%-10s on (%s)   last: %s   certificate until: %s\n' "webfilter" "$d" "${last:-nothing yet}" "${until:-?}"
            done < "$SRC/webfilter"
        else printf '%-10s off\n' "webfilter"; fi
        if [ -s "$SRC/dnsquery-api" ]; then
            printf '%-10s on (%s)   key until: %s\n' "dnsq-api" "$(cat "$SRC/dnsquery-api")" "$(dnsapi_keys dates | awk '{print $2}' | sort | tail -1 | grep . || echo 'none (sentora-elk-node dnsquery-api ADDRESS)')"
        else printf '%-10s off\n' "dnsq-api"; fi
        if [ -s "$SRC/sflow" ]; then
            while read -r a _; do [ -n "$a" ] && printf '%-10s on (%s)   last sample: %s\n' "sflow" "$a" "$(sflow_last "$a")"; done < "$SRC/sflow"
        else printf '%-10s off\n' "sflow"; fi
        if [ -s "$SRC/3cx" ]; then
            last=$(es "https://127.0.0.1:9200/logs-3cx-*/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" -d '{"query":{"term":{"event.dataset":"3cx.syslog"}}}' 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
            lc=$(es "https://127.0.0.1:9200/logs-3cx-*/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" -d '{"query":{"bool":{"must_not":{"term":{"event.dataset":"3cx.syslog"}}}}}' 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
            printf '%-10s on (%s)   syslog last: %s   newest call data: %s\n' "3cx" "$(cat "$SRC/3cx")" "${last:-nothing yet}" "${lc:-nothing yet}"
        else printf '%-10s off\n' "3cx"; fi
        if [ -s "$SRC/mactable" ]; then
            last=$(es "https://127.0.0.1:9200/logs-mactable-*/_search?size=1&sort=@timestamp:desc&filter_path=hits.hits._source.@timestamp" 2> /dev/null | sed -n 's/.*"@timestamp":"\([^"]*\)".*/\1/p')
            printf '%-10s on (%s switch(es))   read every 15 minutes, last change: %s\n' "mac-tables" "$(grep -c . "$SRC/mactable")" "${last:-nothing yet}"
        else printf '%-10s off\n' "mac-tables"; fi ;;
    refresh)
        # (the installer's --update: the newest pipelines and settings for what is on)
        apply > /dev/null ;;
    *) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
