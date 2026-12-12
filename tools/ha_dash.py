#!/usr/bin/env python3
"""ha_dash.py — Home Assistant dashboards over the WebSocket API (Python standard library only).

  ha_dash.py list
  ha_dash.py get <url_path|lovelace> <file.yaml>
  ha_dash.py get-all <folder>
  ha_dash.py put <url_path|lovelace> <file.yaml|.json> [--create] [--title T] [--icon mdi:x]
                 [--no-sidebar] [--admin] [--backup-dir DIR]
  ha_dash.py pa-home                      Panel Assistant "Home dashboard" entities and values
  ha_dash.py set-home <entity_id> <value> e.g. text.smt156_home_dashboard dashboard-panel/home

Environment: HA_URL (http://host:8123), HA_TOKEN (long-lived token of an ADMIN user; never on the
command line), SMT156_LANG=ru|en. Reading YAML files needs PyYAML (Arch: python-yaml); JSON works
without it. Downloads are written as YAML by the built-in writer.
Exit codes: 0 ok, 1 error, 2 usage, 3 not found / not allowed, 4 token rejected.
"""
import base64, hashlib, json, os, re, socket, ssl, struct, sys, time, urllib.parse

LANG = "ru" if os.environ.get("SMT156_LANG", "en").startswith("ru") else "en"
MSG = {
    "no_token": ("HA_TOKEN is not set", "не задан HA_TOKEN"),
    "auth_bad": ("Home Assistant rejected the token", "Home Assistant не принял токен"),
    "connect": ("cannot connect to {0}: {1}", "не удалось подключиться к {0}: {1}"),
    "handshake": ("WebSocket handshake failed: {0}", "ошибка подключения WebSocket: {0}"),
    "admin": ("this needs a token of an ADMIN user (the panel's own non-admin user is not enough)",
              "нужен токен пользователя-АДМИНИСТРАТОРА (пользователя панели без прав администратора мало)"),
    "notfound": ("dashboard {0} not found", "дашборд {0} не найден"),
    "auto": ("{0}: generated automatically by Home Assistant, nothing to save",
             "{0}: создаётся Home Assistant автоматически, сохранять нечего"),
    "yamlmode": ("{0} is a YAML-mode dashboard (configuration.yaml): change its file instead",
                 "{0} — дашборд в режиме YAML (configuration.yaml): меняйте его файл, а не загружайте сюда"),
    "saved": ("saved {0}", "сохранён {0}"),
    "backup": ("previous version kept in {0}", "прежняя версия сохранена в {0}"),
    "created": ("dashboard {0} created", "создан дашборд {0}"),
    "uploaded": ("{0}: uploaded ({1} views)", "{0}: загружено (видов: {1})"),
    "need_create": ("dashboard {0} does not exist (use --create)", "дашборда {0} нет (нужен --create)"),
    "bad_url": ("url_path must be lower-case latin letters, digits and '-', with at least one '-' (e.g. dashboard-smt156)",
                "адрес дашборда: строчные латинские буквы, цифры и «-», хотя бы один «-» (например dashboard-smt156)"),
    "pyyaml": ("reading YAML needs PyYAML: sudo pacman -S python-yaml (or give a .json file)",
               "для чтения YAML нужен PyYAML: sudo pacman -S python-yaml (или дайте файл .json)"),
    "tags": ("{0}: uses Home Assistant YAML tags ({1}); such a dashboard works only in YAML mode",
             "{0}: использует теги YAML Home Assistant ({1}); такой дашборд работает только в режиме YAML"),
    "badcfg": ("{0}: not a dashboard (needs 'views:' or 'strategy:' at the top)",
               "{0}: это не дашборд (нужен «views:» или «strategy:» в начале)"),
    "no_pa": ("no Panel Assistant 'Home dashboard' entity found", "сущность Panel Assistant «Home dashboard» не найдена"),
    "set": ("{0} = {1}", "{0} = {1}"),
}

def t(key, *a):
    return MSG[key][1 if LANG == "ru" else 0].format(*a)

