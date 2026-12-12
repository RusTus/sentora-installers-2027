#!/usr/bin/python3 -I
"""Sentora Elk node: Microsoft 365 / Entra, Veeam's and Aruba's APIs for Kibana (the service sentora-elk-reader, its own user).

Reads Microsoft Graph with an app the administrator registered in Entra (application permissions, read only:
AuditLog.Read.All, Reports.Read.All, ServiceHealth.Read.All; admin consent), and writes to the data stream
logs-m365-default (Elasticsearch user sentora_reader: may only add to logs-m365-*):
  - sign-ins (every 5 minutes): who, from where (Entra's own place for the address), which app, success or why not,
    MFA (needs Entra ID P1 or P2: without it Graph refuses, and the rest still works);
  - Teams and mail activity (every 6 hours, Microsoft's daily reports): per day, and per person for the last 7 days;
  - Microsoft 365 service health (every 5 minutes): the problems Microsoft has open now.
Each document has a fixed id, so nothing is counted twice when a run repeats.

    sentora-elk-reader.py serve     the service
    sentora-elk-reader.py check     one run now, and what each part said

Settings: /etc/sentora-elk-reader/m365.json {"tenant", "app", "secret"} (root and this user only), es.pw, http_ca.crt.
Written by RusTus, 2026-11-20. GPL-3.0.
"""
import base64
import csv
import datetime
import hashlib
import http.client
import io
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

CONF = "/etc/sentora-elk-reader"
STATE = "/var/lib/sentora-elk-reader"
ES = "https://127.0.0.1:9200"
INDEX = "logs-m365-default"
# (the whole-way test points these at its stand-in for Microsoft; a service started by systemd never has them)
LOGIN = os.environ.get("SENTORA_TEST_LOGIN", "https://login.microsoftonline.com")
GRAPH = os.environ.get("SENTORA_TEST_GRAPH", "https://graph.microsoft.com")
GRAPH_CA = os.environ.get("SENTORA_TEST_CA")


def now():
    return datetime.datetime.now(datetime.timezone.utc)


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save_state(st):
    os.makedirs(STATE, exist_ok=True)
    tmp = os.path.join(STATE, "state.json.tmp")
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, os.path.join(STATE, "state.json"))


class Graph:
    def __init__(self, cfg):
        self.cfg = cfg
        self.token = None
        self.until = 0
        self.ctx = ssl.create_default_context(cafile=GRAPH_CA) if GRAPH_CA else ssl.create_default_context()

    def _token(self):
        if self.token and time.time() < self.until - 120:
            return self.token
        body = urllib.parse.urlencode({"client_id": self.cfg["app"], "client_secret": self.cfg["secret"], "grant_type": "client_credentials",
                                       "scope": GRAPH + "/.default"}).encode()
        req = urllib.request.Request(LOGIN + "/" + urllib.parse.quote(self.cfg["tenant"]) + "/oauth2/v2.0/token", data=body, method="POST")
        with urllib.request.urlopen(req, context=self.ctx, timeout=30) as r:
            d = json.load(r)
        self.token, self.until = d["access_token"], time.time() + int(d.get("expires_in", 3600))
        return self.token

    def get(self, url, raw=False):
        """GET a Graph address (or a nextLink); a report's 302 is followed without the token."""
        for attempt in range(4):
            req = urllib.request.Request(url if url.startswith("https://") else GRAPH + url, headers={"Authorization": "Bearer " + self._token()})
            opener = urllib.request.build_opener(NoRedirect, urllib.request.HTTPSHandler(context=self.ctx))
            try:
                with opener.open(req, timeout=60) as r:
                    data = r.read(50 << 20)
                return data if raw else json.loads(data)
            except urllib.error.HTTPError as e:
                if e.code in (301, 302, 303, 307) and e.headers.get("Location", "").startswith("https://"):
                    with urllib.request.urlopen(urllib.request.Request(e.headers["Location"]), context=self.ctx, timeout=60) as r:
                        return r.read(50 << 20)
                if e.code == 429 or e.code >= 500:
                    time.sleep(min(60, int(e.headers.get("Retry-After", "10") or 10)))
                    continue
                raise
        raise RuntimeError("Microsoft Graph kept answering busy")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def bulk(docs, index=INDEX):
    """Add documents (id, body) to a data stream; ones already there are left alone."""
    if not docs:
        return 0
    with open(os.path.join(CONF, "es.pw")) as f:
        pw = f.read().strip()
    lines = []
    for i, d in docs:
        lines.append(json.dumps({"create": {"_index": index, "_id": i}}))
        lines.append(json.dumps(d))
    req = urllib.request.Request(ES + "/_bulk", data=("\n".join(lines) + "\n").encode(), method="POST",
                                 headers={"Content-Type": "application/x-ndjson",
                                          "Authorization": "Basic " + base64.b64encode(("sentora_reader:" + pw).encode()).decode()})
    ctx = ssl.create_default_context(cafile=os.path.join(CONF, "http_ca.crt"))
    with urllib.request.urlopen(req, context=ctx, timeout=60) as r:
        res = json.load(r)
    return sum(1 for it in res.get("items", []) if it.get("create", {}).get("status") == 201)


def base(kind):
    return {"event": {"module": "m365", "dataset": "m365." + kind, "kind": "event"}, "m365": {"kind": kind}}


