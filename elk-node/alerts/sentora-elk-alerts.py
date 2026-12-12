#!/usr/bin/python3 -I
"""Sentora Elk node: alerts for the panel (the service sentora-elk-alerts, its own user).

Every 5 minutes it asks Elasticsearch (user sentora_alerts: read only) what needs a look: a website down, a
certificate running out, a full disk, mail piling up, a burst of failed logins or of requests the web firewall
stopped, many bounces, a busy CPU, and the panel's logs gone quiet. The answer is kept in /var/lib/sentora-elk-alerts/
alerts.json and served on port 6515 to the panel's certificate only (mutual TLS, both sides pinned, as on 6514): the
panel's daemon fetches it, shows each alert as a notice to the administrators and mails them.

    sentora-elk-alerts.py serve     the service (checks every 5 minutes, answers on 6515)
    sentora-elk-alerts.py check     one check now; prints the alerts

Settings (each optional) in /etc/sentora-elk-alerts/limits.json, e.g. {"disk_pct": 85}: see LIMITS.
Written by RusTus, 2026-11-20. GPL-3.0.
"""
import base64
import datetime
import fnmatch
import json
import os
import socket
import socketserver
import ssl
import sys
import threading
import time
import urllib.request

CONF = "/etc/sentora-elk-alerts"
STATE = "/var/lib/sentora-elk-alerts"
ES = "https://127.0.0.1:9200"
PORT = 6515
EVERY = 300
LIMITS = {
    "down_checks": 3,        # a website: failed checks in a row (one a minute) before it counts as down
    "cert_days": 14,         # a certificate: days left before a warning (an outage under 3)
    "disk_pct": 90,          # disk used, % (system or websites)
    "mail_queue": 200,       # mails waiting to go
    "cpu_pct": 90,           # CPU busy, % on average over the last 15 minutes
    "failed_logins": 100,    # failed logins (SSH, panel, mail, FTP) in 15 minutes
    "wan_loss_pct": 5,       # FortiGate: an internet line losing this % of packets on average over 15 minutes (3 checks or more)
    "waf_blocked": 200,      # requests the web firewall stopped in 15 minutes
    "bounces": 50,           # mails bounced in an hour
    "quiet_minutes": 30,     # no log line from the panel for this long (while there were lines the day before)
    "fgt_admin_fail": 5,     # failed admin logins on a FortiGate in 15 minutes
    "fgt_vpn_fail": 20,      # failed VPN logins on a FortiGate in 15 minutes
    "attacker_events": 10,   # an address that tried this many times in an hour, in two places or more
    "travel_hours": 3,       # Microsoft 365: two countries within this many hours is "impossible travel"
    "backup_hours": 26,      # Veeam: a machine whose newest backup is older than this
    "repo_pct": 90,          # Veeam: a repository this full
    "ad_fail_user": 15,      # Active Directory: failed logons of one account in 15 minutes (someone guessing its password)
    "ad_quiet_hours": 6,     # Active Directory: a domain controller that sent nothing for this long (while it did the day before)
    "vs_ds_pct": 90,         # vSphere: a datastore this full (an outage at 97)
    "vs_host_pct": 90,       # vSphere: a host's CPU or memory this busy, on average over 15 minutes
    "vs_snapshot_days": 7,   # vSphere: a VM snapshot older than this (snapshots grow and slow the VM)
    "wifi_fail_user": 15,    # Aruba: failed Wi-Fi sign-ins of one user (or device) in 15 minutes
    "wifi_busy_pct": 80,     # Aruba: a radio's channel this busy, on average over 15 minutes (the Wi-Fi slows for everyone on it)
    "aruba_quiet_minutes": 60,  # Aruba: a device that sent nothing for this long (while it did the day before)
    "vpn_new_days": 30,      # VPN: a country (or address) not used by that person in this many days counts as new
    "vpn_dormant_days": 90,  # VPN: a person with no VPN login for this long (or ever) who logs in
    "vpn_guess_fails": 5,    # VPN: failed logins of the same person in the hour before a login that worked
    "office_risk": 2,
    "wf_switches": 2,        # web filter: relay switches (inline/bypass) in an hour above this alert
    "wf_random_names": 25,   # web filter: random-looking names under one domain one device looked up in an hour (a DNS tunnel)
    "wf_newly": 5,           # web filter: newly registered domains one device looked up in an hour
    "wf_files_pct": 90,      # web filter: a service using this % of its open-file limit
    "wf_quiet_minutes": 30,  # web filter: nothing from it for this long (while it sent the day before)        # Microsoft 365: a sign-in that worked with Entra's risk at least 1 low, 2 medium, 3 high
}
# Lists for this company (each optional, empty = that check is off), set with sentora-elk-node alerts set NAME VALUE...
WATCH = {
    "countries": [],         # where people sign in from (VPN, Microsoft 365), e.g. US IN: a login from elsewhere alerts
    "vpn_skip": [],          # VPN: remote addresses that are not people (another site's IPsec peer)
    "vpn_new_ip_skip": [],   # VPN: countries where a person's address changes all the time (a new address there is not news)
    "off_hours": [],         # VPN: e.g. 23 5 America/Chicago US: a login between 23:00 and 05:00 there, from the US
    "home_nets": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"],  # the own networks (an admin login from outside matters more)
    "ad_groups": [],         # Active Directory: groups besides the admin groups whose new members alert (e.g. the VPN group)
    "ad_accounts": [],       # Active Directory: accounts whose password reset alerts (service and admin accounts)
    "ad_skip": [],           # Active Directory: account names not counted for failed logons (wildcards, e.g. device accounts)
    "rdp_from": [],          # Active Directory: the addresses (or networks) remote desktop to a domain controller may come from
    "veeam_skip": [],        # Veeam: machines not watched for old backups (wildcards, e.g. a retired machine still in a job)
    "mac_skip": [],          # switch MAC tables: devices not alerted as new: MAC beginnings (02-AA-BB, a maker's) or vlan:N (a guest VLAN)
}


def slug(v):
    """An alert id part: lower case letters, digits, dots and dashes only."""
    out = "".join(c if c.isalnum() or c in ".-" else "-" for c in str(v).lower())[:120].strip("-.")
    return out or "x"


def limits():
    out = dict(LIMITS)
    try:
        with open(os.path.join(CONF, "limits.json")) as f:
            mine = json.load(f)
        for k, v in mine.items() if isinstance(mine, dict) else ():
            if k in out and isinstance(v, (int, float)) and v > 0:
                out[k] = v
    except (OSError, ValueError):
        pass
    return out


def watch():
    out = {k: list(v) for k, v in WATCH.items()}
    try:
        with open(os.path.join(CONF, "watch.json")) as f:
            mine = json.load(f)
        for k, v in mine.items() if isinstance(mine, dict) else ():
            if k in out and isinstance(v, list) and all(isinstance(x, str) and 0 < len(x) <= 200 for x in v):
                out[k] = v[:200]
    except (OSError, ValueError):
        pass
    return out


def settings_set(name, values):
    """sentora-elk-node alerts set NAME VALUE... (as root): a limit (one number) or a list (none = empty)."""
    if name in LIMITS:
        if len(values) != 1:
            sys.exit("A limit takes one number: sentora-elk-node alerts set %s %s" % (name, LIMITS[name]))
        try:
            v = float(values[0])
        except ValueError:
            sys.exit("Not a number: " + values[0])
        if not 0 < v < 1e7:
            sys.exit("Out of range: " + values[0])
        path, kind = os.path.join(CONF, "limits.json"), (int(v) if v == int(v) else v)
    elif name in WATCH:
        bad = [x for x in values if not 0 < len(x) <= 200 or any(c in x for c in "\"'\\\n\r\t")]
        if bad or len(values) > 200:
            sys.exit("Not a value it takes: " + " ".join(bad[:3]))
        if name in ("countries", "vpn_new_ip_skip"):
            values = [x.upper() for x in values]
            if any(len(x) != 2 or not x.isalpha() for x in values):
                sys.exit("Countries are two letters each (ISO), e.g. US IN")
        if name == "off_hours" and values:
            if len(values) < 3 or not (values[0].isdigit() and values[1].isdigit() and int(values[0]) < 24 and int(values[1]) < 24):
                sys.exit("off_hours: FROM TO TIMEZONE [COUNTRY...], e.g. 23 5 America/Chicago US")
            try:
                from zoneinfo import ZoneInfo
                ZoneInfo(values[2])
            except Exception:
                sys.exit("Not a time zone: " + values[2])
            values = values[:3] + [x.upper() for x in values[3:]]
        if name in ("vpn_skip", "home_nets", "rdp_from"):
            import ipaddress
            for x in values:
                try:
                    ipaddress.ip_network(x, strict=False)
                except ValueError:
                    sys.exit("Not an address or network: " + x)
        path, kind = os.path.join(CONF, "watch.json"), values
    else:
        sys.exit("No such setting: %s (limits: %s; lists: %s)" % (name, " ".join(LIMITS), " ".join(WATCH)))
    try:
        with open(path) as f:
            d = json.load(f)
        d = d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        d = {}
    d[name] = kind
    tmp = path + ".new"
    with open(tmp, "w") as f:
        json.dump(d, f, indent=1)
    os.chmod(tmp, 0o640)
    try:
        import grp
        os.chown(tmp, 0, grp.getgrnam("sentora-elk-alerts").gr_gid)
    except (KeyError, PermissionError):
        pass
    os.replace(tmp, path)
    print("%s = %s" % (name, " ".join(kind) if isinstance(kind, list) else kind))


def settings_show():
    L, W = limits(), watch()
    for k in LIMITS:
        print("%-20s %s" % (k, L[k]))
    for k in WATCH:
        print("%-20s %s" % (k, " ".join(W[k]) or "(empty: off)"))


def search(index, body):
    return es("/" + index + "/_search?ignore_unavailable=true&allow_no_indices=true", body)


def at_utc(ts):
    """2026-12-08T04:12:00.000Z -> 2026-12-08 04:12 UTC"""
    return str(ts or "")[:16].replace("T", " ") + " UTC"


def in_nets(ip, nets):
    import ipaddress
    try:
        a = ipaddress.ip_address(str(ip))
    except ValueError:
        return False
    for n in nets:
        try:
            if a in ipaddress.ip_network(n, strict=False):
                return True
        except ValueError:
            pass
    return False


