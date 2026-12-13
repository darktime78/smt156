#!/usr/bin/env python3
"""linphone_cfg.py — Linphone remote-provisioning XML for a SIP account, and a one-shot server for it.

  linphone_cfg.py make <out.xml> --server IP --user 302 [--name "SMT156 panel"] [--port 5060]
                  [--transport udp|tcp] [--expires 120] [--ring content://media/...] [--panel] [--no-video]
      The password comes from the environment variable LINPHONE_PASS (never the command line).
      --panel: keep the Linphone service alive and start it at boot (a wall panel must always ring).

  linphone_cfg.py serve <file.xml> [--host 127.0.0.1] [--port 0] [--timeout 120]
      Serves the file ONCE at a random path, prints the URL on the first line, exits 0 after the
      download (exit 3 on timeout). Use with `adb reverse` so the file never leaves the USB/ADB link.

Settings follow the doorbell project (dahua-vto2311-home-assistant/linphone): local network, no
STUN/ICE/SRTP, G.711A first (the Dahua VTO sends PCMA), H.264 first for video, applied once
(transient provisioning).
"""
import argparse, http.server, os, secrets, socket, sys, time
from xml.sax.saxutils import escape


def entry(name, value):
    return f'    <entry name="{name}" overwrite="true">{escape(str(value))}</entry>'


def section(name, items):
    return "\n".join([f'  <section name="{name}">'] + [entry(k, v) for k, v in items] + ["  </section>"])


def make(a):
    password = os.environ.get("LINPHONE_PASS", "")
    if not password:
        sys.exit("LINPHONE_PASS is empty")
    import re
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", a.user):
        sys.exit("--user: latin letters, digits, _ . - only")
    if not re.fullmatch(r"[A-Za-z0-9.:-]+", a.server):
        sys.exit("--server: an IP address or host name")
    host = a.server if ":" not in a.server else f"[{a.server}]"
    tr = a.transport
    name = a.name.replace('"', "'")
    parts = [
        section("misc", [("transient_provisioning", 1)]),
        section("sip", [("keepalive_period", 30000), ("media_encryption", "none"),
                        ("stun_enabled", 0), ("default_proxy", 0)]),
        section("proxy_0", [("reg_identity", f'"{name}" <sip:{a.user}@{host}>'),
                            ("reg_proxy", f"<sip:{host}:{a.port};transport={tr}>"),
                            ("reg_route", f"<sip:{host}:{a.port};transport={tr};lr>"),
                            ("reg_expires", a.expires), ("reg_sendregister", 1), ("publish", 0)]),
        section("auth_info_0", [("username", a.user), ("passwd", password),
                                ("domain", a.server), ("algorithm", "MD5")]),
        section("audio", [("codec_priority", "pcma,pcmu,opus")]),
        section("video", [("capture", 0 if a.no_video else 1), ("display", 1),
                          ("codec_priority", "h264,vp8")]),
    ]
    if a.ring:
        parts.append(section("sound", [("local_ring", a.ring)]))
    if a.panel:
        parts.append(section("app", [("keep_service_alive", 1), ("auto_start", 1)]))
    xml = ('<?xml version="1.0" encoding="UTF-8"?>\n'
           f"<!-- Linphone provisioning for {escape(a.user)}@{escape(a.server)} — made by smt156.sh. "
           "Contains the SIP password: do not publish, delete after import. -->\n"
           '<config xmlns="http://www.linphone.org/xsds/lpconfig.xsd"\n'
           '        xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"\n'
           '        xsi:schemaLocation="http://www.linphone.org/xsds/lpconfig.xsd lpconfig.xsd">\n'
           + "\n".join(parts) + "\n</config>\n")
    fd = os.open(a.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(xml)
    os.chmod(a.out, 0o600)
    print(a.out)


def serve(a):
    with open(a.file, "rb") as f:
        body = f.read()
    path = "/" + secrets.token_urlsafe(12) + ".xml"
    state = {"served": False}

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *x):
            pass

        def do_GET(self):
            if self.path != path or state["served"]:
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
            state["served"] = True
            print(f"served to {self.client_address[0]}", file=sys.stderr, flush=True)

    srv = http.server.HTTPServer((a.host, a.port), H)
    srv.timeout = 1
    host = a.url_host or (a.host if a.host not in ("0.0.0.0", "") else socket.gethostname())
    print(f"http://{host}:{srv.server_address[1]}{path}", flush=True)
    end = time.time() + a.timeout
    while not state["served"] and time.time() < end:
        srv.handle_request()
    srv.server_close()
    sys.exit(0 if state["served"] else 3)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("make")
    m.add_argument("out"); m.add_argument("--server", required=True); m.add_argument("--user", required=True)
    m.add_argument("--name", default="Linphone"); m.add_argument("--port", type=int, default=5060)
    m.add_argument("--transport", choices=["udp", "tcp"], default="udp"); m.add_argument("--expires", type=int, default=120)
    m.add_argument("--ring", default=""); m.add_argument("--panel", action="store_true")
    m.add_argument("--no-video", action="store_true")
    s = sub.add_parser("serve")
    s.add_argument("file"); s.add_argument("--host", default="127.0.0.1"); s.add_argument("--port", type=int, default=0)
    s.add_argument("--url-host", default=""); s.add_argument("--timeout", type=int, default=120)
    a = p.parse_args()
    make(a) if a.cmd == "make" else serve(a)


if __name__ == "__main__":
    main()