def signins(g, st):
    since = st.get("signins_since") or iso(now() - datetime.timedelta(days=7))
    url = "/v1.0/auditLogs/signIns?$top=500&$filter=" + urllib.parse.quote("createdDateTime ge " + since)
    docs, newest, pages = [], since, 0
    while url and pages < 20:
        d = g.get(url)
        pages += 1
        for s in d.get("value", []):
            t = s.get("createdDateTime") or ""
            if not t:
                continue
            newest = max(newest, t)
            st_ = s.get("status") or {}
            loc = s.get("location") or {}
            geo = loc.get("geoCoordinates") or {}
            dev = s.get("deviceDetail") or {}
            ok = (st_.get("errorCode") or 0) == 0
            doc = base("signin")
            doc.update({"@timestamp": t, "user": {"name": (s.get("userPrincipalName") or "")[:255], "full_name": (s.get("userDisplayName") or "")[:255]},
                        "event": dict(doc["event"], action="sign-in", outcome="success" if ok else "failure", category=["authentication"])})
            if s.get("ipAddress"):
                doc["source"] = {"ip": s["ipAddress"]}
                g_ = {k: v for k, v in (("city_name", loc.get("city")), ("region_name", loc.get("state")), ("country_iso_code", loc.get("countryOrRegion"))) if v}
                if geo.get("latitude") is not None and geo.get("longitude") is not None:
                    g_["location"] = {"lat": geo["latitude"], "lon": geo["longitude"]}
                if g_:
                    doc["source"]["geo"] = g_
            if not ok:
                doc["error"] = {"code": str(st_.get("errorCode")), "message": (st_.get("failureReason") or "")[:500]}
            extra = (st_.get("additionalDetails") or "")
            doc["m365"].update({"app": s.get("appDisplayName"), "client_app": s.get("clientAppUsed"), "conditional_access": s.get("conditionalAccessStatus"),
                                "interactive": bool(s.get("isInteractive")), "risk": s.get("riskLevelDuringSignIn"),
                                "mfa": "MFA" in extra or "multi" in extra.lower(), "details": extra[:300]})
            if not ok:
                doc["m365"]["reason"] = (st_.get("failureReason") or str(st_.get("errorCode")))[:300]
            if dev.get("operatingSystem") or dev.get("browser"):
                doc["user_agent"] = {"os": {"name": dev.get("operatingSystem")}, "name": dev.get("browser")}
            docs.append((s.get("id") or hashlib.sha1(json.dumps(s, sort_keys=True).encode()).hexdigest(), doc))
        url = d.get("@odata.nextLink")
    added = bulk(docs)
    st["signins_since"] = newest
    return "%d sign-in(s) read, %d new" % (len(docs), added)


def report(g, name):
    """One of Microsoft's usage reports as rows (CSV)."""
    data = g.get("/v1.0/reports/" + name, raw=True)
    text = data.decode("utf-8-sig", "replace")
    return list(csv.DictReader(io.StringIO(text)))


def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def reports(g, st):
    if time.time() - st.get("reports_at", 0) < 6 * 3600:
        return "reports: read less than 6 hours ago"
    docs = []
    for r in report(g, "getTeamsUserActivityCounts(period='D7')"):
        day = r.get("Report Date")
        if not day:
            continue
        doc = base("teams-day")
        doc.update({"@timestamp": day + "T12:00:00Z", "m365": {"kind": "teams-day", "teams": {
            "team_chat": num(r.get("Team Chat Messages")), "private_chat": num(r.get("Private Chat Messages")),
            "calls": num(r.get("Calls")), "meetings": num(r.get("Meetings")), "posts": num(r.get("Post Messages"))}}})
        docs.append(("teams-day-" + day, doc))
    for r in report(g, "getEmailActivityCounts(period='D7')"):
        day = r.get("Report Date")
        if not day:
            continue
        doc = base("mail-day")
        doc.update({"@timestamp": day + "T12:00:00Z", "m365": {"kind": "mail-day", "mail": {
            "sent": num(r.get("Send")), "received": num(r.get("Receive")), "read": num(r.get("Read"))}}})
        docs.append(("mail-day-" + day, doc))
    for r in report(g, "getTeamsUserActivityUserDetail(period='D7')"):
        day, who = r.get("Report Refresh Date"), r.get("User Principal Name")
        if not day or not who:
            continue
        doc = base("teams-user")
        doc.update({"@timestamp": day + "T12:00:00Z", "user": {"name": who[:255]}, "m365": {"kind": "teams-user", "teams": {
            "team_chat": num(r.get("Team Chat Message Count")), "private_chat": num(r.get("Private Chat Message Count")),
            "calls": num(r.get("Call Count")), "meetings": num(r.get("Meeting Count")), "last_active": r.get("Last Activity Date") or None}}})
        docs.append(("teams-user-" + day + "-" + hashlib.sha1(who.encode()).hexdigest()[:16], doc))
    for r in report(g, "getEmailActivityUserDetail(period='D7')"):
        day, who = r.get("Report Refresh Date"), r.get("User Principal Name")
        if not day or not who:
            continue
        doc = base("mail-user")
        doc.update({"@timestamp": day + "T12:00:00Z", "user": {"name": who[:255]}, "m365": {"kind": "mail-user", "mail": {
            "sent": num(r.get("Send Count")), "received": num(r.get("Receive Count")), "read": num(r.get("Read Count")),
            "last_active": r.get("Last Activity Date") or None}}})
        docs.append(("mail-user-" + day + "-" + hashlib.sha1(who.encode()).hexdigest()[:16], doc))
    added = bulk(docs)
    st["reports_at"] = time.time()
    return "reports: %d row(s), %d new" % (len(docs), added)


def health(g, st):
    d = g.get("/v1.0/admin/serviceAnnouncement/issues?$filter=" + urllib.parse.quote("isResolved eq false"))
    docs, hour = [], now().strftime("%Y%m%d%H")
    for i in d.get("value", []):
        doc = base("service-issue")
        doc.update({"@timestamp": iso(now()), "m365": {"kind": "service-issue", "issue": {
            "id": i.get("id"), "title": (i.get("title") or "")[:300], "service": i.get("service"), "classification": i.get("classification"),
            "status": i.get("status"), "since": i.get("startDateTime"), "impact": (i.get("impactDescription") or "")[:500]}}})
        docs.append(("issue-" + str(i.get("id")) + "-" + hour, doc))
    issues = len(docs)
    # each service's state now (1 working, 0.5 a problem being looked at or fixed, 0 down), for the wall's tiles
    o = g.get("/v1.0/admin/serviceAnnouncement/healthOverviews")
    stamp = now().strftime("%Y%m%d%H%M")[:-1]  # (one reading per service every 10 minutes)
    for s in o.get("value", []):
        name, status = str(s.get("service") or "")[:128], str(s.get("status") or "")
        if not name:
            continue
        h = 0.0 if status in SERVICE_DOWN else 1.0 if status in SERVICE_OK else 0.5
        doc = base("service-health")
        doc.update({"@timestamp": iso(now()), "m365": {"kind": "service-health", "service": name, "status": status[:64], "health": h,
                                                        "state": SERVICE_WORDS.get(status, "working" if h == 1.0 else "a problem")}})
        docs.append(("svc-" + hashlib.sha1(name.encode()).hexdigest()[:16] + "-" + stamp, doc))
    added = bulk(docs)
    return "service health: %d open, %d service(s), %d new" % (issues, len(docs) - issues, added)