def es(path, body):
    with open(os.path.join(CONF, "es.pw")) as f:
        pw = f.read().strip()
    ctx = ssl.create_default_context(cafile=os.path.join(CONF, "http_ca.crt"))
    req = urllib.request.Request(ES + path, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json",
                                          "Authorization": "Basic " + base64.b64encode(("sentora_alerts:" + pw).encode()).decode()})
    with urllib.request.urlopen(req, context=ctx, timeout=30) as r:
        return json.load(r)


def count(index, since, filters, must_not=()):
    q = {"bool": {"filter": [{"range": {"@timestamp": {"gte": since}}}] + list(filters), "must_not": list(must_not)}}
    return es("/" + index + "/_count?ignore_unavailable=true&allow_no_indices=true", {"query": q}).get("count", 0)


def latest_health(field):
    """The newest value of a health figure, per panel (the last 15 minutes)."""
    r = es("/logs-sentora-*/_search?ignore_unavailable=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"sentora.log": "health"}}, {"exists": {"field": field}}, {"range": {"@timestamp": {"gte": "now-15m"}}}]}},
        "aggs": {"p": {"terms": {"field": "sentora.panel", "size": 20},
                       "aggs": {"t": {"top_hits": {"size": 1, "sort": [{"@timestamp": "desc"}], "_source": [field]}},
                                "a": {"avg": {"field": field}}}}}})
    out = {}
    for b in r.get("aggregations", {}).get("p", {}).get("buckets", []):
        src = b["t"]["hits"]["hits"][0]["_source"] if b["t"]["hits"]["hits"] else {}
        v = src
        for part in field.split("."):
            v = v.get(part) if isinstance(v, dict) else None
        out[b["key"]] = (v, b["a"]["value"])
    return out


def per_panel(index, since, filters, must_not=()):
    r = es("/" + index + "/_search?ignore_unavailable=true", {"size": 0, "query": {"bool": {
        "filter": [{"range": {"@timestamp": {"gte": since}}}] + list(filters), "must_not": list(must_not)}},
        "aggs": {"p": {"terms": {"field": "sentora.panel", "size": 20}}}})
    return {b["key"]: b["doc_count"] for b in r.get("aggregations", {}).get("p", {}).get("buckets", [])}


