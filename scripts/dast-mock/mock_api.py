#!/usr/bin/env python3
"""Mock of the unter-hs API used to validate scripts/dast-security-tests.sh.

Usage: python3 mock_api.py {secure|vulnerable} [port]

secure     - mirrors the real API contract (parametrised SQL, sanitised
             comments, token-bound identity, 401 on bad tokens, rate limiter).
vulnerable - deliberately broken: SQL built by string concatenation, raw HTML
             stored, identity taken from ?user=, no 401, 'wystawiajacy' taken
             from the request body, logout does not revoke, no rate limiter.
"""
import html
import json
import re
import secrets
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

MODE = sys.argv[1] if len(sys.argv) > 1 else "secure"
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 8080
VULN = MODE == "vulnerable"
EMAIL_RE = re.compile(r"^[^ ]+@[^ ]+\.[^ ]+$")
LIMITED = {"/login", "/rejestracja", "/wystawkomentarz", "/zamowienie"}

lock = threading.Lock()
users = {"admin@unter.pl": "AdminHaslo123!"}
tokens = {}
rides = []        # (email, vehicle_id)
comments = []     # dicts
limiter = {}      # ip -> (window_start, count)


def sql_injected(value):
    """Emulate what a string-concatenated query would do with a quote."""
    if "'" not in value:
        return None
    if re.search(r"(or\s*'?1'?\s*=\s*'?1|--|union\s+select)", value, re.I):
        return "bypass"
    return "error"


def sanitize(text):
    text = re.sub(r"<script.*?>.*?</script>", "", text, flags=re.I | re.S)
    text = re.sub(r"\son\w+\s*=\s*[^\s>]+", "", text, flags=re.I)
    return text


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, code, payload=None, ctype="application/json;charset=utf-8"):
        body = b"" if payload is None else (
            payload.encode() if isinstance(payload, str) and not ctype.startswith("application/json")
            else json.dumps(payload).encode())
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            return json.loads(self.rfile.read(n) or b"null")
        except ValueError:
            return None

    def identity(self):
        q = parse_qs(urlparse(self.path).query)
        if VULN and "user" in q:
            return q["user"][0]
        auth = self.headers.get("Authorization") or ""
        tok = auth[7:] if auth.startswith("Bearer ") else None
        email = tokens.get(tok) if tok else None
        if email is None and VULN:
            return "admin@unter.pl"
        return email

    def rate_limited(self, path):
        if VULN or path not in LIMITED:
            return False
        ip = self.client_address[0]
        now = time.monotonic()
        start, count = limiter.get(ip, (now, 0))
        if now - start > 10 or count == 0:
            limiter[ip] = (now, 1)
            return False
        if count >= 5:
            return True
        limiter[ip] = (start, count + 1)
        return False

    def do_GET(self):
        path = urlparse(self.path).path
        with lock:
            if path == "/zdrowie":
                return self.send(200, "ok")
            me = self.identity()
            if path == "/ja":
                if not me:
                    return self.send(401)
                return self.send(200, {"mojemail": me, "przejadz": None})
            if path == "/mojeprzejazdy":
                if not me:
                    return self.send(401)
                mine = [{"vehicle_id": int(v), "pickup_lat": 51.1, "pickup_lng": 17.03,
                         "dropoff_lat": 51.11, "dropoff_lng": 17.04, "status": "requested",
                         "created_at": "2026-01-01"} for e, v in rides if e == me]
                return self.send(200, mine)
            return self.send(404)

    def do_POST(self):
        path = urlparse(self.path).path
        data = self.body()
        with lock:
            if self.rate_limited(path):
                return self.send(429, "Za duzo zapytan", "text/plain")
            if path == "/login":
                email = str(data.get("email", ""))
                inj = sql_injected(email) if VULN else None
                if inj == "bypass":
                    tok = secrets.token_hex(32)
                    tokens[tok] = "admin@unter.pl"
                    return self.send(200, {"token": tok})
                if inj == "error":
                    return self.send(500, 'ERROR: syntax error at or near "\'"', "text/plain")
                if users.get(email) == data.get("haslo"):
                    tok = secrets.token_hex(32)
                    tokens[tok] = email
                    return self.send(200, {"token": tok})
                return self.send(401)
            if path == "/rejestracja":
                email, pw = str(data.get("email", "")), str(data.get("haslo", ""))
                if VULN and "'" in email:
                    return self.send(500, "ERROR: unterminated quoted string", "text/plain")
                if len(pw) <= 8 or not EMAIL_RE.match(email):
                    return self.send(400, "Niepoprawne dane", "text/plain")
                if email in users:
                    return self.send(409, "Uzytkownik istnieje", "text/plain")
                users[email] = pw
                tok = secrets.token_hex(32)
                tokens[tok] = email
                return self.send(200, {"token": tok})
            me = self.identity()
            if path == "/wyloguj":
                if not me:
                    return self.send(401)
                if not VULN:
                    auth = self.headers.get("Authorization", "")
                    tokens.pop(auth[7:], None)
                return self.send(200, "OK")
            if not me:
                return self.send(401)
            if path == "/zamowienie":
                if not 1 <= int(data.get("miejsca", 0)) <= 4:
                    return self.send(400)
                rides.append((me, "3"))
                return self.send(200, {"idKierowcy": "3", "lat": 51.1, "lon": 17.0,
                                       "cel": [51.1, 17.03], "celKoncowy": [51.11, 17.04],
                                       "wolne_miejsca": 3})
            if path == "/wystawkomentarz":
                kid = str(data.get("idKier", ""))
                if not VULN and (me, kid) not in rides:
                    return self.send(403)
                tresc = str(data.get("tresc", ""))
                comments.append({
                    "idKier": kid,
                    "wystawiajacy": str(data.get("wystawiajacy")) if VULN else me,
                    "czasotrzymania": "2026-01-01 00:00:00",
                    "ocena": float(data.get("ocena", 0)),
                    "tresc": tresc if VULN else sanitize(tresc),
                })
                return self.send(200, "OK")
            if path == "/komentarze":
                kid = str(data.get("reqidkier", ""))
                if VULN and sql_injected(kid) == "bypass":
                    found = list(comments)
                else:
                    found = [c for c in comments if c["idKier"] == kid]
                return self.send(200, found, "text/html" if VULN else "application/json;charset=utf-8")
            return self.send(404)


if __name__ == "__main__":
    print(f"mock unter API ({MODE}) on :{PORT}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