SERVICE_OK = {"serviceOperational", "serviceRestored", "falsePositive", "postIncidentReviewPublished", "investigationSuspended", "resolved"}
SERVICE_DOWN = {"serviceInterruption"}
SERVICE_WORDS = {"serviceOperational": "working", "serviceRestored": "restored", "serviceDegradation": "slow or partly down", "serviceInterruption": "down",
                 "investigating": "Microsoft is looking", "restoringService": "being fixed", "verifyingService": "fix being checked",
                 "extendedRecovery": "recovering", "falsePositive": "working", "postIncidentReviewPublished": "working", "investigationSuspended": "working"}


# ---- Veeam Backup & Replication's REST API (port 9419, its own certificate, pinned by its SHA-256 when switched on)
HEALTH = {"Success": 1.0, "Warning": 0.5, "Failed": 0.0}


class PinnedHTTPS(http.client.HTTPSConnection):
    """HTTPS to a server whose certificate is known by its fingerprint (Veeam's is its own, not from an authority)."""
    def __init__(self, host, port, pin, who="Veeam", cmd="veeam-api"):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE  # (checked below, by fingerprint, before anything is sent)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        super().__init__(host, port, context=ctx, timeout=60)
        self.pin = pin.lower().replace(":", "")
        self.who, self.cmd = who, cmd

    def connect(self):
        super().connect()
        got = hashlib.sha256(self.sock.getpeercert(binary_form=True)).hexdigest()
        if got != self.pin:
            self.sock.close()
            raise ssl.SSLError("%s's certificate changed (now %s): run sentora-elk-node %s again to check and accept it" % (self.who, got, self.cmd))


def veeam_call(cfg, method, path, body=None, token=None):
    c = PinnedHTTPS(cfg["host"], int(cfg.get("port", 9419)), cfg["sha256"])
    h = {"x-api-version": "1.1-rev0", "Accept": "application/json"}
    if token:
        h["Authorization"] = "Bearer " + token
    if body is not None:
        h["Content-Type"] = "application/x-www-form-urlencoded"
    c.request(method, path, body=body, headers=h)
    r = c.getresponse()
    data = r.read(20 << 20)
    c.close()
    if r.status >= 400:
        raise urllib.error.HTTPError(path, r.status, r.reason, r.headers, None)
    return json.loads(data or b"{}")


def veeam(st):
    cfg = load(os.path.join(CONF, "veeam.json"), {})
    if not all(cfg.get(k) for k in ("host", "user", "password", "sha256")):
        return None
    tok = veeam_call(cfg, "POST", "/api/oauth2/token", urllib.parse.urlencode(
        {"grant_type": "password", "username": cfg["user"], "password": cfg["password"]}))["access_token"]
    hour = now().strftime("%Y%m%d%H")
    stamp = iso(now())
    docs, newest = [], {}
    # every machine's newest restore point (newest first, up to 5000)
    for skip in range(0, 5000, 1000):
        d = veeam_call(cfg, "GET", "/api/v1/objectRestorePoints?limit=1000&skip=%d&orderColumn=CreationTime&orderAsc=false" % skip, token=tok)
        rows = d.get("data") or []
        for x in rows:
            n, t = str(x.get("name") or "")[:255], str(x.get("creationTime") or "")
            if n and t and n not in newest:
                newest[n] = (t, str(x.get("platformName") or "")[:64])
        if len(rows) < 1000:
            break
    for n, (t, plat) in newest.items():
        try:
            age = (now() - datetime.datetime.fromisoformat(t.replace("Z", "+00:00"))).total_seconds() / 3600
        except ValueError:
            continue
        docs.append(("cover-%s-%s" % (hour, hashlib.sha1(n.encode()).hexdigest()[:16]), {
            "@timestamp": stamp, "event": {"module": "veeam", "dataset": "veeam.coverage", "action": "coverage"}, "host": {"name": n},
            "veeam_job": {"last_backup": t, "hours_since": round(age, 1), "platform": plat}, "message": "coverage"}))
    # each job's state: its last result, when it last ran and runs next
    d = veeam_call(cfg, "GET", "/api/v1/jobs/states?limit=1000", token=tok)
    for j in d.get("data") or []:
        name = str(j.get("name") or "")[:255]
        if not name:
            continue
        res = str(j.get("lastResult") or "")[:32].capitalize() or None
        docs.append(("job-%s-%s" % (hour, hashlib.sha1(name.encode()).hexdigest()[:16]), {
            "@timestamp": stamp, "event": {"module": "veeam", "dataset": "veeam.jobs", "action": "job-state"},
            "veeam_job": {"name": name, "result": res, "health": HEALTH.get(res), "status": str(j.get("status") or "")[:32],
                          "last_run": j.get("lastRun"), "next_run": j.get("nextRun"), "type": str(j.get("type") or "")[:32]}, "message": "job-state"}))
    njobs = len(docs) - len(newest)
    # each repository: how full it is
    nrepo = 0
    try:
        d = veeam_call(cfg, "GET", "/api/v1/backupInfrastructure/repositories/states?limit=500", token=tok)
    except urllib.error.HTTPError:
        d = {}
    for x in d.get("data") or []:
        name = str(x.get("name") or "")[:255]
        cap, free = x.get("capacityGB"), x.get("freeGB")
        if not name or not isinstance(cap, (int, float)) or not isinstance(free, (int, float)) or cap <= 0:
            continue
        nrepo += 1
        docs.append(("repo-%s-%s" % (hour, hashlib.sha1(name.encode()).hexdigest()[:16]), {
            "@timestamp": stamp, "event": {"module": "veeam", "dataset": "veeam.repositories", "action": "repo-state"},
            "veeam_repo": {"name": name, "capacity_gb": float(cap), "free_gb": float(free), "used_gb": float(cap - free),
                           "used_pct": round(100.0 * (cap - free) / cap, 1), "type": str(x.get("type") or "")[:32], "host": str(x.get("hostName") or "")[:255]},
            "message": "repo-state"}))
    added = bulk(docs, "logs-veeam-default")
    return "%d machine(s) with backups, %d job(s), %d repositor%s, %d new" % (len(newest), njobs, nrepo, "y" if nrepo == 1 else "ies", added)