def die(text, code=1):
    print(("ошибка: " if LANG == "ru" else "error: ") + text, file=sys.stderr)
    sys.exit(code)

class HAError(Exception):
    def __init__(self, code, message):
        super().__init__(f"{code}: {message}")
        self.code, self.message = code, message

# ------------------------------------------------------------------------------- WebSocket client
class HAWebSocket:
    GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    def __init__(self, base_url, token, timeout=30):
        u = urllib.parse.urlsplit(base_url if "://" in base_url else "http://" + base_url)
        tls = u.scheme in ("https", "wss")
        host, port = u.hostname or "localhost", u.port or (443 if tls else 80)
        try:
            sock = socket.create_connection((host, port), timeout)
            if tls:
                sock = ssl.create_default_context().wrap_socket(sock, server_hostname=host)
        except (OSError, ssl.SSLError) as e:
            die(t("connect", f"{host}:{port}", e))
        self.sock, self.buf, self.next_id = sock, b"", 1
        key = base64.b64encode(os.urandom(16)).decode()
        path = u.path.rstrip("/") + "/api/websocket"
        hosthdr = host if ":" not in host else f"[{host}]"
        if u.port:
            hosthdr += f":{port}"
        self.sock.sendall((f"GET {path} HTTP/1.1\r\nHost: {hosthdr}\r\nUpgrade: websocket\r\n"
                           f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
                           "Sec-WebSocket-Version: 13\r\n\r\n").encode())
        while b"\r\n\r\n" not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                die(t("handshake", "connection closed"))
            self.buf += chunk
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        lines = head.decode("latin-1").split("\r\n")
        if " 101 " not in lines[0] + " ":
            die(t("handshake", lines[0]))
        expect = base64.b64encode(hashlib.sha1((key + self.GUID).encode()).digest()).decode()
        hdrs = {l.split(":", 1)[0].strip().lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
        if hdrs.get("sec-websocket-accept") != expect:
            die(t("handshake", "bad Sec-WebSocket-Accept"))
        first = self.recv()
        if first.get("type") != "auth_required":
            die(t("handshake", first.get("type")))
        self.send({"type": "auth", "access_token": token})
        res = self.recv()
        if res.get("type") != "auth_ok":
            die(t("auth_bad"), 4)
        self.ha_version = res.get("ha_version", "")

    def _exact(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(max(65536, n - len(self.buf)))
            if not chunk:
                raise ConnectionError("connection closed")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def _frame(self, opcode, data):
        n = len(data)
        hdr = bytearray([0x80 | opcode])
        if n < 126:
            hdr.append(0x80 | n)
        elif n < 65536:
            hdr.append(0x80 | 126); hdr += struct.pack(">H", n)
        else:
            hdr.append(0x80 | 127); hdr += struct.pack(">Q", n)
        mask = os.urandom(4)
        hdr += mask
        if n:
            m = (mask * (n // 4 + 1))[:n]
            data = (int.from_bytes(data, "big") ^ int.from_bytes(m, "big")).to_bytes(n, "big")
        self.sock.sendall(bytes(hdr) + data)

    def send(self, obj):
        self._frame(0x1, json.dumps(obj, ensure_ascii=False).encode())

    def recv(self):
        parts = []
        while True:
            b0, b1 = self._exact(2)
            op, n = b0 & 0x0F, b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._exact(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._exact(8))[0]
            mask = self._exact(4) if b1 & 0x80 else None
            data = self._exact(n)
            if mask:
                m = (mask * (n // 4 + 1))[:n]
                data = (int.from_bytes(data, "big") ^ int.from_bytes(m, "big")).to_bytes(n, "big") if n else b""
            if op == 0x9:
                self._frame(0xA, data); continue
            if op == 0xA:
                continue
            if op == 0x8:
                raise ConnectionError("closed by Home Assistant")
            if op in (0x1, 0x2, 0x0):
                parts.append(data)
                if b0 & 0x80:
                    msg = json.loads(b"".join(parts).decode("utf-8"))
                    return msg

    def call(self, mtype, **kw):
        mid = self.next_id; self.next_id += 1
        self.send(dict(kw, id=mid, type=mtype))
        while True:
            msg = self.recv()
            for m in (msg if isinstance(msg, list) else [msg]):
                if m.get("id") == mid and m.get("type") == "result":
                    if m.get("success"):
                        return m.get("result")
                    e = m.get("error") or {}
                    raise HAError(e.get("code", "error"), e.get("message", ""))

# ------------------------------------------------------------------------------- YAML writer
_PLAIN = re.compile(r"^[\w/(][\w ./()+\-]*$")
_AMBIG = re.compile(r"^(?:[-+]?(?:\d[\d_]*(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?|0x[0-9a-fA-F]+|0o[0-7]+|"
                    r"\d{4}-\d\d?-\d\d?.*|[-+]?\.(?:inf|Inf|INF)|\.(?:nan|NaN|NAN)|\d+:\d+(?::\d+)?|"
                    r"y|Y|yes|Yes|YES|n|N|no|No|NO|true|True|TRUE|false|False|FALSE|"
                    r"on|On|ON|off|Off|OFF|null|Null|NULL|~)$")

def _scalar(v):
    if v is None:
        return "null"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, (int, float)):
        return json.dumps(v)
    s = str(v)
    if _PLAIN.fullmatch(s) and not _AMBIG.fullmatch(s) and not s.endswith(" "):
        return s
    return _quote(s)

def _quote(s):
    """JSON-style double quotes (valid YAML); non-printable characters such as U+2028 or U+FEFF escaped."""
    q = json.dumps(s, ensure_ascii=False)
    return "".join(c if c.isprintable() or c == " " else
                   "\\u%04x" % ord(c) if ord(c) < 0x10000 else "\\U%08x" % ord(c) for c in q)

def _block_ok(s):
    return "\n" in s and not s.startswith((" ", "\n")) and not s.endswith("\n\n") and all(not l.endswith(" ") for l in s.split("\n")) \
        and "\t" not in s and "\r" not in s and all(c.isprintable() or c in " \n" for c in s)

def _emit(v, ind, out):
    sp = "  " * ind
    if isinstance(v, dict):
        for k, x in v.items():
            key = _scalar(str(k))
            if isinstance(x, dict) and x:
                out.append(f"{sp}{key}:"); _emit(x, ind + 1, out)
            elif isinstance(x, list) and x:
                out.append(f"{sp}{key}:"); _emit(x, ind, out)
            elif isinstance(x, str) and _block_ok(x):
                out.append(f"{sp}{key}: |{'-' if not x.endswith(chr(10)) else ''}")
                out.extend((sp + "  " + l) if l else "" for l in x.rstrip("\n").split("\n"))
            else:
                out.append(f"{sp}{key}: {_inline(x)}")
    elif isinstance(v, list):
        for x in v:
            if isinstance(x, dict) and x:
                sub = []; _emit(x, ind + 1, sub)
                first = sub[0][len("  " * (ind + 1)):]
                out.append(f"{sp}- {first}"); out.extend(sub[1:])
            elif isinstance(x, list) and x:
                sub = []; _emit(x, ind + 1, sub)
                out.append(f"{sp}- {sub[0].lstrip()}"); out.extend(sub[1:])
            elif isinstance(x, str) and _block_ok(x):
                out.append(f"{sp}- |{'-' if not x.endswith(chr(10)) else ''}")
                out.extend((sp + "    " + l) if l else "" for l in x.rstrip("\n").split("\n"))
            else:
                out.append(f"{sp}- {_inline(x)}")
    else:
        out.append(sp + _inline(v))

def _inline(x):
    if isinstance(x, dict):
        return "{}"
    if isinstance(x, list):
        return "[]"
    return _scalar(x)

def to_yaml(v):
    out = []; _emit(v, 0, out)
    return "\n".join(out) + "\n"

# ------------------------------------------------------------------------------- reading files
def load_dashboard_file(path):
    with open(path, encoding="utf-8-sig") as f:
        text = f.read()
    stripped = text.lstrip()
    if path.lower().endswith(".json") or stripped.startswith("{"):
        try:
            cfg = json.loads(text)
        except ValueError as e:
            die(f"{path}: {e}")
    else:
        try:
            import yaml
        except ImportError:
            die(t("pyyaml"))
        tags = sorted(set(re.findall(r"(?<![\w'\"])!(include\w*|secret|env_var|input)\b", text)))
        if tags:
            die(t("tags", path, ", ".join("!" + x for x in tags)), 3)
        try:
            cfg = yaml.safe_load(text)
        except yaml.YAMLError as e:
            die(f"{path}: {e}")
    if not isinstance(cfg, dict) or not ({"views", "strategy"} & set(cfg)):
        die(t("badcfg", path), 3)
    return cfg

# ------------------------------------------------------------------------------- commands
def connect():
    token = os.environ.get("HA_TOKEN", "")
    if not token:
        die(t("no_token"), 2)
    return HAWebSocket(os.environ.get("HA_URL", "http://homeassistant.local:8123"), token)

def dashboards(ws):
    """url_path -> {mode, title, icon, sidebar, admin} for every Lovelace dashboard, YAML ones included."""
    out = {}
    for url, p in (ws.call("get_panels") or {}).items():
        if p.get("component_name") != "lovelace":
            continue
        cfg = p.get("config") or {}
        out[url] = {"mode": cfg.get("mode", "storage"), "title": p.get("title") or ("Overview" if url == "lovelace" else ""),
                    "icon": p.get("icon") or "", "sidebar": p.get("title") is not None or url == "lovelace",
                    "admin": bool(p.get("require_admin"))}
    try:
        for d in ws.call("lovelace/dashboards/list") or []:
            e = out.setdefault(d["url_path"], {"mode": d.get("mode", "storage"), "title": d.get("title", ""),
                                               "icon": d.get("icon") or "", "sidebar": True, "admin": False})
            e.update(id=d.get("id"), title=d.get("title") or e["title"], sidebar=d.get("show_in_sidebar", e["sidebar"]),
                     admin=d.get("require_admin", e["admin"]))
    except HAError as e:
        if e.code == "unauthorized":
            die(t("admin"), 3)
        raise
    out.setdefault("lovelace", {"mode": "storage", "title": "Overview", "icon": "", "sidebar": True, "admin": False})
    return out

def url_arg(url):
    return None if url in ("lovelace", "", "-") else url

def fetch(ws, url):
    try:
        return ws.call("lovelace/config", url_path=url_arg(url), force=True)
    except HAError as e:
        if e.code == "config_not_found":
            return None
        if e.code == "unauthorized":
            die(t("admin"), 3)
        raise

def write_yaml(path, url, cfg, ha_version):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    head = (f"# Home Assistant dashboard «{url}» — downloaded {time.strftime('%Y-%m-%d %H:%M')}"
            f" (HA {ha_version}) by smt156.sh\n")
    with open(path, "w", encoding="utf-8") as f:
        f.write(head + to_yaml(cfg))

def cmd_list(ws, _):
    rows = dashboards(ws)
    w = max(len(u) for u in rows)
    for url in sorted(rows, key=lambda u: (u != "lovelace", u)):
        d = rows[url]
        flags = ("" if d["sidebar"] else " hidden") + (" admin" if d["admin"] else "")
        print(f"{url:<{w}}  {d['mode']:<7}  {d['title']}{flags}")

def cmd_get(ws, a):
    url, path = a[0], a[1]
    cfg = fetch(ws, url)
    if cfg is None:
        if url_arg(url) and url not in dashboards(ws):
            die(t("notfound", url), 3)
        die(t("auto", url), 3)
    write_yaml(path, url, cfg, ws.ha_version)
    print(t("saved", path))

def cmd_get_all(ws, a):
    folder = a[0]
    for url, d in sorted(dashboards(ws).items()):
        cfg = fetch(ws, url)
        if cfg is None:
            print(t("auto", url)); continue
        path = os.path.join(folder, f"{url}.yaml")
        write_yaml(path, url, cfg, ws.ha_version)
        print(t("saved", path) + ("  (YAML mode)" if d["mode"] == "yaml" else ""))

def cmd_put(ws, a):
    url, path = a[0], a[1]
    opts = a[2:]
    def opt(name, default=None):
        return opts[opts.index(name) + 1] if name in opts and opts.index(name) + 1 < len(opts) else default
    cfg = load_dashboard_file(path)
    known = dashboards(ws)
    if url_arg(url) is None:
        url = "lovelace"
    if url in known and known[url]["mode"] == "yaml":
        die(t("yamlmode", url), 3)
    if url not in known:
        if "--create" not in opts:
            die(t("need_create", url), 3)
        if not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)+", url):
            die(t("bad_url"), 2)
        args = {"url_path": url, "title": opt("--title", url), "mode": "storage",
                "show_in_sidebar": "--no-sidebar" not in opts, "require_admin": "--admin" in opts}
        if opt("--icon"):
            args["icon"] = opt("--icon")
        try:
            ws.call("lovelace/dashboards/create", **args)
        except HAError as e:
            die(t("admin") if e.code == "unauthorized" else str(e), 3 if e.code == "unauthorized" else 1)
        print(t("created", url))
    else:
        old = fetch(ws, url)
        bdir = opt("--backup-dir")
        if old is not None and bdir:
            bpath = os.path.join(bdir, f"{url}-before-{time.strftime('%Y%m%d-%H%M%S')}.yaml")
            write_yaml(bpath, url, old, ws.ha_version)
            print(t("backup", bpath))
    try:
        ws.call("lovelace/config/save", url_path=url_arg(url), config=cfg)
    except HAError as e:
        die(t("admin") if e.code == "unauthorized" else str(e), 3 if e.code == "unauthorized" else 1)
    print(t("uploaded", url, len(cfg.get("views") or [])))

def pa_home_entities(ws):
    reg = ws.call("config/entity_registry/list") or []
    ids = [e["entity_id"] for e in reg if e.get("platform") == "panel_assistant" and
           (e.get("translation_key") == "home_dashboard" or e["entity_id"].endswith("_home_dashboard"))
           and not e.get("disabled_by")]
    states = {s["entity_id"]: s for s in ws.call("get_states") or []}
    return [(i, (states.get(i) or {}).get("state", "?"),
             ((states.get(i) or {}).get("attributes") or {}).get("friendly_name", "")) for i in ids]

def cmd_pa_home(ws, _):
    rows = pa_home_entities(ws)
    if not rows:
        die(t("no_pa"), 3)
    for i, s, name in rows:
        print(f"{i}\t{s}\t{name}")

def cmd_set_home(ws, a):
    entity, value = a[0], a[1]
    try:
        ws.call("call_service", domain="text", service="set_value",
                service_data={"value": value}, target={"entity_id": entity})
    except HAError as e:
        die(str(e))
    print(t("set", entity, value))

COMMANDS = {"list": (cmd_list, 0), "get": (cmd_get, 2), "get-all": (cmd_get_all, 1), "put": (cmd_put, 2),
            "pa-home": (cmd_pa_home, 0), "set-home": (cmd_set_home, 2)}

def main():
    if len(sys.argv) < 2 or sys.argv[1] not in COMMANDS or len(sys.argv) - 2 < COMMANDS[sys.argv[1]][1]:
        print(__doc__.strip(), file=sys.stderr); sys.exit(2)
    fn, _ = COMMANDS[sys.argv[1]]
    ws = connect()
    try:
        fn(ws, sys.argv[2:])
    except HAError as e:
        die(str(e))
    except (ConnectionError, OSError) as e:
        die(str(e))

if __name__ == "__main__":
    main()
