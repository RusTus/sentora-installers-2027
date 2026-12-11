#!/usr/bin/env python3
"""Sentora Elk node: sFlow collector (sentora-elk-node sflow on ADDRESS...).

Takes sFlow v5 datagrams on UDP 6343 from the switches listed in /etc/sentora-elk-sflow/agents only (the firewall lets
only those reach the port as well), reads each sampled packet's header (Ethernet, VLAN, IPv4/IPv6, TCP/UDP/ICMP) and adds
the samples up per minute: from, to, protocol and the service port (the lower of the two ports; the other is a client's
passing port and would only make the records many). Bytes and packets are the samples times the switch's sampling rate,
so they are estimates of the real traffic. Each minute's sums go as JSON lines to Logstash on 127.0.0.1:5521 (the sflow
pipeline: countries for outside addresses, then logs-sflow-default). Standard library only; its own user; nothing
written but its status (/var/lib/sentora-elk-sflow/status.json, read by sentora-elk-node sflow).

    sentora-elk-sflow.py serve        the service
    sentora-elk-sflow.py decode FILE  decode one datagram saved in FILE and print what it holds (for tests)
"""
import ipaddress
import json
import os
import socket
import struct
import sys
import time

PORT = 6343
AGENTS = "/etc/sentora-elk-sflow/agents"
STATE = os.environ.get("STATE_DIRECTORY", "/var/lib/sentora-elk-sflow")
LOGSTASH = ("127.0.0.1", 5521)
MAX_KEYS = 200000      # different from/to/service sums in one minute at most (more are counted as dropped)
MAX_BUFFER = 100000    # sums kept while Logstash is away (a restart takes a minute or two)


def u32(b, o):
    return struct.unpack_from(">I", b, o)[0]


def ip_of(b, o, kind):
    """An address in the datagram: kind 1 = IPv4 (4 bytes), 2 = IPv6 (16). Returns (text, next offset)."""
    if kind == 1:
        return str(ipaddress.IPv4Address(b[o:o + 4])), o + 4
    if kind == 2:
        return str(ipaddress.IPv6Address(b[o:o + 16])), o + 16
    raise ValueError("address type %d" % kind)


TRANSPORT = {1: "icmp", 6: "tcp", 17: "udp", 47: "gre", 50: "esp", 58: "ipv6-icmp", 89: "ospf", 112: "vrrp", 132: "sctp"}


def packet(h):
    """An Ethernet frame's first bytes -> {vlan, type, src, dst, proto, sport, dport} (what can be read)."""
    out = {}
    if len(h) < 14:
        return out
    et, o = struct.unpack_from(">H", h, 12)[0], 14
    while et in (0x8100, 0x88A8, 0x9100) and len(h) >= o + 4:
        out.setdefault("vlan", struct.unpack_from(">H", h, o)[0] & 0x0FFF)
        et, o = struct.unpack_from(">H", h, o + 2)[0], o + 4
    l4 = None
    if et == 0x0800 and len(h) >= o + 20:
        ihl = (h[o] & 0x0F) * 4
        frag = struct.unpack_from(">H", h, o + 6)[0] & 0x1FFF
        out.update(type="ipv4", proto=h[o + 9], src=str(ipaddress.IPv4Address(h[o + 12:o + 16])), dst=str(ipaddress.IPv4Address(h[o + 16:o + 20])))
        if frag == 0 and ihl >= 20:
            l4 = o + ihl
    elif et == 0x86DD and len(h) >= o + 40:
        out.update(type="ipv6", proto=h[o + 6], src=str(ipaddress.IPv6Address(h[o + 8:o + 24])), dst=str(ipaddress.IPv6Address(h[o + 24:o + 40])))
        l4 = o + 40
    elif et == 0x0806:
        out["type"] = "arp"
    if l4 is not None and out.get("proto") in (6, 17, 132) and len(h) >= l4 + 4:
        out["sport"], out["dport"] = struct.unpack_from(">HH", h, l4)
    return out