# ---- An Aruba Mobility Controller's REST API (ArubaOS 8, port 4343, its own certificate pinned when switched on; a
# read-only management user). Every run (5 minutes): each access point (up or down), each radio (channel, how busy,
# noise, interference, clients), each wireless client (who, where, its signal, retries, roams) and the controller's CPU.
# The tables come as JSON with the CLI's own column headings, which differ a little between ArubaOS releases: columns
# are found by name, loosely, and "check" lists what each command gave.
def aruba_call(cfg, path, sid=None, body=None):
    c = PinnedHTTPS(cfg["host"], int(cfg.get("port", 4343)), cfg["sha256"], "The Aruba controller", "aruba-api")
    h = {"Accept": "application/json"}
    if sid:
        h["Cookie"] = "SESSION=" + sid
    if body is not None:
        h["Content-Type"] = "application/x-www-form-urlencoded"
    c.request("POST" if body is not None else "GET", path, body=body, headers=h)
    r = c.getresponse()
    data = r.read(20 << 20)
    c.close()
    if r.status >= 400:
        raise urllib.error.HTTPError(path.split("?")[0], r.status, r.reason, r.headers, None)
    return json.loads(data or b"{}")


def aruba_show(cfg, sid, command):
    """A show command's tables (every list of rows in the answer), and its text lines."""
    d = aruba_call(cfg, "/v1/configuration/showcommand?" + urllib.parse.urlencode({"command": command, "UIDARUBA": sid}), sid)
    rows, text = [], []
    for k, v in (d.items() if isinstance(d, dict) else []):
        if k == "_data" and isinstance(v, list):
            text += [str(x) for x in v]
        elif k != "_meta" and isinstance(v, list):
            rows += [x for x in v if isinstance(x, dict)]
    return rows, text


def col(row, *names):
    """A column by any of its names (case, spaces and punctuation ignored)."""
    norm = lambda x: "".join(ch for ch in str(x).lower() if ch.isalnum())
    want = [norm(n) for n in names]
    for k, v in row.items():
        if norm(k) in want and v not in (None, "", "N/A"):
            return str(v).strip()
    return None


def ival(v):
    try:
        return int(float(str(v).strip().split()[0].rstrip("%")))
    except (ValueError, IndexError, AttributeError):
        return None


def band_of(text, ch=None):
    t = str(text or "").lower()
    if "6ghz" in t.replace(" ", "") or t.startswith("6"):
        return "6 GHz"
    if "5ghz" in t.replace(" ", "") or t[:1] == "a" or t.startswith("5"):
        return "5 GHz"
    if "2.4" in t or t[:1] in ("g", "b"):
        return "2.4 GHz"
    if ch:
        return "2.4 GHz" if ch <= 14 else "5 GHz"
    return None


def aruba_controllers():
    """The controllers to read (aruba.json: {"controllers": [...]}; a single controller's object, as the first version
    wrote it, is one controller), each with host, port, user, password and its certificate's SHA-256."""
    c = load(os.path.join(CONF, "aruba.json"), {})
    lst = c.get("controllers") if isinstance(c, dict) and isinstance(c.get("controllers"), list) else [c]
    return [x for x in lst if isinstance(x, dict) and all(x.get(k) for k in ("host", "user", "password", "sha256"))]


