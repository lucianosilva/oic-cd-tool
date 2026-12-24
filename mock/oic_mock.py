#!/usr/bin/env python3
"""Minimal fake of an OIC Gen 3 instance + identity domain, for tests and demos.

Follows the public REST API docs; it is NOT a substitute for testing on a real instance.
Two environments are served by path prefix: http://host:port/dev and /prod.
State is in memory; POST /<env>/__reset restores it. GET /<env>/__log lists received calls.
"""
import base64, copy, hashlib, io, json, re, sys, time, uuid, zipfile
from email.parser import BytesParser
from email.policy import HTTP
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit

API = "/ic/api/integration/v1"
STATE, TOKENS, CODES = {}, {}, {}


def iar(code, version, path="/orders", extra_step=False, lookup="Country"):
    """A tiny but structurally plausible nested .iar."""
    base = f"icspackage/project/{code}_{version}"
    steps = '<activity type="receive" name="ReceiveOrder"/><activity type="transformer" name="MapOrder"/>'
    if extra_step:
        steps += '<activity type="invoke" name="NotifyERP"/>'
    files = {
        f"{base}/PROJECT-INF/project.xml":
            f'<icsproject version="{version}" timestamp="{time.time()}"><projectName>{code}</projectName>'
            f'<orchestration>{steps}</orchestration></icsproject>',
        f"{base}/resources/processor_1/req.xsl":
            f'<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">\n'
            f'  <xsl:template match="/">\n    <Country><xsl:value-of select="dvm:lookupValue(\'{lookup}\',\'code\',/c,\'name\',\'\')"/></Country>\n'
            + ('    <Priority>HIGH</Priority>\n' if extra_step else '') +
            '  </xsl:template>\n</xsl:stylesheet>\n',
        f"{base}/resources/application_1/inbound.jca":
            f'<adapter-config name="rest"><endpoint-interaction>\n<property name="httpMethod" value="POST"/>\n'
            f'<property name="relativeURI" value="{path}"/>\n</endpoint-interaction></adapter-config>\n',
        "icspackage/appinstances/REST_SRC.xml": '<appinstance><code>REST_SRC</code></appinstance>',
    }
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name, text in files.items():
            z.writestr(name, text)
    return buf.getvalue()


def integration(code, version, status, project=None, **kw):
    return {"id": f"{code}|{version}", "code": code, "version": version, "name": code.replace("_", " ").title(),
            "status": status, "lastUpdated": "2026-12-01T10:00:00.000+0000", "lastUpdatedBy": "mock@example.com",
            "description": "", "_project": project, "_iar": iar(code, version, **kw)}


def lookup(name, rows, project=None):
    return {"name": name, "columns": ["code", "name"], "rows": [{"rowData": list(r)} for r in rows],
            "description": "", "status": "CONFIGURED", "lastUpdated": "2026-12-01T10:00:00.000+0000",
            "lastUpdatedBy": "mock@example.com", "_project": project}


def initial(env):
    dev = env == "dev"
    ints = [integration("ORDER_SYNC", "01.00.0000", "ACTIVATED")]
    lks = [lookup("Country", [("BR", "Brazil"), ("US", "United States"), ("AR", "Argentina")] if dev
                  else [("BR", "Brasil-PRD"), ("US", "United States"), ("CL", "Chile")])]
    if dev:
        ints += [integration("ORDER_SYNC", "01.01.0000", "CONFIGURED", path="/orders/v2", extra_step=True),
                 integration("INVOICE_SEND", "01.00.0000", "CONFIGURED", project="SALES")]
        lks += [lookup("Currency", [("BRL", "Real")]), lookup("SalesRegion", [("S", "South")], project="SALES")]
    return {"integrations": {i["id"]: i for i in ints}, "lookups": {l["name"]: l for l in lks},
            "libraries": {"UTILS|01.00.0000": {"id": "UTILS|01.00.0000", "code": "UTILS", "version": "01.00.0000",
                                              "name": "utils", "status": "ACTIVATED", "_project": None,
                                              "_bytes": iar("UTILS", "01.00.0000")}},
            "connections": {"REST_SRC": {"id": "REST_SRC", "name": "REST Source", "status": "CONFIGURED",
                                         "_project": None}},
            "log": []}