def check():
    L, W = limits(), watch()
    found = []  # (id, level, title, text, board)

    # websites down: the last N checks of a website all failed
    n = int(L["down_checks"])
    r = es("/heartbeat-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"tags": "sentora-site"}}, {"range": {"@timestamp": {"gte": "now-%dm" % (n + 10)}}}]}},
        "aggs": {"m": {"terms": {"field": "monitor.name", "size": 2000},
                       "aggs": {"t": {"top_hits": {"size": n, "sort": [{"@timestamp": "desc"}],
                                                   "_source": ["monitor.status", "error.message", "error.type"]}}}}}})
    for b in r.get("aggregations", {}).get("m", {}).get("buckets", []):
        hits = [h["_source"] for h in b["t"]["hits"]["hits"]]
        if len(hits) >= n and all(h.get("monitor", {}).get("status") == "down" for h in hits):
            why = str((hits[0].get("error") or {}).get("message") or (hits[0].get("error") or {}).get("type") or "no answer")[:200]
            found.append(("site-down:" + b["key"], "outage", b["key"] + " is down",
                          "The Elk node could not reach %s in its last %d checks (one a minute): %s." % (b["key"], n, why), "sentora-uptime"))

    # certificates running out
    r = es("/heartbeat-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"tags": "sentora-site"}}, {"range": {"@timestamp": {"gte": "now-2h"}}}, {"exists": {"field": "tls.server.x509.not_after"}}]}},
        "aggs": {"m": {"terms": {"field": "monitor.name", "size": 2000}, "aggs": {"e": {"max": {"field": "tls.server.x509.not_after"}}}}}})
    now = time.time()
    for b in r.get("aggregations", {}).get("m", {}).get("buckets", []):
        exp = b["e"].get("value")
        if exp is None:
            continue
        days = (exp / 1000 - now) / 86400
        if days < L["cert_days"]:
            when = datetime.datetime.fromtimestamp(exp / 1000, datetime.timezone.utc).strftime("%Y-%m-%d")
            found.append(("cert:" + b["key"], "outage" if days < 3 else "warning", b["key"] + "'s certificate runs out",
                          "The certificate of %s expires on %s (in %d day%s). Renew it in the panel (SSL / Let's Encrypt)."
                          % (b["key"], when, max(0, int(days)), "" if int(days) == 1 else "s"), "sentora-uptime"))

    # the panel's own figures
    for panel, (v, _) in latest_health("sentora.health.disk_root_used_pct").items():
        if v is not None and v >= L["disk_pct"]:
            found.append(("disk-root:" + panel, "warning", panel + ": the system disk is %d%% full" % v,
                          "The system disk of %s is %.1f%% full (the alert starts at %d%%)." % (panel, v, L["disk_pct"]), "sentora-health"))
    for panel, (v, _) in latest_health("sentora.health.disk_sites_used_pct").items():
        if v is not None and v >= L["disk_pct"]:
            found.append(("disk-sites:" + panel, "warning", panel + ": the websites' disk is %d%% full" % v,
                          "The disk with the websites on %s is %.1f%% full (the alert starts at %d%%)." % (panel, v, L["disk_pct"]), "sentora-health"))
    for panel, (v, _) in latest_health("sentora.health.mail_queue").items():
        if v is not None and v >= L["mail_queue"]:
            found.append(("mailq:" + panel, "warning", panel + ": %d mails waiting to go" % v,
                          "%d mails are waiting in the mail queue of %s (the alert starts at %d): look at Mail delivery for why."
                          % (v, panel, L["mail_queue"]), "sentora-delivery"))
    for panel, (_, avg) in latest_health("sentora.health.cpu_pct").items():
        if avg is not None and avg >= L["cpu_pct"]:
            found.append(("cpu:" + panel, "warning", panel + ": the CPU is busy",
                          "The CPU of %s was %.0f%% busy on average over the last 15 minutes." % (panel, avg), "sentora-health"))

    # bursts: failed logins, the web firewall, bounces
    for panel, c in per_panel("logs-sentora-*", "now-15m", [{"term": {"event.outcome": "failure"}}, {"exists": {"field": "event.action"}}],
                              [{"prefix": {"event.action": "waf-"}}]).items():
        if c >= L["failed_logins"]:
            found.append(("logins:" + panel, "warning", panel + ": %d failed logins in 15 minutes" % c,
                          "%d failed logins (SSH, the panel, mail, FTP) on %s in the last 15 minutes: someone may be guessing passwords."
                          % (c, panel), "sentora-security"))
    for panel, c in per_panel("logs-sentora-*", "now-15m", [{"term": {"event.action": "waf-blocked"}}]).items():
        if c >= L["waf_blocked"]:
            found.append(("waf:" + panel, "warning", panel + ": the web firewall stopped %d requests" % c,
                          "The web firewall stopped %d requests to the websites on %s in the last 15 minutes." % (c, panel), "sentora-firewall"))
    for panel, c in per_panel("logs-sentora-*", "now-1h", [{"term": {"sentora.mail.status": "bounced"}}]).items():
        if c >= L["bounces"]:
            found.append(("bounces:" + panel, "warning", panel + ": %d mails bounced in an hour" % c,
                          "%d mails from %s bounced in the last hour: a mailbox may be sending spam, or the server may be on a block list."
                          % (c, panel), "sentora-delivery"))

    # other sources (when switched on): a Veeam job whose last run failed, bursts of failed logins on a FortiGate
    r = es("/logs-veeam-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"event.action": "job-finished"}}, {"range": {"@timestamp": {"gte": "now-26h"}}}]}},
        "aggs": {"j": {"terms": {"field": "veeam_job.name", "size": 500},
                       "aggs": {"t": {"top_hits": {"size": 1, "sort": [{"@timestamp": "desc"}], "_source": ["veeam_job.result", "message", "observer.name"]}}}}}})
    for b in r.get("aggregations", {}).get("j", {}).get("buckets", []):
        h = b["t"]["hits"]["hits"][0]["_source"] if b["t"]["hits"]["hits"] else {}
        res = (h.get("veeam_job") or {}).get("result")
        if res == "Failed":
            found.append(("veeam:" + slug(b["key"]), "outage", "Veeam: " + b["key"][:80] + " failed",
                          "The last run of the Veeam job %s on %s failed: %s" % (b["key"][:120], h.get("observer", {}).get("name", "?"), str(h.get("message", ""))[:300]),
                          "sentora-veeam"))
        elif res != "Success":
            found.append(("veeam:" + slug(b["key"]), "warning", "Veeam: " + b["key"][:80] + " ended with " + str(res or "no result"),
                          "The last run of the Veeam job %s on %s did not end with Success (%s): %s" % (b["key"][:120], h.get("observer", {}).get("name", "?"),
                          res or "no result", str(h.get("message", ""))[:300]), "sentora-veeam"))
    # Veeam found malware in a backup (a sign of ransomware): always
    r = search("logs-veeam-*", {"size": 20, "sort": [{"@timestamp": "desc"}], "_source": ["@timestamp", "message", "host.name", "observer.name", "veeam_job.name"],
        "query": {"bool": {"filter": [{"term": {"event.action": "malware-detected"}}, {"range": {"@timestamp": {"gte": "now-24h"}}}],
            # (a scan starting or finishing is not a finding: older pipelines stored "session has been started" as one)
            "must_not": [{"terms": {"event.code": ["41610", "42200", "42210", "42280", "42290"]}}, {"terms": {"veeam.instanceId": ["41610", "42200", "42210", "42280", "42290"]}},
                         {"match_phrase": {"message": "detection session"}}]}}})
    for h in r.get("hits", {}).get("hits", []):
        x = h["_source"]
        what = (x.get("host") or {}).get("name") or (x.get("veeam_job") or {}).get("name") or (x.get("observer") or {}).get("name") or "?"
        found.append(("veeam-malware:" + slug(what), "outage", "Veeam found malware: " + str(what)[:80],
                      "Veeam reported malware (%s): %s. That can be ransomware at work: look at the machine before restoring from it."
                      % (at_utc(x.get("@timestamp")), str(x.get("message", ""))[:300]), "sentora-veeam"))
    # Veeam's API (when read): a machine whose newest backup is older than the limit
    r = es("/logs-veeam-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"event.action": "coverage"}}, {"range": {"@timestamp": {"gte": "now-3h"}}}]}},
        "aggs": {"h": {"terms": {"field": "host.name", "size": 2000}, "aggs": {"a": {"min": {"field": "veeam_job.hours_since"}}}}}})
    for b in r.get("aggregations", {}).get("h", {}).get("buckets", []):
        a = b["a"].get("value")
        if a is not None and a > L["backup_hours"] and not any(fnmatch.fnmatch(str(b["key"]).lower(), p.lower()) for p in W["veeam_skip"]):
            found.append(("backup-stale:" + slug(b["key"]), "warning", "%s has no backup for %d hours" % (b["key"][:80], a),
                          "Veeam's newest backup of %s is %.0f hours old (the alert starts after %d hours): it may have dropped out of its job." % (b["key"][:120], a, L["backup_hours"]),
                          "sentora-coverage"))
    # Veeam's API: a backup repository filling up
    r = es("/logs-veeam-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"event.action": "repo-state"}}, {"range": {"@timestamp": {"gte": "now-3h"}}}]}},
        "aggs": {"r": {"terms": {"field": "veeam_repo.name", "size": 200},
                       "aggs": {"t": {"top_hits": {"size": 1, "sort": [{"@timestamp": "desc"}], "_source": ["veeam_repo.used_pct", "veeam_repo.free_gb"]}}}}}})
    for b in r.get("aggregations", {}).get("r", {}).get("buckets", []):
        h = (b["t"]["hits"]["hits"][0]["_source"].get("veeam_repo") or {}) if b["t"]["hits"]["hits"] else {}
        u = h.get("used_pct")
        if isinstance(u, (int, float)) and u >= L["repo_pct"]:
            found.append(("repo-full:" + slug(b["key"]), "outage" if u >= 97 else "warning", "Backup repository %s is %d%% full" % (b["key"][:80], u),
                          "The Veeam repository %s is %.0f%% full (%.0f GB free; the alert starts at %d%%): backups will fail when it is full." % (b["key"][:120], u, h.get("free_gb") or 0, L["repo_pct"]),
                          "sentora-backupwall"))
    # a repository Veeam listed earlier today and no longer does (offline, or removed), while Veeam is still read
    recent_repos = {b["key"] for b in r.get("aggregations", {}).get("r", {}).get("buckets", [])}
    if recent_repos:
        r = search("logs-veeam-*", {"size": 0, "query": {"bool": {"filter": [{"term": {"event.action": "repo-state"}}, {"range": {"@timestamp": {"gte": "now-24h"}}}]}},
            "aggs": {"r": {"terms": {"field": "veeam_repo.name", "size": 200}}}})
        for b in r.get("aggregations", {}).get("r", {}).get("buckets", []):
            if b["key"] not in recent_repos:
                found.append(("repo-gone:" + slug(b["key"]), "warning", "Backup repository %s is not listed any more" % b["key"][:80],
                              "Veeam listed the repository %s earlier today but not in the last 3 hours: it may be offline (look at it in Veeam)." % b["key"][:120],
                              "sentora-backupwall"))
    for what, q, n_, board in (("admin logins on the FortiGate", {"term": {"event.category": "admin-login"}}, L["fgt_admin_fail"], "sentora-threats"),
                               ("VPN logins", {"term": {"event.category": "vpn"}}, L["fgt_vpn_fail"], "sentora-vpn")):
        c = count("logs-fortigate-*", "now-15m", [q, {"term": {"event.outcome": "failure"}}])
        if c >= n_:
            found.append(("fortigate:" + slug(what), "warning", "FortiGate: %d failed %s in 15 minutes" % (c, what),
                          "%d failed %s in the last 15 minutes: someone may be guessing passwords." % (c, what), board))
    # the FortiGate's settings changed (one alert per admin and setting, for a day)
    r = search("logs-fortigate-*", {"size": 100, "sort": [{"@timestamp": "desc"}], "_source": ["@timestamp", "fgt.user", "fgt.cfgpath", "fgt.cfgobj", "fgt.msg", "fgt.ui", "observer.name"],
        "query": {"bool": {"filter": [{"term": {"fgt.subtype": "system"}}, {"terms": {"fgt.action": ["Edit", "Add", "Delete", "edit", "add", "delete"]}},
                                      {"range": {"@timestamp": {"gte": "now-24h"}}}]}}})
    for h in r.get("hits", {}).get("hits", []):
        f = h["_source"].get("fgt") or {}
        who, path = str(f.get("user") or "?"), str(f.get("cfgpath") or "?")
        found.append(("fgt-config:" + slug(who + "-" + path), "warning", "FortiGate settings changed by %s: %s" % (who[:40], path[:60]),
                      "%s changed %s%s on the FortiGate %s (%s, through %s): %s. Check it was meant."
                      % (who[:80], path[:120], (" " + str(f.get("cfgobj"))[:80]) if f.get("cfgobj") else "", (h["_source"].get("observer") or {}).get("name", ""),
                         at_utc(h["_source"].get("@timestamp")), str(f.get("ui") or "?")[:80], str(f.get("msg") or "")[:250]), "sentora-threats"))
    # an internet line losing packets: the SD-WAN health checks' average over the last 15 minutes, per FortiGate and line
    # (a line that is down counts as 100% lost); a single bad check is not "sustained", so 3 checks or more
    r = search("logs-fortigate-*", {"size": 0, "query": {"bool": {"filter": [{"range": {"@timestamp": {"gte": "now-15m"}}},
        {"exists": {"field": "fortigate.wan.loss_pct"}}]}}, "aggs": {"l": {"terms": {"field": "fortigate.wan.line", "size": 50},
        "aggs": {"loss": {"avg": {"field": "fortigate.wan.loss_pct"}}, "lat": {"avg": {"field": "fortigate.wan.latency_ms"}},
                 "chk": {"terms": {"field": "fortigate.wan.check", "size": 3}}}}}})
    for b in r.get("aggregations", {}).get("l", {}).get("buckets", []):
        loss = (b.get("loss") or {}).get("value")
        if loss is None or b["doc_count"] < 3 or loss < L["wan_loss_pct"]:
            continue
        lat = (b.get("lat") or {}).get("value")
        chk = ", ".join(str(c["key"]) for c in (b.get("chk") or {}).get("buckets", [])) or "?"
        found.append(("wan-loss:" + slug(b["key"]), "outage" if loss >= 50 else "warning",
                      "Internet line %s: %.0f%% packet loss" % (b["key"], loss),
                      "The FortiGate's health check (%s) on %s lost %.1f%% of its packets on average over the last 15 minutes "
                      "(%d checks%s). Calls and video break up from about 2%%; check the line and the provider."
                      % (chk[:80], b["key"], loss, b["doc_count"], (", latency %.0f ms" % lat) if lat is not None else ""), "sentora-wan"))
    # an admin login on the FortiGate that worked (the failures are noise: its admin page faces the internet);
    # from outside the own networks it matters more
    r = search("logs-fortigate-*", {"size": 100, "sort": [{"@timestamp": "desc"}], "_source": ["@timestamp", "user.name", "source.ip", "fgt.ui", "fgt.user", "observer.name"],
        "query": {"bool": {"filter": [{"term": {"event.category": "admin-login"}}, {"term": {"event.outcome": "success"}}, {"range": {"@timestamp": {"gte": "now-24h"}}}],
            # (not a lockout: "Admin login disabled" after too many tries has status=failed and no user; it was once marked a success)
            "must_not": [{"term": {"fgt.status": "failed"}}, {"term": {"fgt.logid": "0100032021"}}, {"term": {"fgt.reason": "exceed_limit"}},
                         {"term": {"event.action": "admin-lockout"}}]}}})
    for h in r.get("hits", {}).get("hits", []):
        x, f = h["_source"], h["_source"].get("fgt") or {}
        who = str((x.get("user") or {}).get("name") or f.get("user") or "").strip()
        if not who:
            continue  # (a login names its user: without one it is not a login)
        ui = str(f.get("ui") or "")
        ip = (x.get("source") or {}).get("ip") or (ui.split("(", 1)[1].rstrip(")") if "(" in ui else "")
        outside = bool(ip) and not in_nets(ip, W["home_nets"])
        found.append(("fgt-admin:" + slug(who + "-" + str(ip)), "outage" if outside else "warning",
                      "FortiGate admin login: %s from %s%s" % (who[:40], ip or "?", " (outside)" if outside else ""),
                      "%s logged in to the FortiGate %s as an administrator from %s (%s, %s)%s."
                      % (who[:80], (x.get("observer") or {}).get("name", ""), ip or "?", ui[:80] or "?", at_utc(x.get("@timestamp")),
                         ": that is outside your own networks. If it was not them, change that password now and look at the settings changes"
                         if outside else ""), "sentora-threats"))

    vpn_checks(L, W, found)
    webfilter_checks(L, W, found)
    mactable_checks(W, found)

    # Windows member servers (when switched on): an unexpected restart or blue screen in the last day, a service that crashed
    # in the last hour
    r = search("logs-winserver-*", {"size": 100, "sort": [{"@timestamp": "desc"}], "_source": ["@timestamp", "event.action", "host.name", "service.name",
                                                                                               "windows.bugcheck", "windows.times"],
        "query": {"bool": {"filter": [{"range": {"@timestamp": {"gte": "now-24h"}}}], "should": [
            {"terms": {"event.action": ["unexpected-restart", "unexpected-shutdown", "blue-screen"]}},
            {"bool": {"filter": [{"term": {"event.action": "service-crashed"}}, {"range": {"@timestamp": {"gte": "now-1h"}}}]}}], "minimum_should_match": 1}}})
    for h in r.get("hits", {}).get("hits", []):
        x = h["_source"]
        act, host = (x.get("event") or {}).get("action"), str((x.get("host") or {}).get("name") or "?")[:80]
        w = x.get("windows") or {}
        if act == "service-crashed":
            svc = str((x.get("service") or {}).get("name") or "?")[:100]
            key = "srv-service:" + slug(host + "-" + svc)
            if any(f[0] == key for f in found):
                continue
            found.append((key, "warning", "Service %s on %s crashed" % (svc[:60], host),
                          "The service %s on the server %s stopped unexpectedly (%s%s). Windows may restart it; look at why in its own log."
                          % (svc, host, at_utc(x.get("@timestamp")), (", %s times so far" % w["times"]) if isinstance(w.get("times"), int) and w["times"] > 1 else ""), "sentora-winservers"))
            continue
        key = "srv-restart:" + slug(host)
        if any(f[0] == key for f in found):
            continue
        bc = w.get("bugcheck")
        found.append((key, "warning", "%s restarted unexpectedly%s" % (host, " (blue screen %s)" % bc if bc else ""),
                      "The server %s %s (%s)%s. Check its System log and, for a blue screen, the dump file."
                      % (host, "had a blue screen" if act == "blue-screen" else "restarted without being shut down properly", at_utc(x.get("@timestamp")),
                         (": stop code %s" % bc) if bc else ""), "sentora-winservers"))

    # Active Directory (when switched on): lockouts, admin groups, a cleared log or changed audit policy, remote desktop
    # from elsewhere, guessing, a domain controller gone quiet
    watched_groups = {g.lower() for g in W["ad_groups"]}
    watched_accounts = {a.lower() for a in W["ad_accounts"]}
    r = es("/logs-windows-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 300, "sort": [{"@timestamp": "desc"}],
        "_source": ["@timestamp", "event.action", "user.name", "host.name", "group.name", "windows.member", "windows.from", "windows.admin_group", "windows.target",
                    "windows.logon_type", "source.ip"],
        "query": {"bool": {"filter": [{"range": {"@timestamp": {"gte": "now-24h"}}}, {"bool": {"should": [
            {"bool": {"filter": [{"term": {"event.action": "locked-out"}}, {"range": {"@timestamp": {"gte": "now-1h"}}}]}},
            {"terms": {"event.action": ["group-member-added", "account-created", "account-enabled", "log-cleared", "audit-policy-changed"]}},
            {"bool": {"filter": [{"term": {"event.action": "logon"}}, {"term": {"windows.logon_type": 10}}],
                      "must_not": [{"term": {"source.ip": n}} for n in W["rdp_from"]]}} if W["rdp_from"] else {"match_none": {}},
            {"bool": {"filter": [{"term": {"event.action": "password-reset"}}]}} if watched_accounts else {"match_none": {}}],
            "minimum_should_match": 1}}]}}})

    def switched_off(who):
        """A locked-out account that is switched off (or deleted), as far as the kept events tell: the node can not ask the
        directory, so it goes by the account's newest enable/disable/delete, and by failed logons saying "account disabled"."""
        q = es("/logs-windows-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 1, "sort": [{"@timestamp": "desc"}],
            "_source": ["event.action"], "query": {"bool": {"filter": [
                {"terms": {"event.action": ["account-enabled", "account-disabled", "account-deleted"]}},
                {"term": {"windows.target": {"value": who, "case_insensitive": True}}}]}}})
        last = [((x["_source"].get("event") or {}).get("action")) for x in q.get("hits", {}).get("hits", [])]
        if last and last[0] in ("account-disabled", "account-deleted"):
            return True
        return count("logs-windows-*", "now-1h", [{"term": {"user.name": who.lower()}}, {"term": {"windows.reason": "account disabled"}}]) > 0
    for h in r.get("hits", {}).get("hits", []):
        x = h["_source"]
        act, who, dc = (x.get("event") or {}).get("action"), (x.get("user") or {}).get("name") or "?", (x.get("host") or {}).get("name") or "?"
        w = x.get("windows") or {}
        target = str(w.get("target") or "?")
        if act == "group-member-added" and not (w.get("admin_group") is True or str((x.get("group") or {}).get("name") or "").lower() in watched_groups):
            continue  # (an ordinary group)
        if act == "account-created" or act == "account-enabled":
            found.append(("ad-" + act + ":" + slug(target), "warning", "Account %s was %s" % (target[:80], "made" if act == "account-created" else "switched on"),
                          "%s %s the Active Directory account %s (domain controller %s, %s). Check it was meant."
                          % (who, "made" if act == "account-created" else "switched on", target[:120], dc, at_utc(x.get("@timestamp"))), "sentora-ad"))
            continue
        if act == "password-reset":
            if target.lower() in watched_accounts:
                found.append(("ad-reset:" + slug(target), "outage", "The password of %s was reset" % target[:80],
                              "%s reset the password of %s, one of the watched accounts (domain controller %s, %s). Check it was meant: "
                              "a reset service or admin account is a way in." % (who, target[:120], dc, at_utc(x.get("@timestamp"))), "sentora-ad"))
            continue
        if act == "logon":
            ip = (x.get("source") or {}).get("ip")
            if ip and in_nets(ip, W["rdp_from"]):
                continue
            found.append(("ad-rdp:" + slug("%s-%s-%s" % (who, ip or "unknown", dc)), "outage", "Remote desktop to %s from %s" % (dc, ip or "an unknown address"),
                          "%s logged on to the domain controller %s by remote desktop from %s (%s, %s). Remote desktop to the domain controllers "
                          "should only come from %s: check it was them." % (who, dc, ip or "an unknown address", w.get("from") or "?",
                                                                               at_utc(x.get("@timestamp")), " ".join(W["rdp_from"])), "sentora-ad"))
            continue
        if act == "locked-out" and switched_off(who):
            continue  # (an account that is switched off: nobody is kept from working; the guessing still counts in ad-guess)
        if act == "locked-out":
            found.append(("ad-lockout:" + slug(who), "warning", "%s is locked out" % who,
                          "Active Directory locked the account %s out (too many wrong passwords, from %s; domain controller %s). If that was not them, someone "
                          "is guessing its password." % (who, w.get("from") or "?", dc), "sentora-adwall"))
        elif act == "group-member-added":
            g = (x.get("group") or {}).get("name") or "?"
            found.append(("ad-admin:" + slug(g + "-" + str(w.get("member") or "?")), "outage", "%s was added to %s" % (str(w.get("member") or "?")[:80], g[:60]),
                          "%s added %s to the group %s (domain controller %s, %s). Admin groups rarely change: check it was meant."
                          % (who, w.get("member") or "?", g, dc, x.get("@timestamp", "")[:16].replace("T", " ")), "sentora-ad"))
        elif act == "log-cleared":
            found.append(("ad-cleared:" + slug(dc), "outage", "The security log of %s was cleared" % dc,
                          "%s cleared the security log of the domain controller %s. That hides what happened before: check who and why." % (who, dc), "sentora-ad"))
        elif act == "audit-policy-changed":
            found.append(("ad-audit:" + slug(dc), "outage", "The audit policy of %s was changed" % dc,
                          "%s changed what the domain controller %s records (its audit policy, %s). Switching auditing off hides what happens next: "
                          "check who and why (auditpol /get /category:* on it)." % (who, dc, at_utc(x.get("@timestamp"))), "sentora-ad"))
    r = es("/logs-windows-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"range": {"@timestamp": {"gte": "now-15m"}}}, {"term": {"event.outcome": "failure"}}, {"exists": {"field": "user.name"}}],
        "must_not": [{"term": {"event.action": "locked-out"}}, {"term": {"windows.system_account": True}}, {"wildcard": {"user.name": "*$"}}]
                    + [{"wildcard": {"user.name": {"value": p.lower()}}} for p in W["ad_skip"]]}},
        "aggs": {"u": {"terms": {"field": "user.name", "size": 50, "min_doc_count": int(L["ad_fail_user"])}}}})
    for b in r.get("aggregations", {}).get("u", {}).get("buckets", []):
        found.append(("ad-guess:" + slug(b["key"]), "warning", "%d failed logons for %s" % (b["doc_count"], b["key"]),
                      "%d failed logons for the account %s in the last 15 minutes: someone may be guessing its password (or a device keeps an old one)."
                      % (b["doc_count"], b["key"]), "sentora-ad"))
    q_h = int(L["ad_quiet_hours"])
    r = es("/logs-windows-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [{"range": {"@timestamp": {"gte": "now-1d"}}}]}},
        "aggs": {"d": {"terms": {"field": "host.name", "size": 50}, "aggs": {"last": {"max": {"field": "@timestamp"}}}}}})
    for b in r.get("aggregations", {}).get("d", {}).get("buckets", []):
        last = b["last"].get("value")
        if last is not None and now - last / 1000 > q_h * 3600:
            found.append(("ad-quiet:" + slug(b["key"]), "warning", "%s sent nothing for %d hours" % (b["key"], q_h),
                          "The domain controller %s has sent no security event for over %d hours. On it: Get-Service winlogbeat (and its log in C:\\ProgramData\\winlogbeat\\logs)."
                          % (b["key"], q_h), "sentora-adwall"))

    # VMware vSphere (when read): datastores, hosts, alarms, old snapshots, vCenter gone quiet
    r = es("/logs-vsphere-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [{"range": {"@timestamp": {"gte": "now-15m"}}}]}},
        "aggs": {"k": {"terms": {"field": "vmw.kind", "size": 10}, "aggs": {"n": {"terms": {"field": "vmw.name", "size": 2000},
            "aggs": {"t": {"top_hits": {"size": 1, "sort": [{"@timestamp": "desc"}], "_source": ["vmw"]}},
                     "cpu": {"avg": {"field": "vmw.cpu_pct"}}, "mem": {"avg": {"field": "vmw.mem_pct"}}}}}}}})
    for k in r.get("aggregations", {}).get("k", {}).get("buckets", []):
        for b in k["n"]["buckets"]:
            w = (b["t"]["hits"]["hits"][0]["_source"].get("vmw") or {}) if b["t"]["hits"]["hits"] else {}
            name, kind = b["key"], k["key"]
            u = w.get("used_pct")
            if kind == "datastore" and isinstance(u, (int, float)) and u * 100 >= L["vs_ds_pct"]:
                found.append(("vsphere-ds:" + slug(name), "outage" if u >= 0.97 else "warning", "Datastore %s is %d%% full" % (name[:80], u * 100),
                              "The vSphere datastore %s is %.0f%% full (%.0f GB free; the alert starts at %d%%): VMs on it stop when it is full."
                              % (name[:120], u * 100, w.get("free_gb") or 0, L["vs_ds_pct"]), "sentora-vswall"))
            if kind == "host" and w.get("status") == "red":
                found.append(("vsphere-host:" + slug(name), "outage", "vSphere host %s is red" % name[:80],
                              "vCenter shows the host %s in red: look at it in vCenter (its alarms say why)." % name[:120], "sentora-vswall"))
            if kind == "host":
                busy = max(b["cpu"].get("value") or 0, b["mem"].get("value") or 0)
                if busy * 100 >= L["vs_host_pct"]:
                    found.append(("vsphere-busy:" + slug(name), "warning", "vSphere host %s is %d%% busy" % (name[:80], busy * 100),
                                  "The host %s used %.0f%% of its CPU and %.0f%% of its memory on average over 15 minutes: its VMs may be slow."
                                  % (name[:120], (b["cpu"].get("value") or 0) * 100, (b["mem"].get("value") or 0) * 100), "sentora-vswall"))
            if w.get("alarm_status") == "red":
                found.append(("vsphere-alarm:" + slug(kind + "-" + name), "warning", "vSphere: %s on %s" % (str(w.get("alarm") or "an alarm")[:60], name[:60]),
                              "vCenter has a red alarm on the %s %s: %s." % ({"vm": "VM"}.get(kind, kind), name[:120], str(w.get("alarm") or "?")[:200]), "sentora-vsphere"))
            sd = w.get("snapshot_days")
            if kind == "vm" and isinstance(sd, (int, float)) and sd > L["vs_snapshot_days"]:
                found.append(("vsphere-snap:" + slug(name), "warning", "%s has a snapshot %d days old" % (name[:80], sd),
                              "The VM %s has a snapshot %.0f days old (the alert starts after %d days). Old snapshots keep growing and slow the VM: "
                              "delete it in vCenter once it is not needed." % (name[:120], sd, L["vs_snapshot_days"]), "sentora-vsphere"))
    if count("logs-vsphere-*", "now-1d", []) > 0 and count("logs-vsphere-*", "now-15m", []) == 0:
        found.append(("vsphere-quiet:vcenter", "warning", "Nothing from vCenter for 15 minutes",
                      "The Elk node has read nothing from vCenter for 15 minutes. On the Elk node: journalctl -u sentora-vsphere -n 30.", "sentora-vswall"))

    # Aruba (when on): an access point down, someone guessing a Wi-Fi password, a radio that stays busy, rogue APs,
    # a loop on a switch, a device gone quiet
    r = es("/logs-aruba-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"event.action": "ap-state"}}, {"range": {"@timestamp": {"gte": "now-15m"}}}]}},
        "aggs": {"a": {"terms": {"field": "aruba.ap", "size": 1000}, "aggs": {"t": {"top_hits": {"size": 1, "sort": [{"@timestamp": "desc"}], "_source": ["aruba"]}}}}}})
    api_aps = r.get("aggregations", {}).get("a", {}).get("buckets", [])
    for b in api_aps:
        w = (b["t"]["hits"]["hits"][0]["_source"].get("aruba") or {}) if b["t"]["hits"]["hits"] else {}
        if w.get("ap_up") == 0:
            found.append(("aruba-ap:" + slug(b["key"]), "outage", "Access point %s is down" % b["key"][:80],
                          "The Aruba controller shows the access point %s as down: the people near it have no Wi-Fi (or a weaker one from "
                          "the next AP). Look at its cable and its PoE port on the switch." % b["key"][:120], "sentora-wifiwall"))
    if not api_aps:
        # (without the API: an AP the controller said went down in the last 15 minutes and did not come back)
        r = es("/logs-aruba-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
            {"terms": {"event.action": ["ap-down", "ap-up"]}}, {"exists": {"field": "aruba.ap"}}, {"range": {"@timestamp": {"gte": "now-15m"}}}]}},
            "aggs": {"a": {"terms": {"field": "aruba.ap", "size": 200}, "aggs": {"t": {"top_hits": {"size": 1, "sort": [{"@timestamp": "desc"}], "_source": ["event.action"]}}}}}})
        for b in r.get("aggregations", {}).get("a", {}).get("buckets", []):
            h = b["t"]["hits"]["hits"]
            if h and (h[0]["_source"].get("event") or {}).get("action") == "ap-down":
                found.append(("aruba-ap:" + slug(b["key"]), "outage", "Access point %s is down" % b["key"][:80],
                              "The Aruba controller said the access point %s went down. Look at its cable and its PoE port on the switch." % b["key"][:120], "sentora-wifiwall"))
    r = es("/logs-aruba-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"event.action": "sign-in-failed"}}, {"range": {"@timestamp": {"gte": "now-15m"}}}]}},
        "aggs": {"u": {"terms": {"field": "user.name", "size": 20, "min_doc_count": int(L["wifi_fail_user"])}},
                 "m": {"terms": {"field": "client.mac", "size": 20, "min_doc_count": int(L["wifi_fail_user"])}}}})
    for b in r.get("aggregations", {}).get("u", {}).get("buckets", []):
        found.append(("aruba-guess:" + slug(b["key"]), "warning", "%d failed Wi-Fi sign-ins for %s" % (b["doc_count"], b["key"][:60]),
                      "%d failed Wi-Fi sign-ins for %s in the last 15 minutes: a phone or laptop with an old password, or someone guessing it."
                      % (b["doc_count"], b["key"][:120]), "sentora-wifi"))
    for b in r.get("aggregations", {}).get("m", {}).get("buckets", []):
        found.append(("aruba-guess:" + slug(b["key"]), "warning", "%d failed Wi-Fi sign-ins from device %s" % (b["doc_count"], b["key"]),
                      "The device %s failed to sign in to the Wi-Fi %d times in the last 15 minutes (an old saved password, or someone trying)."
                      % (b["key"], b["doc_count"]), "sentora-wifi"))
    r = es("/logs-aruba-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"event.action": "radio"}}, {"range": {"@timestamp": {"gte": "now-15m"}}}]}},
        "aggs": {"a": {"multi_terms": {"terms": [{"field": "aruba.ap"}, {"field": "aruba.band"}], "size": 500},
                       "aggs": {"u": {"avg": {"field": "aruba.util_pct"}}, "i": {"avg": {"field": "aruba.interference_pct"}}}}}})
    for b in r.get("aggregations", {}).get("a", {}).get("buckets", []):
        u = b["u"].get("value")
        if isinstance(u, (int, float)) and u >= L["wifi_busy_pct"]:
            ap, band = b["key"][0], b["key"][1]
            i = b["i"].get("value") or 0
            found.append(("aruba-busy:" + slug(ap + "-" + band), "warning", "%s's %s radio is %d%% busy" % (ap[:60], band, u),
                          "The %s radio of the access point %s was %.0f%% busy on average over 15 minutes (%.0f%% of it interference): Wi-Fi there is slow. "
                          "%s" % (band, ap[:120], u, i, "Much of it is interference (other networks, microwaves, Bluetooth): another channel may help."
                                  if i >= 30 else "Many clients or heavy use: 5 GHz, or another access point nearby, spreads it."), "sentora-wifihealth"))
    r = es("/logs-aruba-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"terms": {"event.action": ["wireless-threat", "loop"]}}, {"range": {"@timestamp": {"gte": "now-15m"}}}]}},
        "aggs": {"k": {"terms": {"field": "event.action", "size": 2}, "aggs": {"o": {"terms": {"field": "observer.name", "size": 20},
                 "aggs": {"t": {"top_hits": {"size": 1, "sort": [{"@timestamp": "desc"}], "_source": ["message"]}}}}}}}})
    for k in r.get("aggregations", {}).get("k", {}).get("buckets", []):
        for b in k["o"]["buckets"]:
            msg = (b["t"]["hits"]["hits"][0]["_source"].get("message") or "")[:200] if b["t"]["hits"]["hits"] else ""
            if k["key"] == "loop":
                found.append(("aruba-loop:" + slug(b["key"]), "outage", "A loop on switch %s" % b["key"][:80],
                              "The switch %s reported a loop (a cable plugged in twice, or two switches joined twice): %s" % (b["key"][:120], msg), "sentora-switches"))
            else:
                found.append(("aruba-rogue:" + slug(b["key"]), "warning", "Wireless threat seen by %s" % b["key"][:80],
                              "%s reported %d wireless threat(s) in the last 15 minutes (a rogue access point, spoofing or a flood): %s"
                              % (b["key"][:120], b["doc_count"], msg), "sentora-wifihealth"))
    qm = int(L["aruba_quiet_minutes"])
    r = es("/logs-aruba-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"range": {"@timestamp": {"gte": "now-1d"}}}], "must_not": [{"term": {"event.dataset": "aruba.api"}}]}},
        "aggs": {"d": {"terms": {"field": "observer.ip", "size": 200}, "aggs": {"last": {"max": {"field": "@timestamp"}},
                 "n": {"terms": {"field": "observer.name", "size": 1}}}}}})
    for b in r.get("aggregations", {}).get("d", {}).get("buckets", []):
        last = b["last"].get("value")
        if last is not None and now - last / 1000 > qm * 60:
            nm = b["n"]["buckets"][0]["key"] if b["n"]["buckets"] else b["key"]
            found.append(("aruba-quiet:" + slug(b["key"]), "warning", "Nothing from %s for %d minutes" % (nm[:60], qm),
                          "The Aruba device %s (%s) has sent no log line for over %d minutes, while it did earlier today: is it up, and does it still "
                          "send its syslog to the Elk node (port 6519)?" % (nm[:120], b["key"], qm), "sentora-wifiwall"))

    # an address that attacks in more than one place (the panel, the FortiGate, Microsoft 365) within an hour
    bad = {"bool": {"should": [{"term": {"event.outcome": "failure"}}, {"prefix": {"event.action": "waf-"}},
                               {"term": {"fortigate.subtype": "ips"}}, {"term": {"event.action": "ban"}}], "minimum_should_match": 1}}
    private = [{"term": {"source.ip": c}} for c in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "fc00::/7", "fe80::/10", "::1")]
    r = es("/logs-sentora-*,logs-fortigate-*,logs-m365-*,logs-windows-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {
        "filter": [{"range": {"@timestamp": {"gte": "now-1h"}}}, {"exists": {"field": "source.ip"}}, bad], "must_not": private}},
        "aggs": {"ip": {"terms": {"field": "source.ip", "size": 200, "min_doc_count": int(L["attacker_events"])},
                        "aggs": {"src": {"terms": {"field": "data_stream.dataset", "size": 5}}}}}})
    names = {"sentora": "the panel", "fortigate": "the FortiGate", "m365": "Microsoft 365", "windows": "Active Directory"}
    for b in r.get("aggregations", {}).get("ip", {}).get("buckets", []):
        srcs = [(x["key"], x["doc_count"]) for x in b["src"]["buckets"]]
        if len(srcs) >= 2:
            where = ", ".join("%s (%d)" % (names.get(k, k), c) for k, c in srcs)
            found.append(("attacker:" + slug(b["key"]), "warning", "%s attacks in %d places" % (b["key"], len(srcs)),
                          "In the last hour the address %s tried %d times: %s. Blocking it on the firewall stops it everywhere." % (b["key"], b["doc_count"], where),
                          "sentora-attackers"))

    # Microsoft 365: one person signing in from two countries too close together, or from a country new for them
    r = es("/logs-m365-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 3000, "sort": [{"@timestamp": "asc"}],
        "_source": ["@timestamp", "user.name", "source.geo.country_iso_code", "source.ip"],
        "query": {"bool": {"filter": [{"term": {"m365.kind": "signin"}}, {"term": {"event.outcome": "success"}},
                                      {"range": {"@timestamp": {"gte": "now-%dh" % int(L["travel_hours"] * 2)}}}, {"exists": {"field": "source.geo.country_iso_code"}}]}}})
    seen = {}
    for h in r.get("hits", {}).get("hits", []):
        x = h["_source"]
        u, c = (x.get("user") or {}).get("name"), ((x.get("source") or {}).get("geo") or {}).get("country_iso_code")
        t = datetime.datetime.fromisoformat(x["@timestamp"].replace("Z", "+00:00")).timestamp()
        if not u or not c:
            continue
        prev = seen.get(u)
        if prev and prev[1] != c and t - prev[0] <= L["travel_hours"] * 3600 and now - t <= L["travel_hours"] * 3600:
            found.append(("office-travel:" + slug(u), "warning", "%s signed in from %s and %s" % (u, prev[1], c),
                          "Microsoft 365: %s signed in from %s and then from %s within %.1f hours. If that was not them (a VPN or a phone abroad can explain it), "
                          "reset their password and sign them out in Entra." % (u, prev[1], c, (t - prev[0]) / 3600), "sentora-m365"))
        seen[u] = (t, c)
    r = es("/logs-m365-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"m365.kind": "signin"}}, {"term": {"event.outcome": "success"}}, {"range": {"@timestamp": {"gte": "now-30d", "lt": "now-1h"}}}]}},
        "aggs": {"u": {"terms": {"field": "user.name", "size": 2000}, "aggs": {"c": {"terms": {"field": "source.geo.country_iso_code", "size": 50}}}}}})
    known = {b["key"]: {x["key"] for x in b["c"]["buckets"]} for b in r.get("aggregations", {}).get("u", {}).get("buckets", [])}
    r = es("/logs-m365-*/_search?ignore_unavailable=true&allow_no_indices=true", {"size": 0, "query": {"bool": {"filter": [
        {"term": {"m365.kind": "signin"}}, {"term": {"event.outcome": "success"}}, {"range": {"@timestamp": {"gte": "now-1h"}}}]}},
        "aggs": {"u": {"terms": {"field": "user.name", "size": 2000}, "aggs": {"c": {"terms": {"field": "source.geo.country_iso_code", "size": 50}}}}}})
    for b in r.get("aggregations", {}).get("u", {}).get("buckets", []):
        if b["key"] not in known:
            continue  # (no history for them yet: nothing is new)
        for x in b["c"]["buckets"]:
            if x["key"] not in known[b["key"]]:
                found.append(("office-new:" + slug(b["key"] + "-" + x["key"]), "warning", "%s signed in from a new country (%s)" % (b["key"], x["key"]),
                              "Microsoft 365: %s signed in from %s, where they have not signed in for at least 30 days." % (b["key"], x["key"]), "sentora-m365"))
    # Microsoft 365: a sign-in that worked from outside the company's countries, or that Entra found risky
    risk = {"low": 1, "medium": 2, "high": 3}
    rq = [{"terms": {"m365.risk": [k for k, v in risk.items() if v >= L["office_risk"]]}}]
    if W["countries"]:
        rq.append({"bool": {"filter": [{"exists": {"field": "source.geo.country_iso_code"}}],
                            "must_not": [{"terms": {"source.geo.country_iso_code": W["countries"]}}]}})
    r = search("logs-m365-*", {"size": 200, "sort": [{"@timestamp": "desc"}],
        "_source": ["@timestamp", "user.name", "source.ip", "source.geo.country_iso_code", "m365.risk", "m365.app", "m365.mfa"],
        "query": {"bool": {"filter": [{"term": {"m365.kind": "signin"}}, {"term": {"event.outcome": "success"}}, {"range": {"@timestamp": {"gte": "now-24h"}}},
                                      {"bool": {"should": rq, "minimum_should_match": 1}}]}}})
    for h in r.get("hits", {}).get("hits", []):
        x = h["_source"]
        u, m = (x.get("user") or {}).get("name") or "?", x.get("m365") or {}
        c = ((x.get("source") or {}).get("geo") or {}).get("country_iso_code") or ""
        ip = (x.get("source") or {}).get("ip") or "?"
        how = "%s (%s), app %s, %s, %s" % (ip, c or "?", m.get("app") or "?", "with MFA" if m.get("mfa") else "without MFA", at_utc(x.get("@timestamp")))
        if W["countries"] and c and c not in W["countries"]:
            found.append(("office-abroad:" + slug(u + "-" + c), "outage", "%s signed in to Microsoft 365 from %s" % (u[:60], c),
                          "Microsoft 365: %s signed in from %s, outside the countries set for this company (%s). If that was not them, reset their "
                          "password and sign them out in Entra." % (u, how, " ".join(W["countries"])), "sentora-m365"))
        if risk.get(str(m.get("risk") or "").lower(), 0) >= L["office_risk"]:
            found.append(("office-risk:" + slug(u), "outage" if str(m.get("risk")).lower() == "high" else "warning",
                          "%s signed in with %s risk" % (u[:60], m.get("risk")),
                          "Microsoft 365: Entra rated a sign-in of %s that worked as %s risk: %s. Look at it in Entra (Risky sign-ins)." % (u, m.get("risk"), how),
                          "sentora-m365"))

    # the panel's logs gone quiet (rsyslog stopped forwarding); its health lines come another way and do not count
    m = int(L["quiet_minutes"])
    before = per_panel("logs-sentora-*", "now-1d", [], [{"term": {"sentora.log": "health"}}])
    recent = per_panel("logs-sentora-*", "now-%dm" % m, [], [{"term": {"sentora.log": "health"}}])
    for panel, c in before.items():
        if c > 0 and recent.get(panel, 0) == 0:
            found.append(("quiet:" + panel, "warning", panel + ": no logs for %d minutes" % m,
                          "The Elk node has had no log line from %s for %d minutes. On the panel: systemctl status rsyslog." % (panel, m),
                          "sentora-overview"))
    return found


