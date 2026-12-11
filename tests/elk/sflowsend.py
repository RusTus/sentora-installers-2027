"""Send sFlow v5 datagrams to the Elk node as an Arista switch would (the Elk node test), or save one to a file.
Usage: sflowsend.py HOST [PORT] [COUNT]   or   sflowsend.py --file PATH
Each datagram holds: a flow sample (1 in 16384) of an HTTPS packet 172.16.0.50 -> 93.184.216.34 on VLAN 10 (frame 1514),
an expanded flow sample of DNS over IPv6 (fd00::5 -> 2001:4860:4860::8888, frame 90), and a counter sample (skipped)."""
import socket, struct, sys, time


def eth(vlan, et, payload):
    h = b"\x00\x1c\x73\x00\x00\x01" + b"\x00\x1c\x73\x00\x00\x02"
    if vlan:
        h += struct.pack(">HH", 0x8100, vlan)
    return h + struct.pack(">H", et) + payload


def ipv4(src, dst, proto, l4):
    return struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20 + len(l4), 1, 0x4000, 64, proto, 0, socket.inet_aton(src), socket.inet_aton(dst)) + l4


def ipv6(src, dst, nh, l4):
    return struct.pack(">IHBB16s16s", 6 << 28, len(l4), nh, 64, socket.inet_pton(socket.AF_INET6, src), socket.inet_pton(socket.AF_INET6, dst)) + l4


def pad(b):
    return b + b"\x00" * (-len(b) % 4)


def raw(frame_len, hdr):
    d = struct.pack(">IIII", 1, frame_len, 4, len(hdr)) + pad(hdr)
    return struct.pack(">II", 1, len(d)) + d


def datagram(seq):
    p1 = eth(10, 0x0800, ipv4("172.16.0.50", "93.184.216.34", 6, struct.pack(">HHIIHHHH", 51234, 443, 1, 0, 0x5018, 1024, 0, 0)))
    s1 = struct.pack(">IIIIIIII", seq, 5, 16384, seq * 16384, 0, 5, 49, 1) + raw(1514, p1)
    p2 = eth(0, 0x86DD, ipv6("fd00::5", "2001:4860:4860::8888", 17, struct.pack(">HHHH", 53000, 53, 8, 0)))
    s2 = struct.pack(">IIIIIIIIIII", seq, 0, 7, 16384, seq * 16384, 0, 0, 7, 0, 49, 1) + raw(90, p2)
    c = struct.pack(">II", seq, 5) + struct.pack(">I", 0)
    samples = [(1, s1), (3, s2), (2, c)]
    body = b"".join(struct.pack(">II", f, len(s)) + s for f, s in samples)
    return struct.pack(">II4sIIII", 5, 1, socket.inet_aton("172.16.0.146"), 0, seq, 1000, len(samples)) + body


if __name__ == "__main__":
    if sys.argv[1] == "--file":
        open(sys.argv[2], "wb").write(datagram(1))
    else:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        for i in range(int(sys.argv[3]) if len(sys.argv) > 3 else 1):
            s.sendto(datagram(i + 1), (sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 6343))
            time.sleep(0.05)
        print("sent")
