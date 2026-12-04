#!/opt/homebrew/bin/python3
"""Calls the Runlayer Linear MCP server directly, with no Claude session in between: Runlayer
is the approved, org-owned path to Linear, and I sign in to it once as myself (OAuth + PKCE).
The token lives in the macOS Keychain and refreshes on its own.

  runlayer.py login                         one-time browser sign-in
  runlayer.py call TOOL [JSON] [--all KEY]  print the tool's result; --all follows `cursor`
                                            while `hasNextPage`, merging the KEY lists
Exits 2 when I need to sign in again, 1 on any other failure.
"""
import base64
import fcntl
import hashlib
import http.server
import json
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

BASE = "https://klaviyo.runlayer.com"
SERVER = "4e7eb8f4-ac01-4566-a56d-384d5f6a879f"  # Runlayer - Linear
MCP = f"{BASE}/api/v1/proxy/{SERVER}/mcp"
CLIENT_ID = "client_fdgfK9ULU5HaePoqBre_4Q"  # a public client (PKCE, no secret), registered for the inbox
REDIRECT = "http://127.0.0.1:8799/callback"
KEYCHAIN = ("-a", "inbox", "-s", "inbox-runlayer")
LOCK = Path.home() / ".local/state/inbox/runlayer.lock"  # one refresh at a time: refresh tokens rotate


class NeedsLogin(Exception):
    pass


def post_form(url, fields):
    req = urllib.request.Request(url, urllib.parse.urlencode(fields).encode(),
                                 {"Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def save(tok):
    tok["expires_at"] = time.time() + int(tok.get("expires_in") or 3600) - 120
    # Through `security -i` on stdin, so the token never shows in the process list.
    blob = base64.b64encode(json.dumps(tok).encode()).decode()
    subprocess.run(["security", "-i"], input=f"add-generic-password -U {' '.join(KEYCHAIN)} -w {blob}\n",
                   text=True, capture_output=True, check=True)


def stored():
    out = subprocess.run(["security", "find-generic-password", *KEYCHAIN, "-w"], capture_output=True, text=True)
    if out.returncode:
        raise NeedsLogin("not signed in to Runlayer")
    return json.loads(base64.b64decode(out.stdout.strip()))


def access_token(force_refresh=False):
    LOCK.parent.mkdir(parents=True, exist_ok=True)
    with open(LOCK, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        tok = stored()
        if force_refresh or time.time() > tok["expires_at"]:
            try:
                new = post_form(f"{BASE}/api/v1/oauth/token", {
                    "grant_type": "refresh_token", "refresh_token": tok["refresh_token"],
                    "client_id": CLIENT_ID, "resource": MCP})
            except urllib.error.HTTPError as e:
                if e.code in (400, 401):
                    raise NeedsLogin(f"Runlayer sign-in expired ({e.code})")
                raise
            new.setdefault("refresh_token", tok["refresh_token"])
            save(new)
            tok = new
        return tok["access_token"]


def login():
    verifier = secrets.token_urlsafe(64)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    state, got = secrets.token_urlsafe(16), {}

    class Callback(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            got.update({k: v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).items()})
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(b"Signed in to Runlayer for the inbox. You can close this tab.")

        def log_message(self, *a):
            pass

    srv = http.server.HTTPServer(("127.0.0.1", 8799), Callback)
    srv.timeout = 300
    subprocess.run(["open", f"{BASE}/api/v1/oauth/authorize?" + urllib.parse.urlencode({
        "response_type": "code", "client_id": CLIENT_ID, "redirect_uri": REDIRECT, "state": state,
        "code_challenge": challenge, "code_challenge_method": "S256", "resource": MCP,
        "scope": f"mcp:proxy:{SERVER}"})])
    print("Opened the Runlayer sign-in page in your browser; waiting up to 5 minutes.", flush=True)
    srv.handle_request()
    if got.get("state") != state or "code" not in got:
        sys.exit(f"sign-in failed: {got.get('error', 'no reply')} {got.get('error_description', '')}")
    save(post_form(f"{BASE}/api/v1/oauth/token", {
        "grant_type": "authorization_code", "code": got["code"], "redirect_uri": REDIRECT,
        "client_id": CLIENT_ID, "code_verifier": verifier, "resource": MCP}))
    print("Signed in.")


class Session:
    """One MCP session over streamable HTTP."""

    def __init__(self):
        self.token, self.id, self.next_id = access_token(), None, 0
        self.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                    "clientInfo": {"name": "inbox", "version": "1"}})
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def send(self, msg, retried=False):
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                   "Authorization": f"Bearer {self.token}"}
        if self.id:
            headers["Mcp-Session-Id"] = self.id
        try:
            with urllib.request.urlopen(urllib.request.Request(MCP, json.dumps(msg).encode(), headers), timeout=60) as r:
                self.id = r.headers.get("Mcp-Session-Id") or self.id
                return r.read().decode(), r.headers.get("Content-Type", "")
        except urllib.error.HTTPError as e:
            if e.code == 401 and not retried:  # revoked or expired early: refresh once
                self.token = access_token(force_refresh=True)
                return self.send(msg, retried=True)
            if e.code == 401:
                raise NeedsLogin("Runlayer rejected the token")
            raise

    def request(self, method, params):
        self.next_id += 1
        body, ctype = self.send({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params})
        replies = [json.loads(line[5:]) for line in body.splitlines() if line.startswith("data:")] \
            if "text/event-stream" in ctype else [json.loads(body)]
        reply = next((r for r in replies if r.get("id") == self.next_id), None)
        if reply is None:
            raise ValueError(f"no reply to {method}: {body[:200]}")
        if "error" in reply:
            raise ValueError(f"{method}: {reply['error'].get('message')}")
        return reply["result"]

    def call(self, tool, args):
        result = self.request("tools/call", {"name": tool, "arguments": args})
        text = "".join(c.get("text", "") for c in result.get("content") or [] if c.get("type") == "text")
        if result.get("isError"):
            raise ValueError(f"{tool}: {text[:300]}")
        return text


def call_all(session, tool, args, key):
    """Follow `cursor` while `hasNextPage`, merging the `key` lists."""
    items, args = [], dict(args)
    for _ in range(50):
        page = json.loads(session.call(tool, args))
        items += page.get(key) or []
        if not page.get("hasNextPage") or not page.get("cursor"):
            return {key: items}
        args["cursor"] = page["cursor"]
    raise ValueError(f"{tool}: more than 50 pages")


def main(argv):
    if argv[:1] == ["login"]:
        return login()
    if argv[:1] != ["call"] or len(argv) < 2:
        sys.exit(__doc__)
    tool, rest = argv[1], argv[2:]
    key = rest[rest.index("--all") + 1] if "--all" in rest else None
    rest = [a for i, a in enumerate(rest) if a != "--all" and (i == 0 or rest[i - 1] != "--all")]
    args = json.loads(rest[0]) if rest else {}
    try:
        s = Session()
        print(json.dumps(call_all(s, tool, args, key)) if key else s.call(tool, args))
    except NeedsLogin as e:
        print(f"{e}: run runlayer.py login", file=sys.stderr)
        sys.exit(2)
    except (urllib.error.URLError, ValueError, OSError) as e:
        print(f"runlayer: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main(sys.argv[1:])