def aruba(st, cfg, say=None):
    """One controller: its access points, radios, clients and itself, as documents for this 5-minute slot."""
    hk = hashlib.sha1(cfg["host"].encode()).hexdigest()[:8]
    login = aruba_call(cfg, "/v1/api/login", body=urllib.parse.urlencode({"username": cfg["user"], "password": cfg["password"]}))
    sid = str((login.get("_global_result") or {}).get("UIDARUBA") or "")
    if not sid:
        raise urllib.error.HTTPError("/v1/api/login", 401, "no session", None, None)
    slot = int(time.time() // 300)
    stamp = iso(now())
    seen = {}
    base = lambda action: {"@timestamp": stamp, "event": {"module": "aruba", "dataset": "aruba.api", "action": action},
                           "observer": {"ip": cfg["host"], "vendor": "Aruba", "type": "wireless"}, "aruba": {"device": "controller"}, "message": action}
    docs = []
    try:
        # access points: up or down
        aps, _ = aruba_show(cfg, sid, "show ap database long")
        if not aps:
            aps, _ = aruba_show(cfg, sid, "show ap database")
        seen["ap database"] = sorted(aps[0].keys()) if aps else []
        up = {}
        for r in aps:
            name = col(r, "Name", "AP Name")
            if not name:
                continue
            status = col(r, "Status") or ""
            up[name] = status.lower().startswith("up")
            d = base("ap-state")
            d["aruba"].update({"ap": name[:64], "ap_up": 1 if up[name] else 0, "status": status.split()[0][:16] if status else "?",
                               "ap_group": (col(r, "Group") or "")[:64], "ap_model": (col(r, "AP Type", "Type") or "")[:32]})
            ip = col(r, "IP Address", "IP")
            if ip and ip != "0.0.0.0":
                d["aruba"]["ap_ip"] = ip
            m = re.search(r"(\d+)d:(\d+)h", status)
            if m:
                d["aruba"]["uptime_days"] = round(int(m.group(1)) + int(m.group(2)) / 24.0, 1)
            docs.append(("ap-%d-%s-%s" % (slot, hk, hashlib.sha1(name.encode()).hexdigest()[:16]), d))
        # radios: channel, how busy, noise, interference
        radios, _ = aruba_show(cfg, sid, "show ap radio-summary")
        seen["radio-summary"] = sorted(radios[0].keys()) if radios else []
        nrad = 0
        for r in radios:
            name = col(r, "Name", "AP Name")
            if not name:
                continue
            chs = col(r, "Channel", "Chan", "Ch", "Current Channel") or ""
            ch = ival("".join(c for c in chs if c.isdigit() or c == " ").strip() or None)
            # (ArubaOS 8.12 has no Channel column: the channel is the end of Mode, as AP:HE:149E or AP:VHT:36+, with E, +
            # or - for the width; the first number is the primary channel)
            if not ch:
                m = re.search(r":(\d{1,3})[A-Za-z+-]*\s*$", col(r, "Mode") or "")
                ch = int(m.group(1)) if m else None
            band = band_of(col(r, "Band", "Radio Band", "Radio"), ch)
            d = base("radio")
            d["aruba"].update({"ap": name[:64], "mode": (col(r, "Mode") or "")[:16]})
            if band:
                d["aruba"]["band"] = band
            if ch:
                d["aruba"]["channel"] = ch
            nfui = col(r, "NF/U/I", "NF/CU/I")
            if nfui and nfui.count("/") >= 2:
                nf, u, it = (nfui.split("/") + ["", "", ""])[:3]
                if ival(nf) is not None:
                    d["aruba"]["noise_floor"] = -abs(ival(nf))
                if ival(u) is not None:
                    d["aruba"]["util_pct"] = float(ival(u))
                if ival(it) is not None:
                    d["aruba"]["interference_pct"] = float(ival(it))
            for f, names in (("noise_floor", ("Noise Floor", "NF", "Noise")), ("util_pct", ("Ch Util", "CU", "Utilization", "Channel Utilization", "Util")),
                             ("interference_pct", ("Interference", "Intf"))):
                v = ival(col(r, *names))
                if v is not None and f not in d["aruba"]:
                    d["aruba"][f] = -abs(v) if f == "noise_floor" else float(v)
            e = col(r, "EIRP/MaxEIRP", "EIRP")
            if e:
                try:
                    d["aruba"]["eirp"] = float(e.split("/")[0])
                except ValueError:
                    pass
            nrad += 1
            docs.append(("radio-%d-%s-%s" % (slot, hk, hashlib.sha1((name + "|" + str(band) + "|" + str(ch)).encode()).hexdigest()[:16]), d))
        # clients: the user table (who, where), the association table (which radio, how often it joined),
        # each AP's client table (signal, retries)
        clients = {}
        users, _ = aruba_show(cfg, sid, "show user-table")
        seen["user-table"] = sorted(users[0].keys()) if users else []
        for r in users:
            mac = (col(r, "MAC") or "").lower()
            if len(mac) != 17:
                continue
            ebp = (col(r, "Essid/Bssid/Phy") or "").split("/")
            c = clients.setdefault(mac, {})
            c.update({k: v for k, v in {"name": col(r, "Name", "User Name"), "ip": col(r, "IP"), "role": col(r, "Role"), "ap": col(r, "AP name", "AP"),
                                         "ssid": ebp[0] if ebp and ebp[0] else None, "bssid": ebp[1] if len(ebp) > 1 else None, "phy": ebp[2] if len(ebp) > 2 else None,
                                         "type": col(r, "Type", "Device Type"), "host": col(r, "Host Name"), "roaming": col(r, "Roaming"),
                                         "auth": col(r, "Auth")}.items() if v})
        assoc, _ = aruba_show(cfg, sid, "show ap association")
        seen["association"] = sorted(assoc[0].keys()) if assoc else []
        for r in assoc:
            mac = (col(r, "mac", "Client MAC") or "").lower()
            if len(mac) != 17:
                continue
            c = clients.setdefault(mac, {})
            for k, names in (("ap", ("Name", "AP name")), ("ssid", ("essid",)), ("phy", ("phy",)), ("bssid", ("bssid",)), ("assoc_count", ("num assoc",))):
                v = col(r, *names)
                if v and not c.get(k):
                    c[k] = v
        per_ap = sorted({c["ap"] for c in clients.values() if c.get("ap")})[:100]
        seen["client-table"] = []
        for ap in per_ap:
            try:
                rows, _ = aruba_show(cfg, sid, "show ap debug client-table ap-name " + ap)
            except (urllib.error.HTTPError, OSError, ValueError):
                continue
            if rows and not seen["client-table"]:
                seen["client-table"] = sorted(rows[0].keys())
            for r in rows:
                mac = (col(r, "MAC") or "").lower()
                if len(mac) != 17 or mac not in clients:
                    continue
                c = clients[mac]
                for k, names in (("snr", ("Last_Rx_SNR", "Rx_SNR", "SNR", "Last_ACK_SNR")), ("tx_pkts", ("Tx_Pkts",)), ("rx_pkts", ("Rx_Pkts",)),
                                 ("tx_retries", ("Tx_Retries",)), ("tx_rate", ("Tx_Rate",)), ("rx_rate", ("Rx_Rate",)), ("health", ("Client Health (C/R)", "Client_Health", "Health"))):
                    v = col(r, *names)
                    if v is not None:
                        c[k] = v
        prev = st.setdefault("aruba_pk_by", {}).get(cfg["host"], {})
        nxt, weak = {}, 0
        for mac, c in clients.items():
            d = base("client")
            d["client"] = {"mac": mac}
            if c.get("ip") and c["ip"] != "0.0.0.0":
                d["client"]["ip"] = c["ip"]
            if c.get("name") and c["name"].lower() not in ("n/a", c.get("ip", "").lower()):
                d["user"] = {"name": c["name"][:128]}
            if c.get("host"):
                d["host"] = {"name": c["host"][:128]}
            a = d["aruba"]
            for k, to in (("ap", "ap"), ("ssid", "ssid"), ("role", "role"), ("phy", "phy"), ("type", "device_type"), ("bssid", "bssid")):
                if c.get(k):
                    a[to] = c[k][:64]
            b = band_of(c.get("phy"))
            if b:
                a["band"] = b
            a["roamed"] = "roam" in str(c.get("roaming") or "").lower()
            for k in ("snr", "tx_rate", "rx_rate", "assoc_count"):
                if ival(c.get(k)) is not None:
                    a[k] = ival(c[k])
            h = ival(str(c.get("health") or "").split("/")[0])
            if h is not None:
                a["health"] = float(h)
            tx, rx, rt = ival(c.get("tx_pkts")), ival(c.get("rx_pkts")), ival(c.get("tx_retries"))
            if tx:
                a["tx_retry_pct"] = round(100.0 * (rt or 0) / max(tx, 1), 1)
            if tx is not None and rx is not None:
                nxt[mac] = [tx, rx]
                if mac in prev and tx + rx >= sum(prev[mac]):
                    a["packets"] = tx + rx - sum(prev[mac])
            if a.get("snr") is not None and a["snr"] < 20:
                weak += 1
            a["problem"] = bool((a.get("snr") is not None and a["snr"] < 15) or a.get("tx_retry_pct", 0) > 25)
            docs.append(("client-%d-%s" % (slot, mac.replace(":", "")), d))
        st["aruba_pk_by"][cfg["host"]] = nxt
        # (each radio's clients: those on that AP in that band)
        per = {}
        for i, d in docs:
            if i.startswith("client-"):
                k = (d["aruba"].get("ap"), d["aruba"].get("band"))
                per[k] = per.get(k, 0) + 1
        for i, d in docs:
            if i.startswith("radio-"):
                d["aruba"]["clients"] = per.get((d["aruba"].get("ap"), d["aruba"].get("band")), 0)
        # the controller itself
        _, text = aruba_show(cfg, sid, "show cpuload")
        m = re.search(r"idle\s+([\d.]+)%", " ".join(text))
        if m:
            d = base("controller")
            d["aruba"]["cpu_pct"] = round(100 - float(m.group(1)), 1)
            d["observer"]["name"] = cfg["host"]
            docs.append(("ctl-%d-%s" % (slot, hk), d))
    finally:
        try:
            aruba_call(cfg, "/v1/api/logout?" + urllib.parse.urlencode({"UIDARUBA": sid}), sid)
        except Exception:
            pass
    added = bulk(docs, "logs-aruba-default")
    if say:
        for k, v in seen.items():
            say("aruba %s (columns of %s: %s)" % (cfg["host"], k, ", ".join(v)[:400] or "none"))
    nup = sum(1 for v in up.values() if v)
    return "%d AP(s) (%d up), %d radio(s), %d client(s) (%d with a weak signal), %d new" % (len(up), nup, nrad, len(clients), weak, added)


# ---- Switch MAC tables (sentora-elk-node mac-tables): SNMPv3 (authentication and encryption), read only ----
# snmp.json: {"user", "auth": SHA|SHA-256|..., "priv": AES|AES-256|..., "authpass", "privpass", "context", "switches": [...]}.
# Each switch every 15 minutes: which MAC address is on which port and VLAN (Q-BRIDGE-MIB, else BRIDGE-MIB without VLANs),
# the ports' names and descriptions, and the ARP table (the address of each MAC, from the switches that route). A
# document is written when a MAC is first on a port, moves, or every 6 hours while it stays (logs-mactable-default).
# The passphrases go to net-snmp in a file of this user's alone, made for the run and deleted after it.
SNMP_OIDS = {"sysname": "1.3.6.1.2.1.1.5.0", "baseport": "1.3.6.1.2.1.17.1.4.1.2", "ifname": "1.3.6.1.2.1.31.1.1.1.1",
             "ifalias": "1.3.6.1.2.1.31.1.1.1.18", "qfdb": "1.3.6.1.2.1.17.7.1.2.2.1.2", "fdb": "1.3.6.1.2.1.17.4.3.1.2",
             "vlanfdb": "1.3.6.1.2.1.17.7.1.4.2.1.3", "arp": "1.3.6.1.2.1.4.22.1.2"}
MAC_EVERY = 900
MAC_KEEP = 6 * 3600
MAC_UPLINK = 8   # a port with more MAC addresses than this is a link to other switches (or a hub), not one device's


def snmp_conf(cfg):
    """The settings net-snmp reads (SNMPCONFPATH): this user's alone."""
    d = os.path.join(STATE, "snmp")
    os.makedirs(d, mode=0o700, exist_ok=True)
    os.chmod(d, 0o700)
    path = os.path.join(d, "snmp.conf")
    fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write("defVersion 3\ndefSecurityName %s\ndefSecurityLevel authPriv\ndefAuthType %s\ndefPrivType %s\n"
                "defAuthPassphrase %s\ndefPrivPassphrase %s\n%s" % (cfg["user"], cfg.get("auth") or "SHA", cfg.get("priv") or "AES",
                                                                cfg["authpass"], cfg["privpass"],
                                                                ("defContext %s\n" % cfg["context"]) if cfg.get("context") else ""))
    os.replace(path + ".tmp", path)
    return d


def snmp_walk(d, host, oid, get=False, port=161):
    """{oid suffix: value} (values as bytes for strings, int for numbers)."""
    import subprocess
    env = {"SNMPCONFPATH": d, "SNMP_PERSISTENT_DIR": d, "HOME": d, "PATH": "/usr/bin:/bin", "MIBS": "", "MIBDIRS": "/nonexistent"}
    cmd = ["snmpget" if get else "snmpbulkwalk", "-m", "", "-On", "-Ox", "-Oq", "-t", "3", "-r", "1"]
    if not get:
        cmd += ["-Cr25"]
    r = subprocess.run(cmd + [("udp:%s:%d" % (host, port)) if ":" not in host else ("udp6:[%s]:%d" % (host, port)), oid], env=env,
                       capture_output=True, timeout=180, text=True)
    if r.returncode != 0 and not r.stdout:
        raise RuntimeError((r.stderr or "no answer").strip().splitlines()[-1][:200])
    out = {}
    pre = "." + oid + "."
    for line in r.stdout.splitlines():
        k, _, v = line.partition(" ")
        if get and k == "." + oid:
            sfx = ""
        elif k.startswith(pre):
            sfx = k[len(pre):]
        else:
            continue
        v = v.strip()
        if v.startswith('"'):
            v = v.strip('"').strip()
            try:
                out[sfx] = bytes.fromhex(v.replace(" ", "")) if v else b""
            except ValueError:
                out[sfx] = v.encode()
        elif re.fullmatch(r"-?\d+", v):
            out[sfx] = int(v)
        elif re.fullmatch(r"([0-9A-Fa-f]{2} ?)+", v):
            out[sfx] = bytes.fromhex(v.replace(" ", ""))
    return out


def mac_text(b):
    return "-".join("%02X" % x for x in b)


def text(v):
    return v.decode("utf-8", "replace").strip("\x00 ")[:200] if isinstance(v, bytes) else str(v)[:200]


def mactable(say=None, force=False):
    cfg = load(os.path.join(CONF, "snmp.json"), {})
    if not (isinstance(cfg, dict) and cfg.get("switches") and all(cfg.get(k) for k in ("user", "authpass", "privpass"))):
        return None
    # (one read at a time: the service and a check run by hand would otherwise both write what they found)
    import fcntl
    os.makedirs(STATE, exist_ok=True)
    with open(os.path.join(STATE, "mactable.lock"), "w") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        return mactable_read(cfg, say, force)


def mactable_read(cfg, say, force):
    sp = os.path.join(STATE, "mactable.json")
    st = load(sp, {})
    if not force and time.time() - st.get("at", 0) < MAC_EVERY - 30:
        return None
    st["at"] = time.time()
    known = st.setdefault("known", {})       # MAC -> first seen (any switch)
    seen = st.setdefault("seen", {})         # switch -> {MAC|VLAN: [port, written]}
    polled = st.setdefault("polled", [])     # switches read at least once (their first read finds nothing "new")
    d = snmp_conf(cfg)
    t = now()
    stamp = iso(t)
    out, docs, tables, arp = {}, [], {}, {}
    pt = int(cfg.get("port") or 161)
    try:
        for sw in cfg["switches"][:1000]:
            try:
                name = text(snmp_walk(d, sw, SNMP_OIDS["sysname"], get=True, port=pt).get("", b"")) or sw
                base = snmp_walk(d, sw, SNMP_OIDS["baseport"], port=pt)
                ifn = snmp_walk(d, sw, SNMP_OIDS["ifname"], port=pt)
                ifa = snmp_walk(d, sw, SNMP_OIDS["ifalias"], port=pt)
                fdb = snmp_walk(d, sw, SNMP_OIDS["qfdb"], port=pt)
                q = True
                if not fdb:
                    fdb, q = snmp_walk(d, sw, SNMP_OIDS["fdb"], port=pt), False
                vmap = {}
                if q:
                    for k, v in snmp_walk(d, sw, SNMP_OIDS["vlanfdb"], port=pt).items():
                        parts = k.split(".")
                        if len(parts) == 2 and isinstance(v, int):
                            vmap[v] = int(parts[1])
                for k, v in snmp_walk(d, sw, SNMP_OIDS["arp"], port=pt).items():
                    parts = k.split(".")
                    if len(parts) == 5 and isinstance(v, bytes) and len(v) == 6:
                        arp.setdefault(mac_text(v), ".".join(parts[1:]))
                rows = []
                for k, port in fdb.items():
                    parts = k.split(".")
                    if not isinstance(port, int) or port <= 0 or len(parts) != (7 if q else 6):
                        continue
                    m = bytes(int(x) for x in parts[-6:])
                    if m[0] & 1:
                        continue  # (multicast)
                    fid = int(parts[0]) if q else None
                    vlan = vmap.get(fid, fid) if q else None
                    idx = base.get(str(port), port)
                    rows.append((mac_text(m), vlan, port, idx))
                tables[sw] = (name, rows, ifn, ifa)
                out["mac " + sw] = "%d MAC addresses (%s)" % (len(rows), name)
            except Exception as e:
                out["mac " + sw] = "failed: %s" % str(e.args[0] if len(e.args) == 1 else e)[:200]
    finally:
        try:
            os.remove(os.path.join(d, "snmp.conf"))
        except OSError:
            pass
    for sw, (name, rows, ifn, ifa) in tables.items():
        per_port = {}
        for mac, vlan, port, idx in rows:
            per_port[port] = per_port.get(port, 0) + 1
        old = seen.get(sw, {})
        new_seen = {}
        first = sw not in polled
        for mac, vlan, port, idx in rows:
            key = "%s|%s" % (mac, vlan if vlan is not None else "")
            prev = old.get(key)
            uplink = per_port[port] > MAC_UPLINK
            never = mac not in known
            if never:
                known[mac] = stamp
            if prev and prev[0] == port and time.time() - prev[1] < MAC_KEEP:
                new_seen[key] = prev
                continue
            act = "mac-new" if never and not first else ("mac-moved" if prev and prev[0] != port else "mac-seen")
            doc = {"@timestamp": stamp, "event": {"module": "mactable", "dataset": "mactable", "kind": "state", "action": act},
                   "observer": {"ip": sw, "name": name, "type": "switch",
                                "ingress": {"interface": {"id": str(idx), "name": text(ifn.get(str(idx), b"")) or str(port),
                                                          "alias": text(ifa.get(str(idx), b""))}}},
                   "source": {"mac": mac},
                   "mac": {"oui": mac[:8], "port_macs": per_port[port], "uplink": uplink, "new": act == "mac-new"},
                   "message": "%s on %s port %s%s" % (mac, name, text(ifn.get(str(idx), b"")) or port, (" VLAN %s" % vlan) if vlan is not None else "")}
            if vlan is not None:
                doc["observer"]["ingress"]["vlan"] = {"id": str(vlan)}
            if mac in arp:
                doc["source"]["ip"] = arp[mac]
            if act == "mac-moved":
                doc["mac"]["moved_from"] = str(prev[0])
            if not doc["observer"]["ingress"]["interface"]["alias"]:
                del doc["observer"]["ingress"]["interface"]["alias"]
            docs.append((hashlib.sha1(("%s|%s|%s" % (sw, key, stamp)).encode()).hexdigest(), doc))
            new_seen[key] = [port, time.time()]
        seen[sw] = new_seen
        if first:
            polled.append(sw)
    # (at most 200,000 MAC addresses remembered: past that, those first seen longest ago go)
    if len(known) > 200000:
        for k in sorted(known, key=known.get)[:len(known) - 200000]:
            del known[k]
    n = 0
    for i in range(0, len(docs), 2000):
        n += bulk(docs[i:i + 2000], "logs-mactable-default")
    tmp = sp + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, sp)
    out["mac"] = "%d switches read, %d records written, %d MAC addresses known" % (len(tables), n, len(known))
    return out