def public(o):
    return {k: v for k, v in o.items() if not k.startswith("_")}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, status, body=b"", ctype="application/json"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            out = b""
            while True:
                n = int(self.rfile.readline().strip().split(b";")[0], 16)
                if not n:
                    self.rfile.readline()
                    return out
                out += self.rfile.read(n)
                self.rfile.readline()
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def parts(self, raw):
        msg = BytesParser(policy=HTTP).parsebytes(
            b"Content-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n" + raw)
        return {p.get_param("name", header="content-disposition"): p.get_payload(decode=True)
                for p in msg.iter_parts()}

    def do_GET(self):
        self.route("GET")

    def do_POST(self):
        self.route(self.headers.get("X-HTTP-Method-Override", "POST").upper())

    def do_PUT(self):
        self.route("PUT")

    def route(self, method):
        url = urlsplit(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        m = re.match(r"^/(dev|prod|test)(/.*)$", url.path)
        raw = self.body()
        if not m:
            return self.reply(404, {"detail": "unknown environment"})
        env, path = m.groups()
        st = STATE.setdefault(env, initial(env))
        if path == "/__reset":
            STATE[env] = initial(env)
            return self.reply(200, {})
        if path == "/__log":
            return self.reply(200, st["log"])
        if path == "/__fail":  # ?op=activate|lookup : the next such call is refused once
            st.setdefault("fail", set()).add(q.get("op"))
            return self.reply(200, {})
        if path == "/oauth2/v1/authorize":  # auto-consent, redirects back with a code
            code = uuid.uuid4().hex
            CODES[code] = q
            self.send_response(302)
            self.send_header("Location", f"{q['redirect_uri']}{'&' if '?' in q['redirect_uri'] else '?'}code={code}&state={q['state']}")
            self.send_header("Content-Length", "0")
            return self.end_headers()
        if path == "/oauth2/v1/token":
            f = {k: v[0] for k, v in parse_qs(raw.decode()).items()}
            if not self.headers.get("Authorization", "").startswith("Basic "):
                return self.reply(401, {"error": "invalid_client"})
            if f.get("grant_type") == "authorization_code" and not f.get("code"):
                return self.reply(400, {"error": "invalid_grant"})
            if f.get("grant_type") == "refresh_token" and not f.get("refresh_token", "").startswith("rt-"):
                return self.reply(400, {"error": "invalid_grant"})
            # codes issued by /authorize are single use and bound to the PKCE challenge and redirect URI
            sent = CODES.pop(f.get("code"), None) if f.get("grant_type") == "authorization_code" else None
            if sent and sent.get("code_challenge"):
                digest = hashlib.sha256(f.get("code_verifier", "").encode()).digest()
                if (base64.urlsafe_b64encode(digest).decode().rstrip("=") != sent["code_challenge"]
                        or f.get("redirect_uri") != sent.get("redirect_uri")):
                    return self.reply(400, {"error": "invalid_grant"})
            at = "at-" + uuid.uuid4().hex
            TOKENS[at] = env
            return self.reply(200, {"access_token": at, "token_type": "Bearer", "expires_in": 3600,
                                    "refresh_token": "rt-" + uuid.uuid4().hex})
        if not path.startswith(API):
            return self.reply(404, {})
        auth = self.headers.get("Authorization", "")
        if TOKENS.get(auth[7:]) != env:
            return self.reply(401, {"title": "Unauthorized"})
        if not q.get("integrationInstance"):
            return self.reply(400, {"detail": "integrationInstance is required"})
        st["log"].append({"method": method, "path": path, "bytes": len(raw)})
        seg = [unquote(s) for s in path[len(API):].strip("/").split("/")]
        project = None
        if seg[0] == "projects" and len(seg) >= 3:
            project, seg = seg[1], seg[2:]
        kind, rest = seg[0], seg[1:]
        if kind not in ("integrations", "lookups", "libraries", "connections"):
            return self.reply(404, {})
        items = st[kind]
        mine = lambda o: o.get("_project") == project

        if method == "GET" and not rest:
            lst = [public(o) for o in items.values() if mine(o)]
            if kind == "lookups":
                lst = [{k: v for k, v in o.items() if k not in ("rows", "columns")} for o in lst]
            off, lim = int(q.get("offset", 0)), int(q.get("limit", 100))
            return self.reply(200, {"items": lst[off:off + lim], "totalResults": len(lst),
                                    "hasMore": off + lim < len(lst), "offset": off, "limit": lim})
        if rest == ["archive"] and method in ("POST", "PUT"):
            data = self.parts(raw).get("file")
            if not data:
                return self.reply(400, {"detail": "file part missing"})
            if kind == "integrations":
                try:
                    names = zipfile.ZipFile(io.BytesIO(data)).namelist()
                except zipfile.BadZipFile:
                    return self.reply(400, {"detail": "not an archive"})
                mm = next((re.search(r"project/(.+)_(\d\d\.\d\d\.\d{4})/", n) for n in names
                           if "PROJECT-INF/project.xml" in n), None)
                if not mm:
                    return self.reply(400, {"detail": "project.xml missing"})
                key = f"{mm[1]}|{mm[2]}"
                if method == "POST" and key in items:
                    return self.reply(409, {"detail": "already exists"})
                if method == "PUT" and key not in items:
                    return self.reply(404, {"detail": "not found"})
                items[key] = dict(integration(mm[1], mm[2], "CONFIGURED", project), _iar=data)
            return self.reply(204 if method == "POST" else 200)
        if kind == "lookups" and method == "POST" and not rest:
            o = json.loads(raw)
            if o["name"] in items:
                return self.reply(409, {"detail": "already exists"})
            items[o["name"]] = dict(o, status="CONFIGURED", _project=project)
            return self.reply(200, public(items[o["name"]]))

        key = rest[0] if rest else None
        obj = items.get(key)
        if not obj or not mine(obj):
            return self.reply(404, {"detail": f"{kind} {key} not found"})
        if rest[1:] == ["archive"] and method == "GET":
            if kind == "integrations":
                return self.reply(200, obj["_iar"], "application/octet-stream")
            if kind == "libraries":
                return self.reply(200, obj["_bytes"], "application/octet-stream")
            csv = f"DVM,{key}\n" + "\n".join(",".join(r) for r in [obj["columns"]] + [r["rowData"] for r in obj["rows"]]) + "\n"
            return self.reply(200, csv.encode(), "application/octet-stream")
        if method == "GET":
            return self.reply(200, public(obj))
        if method == "PUT" and kind == "lookups":
            if "lookup" in st.get("fail", set()):
                st["fail"].discard("lookup")
                return self.reply(400, {"detail": "simulated lookup failure"})
            new = json.loads(raw)
            items[key] = dict(obj, columns=new["columns"], rows=new["rows"])
            return self.reply(200, public(items[key]))
        if method == "PATCH" and kind == "integrations":
            if json.loads(raw)["status"] == "ACTIVATED" and "activate" in st.get("fail", set()):
                st["fail"].discard("activate")
                return self.reply(400, {"detail": "simulated activation failure"})
            obj["status"] = json.loads(raw)["status"]
            return self.reply(200, public(obj))
        return self.reply(405, {})


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    ThreadingHTTPServer(("0.0.0.0", port), H).serve_forever()
