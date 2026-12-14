"""Sentora Elk node: a narrow door to the DCs' DNS questions (sentora-elk-node dnsquery-api ADDRESS).

Elasticsearch answers on this node only (127.0.0.1:9200). This door lets one other machine (the web filter, which names
the PC behind a lookup it saw from a DC) search logs-dnsquery-* and nothing else:

- TLS on port 6522 with the node's certificate (its addresses, signed by the node's authority);
- only from the addresses in /etc/sentora-elk-dnsapi/allowed (the firewall lets only those in, and so does this);
- only GET or POST of /logs-dnsquery-.../_search or _count, a body of at most 64 KB, and only with an API key
  (Authorization: ApiKey ...; no user and password can be tried through it). The key itself reads logs-dnsquery-* only
  (sentora-elk-node dnsquery-api makes it), so Elasticsearch refuses anything else too.

Runs as its own user, sentora-elk-dnsapi. Written by RusTus, 2026-12-14. GPL-3.0.
"""
import http.client
import http.server
import ipaddress
import re
import socket
import socketserver
import ssl
import sys
import threading

CONF = "/etc/sentora-elk-dnsapi"
PORT = 6522
PATH = re.compile(r"\A/logs-dnsquery-[a-z0-9*,-]{0,64}/_(search|count)(\?[A-Za-z0-9_=&.,:*%-]{0,512})?\Z")
MAXBODY = 65536
SLOTS = threading.BoundedSemaphore(16)


def client_ip(a):
    try:
        ip = ipaddress.ip_address(a.split("%")[0])
    except ValueError:
        return None
    return getattr(ip, "ipv4_mapped", None) or ip


def allowed():
    out = set()
    try:
        for line in open(CONF + "/allowed"):
            line = line.strip()
            if line:
                out.add(ipaddress.ip_address(line))
    except (OSError, ValueError):
        pass
    return out


class Door(http.server.BaseHTTPRequestHandler):
    server_version = "sentora-elk-dnsapi"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    timeout = 30

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.client_address[0], fmt % args))

    def no(self, code, why):
        body = ('{"error":"%s"}' % why).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def setup(self):
        # (the TLS handshake here, in this connection's own thread, with its time limit)
        self.request.settimeout(self.timeout)
        self.request.do_handshake()
        super().setup()

    def handle_one_request(self):
        if not SLOTS.acquire(blocking=False):
            self.close_connection = True
            return
        try:
            super().handle_one_request()
        finally:
            SLOTS.release()

    def go(self):
        if client_ip(self.client_address[0]) not in allowed():
            return self.no(403, "not from an allowed address")
        if not PATH.match(self.path):
            return self.no(403, "only searches of logs-dnsquery-* (_search or _count)")
        auth = self.headers.get("Authorization", "")
        if not re.fullmatch(r"ApiKey [A-Za-z0-9+/=_-]{20,400}", auth):
            return self.no(401, "an API key is needed (Authorization: ApiKey ...)")
        try:
            n = int(self.headers.get("Content-Length", "0") or 0)
        except ValueError:
            return self.no(400, "bad Content-Length")
        if n < 0 or n > MAXBODY or self.headers.get("Transfer-Encoding"):
            return self.no(413, "a body of at most 64 KB, with a Content-Length")
        body = self.rfile.read(n) if n else None
        ctx = ssl.create_default_context(cafile=CONF + "/http_ca.crt")
        c = http.client.HTTPSConnection("127.0.0.1", 9200, context=ctx, timeout=60)
        try:
            h = {"Authorization": auth, "Content-Type": "application/json"}
            if body is not None:
                h["Content-Length"] = str(len(body))
            c.request(self.command, self.path, body=body, headers=h)
            r = c.getresponse()
            data = r.read(32 * 1024 * 1024)
        except (OSError, http.client.HTTPException):
            return self.no(502, "Elasticsearch did not answer")
        finally:
            c.close()
        self.send_response(r.status)
        self.send_header("Content-Type", r.getheader("Content-Type", "application/json"))
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = go
    do_POST = go

    def other(self):
        self.no(405, "only GET and POST")

    do_PUT = do_DELETE = do_HEAD = do_PATCH = do_OPTIONS = other


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    address_family = socket.AF_INET6
    ctx = None

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()

    def verify_request(self, request, client_address):
        # (an address not on the list is closed before any TLS)
        try:
            return client_ip(client_address[0]) in allowed()
        except Exception:
            return False

    def get_request(self):
        sock, addr = self.socket.accept()
        return self.ctx.wrap_socket(sock, server_side=True, do_handshake_on_connect=False), addr

    def handle_error(self, request, client_address):
        pass


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(CONF + "/tls.crt", CONF + "/tls.key")
    Server.ctx = ctx
    try:
        srv = Server(("::", PORT), Door)
    except OSError:
        # (a server without IPv6)
        Server.address_family = socket.AF_INET
        Server.server_bind = http.server.HTTPServer.server_bind
        srv = Server(("0.0.0.0", PORT), Door)
    srv.serve_forever()


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "serve":
        main()
    else:
        print(__doc__)
        sys.exit(2)