# ---- 3CX (sentora-elk-node 3cx): what its data connector wrote into the node's PostgreSQL (database threecx) ----
# The reader logs in through PostgreSQL's socket as itself (peer; may read, nothing else). Each table 3CX made is copied
# into logs-3cx-default as it grows: rows from the newest one copied (by the table's time column) on, at most 20,000 a
# table each run; the first run goes back 31 days. 3CX sends its rows in batches, so a row can arrive after newer ones
# were copied: each run looks 2 hours further back, and once a day 8 days (a weekly transfer). A row goes in once (its
# id is a hash of it), so what is read again is not copied again. Its columns go under
# threecx.db.<table>.<column>; threecx.table names the table. Tables of 3CX's own staging (temptable) are left out.
TCX_DB = "threecx"
TCX_ROWS = 20000
TCX_SKIP = re.compile(r"temptable", re.I)


def tcx_sql(q):
    """Lines of psql's answer (unaligned, tuples only); raises on an error."""
    import subprocess
    r = subprocess.run(["psql", "-X", "-A", "-t", "-q", "-F", "\t", "-v", "ON_ERROR_STOP=1", "-d", TCX_DB, "-c", q],
                       capture_output=True, text=True, timeout=300, env={"PATH": "/usr/bin:/bin", "PGCONNECT_TIMEOUT": "10"})
    if r.returncode != 0:
        raise RuntimeError((r.stderr or "psql failed").strip().splitlines()[-1][:200])
    return [x for x in r.stdout.split("\n") if x]