def iface(v):
    """sFlow's interface value: the ifIndex, or None when the packet was dropped or went to several ports."""
    return v & 0x3FFFFFFF if v >> 30 == 0 and v & 0x3FFFFFFF else None


def datagram(b):
    """One sFlow v5 datagram -> (agent address, [sample dicts]). Counter samples are skipped."""
    if len(b) < 28 or u32(b, 0) != 5:
        raise ValueError("not sFlow v5")
    agent, o = ip_of(b, 8, u32(b, 4))
    o += 12  # sub-agent id, sequence, uptime
    n = u32(b, o); o += 4
    out = []
    for _ in range(min(n, 1000)):
        fmt, ln = u32(b, o), u32(b, o + 4)
        s, o = o + 8, o + 8 + ln
        if o > len(b):
            raise ValueError("cut short")
        if fmt not in (1, 3):  # (enterprise 0: 1 flow sample, 3 expanded flow sample)
            continue
        if fmt == 1:
            rate, inp, outp, nrec = u32(b, s + 8), iface(u32(b, s + 20)), iface(u32(b, s + 24)), u32(b, s + 28); r = s + 32
        else:
            rate, nrec = u32(b, s + 12), u32(b, s + 40)
            inp = u32(b, s + 28) if u32(b, s + 24) == 0 else None
            outp = u32(b, s + 36) if u32(b, s + 32) == 0 else None
            r = s + 44
        x = {"rate": max(rate, 1), "in": inp, "out": outp}
        for _ in range(min(nrec, 64)):
            rf, rl = u32(b, r), u32(b, r + 4)
            d, r = r + 8, r + 8 + rl
            if r > o:
                break
            if rf == 1:  # raw packet header
                proto, frame, hl = u32(b, d), u32(b, d + 4), u32(b, d + 12)
                x["frame"] = frame
                if proto == 1:  # Ethernet
                    x.update(packet(b[d + 16:d + 16 + hl]))
            elif rf == 3 and "src" not in x:  # sampled IPv4
                x.update(frame=u32(b, d), proto=u32(b, d + 4), src=str(ipaddress.IPv4Address(b[d + 8:d + 12])),
                         dst=str(ipaddress.IPv4Address(b[d + 12:d + 16])), sport=u32(b, d + 16), dport=u32(b, d + 20), type="ipv4")
            elif rf == 1001:  # extended switch: the VLAN coming in
                x.setdefault("vlan", u32(b, d))
        if "src" in x or "type" in x:
            out.append(x)
    return agent, out


def key_of(sender, x):
    """What one minute's sums are kept by: from, to, protocol, service port, interfaces, VLAN."""
    sp, dp = x.get("sport"), x.get("dport")
    p = x.get("proto")
    keep_s = keep_d = None
    if sp is not None and dp is not None:
        if dp <= sp:
            keep_d = dp
        else:
            keep_s = sp
    return (sender, x.get("src"), x.get("dst"), p, x.get("type"), keep_s, keep_d, x.get("in"), x.get("out"), x.get("vlan"))


def doc(minute, k, v):
    sender, src, dst, p, typ, sp, dp, inp, outp, vlan = k
    d = {"@timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(minute)),
         "event": {"kind": "metric", "category": ["network"], "type": ["connection"], "action": "flow", "module": "sflow", "dataset": "sflow"},
         "observer": {"ip": sender, "type": "switch"},
         "network": {"bytes": v[0], "packets": v[1]},
         "sflow": {"samples": v[2], "sampling_rate": v[3]}}
    if src:
        d["source"] = {"ip": src}
    if dst:
        d["destination"] = {"ip": dst}
    if sp is not None:
        d["source"]["port"] = sp
    if dp is not None:
        d["destination"]["port"] = dp
    if typ:
        d["network"]["type"] = typ
    if p is not None:
        t = TRANSPORT.get(p, str(p))
        d["network"]["transport"], d["network"]["iana_number"] = t, str(p)
        port = dp if dp is not None else sp
        d["network"]["service"] = "%s/%d" % (t, port) if port is not None else t
    elif typ:
        d["network"]["service"] = typ
    if inp is not None:
        d["sflow"]["in_if"] = inp
    if outp is not None:
        d["sflow"]["out_if"] = outp
    if vlan:
        d["network"]["vlan"] = {"id": str(vlan)}
    return d


