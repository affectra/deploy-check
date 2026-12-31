"""Fake Affectra for the tests: answers each POST with the next scripted
response (the last one repeats) and logs each request to LOGFILE, one JSON
object per line. A GET is GitHub's OIDC token endpoint
and isn't logged. Usage: fake_server.py PORTFILE LOGFILE SCRIPT...
A SCRIPT item is allow, deny, deny-short (a tool proxy key's answer), unknown,
html (a 200 that isn't Affectra's), or STATUS[:RETRY_AFTER]."""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

portfile, logfile, *script = sys.argv[1:]
count = 0


def answer(verdict, rules, releases):
    return {"verdict": verdict, "rules_version": 1, "rules": rules, "as_of": "2026-12-31T00:00:00Z",
            "releases": releases, "release_count": len(releases)}


OLD = {"id": "r1", "product": "Gateway", "variant": "default", "version": "1.4.0", "archived_at": "2026-11-28T10:12:00Z"}
ANSWERS = {
    "allow": answer("allow", [], [dict(OLD, archived_at=None)]),
    "deny": answer("deny", ["release_archived"], [OLD]),
    "deny-short": {"verdict": "deny", "rules_version": 1, "rules": ["release_archived"], "as_of": "2026-12-31T00:00:00Z"},
    "unknown": answer("unknown", ["release_unknown"], []),
}


class H(BaseHTTPRequestHandler):
    # GitHub's token endpoint: the token names the audience asked for, "bad" gives none.
    def do_GET(self):
        q = parse_qs(urlparse(self.path).query)
        ok = self.headers.get("Authorization") == "Bearer request-token"
        aud = q["audience"][0].split("//")[-1].split(":")[0]
        out = json.dumps({"value": "gh." + aud + ".sig"} if aud != "bad" else {}).encode()
        self.send_response(200 if ok else 403)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_POST(self):
        global count
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        with open(logfile, "a") as f:
            f.write(json.dumps({"path": self.path, "auth": self.headers.get("Authorization"), "body": json.loads(body)}) + "\n")
        item = script[min(count, len(script) - 1)]
        count += 1
        status, _, retry = item.partition(":")
        if item in ANSWERS or item == "html":
            self.send_response(200)
            out = b"<html>hello</html>" if item == "html" else json.dumps(ANSWERS[item]).encode()
        else:
            self.send_response(int(status))
            if retry:
                self.send_header("Retry-After", retry)
            out = json.dumps({"detail": "problem detail", "code": "some.code"}).encode()
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *_):
        pass


srv = HTTPServer(("127.0.0.1", 0), H)
with open(portfile + ".tmp", "w") as f:
    f.write(str(srv.server_port))
os.replace(portfile + ".tmp", portfile)
srv.serve_forever()
