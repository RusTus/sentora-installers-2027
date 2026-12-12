"""Send sample events to the Elk node as the web filter's SIEM export does (the Elk node test).
Usage: wfsend.py HOST PORT CA-FILE CERT|- KEY|- [NAME]
One JSON line per event (ECS, as the filter's export writes them), over TLS with the filter's certificate. With NAME the
node's certificate must carry that name or address (as the filter checks it); without, only the authority is checked.
Prints "sent N" or "refused: ..."."""
import datetime, json, socket, ssl, sys, time

host, port, ca, cert, key = sys.argv[1:6]
name = sys.argv[6] if len(sys.argv) > 6 else None
now = datetime.datetime.now(datetime.timezone.utc)


def at(mins):
    return (now - datetime.timedelta(minutes=mins)).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def ev(kind, mins, action, msg, **more):
    o = {"@timestamp": at(mins), "ecs": {"version": "8.11.0"}, "message": msg,
         "observer": {"vendor": "Cairnstone", "product": "Web Filter", "type": "proxy", "hostname": "wf-test"},
         "event": {"module": "cynthology_webfilter", "dataset": "cynthology_webfilter." + kind, "kind": "event", "action": action},
         "cynthology": {"source": kind}}
    for k, v in more.items():
        if k == "event":
            o["event"].update(v)
        elif k == "cynthology":
            o["cynthology"].update(v)
        else:
            o[k] = v
    return o


E = []
# the relay: 3 switches within the hour (an alert), one the day before (not)
for m, a in ((50, "bypass"), (40, "inline"), (20, "bypass")):
    E.append(ev("guard", m, a, "guard relay: " + a, cynthology={"guard": {"reason": "wsa-dns stopped answering" if a == "bypass" else "healthy again", "hold": 30}}))
# services: wsa-dns out of file handles, a crash, and the hourly count
E.append(ev("service", 30, "error", "wsa-dns: accept: Too many open files", service={"name": "wsa-dns"}))
E.append(ev("service", 25, "crash", "wsa-proxy.service: Main process exited, code=exited, status=1/FAILURE", service={"name": "wsa-proxy"}, process={"exit_code": 1}))
E.append(ev("service", 10, "open-files", "wsa-dns has 950 of 1024 files open", service={"name": "wsa-dns"}, cynthology={"service": {"open_files": 950, "open_files_limit": 1024}}))
E.append(ev("service", 9, "start", "wsa-proxy started", service={"name": "wsa-proxy"}))
# a network card and a virus hit
E.append(ev("nic", 33, "link-down", "igb 0000:01:00.0 enp1s0: NIC Link is Down", cynthology={"nic": {"interface": "enp1s0"}}))
E.append(ev("nic", 32, "link-up", "igb 0000:01:00.0 enp1s0: NIC Link is Up 1000 Mbps Full Duplex", cynthology={"nic": {"interface": "enp1s0", "speed": 1000}}))
E.append(ev("av", 15, "virus-found", "Eicar-Test-Signature in eicar.com from secure.eicar.org", cynthology={"av": {"threat": "Eicar-Test-Signature"}},
            file={"name": "eicar.com"}, url={"domain": "secure.eicar.org"}, source={"ip": "172.16.5.20"}, event={"outcome": "blocked"}))
# a new device
E.append(ev("device", 12, "device-new", "new device 02-11-22-33-44-55 (172.16.5.77, lab-pc7)", source={"mac": "02-11-22-33-44-55", "ip": "172.16.5.77"},
            host={"hostname": "lab-pc7"}, cynthology={"device": {"vendor": "Example Corp", "kind": "pc", "side": "lan"}}))