def agents():
    try:
        with open(AGENTS) as f:
            return {str(ipaddress.ip_address(l.split()[0])) for l in f if l.strip()}
    except (OSError, ValueError):
        return set()


def send(lines):
    """JSON lines to Logstash; True when they went."""
    try:
        with socket.create_connection(LOGSTASH, timeout=10) as c:
            c.sendall(("\n".join(lines) + "\n").encode())
        return True
    except OSError:
        return False


def serve():
    try:  # (IPv4 and IPv6 on one socket; IPv4 alone where the system has no IPv6)
        s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        s.bind(("::", PORT))
    except OSError:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("0.0.0.0", PORT))
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
    s.settimeout(1.0)
    allow, allow_t = agents(), 0
    try:
        allow_m = os.stat(AGENTS).st_mtime
    except OSError:
        allow_m = 0
    sums, minute = {}, int(time.time()) // 60 * 60
    pending, st = [], {"agents": {}, "refused": {}, "sent": 0, "dropped": 0, "bad": 0}
    while True:
        try:
            b, a = s.recvfrom(65535)
        except socket.timeout:
            b = None
        now = time.time()
        if now - allow_t > 30:  # (the list changes when sentora-elk-node sflow on/off runs)
            allow_t = now
            try:
                m = os.stat(AGENTS).st_mtime
            except OSError:
                m = 0
            if m != allow_m:
                allow, allow_m = agents(), m
        if b is not None:
            sender = a[0][7:] if a[0].startswith("::ffff:") else a[0]
            if sender not in allow:
                st["refused"][sender] = st["refused"].get(sender, 0) + 1
                if len(st["refused"]) > 100:
                    st["refused"].pop(next(iter(st["refused"])))
            else:
                try:
                    agent, samples = datagram(b)
                except (ValueError, struct.error, IndexError):
                    st["bad"] += 1
                    samples, agent = [], None
                g = st["agents"].setdefault(sender, {"datagrams": 0, "samples": 0, "last": 0, "agent": agent})
                g["datagrams"] += 1; g["samples"] += len(samples); g["last"] = int(now); g["agent"] = agent
                for x in samples:
                    k = key_of(sender, x)
                    v = sums.get(k)
                    if v is None:
                        if len(sums) >= MAX_KEYS:
                            st["dropped"] += 1
                            continue
                        v = sums[k] = [0, 0, 0, x["rate"]]
                    v[0] += x.get("frame", 0) * x["rate"]; v[1] += x["rate"]; v[2] += 1; v[3] = x["rate"]
        if now >= minute + 60:
            pending += [json.dumps(doc(minute, k, v), separators=(",", ":")) for k, v in sums.items()]
            sums, minute = {}, int(now) // 60 * 60
            if pending and send(pending):
                st["sent"] += len(pending); pending = []
            elif len(pending) > MAX_BUFFER:
                st["dropped"] += len(pending) - MAX_BUFFER; pending = pending[-MAX_BUFFER:]
            st["time"], st["waiting"] = int(now), len(pending)
            try:
                tmp = os.path.join(STATE, "status.json.new")
                with open(tmp, "w") as f:
                    json.dump(st, f)
                os.replace(tmp, os.path.join(STATE, "status.json"))
            except OSError:
                pass


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "serve":
        serve()
    elif len(sys.argv) > 2 and sys.argv[1] == "decode":
        with open(sys.argv[2], "rb") as f:
            ag, ss = datagram(f.read())
        print(json.dumps({"agent": ag, "samples": ss, "docs": [doc(0, key_of("192.0.2.1", x), [x.get("frame", 0) * x["rate"], x["rate"], 1, x["rate"]]) for x in ss]}, indent=1))
    else:
        print(__doc__)
        sys.exit(2)