def vpn_checks(L, W, found):
    """FortiGate VPN logins that worked but look wrong (failures alone are noise: names are sprayed all day): a new country
    or address for that person, a person back after a long time (or for the first time), a login right after a run of
    failures for the same name, a login in the night. Tunnels to other sites (no person) and vpn_skip addresses are left out."""
    up = [{"term": {"event.category": "vpn"}}, {"term": {"event.action": "tunnel-up"}}, {"exists": {"field": "user.name"}}]
    skip = [{"term": {"fortigate.vpn.kind": "site-to-site"}}] + [{"term": {"source.ip": a}} for a in W["vpn_skip"]]
    r = search("logs-fortigate-*", {"size": 2000, "sort": [{"@timestamp": "asc"}],
        "_source": ["@timestamp", "user.name", "source.ip", "source.geo.country_iso_code", "fortigate.vpn.assigned_ip"],
        "query": {"bool": {"filter": up + [{"range": {"@timestamp": {"gte": "now-24h"}}}], "must_not": skip}}})
    recent = [h["_source"] for h in r.get("hits", {}).get("hits", [])]
    if not recent:
        return
    users = sorted({x["user"]["name"] for x in recent})[:200]
    recent = [x for x in recent if x["user"]["name"] in users]
    def geo(x):
        return ((x.get("source") or {}).get("geo") or {}).get("country_iso_code") or ""
    # what each of them did before today: countries and addresses (vpn_new_days), the last login (vpn_dormant_days)
    nd, dd = int(L["vpn_new_days"]), int(L["vpn_dormant_days"])
    r = search("logs-fortigate-*", {"size": 0, "query": {"bool": {"filter": up + [{"terms": {"user.name": users[:1000]}},
        {"range": {"@timestamp": {"gte": "now-%dd" % max(nd, dd), "lt": "now-24h"}}}], "must_not": skip}},
        "aggs": {"u": {"terms": {"field": "user.name", "size": 1000}, "aggs": {
            "last": {"max": {"field": "@timestamp"}},
            "new": {"filter": {"range": {"@timestamp": {"gte": "now-%dd" % nd}}}, "aggs": {
                "c": {"terms": {"field": "source.geo.country_iso_code", "size": 100}},
                "ip": {"terms": {"field": "source.ip", "size": 1000}}}}}}}})
    hist = {b["key"]: b for b in r.get("aggregations", {}).get("u", {}).get("buckets", [])}
    # how far back this node's VPN logins go (a short history makes everyone look new)
    r = search("logs-fortigate-*", {"size": 0, "query": {"bool": {"filter": up}}, "aggs": {"first": {"min": {"field": "@timestamp"}}}})
    first = (r.get("aggregations", {}).get("first") or {}).get("value")
    history_days = (time.time() - first / 1000) / 86400 if first else 0
    now = time.time()
    told = set()
    for x in recent:
        u, ip, c = x["user"]["name"], (x.get("source") or {}).get("ip") or "?", geo(x)
        h = hist.get(u)
        where = "%s%s" % (ip, " (%s)" % c if c else "")
        if W["countries"] and c and c not in W["countries"] and ("abroad", u, c) not in told:
            told.add(("abroad", u, c))
            found.append(("vpn-abroad:" + slug(u + "-" + c), "outage", "VPN: %s logged in from %s" % (u[:60], c),
                          "%s logged in to the VPN from %s at %s, outside the countries set for this company (%s). If that was not them, switch the "
                          "account off and change its password." % (u, where, at_utc(x.get("@timestamp")), " ".join(W["countries"])), "sentora-vpn"))
        if h is None or h["last"].get("value") is None or (now - h["last"]["value"] / 1000) > dd * 86400:
            # back after a long time, or the first time this node has seen (only once it has seen a week of logins)
            if history_days >= 7 and ("dormant", u) not in told:
                told.add(("dormant", u))
                if h is None or h["last"].get("value") is None:
                    why = "the first VPN login of %s this node has seen (it holds %d days of VPN logins)" % (u, history_days)
                else:
                    why = "%s's first VPN login in %d days (the one before was on %s)" % (u, (now - h["last"]["value"] / 1000) / 86400,
                                                                                       datetime.datetime.fromtimestamp(h["last"]["value"] / 1000, datetime.timezone.utc).strftime("%Y-%m-%d"))
                found.append(("vpn-dormant:" + slug(u), "outage", "VPN: %s is back after a long time" % u[:60],
                              "%s, from %s at %s. An old or forgotten account that logs in again is how many break-ins start: check it was them, "
                              "and switch the account off if it is no longer used." % (why, where, at_utc(x.get("@timestamp"))), "sentora-vpn"))
            continue
        nb = h.get("new") or {}
        countries = {b["key"] for b in (nb.get("c") or {}).get("buckets", [])}
        ips = {b["key"] for b in (nb.get("ip") or {}).get("buckets", [])}
        if c and countries and c not in countries and ("country", u, c) not in told:
            told.add(("country", u, c))
            found.append(("vpn-country:" + slug(u + "-" + c), "outage", "VPN: %s logged in from %s, new for them" % (u[:60], c),
                          "%s logged in to the VPN from %s at %s; in the %d days before they only came from %s. If that was not them, switch the account off "
                          "and change its password." % (u, where, at_utc(x.get("@timestamp")), nd, ", ".join(sorted(countries))), "sentora-vpn"))
        elif ip != "?" and ips and ip not in ips and c not in W["vpn_new_ip_skip"] and ("ip", u, ip) not in told:
            told.add(("ip", u, ip))
            found.append(("vpn-ip:" + slug(u + "-" + ip), "warning", "VPN: %s logged in from a new address" % u[:60],
                          "%s logged in to the VPN from %s at %s, an address they did not use in the %d days before (same country as before: "
                          "often a new home connection or a phone; check it if it is unexpected)." % (u, where, at_utc(x.get("@timestamp")), nd), "sentora-vpn"))
    # a run of failures for the same name in the hour before a login that worked: a password guessed
    names = sorted({u for u in users} | {u.lower() for u in users})
    r = search("logs-fortigate-*", {"size": 0, "query": {"bool": {"filter": [{"term": {"event.category": "vpn"}}, {"term": {"event.outcome": "failure"}},
        {"terms": {"user.name": names[:400]}}, {"range": {"@timestamp": {"gte": "now-25h"}}}]}},
        "aggs": {"u": {"terms": {"field": "user.name", "size": 2000}, "aggs": {"t": {"date_histogram": {"field": "@timestamp", "fixed_interval": "5m", "min_doc_count": 1}}}}}})
    fails = {}
    for b in r.get("aggregations", {}).get("u", {}).get("buckets", []):
        fails.setdefault(b["key"].lower(), []).extend((t["key"] / 1000, t["doc_count"]) for t in b["t"]["buckets"])
    for x in recent:
        u = x["user"]["name"]
        t = datetime.datetime.fromisoformat(x["@timestamp"].replace("Z", "+00:00")).timestamp()
        n = sum(c for s, c in fails.get(u.lower(), []) if t - 3600 - 300 < s <= t)
        if n >= L["vpn_guess_fails"] and ("guess", u) not in told:
            told.add(("guess", u))
            found.append(("vpn-guessed:" + slug(u), "outage", "VPN: %s logged in after %d failures" % (u[:60], n),
                          "%s logged in to the VPN from %s at %s, after %d failed logins for that name in the hour before: the password may have been "
                          "guessed. If that was not them, switch the account off and change its password."
                          % (u, (x.get("source") or {}).get("ip") or "?", at_utc(x.get("@timestamp")), n), "sentora-vpn"))
    # a login in the night (off_hours: FROM TO TIMEZONE COUNTRY...), only for logins from those countries
    oh = W["off_hours"]
    if len(oh) >= 3:
        try:
            from zoneinfo import ZoneInfo
            tz, a, b = ZoneInfo(oh[2]), int(oh[0]), int(oh[1])
        except Exception:
            tz = None
        for x in recent if tz else ():
            c = geo(x)
            if oh[3:] and c not in oh[3:]:
                continue
            lt = datetime.datetime.fromisoformat(x["@timestamp"].replace("Z", "+00:00")).astimezone(tz)
            night = (a <= lt.hour or lt.hour < b) if a > b else (a <= lt.hour < b)
            u = x["user"]["name"]
            if night and ("night", u) not in told:
                told.add(("night", u))
                found.append(("vpn-night:" + slug(u), "warning", "VPN: %s logged in at %s" % (u[:60], lt.strftime("%H:%M")),
                              "%s logged in to the VPN at %s (%s) from %s. Out of hours: check it was them."
                              % (u, lt.strftime("%Y-%m-%d %H:%M"), oh[2], (x.get("source") or {}).get("ip") or "?"), "sentora-vpn"))