def tcx_ident(x):
    return '"' + x.replace('"', '""') + '"'


def tcx_time_col(cols):
    """The column that says when a row happened: ended, then started, then any other time column."""
    ts = [c for c, t in cols if t.startswith("timestamp") or t == "date"]
    for pat in (r"end", r"start", r"answer", r"time|_at$|date|created"):
        for c in ts:
            if re.search(pat, c, re.I):
                return c
    return ts[0] if ts else None


def tcx_when(v):
    """A PostgreSQL time from row_to_json as UTC (3CX writes UTC; a time without a zone is taken as UTC)."""
    try:
        t = datetime.datetime.fromisoformat(str(v).replace("Z", "+00:00"))
    except ValueError:
        return None
    if t.tzinfo is None:
        t = t.replace(tzinfo=datetime.timezone.utc)
    return t.astimezone(datetime.timezone.utc)


def threecx(st, say=None):
    if not os.path.exists(os.path.join(CONF, "3cx.on")):
        return None
    cols = {}
    for line in tcx_sql("SELECT n.nspname, c.relname, a.attname, format_type(a.atttypid, a.atttypmod) FROM pg_attribute a "
                        "JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace "
                        "WHERE c.relkind IN ('r', 'p', 'v') AND a.attnum > 0 AND NOT a.attisdropped "
                        "AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%' "
                        "ORDER BY 1, 2, a.attnum"):
        parts = line.split("\t")
        if len(parts) == 4:
            cols.setdefault((parts[0], parts[1]), []).append((parts[2], parts[3]))
    marks = st.setdefault("threecx", {})
    sweep = (now() - (tcx_when(st.get("threecx_sweep")) or now() - datetime.timedelta(days=2))) > datetime.timedelta(days=1)
    back = datetime.timedelta(days=8 if sweep else 0, hours=0 if sweep else 2)
    out, total = [], 0
    for (sch, tab), cl in sorted(cols.items())[:200]:
        if TCX_SKIP.search(tab):
            continue
        name = re.sub(r"[^A-Za-z0-9_]", "_", tab if sch == "public" else sch + "_" + tab)[:100]
        tc = tcx_time_col(cl)
        if not tc:
            out.append("%s (no time column, not copied)" % name)
            continue
        key = "%s.%s" % (sch, tab)
        mark = tcx_when(marks.get(key))
        since = iso(mark - back) if mark else iso(now() - datetime.timedelta(days=31))
        q = "SELECT row_to_json(t)::text FROM %s.%s t WHERE %s >= '%s' ORDER BY %s LIMIT %d" % (
            tcx_ident(sch), tcx_ident(tab), tcx_ident(tc), since, tcx_ident(tc), TCX_ROWS)
        docs, last = [], None
        for line in tcx_sql(q):
            if len(line) > 100000:
                continue
            try:
                row = json.loads(line)
            except ValueError:
                continue
            t = tcx_when(row.get(tc))
            if t is None:
                continue
            if last is None or t > last:
                last = t
            docs.append((hashlib.sha1((key + "|" + line).encode()).hexdigest(),
                         {"@timestamp": t.strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
                          "event": {"module": "3cx", "dataset": "3cx." + name[:60], "kind": "event"},
                          "observer": {"vendor": "3CX", "product": "Phone System"},
                          "threecx": {"table": name, "db": {name: row}}}))
        n = 0
        for i in range(0, len(docs), 2000):
            n += bulk(docs[i:i + 2000], "logs-3cx-default")
        # (the mark only moves forward: a look back never sets it back)
        if last is not None and (mark is None or last > mark):
            marks[key] = last.isoformat()
        total += n
        out.append("%s %d new" % (name, n))
    if sweep:
        st["threecx_sweep"] = iso(now())
    return "%d rows copied (%s)" % (total, ", ".join(out)[:600] or "no tables yet: 3CX has not sent anything")


