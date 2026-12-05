"""A stand-in for an Aruba Mobility Controller's REST API (ArubaOS 8, the Elk node test), on its own self-signed certificate.
Usage: fakearuba.py PORT CERT KEY      (user sentora-ro, password aruba-test)
The tables are shaped as ArubaOS 8 gives them: {"_meta": [headings], "<table name>": [{heading: value}]}."""
import http.server, json, ssl, sys, urllib.parse
port, cert, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
SID = "a1b2c3d4-sid"
AP = ["Name", "Group", "AP Type", "IP Address", "Status", "Flags", "Switch IP", "Standby IP"]
TABLES = {
    "show ap database long": {"AP Database": [
        {"Name": "AP-Office-1", "Group": "HQ", "AP Type": "515", "IP Address": "10.30.0.11", "Status": "Up 12d:3h:4m:5s", "Flags": None, "Switch IP": "10.10.0.2", "Standby IP": "0.0.0.0"},
        {"Name": "AP-Office-2", "Group": "HQ", "AP Type": "515", "IP Address": "10.30.0.12", "Status": "Up 12d:3h:1m:2s", "Flags": None, "Switch IP": "10.10.0.2", "Standby IP": "0.0.0.0"},
        {"Name": "AP-Lobby", "Group": "HQ", "AP Type": "505", "IP Address": "10.30.0.13", "Status": "Up 2d:1h:0m:9s", "Flags": None, "Switch IP": "10.10.0.2", "Standby IP": "0.0.0.0"},
        {"Name": "AP-Warehouse", "Group": "WH", "AP Type": "535", "IP Address": "0.0.0.0", "Status": "Down", "Flags": None, "Switch IP": "10.10.0.2", "Standby IP": "0.0.0.0"}],
        "_meta": AP},
    "show ap radio-summary": {"APs Radios information": [
        {"Name": "AP-Office-1", "Group": "HQ", "AP Type": "515", "IP Address": "10.30.0.11", "Band": "5GHz", "Mode": "AP:VHT:36E", "Channel": "36E", "EIRP/MaxEIRP": "18.0/23.0", "NF/U/I": "-95/22/3"},
        {"Name": "AP-Office-1", "Group": "HQ", "AP Type": "515", "IP Address": "10.30.0.11", "Band": "2.4GHz", "Mode": "AP:HT:1", "Channel": "1", "EIRP/MaxEIRP": "12.0/21.0", "NF/U/I": "-91/48/20"},
        {"Name": "AP-Lobby", "Group": "HQ", "AP Type": "505", "IP Address": "10.30.0.13", "Band": "2.4GHz", "Mode": "AP:HT:6", "Channel": "6", "EIRP/MaxEIRP": "15.0/21.0", "NF/U/I": "-82/81/62"},
        {"Name": "AP-Lobby", "Group": "HQ", "AP Type": "505", "IP Address": "10.30.0.13", "Band": "5GHz", "Mode": "AP:VHT:149E", "Channel": "149E", "EIRP/MaxEIRP": "18.0/23.0", "NF/U/I": "-96/12/1"}],
        "_meta": ["Name", "Group", "AP Type", "IP Address", "Band", "Mode", "Channel", "EIRP/MaxEIRP", "NF/U/I"]},
    "show user-table": {"Users": [
        {"IP": "10.20.0.51", "MAC": "a4:83:e7:11:22:33", "Name": "jsmith", "Role": "employee", "Age(d:h:m)": "00:01:12", "Auth": "802.1x", "VPN link": None,
         "AP name": "AP-Office-2", "Roaming": "Wireless", "Essid/Bssid/Phy": "HEMSAW-Corp/24:f2:7f:c0:12:30/a-VHT-80sgi-2ss", "Profile": "Corp-AAA", "Forward mode": "tunnel", "Type": "iPhone", "Host Name": "Johns-iPhone", "User Type": "WIRELESS"},
        {"IP": "10.20.0.77", "MAC": "8c:85:90:12:34:56", "Name": "mjones", "Role": "employee", "Age(d:h:m)": "00:00:40", "Auth": "802.1x", "VPN link": None,
         "AP name": "AP-Lobby", "Roaming": "Wireless", "Essid/Bssid/Phy": "HEMSAW-Corp/24:f2:7f:c0:13:30/g-HT-20", "Profile": "Corp-AAA", "Forward mode": "tunnel", "Type": "Android", "Host Name": None, "User Type": "WIRELESS"},
        {"IP": "10.40.0.9", "MAC": "3c:22:fb:00:00:01", "Name": "N/A", "Role": "guest", "Age(d:h:m)": "00:00:05", "Auth": None, "VPN link": None,
         "AP name": "AP-Office-1", "Roaming": "Wireless", "Essid/Bssid/Phy": "HEMSAW-Guest/24:f2:7f:c0:11:21/a-HE-40", "Profile": "Guest", "Forward mode": "tunnel", "Type": "OS X", "Host Name": "MacBook", "User Type": "WIRELESS"}],
        "_meta": ["IP", "MAC", "Name", "Role", "Age(d:h:m)", "Auth", "VPN link", "AP name", "Roaming", "Essid/Bssid/Phy", "Profile", "Forward mode", "Type", "Host Name", "User Type"]},
    "show ap association": {"Association Table": [
        {"Name": "AP-Office-2", "bssid": "24:f2:7f:c0:12:30", "mac": "a4:83:e7:11:22:33", "auth": "y", "assoc": "y", "aid": "1", "l-int": "10", "essid": "HEMSAW-Corp", "vlan-id": "20", "tunnel-id": "0x1", "phy": "a-VHT-80sgi-2ss", "assoc. time": "1h:12m", "num assoc": "4", "Flags": "WVA"},
        {"Name": "AP-Lobby", "bssid": "24:f2:7f:c0:13:30", "mac": "8c:85:90:12:34:56", "auth": "y", "assoc": "y", "aid": "2", "l-int": "10", "essid": "HEMSAW-Corp", "vlan-id": "20", "tunnel-id": "0x2", "phy": "g-HT-20", "assoc. time": "40m", "num assoc": "9", "Flags": "W"},
        {"Name": "AP-Office-1", "bssid": "24:f2:7f:c0:11:21", "mac": "3c:22:fb:00:00:01", "auth": "y", "assoc": "y", "aid": "3", "l-int": "10", "essid": "HEMSAW-Guest", "vlan-id": "40", "tunnel-id": "0x3", "phy": "a-HE-40", "assoc. time": "5m", "num assoc": "1", "Flags": "W"}],
        "_meta": ["Name", "bssid", "mac", "auth", "assoc", "aid", "l-int", "essid", "vlan-id", "tunnel-id", "phy", "assoc. time", "num assoc", "Flags"]},
}
CLIENTS = {
    "AP-Office-2": [{"MAC": "a4:83:e7:11:22:33", "ESSID": "HEMSAW-Corp", "Tx_Pkts": "52000", "Rx_Pkts": "48000", "Tx_Retries": "2100", "Tx_Rate": "866", "Rx_Rate": "780", "Last_Rx_SNR": "41", "Client Health (C/R)": "96/98"}],
    "AP-Lobby": [{"MAC": "8c:85:90:12:34:56", "ESSID": "HEMSAW-Corp", "Tx_Pkts": "9000", "Rx_Pkts": "7000", "Tx_Retries": "3600", "Tx_Rate": "13", "Rx_Rate": "6", "Last_Rx_SNR": "11", "Client Health (C/R)": "38/41"}],
    "AP-Office-1": [{"MAC": "3c:22:fb:00:00:01", "ESSID": "HEMSAW-Guest", "Tx_Pkts": "1200", "Rx_Pkts": "900", "Tx_Retries": "40", "Tx_Rate": "573", "Rx_Rate": "286", "Last_Rx_SNR": "33", "Client Health (C/R)": "90/92"}],
}


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def send(self, code, obj, cookie=None):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b)))
        if cookie:
            self.send_header("Set-Cookie", "SESSION=%s; Path=/; Secure; HttpOnly" % cookie)
        self.end_headers(); self.wfile.write(b)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); f = urllib.parse.parse_qs(self.rfile.read(n).decode())
        if self.path == "/v1/api/login" and f.get("username") == ["sentora-ro"] and f.get("password") == ["aruba-test"]:
            return self.send(200, {"_global_result": {"status": "0", "status_str": "You've logged in successfully.", "UIDARUBA": SID}}, SID)
        self.send(401, {"_global_result": {"status": "1", "status_str": "Unauthorized"}})

    def do_GET(self):
        p = urllib.parse.urlparse(self.path); qs = urllib.parse.parse_qs(p.query)
        if qs.get("UIDARUBA") != [SID] or self.headers.get("Cookie") != "SESSION=" + SID:
            return self.send(401, {"_global_result": {"status": "1", "status_str": "Unauthorized"}})
        if p.path == "/v1/api/logout":
            return self.send(200, {"_global_result": {"status": "0", "status_str": "You've logged out successfully."}})
        if p.path != "/v1/configuration/showcommand":
            return self.send(404, {})
        cmd = qs.get("command", [""])[0]
        if cmd in TABLES:
            return self.send(200, TABLES[cmd])
        if cmd.startswith("show ap debug client-table ap-name "):
            rows = CLIENTS.get(cmd.rsplit(" ", 1)[1], [])
            return self.send(200, {"Client Table": rows, "_meta": ["MAC", "ESSID", "Tx_Pkts", "Rx_Pkts", "Tx_Retries", "Tx_Rate", "Rx_Rate", "Last_Rx_SNR", "Client Health (C/R)"]})
        if cmd == "show cpuload":
            return self.send(200, {"_data": ["user 12.5%, system 9.3%, idle 78.2%"]})
        self.send(200, {"_data": ["% Invalid input detected"]})


srv = http.server.ThreadingHTTPServer(("0.0.0.0", port), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