def webfilter_checks(L, W, found):
    """The web filter (when switched on): its relay switching back and forth, its services failing or out of open files,
    a serious intrusion alert involving one of the own devices, a device looking up random names (a DNS tunnel) or many
    newly registered domains, and the filter gone quiet."""
    idx = "logs-webfilter*"
    # relay switches in the last hour, per filter
    r = search(idx, {"size": 0, "query": {"bool": {"filter": [{"term": {"webfilter.kind": "guard"}}, {"range": {"@timestamp": {"gte": "now-1h"}}}]}},
        "aggs": {"f": {"terms": {"field": "observer.hostname", "size": 20}, "aggs": {
            "b": {"filter": {"term": {"event.action": "bypass"}}},
            "t": {"top_hits": {"size": 1, "sort": [{"@timestamp": "desc"}], "_source": ["event.action", "cynthology.guard.reason"]}}}}}})
    for b in r.get("aggregations", {}).get("f", {}).get("buckets", []):
        if b["doc_count"] <= L["wf_switches"]:
            continue
        last = b["t"]["hits"]["hits"][0]["_source"] if b["t"]["hits"]["hits"] else {}
        why = str(((last.get("cynthology") or {}).get("guard") or {}).get("reason") or "?")[:200]
        state = str((last.get("event") or {}).get("action") or "?")
        found.append(("wf-guard:" + slug(b["key"]), "outage" if state == "bypass" else "warning",
                      "Web filter %s switched its relay %d times in an hour" % (b["key"], b["doc_count"]),
                      "The web filter %s went between filtering (inline) and letting everything through (bypass) %d times in the last hour "
                      "(%d to bypass); it is now %s. Last reason: %s. While in bypass nothing is filtered."
                      % (b["key"], b["doc_count"], b["b"]["doc_count"], state, why), "sentora-webfilter"))
    # services: a crash, out of open files, or close to the limit
    r = search(idx, {"size": 50, "sort": [{"@timestamp": "desc"}], "_source": ["@timestamp", "event.action", "service.name", "message", "observer.hostname",
                                                                                "cynthology.service", "process.exit_code"],
        "query": {"bool": {"filter": [{"term": {"webfilter.kind": "service"}}, {"range": {"@timestamp": {"gte": "now-1h"}}}], "should": [
            {"term": {"event.action": "crash"}}, {"match_phrase": {"message": "Too many open files"}}, {"term": {"event.action": "open-files"}}],
            "minimum_should_match": 1}}})
    seen = set()
    for h in r.get("hits", {}).get("hits", []):
        x = h["_source"]
        act, svc = str((x.get("event") or {}).get("action") or ""), str((x.get("service") or {}).get("name") or "?")[:60]
        wf, msg = str((x.get("observer") or {}).get("hostname") or "?")[:60], str(x.get("message") or "")[:250]
        if act == "open-files":
            sv = (x.get("cynthology") or {}).get("service") or {}
            n, lim = sv.get("open_files"), sv.get("open_files_limit")
            if not isinstance(n, (int, float)) or not isinstance(lim, (int, float)) or lim <= 0 or n * 100.0 / lim < L["wf_files_pct"]:
                continue
            key = ("wf-files:" + slug(wf + "-" + svc))
            if key in seen:
                continue
            seen.add(key)
            found.append((key, "warning", "Web filter %s: %s has %d of %d files open" % (wf, svc, n, lim),
                          "%s on the web filter %s uses %.0f%% of its open-file limit (%s). At the limit it stops taking new connections "
                          "(\"Too many open files\")." % (svc, wf, n * 100.0 / lim, at_utc(x.get("@timestamp"))), "sentora-webfilter"))
            continue
        files = "too many open files" in msg.lower()
        key = ("wf-files-out:" if files else "wf-crash:") + slug(wf + "-" + svc)
        if key in seen:
            continue
        seen.add(key)
        found.append((key, "outage", ("Web filter %s: %s ran out of open files" if files else "Web filter %s: %s crashed") % (wf, svc),
                      "%s on the web filter %s %s (%s): %s" % (svc, wf, "could not open more files" if files else "stopped with an error",
                                                              at_utc(x.get("@timestamp")), msg), "sentora-webfilter"))
    # intrusion alerts of the highest severity (1) with one of the own devices on either side
    r = search(idx, {"size": 100, "sort": [{"@timestamp": "desc"}], "_source": ["@timestamp", "source.ip", "destination.ip", "destination.port", "rule.name", "rule.id", "observer.hostname"],
        "query": {"bool": {"filter": [{"term": {"webfilter.kind": "ids"}}, {"range": {"event.severity": {"lte": 1}}}, {"range": {"@timestamp": {"gte": "now-1h"}}}]}}})
    for h in r.get("hits", {}).get("hits", []):
        x = h["_source"]
        src, dst = str((x.get("source") or {}).get("ip") or ""), str((x.get("destination") or {}).get("ip") or "")
        inside = src if in_nets(src, W["home_nets"]) else (dst if in_nets(dst, W["home_nets"]) else "")
        if not inside:
            continue
        rule = (x.get("rule") or {})
        name = str(rule.get("name") or rule.get("id") or "?")[:120]
        key = "wf-ids:" + slug(str(rule.get("id") or name) + "-" + inside)
        if any(f[0] == key for f in found):
            continue
        found.append((key, "outage", "Intrusion alert: %s (%s)" % (name[:80], inside),
                      "The web filter's intrusion detection raised a high-severity alert, %s, between %s and %s%s (%s). "
                      "Look at the device %s." % (name, src or "?", dst or "?", (" port %s" % (x.get("destination") or {}).get("port"))
                                                   if (x.get("destination") or {}).get("port") else "", at_utc(x.get("@timestamp")), inside), "sentora-webfilter"))
    # a device looking up many random-looking names under one domain (a DNS tunnel), or many newly registered domains
    r = search(idx, {"size": 0, "query": {"bool": {"filter": [{"term": {"webfilter.kind": "dns"}}, {"term": {"webfilter.dns.random": True}},
        {"range": {"@timestamp": {"gte": "now-1h"}}}]}}, "aggs": {"d": {"terms": {"field": "source.ip", "size": 50}, "aggs": {
            "b": {"terms": {"field": "webfilter.dns.base", "size": 3}, "aggs": {"n": {"cardinality": {"field": "dns.question.name"}}}}}}}})
    for d in r.get("aggregations", {}).get("d", {}).get("buckets", []):
        for b in d["b"]["buckets"]:
            n = b["n"]["value"]
            if n < L["wf_random_names"]:
                continue
            found.append(("wf-tunnel:" + slug(d["key"] + "-" + b["key"]), "outage", "%s looked up %d random names under %s" % (d["key"], n, b["key"][:80]),
                          "The device %s asked the web filter for %d different random-looking names under %s in the last hour. "
                          "Malware and DNS tunnels carry data out this way; look at that device." % (d["key"], n, b["key"][:120]), "sentora-webfilter"))
    r = search(idx, {"size": 0, "query": {"bool": {"filter": [{"term": {"webfilter.kind": "dns"}}, {"term": {"webfilter.dns.newly": True}},
        {"range": {"@timestamp": {"gte": "now-1h"}}}]}}, "aggs": {"d": {"terms": {"field": "source.ip", "size": 50}, "aggs": {
            "n": {"cardinality": {"field": "webfilter.dns.base"}}, "e": {"terms": {"field": "webfilter.dns.base", "size": 3}}}}}})
    for d in r.get("aggregations", {}).get("d", {}).get("buckets", []):
        n = d["n"]["value"]
        if n < L["wf_newly"]:
            continue
        ex = ", ".join(str(e["key"]) for e in d["e"]["buckets"])[:200]
        found.append(("wf-newly:" + slug(d["key"]), "warning", "%s looked up %d newly registered domains" % (d["key"], n),
                      "The device %s looked up %d newly registered domains in the last hour (e.g. %s). Phishing and malware use fresh "
                      "domains; look at that device." % (d["key"], n, ex), "sentora-webfilter"))
    # a filter gone quiet (it sends its stats every 5 minutes)
    q = int(L["wf_quiet_minutes"])
    r = search(idx, {"size": 0, "query": {"range": {"@timestamp": {"gte": "now-24h"}}},
        "aggs": {"f": {"terms": {"field": "observer.hostname", "size": 20}, "aggs": {"last": {"max": {"field": "@timestamp"}}}}}})
    for b in r.get("aggregations", {}).get("f", {}).get("buckets", []):
        last = (b.get("last") or {}).get("value")
        if last and time.time() - last / 1000.0 > q * 60:
            found.append(("wf-quiet:" + slug(b["key"]), "warning", "Web filter %s sent nothing for %d minutes" % (b["key"], (time.time() - last / 1000.0) // 60),
                          "The web filter %s sent nothing to the Elk node since %s. Check that it runs and that its SIEM export is on."
                          % (b["key"], at_utc((b.get("last") or {}).get("value_as_string"))), "sentora-webfilter"))


def mac_norm(v):
    """A MAC address or its beginning as the MAC tables write it: AA-BB-CC (any of : - . or none between)."""
    h = "".join(c for c in str(v).upper() if c in "0123456789ABCDEF")
    return "-".join(h[i:i + 2] for i in range(0, len(h) - len(h) % 2, 2))


def mactable_checks(W, found):
    """The switches' MAC tables (when switched on): a device never seen before on any switch, on a port that is not a link
    to other switches, in the last day (at most 20; mac_skip leaves out a maker's or a guest VLAN's)."""
    pre = [mac_norm(x) for x in W.get("mac_skip", []) if not x.lower().startswith("vlan:") and mac_norm(x)]
    vl = [x.split(":", 1)[1].strip() for x in W.get("mac_skip", []) if x.lower().startswith("vlan:")]
    r = search("logs-mactable-*", {"size": 200, "sort": [{"@timestamp": "desc"}],
        "_source": ["@timestamp", "source.mac", "source.ip", "observer.name", "observer.ip", "observer.ingress", "mac.oui"],
        "query": {"bool": {"filter": [{"term": {"mac.new": True}}, {"term": {"mac.uplink": False}}, {"range": {"@timestamp": {"gte": "now-24h"}}}]}}})
    n = 0
    for h in r.get("hits", {}).get("hits", []):
        x = h["_source"]
        mac = str((x.get("source") or {}).get("mac") or "")
        ing = (x.get("observer") or {}).get("ingress") or {}
        vlan = str((ing.get("vlan") or {}).get("id") or "")
        if not mac or any(mac.startswith(p) for p in pre) or (vlan and vlan in vl):
            continue
        n += 1
        if n > 20:
            break
        itf = ing.get("interface") or {}
        port = str(itf.get("name") or itf.get("id") or "?")[:60] + ((" (%s)" % str(itf["alias"])[:60]) if itf.get("alias") else "")
        sw = str((x.get("observer") or {}).get("name") or (x.get("observer") or {}).get("ip") or "?")[:60]
        ip = str((x.get("source") or {}).get("ip") or "")
        found.append(("mac-new:" + slug(mac), "warning", "New device %s on %s port %s" % (mac, sw, port[:60]),
                      "A device never seen before on any switch, %s%s, appeared on the switch %s, port %s%s (%s). If nobody plugged "
                      "in something new there, go and look. (sentora-elk-node mac %s shows where it is now; a maker's or a guest "
                      "VLAN's devices are left out with sentora-elk-node alerts set mac_skip 02-AA-BB vlan:30.)"
                      % (mac, (" at " + ip[:45]) if ip else "", sw, port, (", VLAN " + vlan[:8]) if vlan else "", at_utc(x.get("@timestamp")), mac),
                      "sentora-macs"))


def save(found):
    os.makedirs(STATE, exist_ok=True)
    path = os.path.join(STATE, "alerts.json")
    try:
        with open(path) as f:
            old = {a["id"]: a for a in json.load(f).get("alerts", [])}
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        old = {}
    now = int(time.time())
    alerts = [{"id": i, "level": lv, "title": t, "text": x, "board": bd, "since": int(old.get(i, {}).get("since", now))}
              for i, lv, t, x, bd in found[:200]]
    tmp = path + ".tmp"
    try:
        with open(os.path.join(CONF, "sources.json")) as f:
            src = {k: v for k, v in json.load(f).items() if k in ("fortigate", "veeam", "m365") and v in ("on", "off")}
    except (OSError, ValueError, AttributeError):
        src = {}
    with open(tmp, "w") as f:
        json.dump({"time": now, "ok": True, "alerts": alerts, "sources": src}, f)
    os.replace(tmp, path)
    return alerts


def failed(why):
    path = os.path.join(STATE, "alerts.json")
    try:
        with open(path) as f:
            d = json.load(f)
    except (OSError, ValueError):
        d = {"alerts": []}
    d.update({"time": int(time.time()), "ok": False, "error": str(why)[:300]})
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f)
    os.replace(tmp, path)