# stats
E.append(ev("stats", 5, "stats", "cpu 12.5% mem 41% disk 33%", cynthology={"stats": {"cpu_pct": 12.5, "mem_pct": 41, "disk_pct": 33.2, "load1": 0.42}}))
# intrusion alerts: severity 1 from an inside address (an alert), severity 1 from outside to inside, severity 3 (neither)
E.append(ev("ids", 14, "alert", "ET MALWARE Test beacon", event={"kind": "alert", "severity": 1}, source={"ip": "172.16.5.20", "port": 51515},
            destination={"ip": "198.51.100.9", "port": 443}, rule={"id": "2030001", "name": "ET MALWARE Test beacon", "category": "A Network Trojan was detected", "ruleset": "suricata"}))
E.append(ev("ids", 13, "alert", "ET SCAN Test scan", event={"kind": "alert", "severity": 1}, source={"ip": "203.0.113.50", "port": 4444},
            destination={"ip": "172.16.5.20", "port": 22}, rule={"id": "2030002", "name": "ET SCAN Test scan", "category": "Attempted Information Leak", "ruleset": "suricata"}))
E.append(ev("ids", 12, "alert", "ET INFO Test info", event={"kind": "alert", "severity": 3}, source={"ip": "172.16.5.21"},
            destination={"ip": "198.51.100.10"}, rule={"id": "2030003", "name": "ET INFO Test info", "ruleset": "suricata"}))
# lookups: ordinary ones (kept 14 days), a blocked one (with the rest), one newly registered domain, and a device that
# asks for many random names under one domain (a DNS tunnel)
for i, n in enumerate(("www.example.com", "mail.example.org", "news.example.co.uk")):
    E.append(ev("dns", 20 - i, "allow", "lookup " + n, source={"ip": "172.16.5.30"}, dns={"type": "query", "question": {"name": n, "type": "A"}},
                event={"category": ["network"], "type": ["protocol", "allowed"]}))
E.append(ev("dns", 19, "block", "blocked lookup ads.example.net", source={"ip": "172.16.5.30"}, dns={"type": "query", "question": {"name": "ads.example.net", "type": "A"}},
            rule={"category": "advertising"}, cynthology={"category": "advertising"}, event={"category": ["network"], "type": ["protocol", "denied"]}))
for i in range(5):  # (five newly registered domains from one device: an alert)
    n = "fresh-shop-%d.example" % i
    E.append(ev("dns", 18 - i * 0.1, "allow", "lookup " + n, source={"ip": "172.16.5.31"}, dns={"type": "query", "question": {"name": n, "type": "A"}},
                rule={"category": "newly_registered"}, cynthology={"category": "newly_registered"}, event={"category": ["network"], "type": ["protocol", "allowed"]}))
import hashlib
for i in range(40):
    lab = hashlib.sha256(b"t%d" % i).hexdigest()[:30]
    E.append(ev("dns", 8 - i * 0.1, "allow", "lookup", source={"ip": "172.16.5.66"}, dns={"type": "query", "question": {"name": lab + ".t.tunnel-test.example", "type": "TXT"}},
                event={"category": ["network"], "type": ["protocol", "allowed"]}))
# a connection (kept 7 days)
E.append(ev("flows", 7, "block", "blocked connection", source={"ip": "172.16.5.30"}, destination={"ip": "198.51.100.20", "port": 443, "domain": "bad.example"},
            event={"category": ["network"], "type": ["connection", "denied"]}))
# a line that tries to choose where it is stored (the node must not follow it)
x = ev("stats", 4, "stats", "routing attempt", cynthology={"stats": {"cpu_pct": 1}})
x["data_stream"] = {"type": "logs", "dataset": "sentora", "namespace": "default"}
x["_index"] = "logs-sentora-default"
E.append(x)

ctx = ssl.create_default_context(cafile=ca)
if not name:
    ctx.check_hostname = False
if cert != "-":
    ctx.load_cert_chain(cert, key)
try:
    s = ctx.wrap_socket(socket.create_connection((host, int(port)), timeout=10), server_hostname=name or host)
    for o in E:
        s.sendall((json.dumps(o) + "\n").encode())
    time.sleep(2)  # (the node reads while the connection is open)
    s.close()
    print("sent", len(E))
except Exception as e:
    print("refused:", type(e).__name__, e)