def run(say=None):
    cfg = load(os.path.join(CONF, "m365.json"), {})
    st = load(os.path.join(STATE, "state.json"), {})
    out = {}
    if not all(cfg.get(k) for k in ("tenant", "app", "secret")):
        pass
    else:
        g = Graph(cfg)
        for name, part in (("sign-ins", signins), ("reports", reports), ("health", health)):
            try:
                out[name] = part(g, st)
            except urllib.error.HTTPError as e:
                why = {401: "the app's secret or IDs are not right", 403: "the app lacks that permission (or admin consent)" +
                       (", or the tenant has no Entra ID P1/P2 (needed for sign-ins)" if name == "sign-ins" else "")}.get(e.code, "")
                out[name] = "Microsoft said %d %s" % (e.code, why)
            except Exception as e:
                out[name] = "failed: %s" % str(e)[:200]
    try:
        v = veeam(st) if time.time() - st.get("veeam_at", 0) >= 3000 or say else None
        if v is not None:
            out["veeam"] = v
            st["veeam_at"] = time.time()
    except urllib.error.HTTPError as e:
        out["veeam"] = "Veeam said %d %s" % (e.code, {401: "the user or password is not right", 403: "that user may not read this"}.get(e.code, ""))
    except Exception as e:
        out["veeam"] = "failed: %s" % str(e.args[0] if len(e.args) == 1 else e)[:200]
    # (each Aruba controller on its own: one that does not answer does not stop the others)
    st.pop("aruba_pk", None)
    for cfg in aruba_controllers():
        k = "aruba " + cfg["host"]
        try:
            out[k] = aruba(st, cfg, say)
        except urllib.error.HTTPError as e:
            out[k] = "the controller said %d %s" % (e.code, {401: "the user or password is not right", 403: "that user may not read this"}.get(e.code, ""))
        except Exception as e:
            out[k] = "failed: %s" % str(e.args[0] if len(e.args) == 1 else e)[:200]
    try:
        x = threecx(st, say)
        if x is not None:
            out["3cx"] = x
    except Exception as e:
        out["3cx"] = "failed: %s" % str(e.args[0] if len(e.args) == 1 else e)[:200]
    try:
        m = mactable(say, force=bool(say))
        if m:
            out.update(m)
    except Exception as e:
        out["mac"] = "failed: %s" % str(e.args[0] if len(e.args) == 1 else e)[:200]
    st["last"] = {"time": int(time.time()), "parts": out}
    save_state(st)
    if say:
        for k, v in out.items():
            say("%-9s %s" % (k, v))
    return out


if __name__ == "__main__":
    what = sys.argv[1] if len(sys.argv) > 1 else ""
    if what == "serve":
        while True:
            run()
            time.sleep(300)
    elif what == "check":
        run(print)
    else:
        print(__doc__)
        sys.exit(2)