def loop():
    while True:
        try:
            save(check())
        except Exception as e:  # (the checks go on next time; the panel sees ok false)
            failed(e)
        time.sleep(EVERY)


class Answer(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(10)
        try:
            conn = self.server.tls.wrap_socket(self.request, server_side=True)
        except (OSError, ssl.SSLError):
            return  # (no certificate, or not the panel's)
        try:
            with open(os.path.join(STATE, "alerts.json"), "rb") as f:
                data = f.read(1 << 20)
        except OSError:
            data = b'{"ok": false, "error": "no check yet", "alerts": []}'
        try:
            conn.sendall(data)
            conn.unwrap()
        except (OSError, ssl.SSLError):
            pass
        finally:
            conn.close()


class Server(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 16


class Server6(Server):
    address_family = socket.AF_INET6

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


def serve():
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_2
    tls.load_cert_chain(os.path.join(CONF, "node.crt"), os.path.join(CONF, "node.key"))
    tls.verify_mode = ssl.CERT_REQUIRED
    tls.load_verify_locations(os.path.join(CONF, "panel.crt"))  # the panel's own certificate, and only it
    threading.Thread(target=loop, daemon=True).start()
    try:
        srv = Server6(("::", PORT), Answer)  # IPv6 and IPv4
    except OSError:
        srv = Server(("0.0.0.0", PORT), Answer)  # (a system without IPv6)
    srv.tls = tls
    srv.serve_forever()


if __name__ == "__main__":
    what = sys.argv[1] if len(sys.argv) > 1 else ""
    if what == "serve":
        serve()
    elif what == "settings":
        settings_show()
    elif what == "set" and len(sys.argv) >= 3:
        settings_set(sys.argv[2], sys.argv[3:])
    elif what == "check":
        for a in save(check()):
            print("%-8s %s: %s" % (a["level"], a["title"], a["text"]))
        print("(no alerts)" if not json.load(open(os.path.join(STATE, "alerts.json")))["alerts"] else "")
    else:
        print(__doc__)
        sys.exit(2)
