#!/usr/bin/env python3
"""Local OAuth popup fixture: no external requests, accounts or real credentials."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys
import json
import time


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        data = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if not self.path.startswith("/finish/account-") or data != b"account=fixture":
            self.send_error(400)
            return
        finish = "location.replace('about:blank')" if self.path.endswith("blank") else "window.close()"
        self.send_body(f"<title>Account callback</title><script>document.cookie='google_result=fixture; path=/; SameSite=Lax';{finish};</script>")

    def send_body(self, body):
        data = ("<!doctype html><meta charset=utf-8><style>body{font:18px system-ui;padding:40px;background:#fafafa;color:#222}</style>" + body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        if self.path == "/zane/comments":
            assert self.headers.get("X-Figma-Token") == "fixture-token"
            data = json.dumps({"comments": [{"id": "root", "message": "Fix alignment", "parent_id": "", "user": {"handle": "Alice"}, "created_at": "2026-01-01T00:00:00Z", "resolved_at": None}, {"id": "reply", "parent_id": "root", "message": "Agreed", "user": {"handle": "Bob"}}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        mode = "blank" if "blank" in self.path else "close"
        if self.path.startswith("/session/account-"):
            time.sleep(1.5)
            self.send_body("session established")
            return
        if self.path.startswith("/choose/account-"):
            body = f"""<title>ACCOUNT CHOOSER</title>
              <script>document.addEventListener('click',event=>console.log('Account click: '+event.target.tagName+' trusted='+event.isTrusted));</script>
              <form method="post" action="/finish/account-{mode}">
                <button name="account" value="fixture" style="position:fixed;left:40px;top:40px;width:280px;height:56px"
                  onclick="if(!event.isTrusted || innerWidth &lt; 400 || innerHeight &lt; 300){{event.preventDefault();document.title='Invalid account input viewport';}}">Fixture Google account</button>
              </form>"""
        elif self.path.startswith("/start/account-"):
            body = f"""<title>ACCOUNT START</title>
              <button id="signin" style="position:fixed;left:40px;top:40px;width:280px;height:56px">Sign in with Google</button>
              <script>
                const signedIn = document.cookie.includes('signed_in=yes');
                if (signedIn && localStorage.getItem('handoff') === 'yes') document.title = 'AUTH PASS';
                else if (sessionStorage.getItem('exchange')) document.title = 'AUTH INTERRUPTED';
                else document.querySelector('#signin').onclick = event => {{
                  if (!event.isTrusted) {{ document.title = 'Untrusted sign-in click'; return; }}
                  const popup = window.open('/choose/account-{mode}', 'sign-in');
                  if (!popup) {{ document.title = 'Popup blocked'; return; }}
                  document.title = 'Waiting for account';
                  const poll = setInterval(async () => {{
                    if (!document.cookie.includes('google_result=fixture')) return;
                    clearInterval(poll);
                    document.cookie = 'google_result=; Max-Age=0; path=/';
                    sessionStorage.setItem('exchange', 'started');
                    await fetch('/session/account-{mode}');
                    document.cookie = 'signed_in=yes; path=/; SameSite=Lax';
                    localStorage.setItem('handoff', 'yes');
                    location.reload();
                  }}, 250);
                }};
              </script>"""
        elif self.path.startswith("/profile"):
            role = "zane" if "role=zane" in self.path else "main"
            body = f"<title>PROFILE READY</title><script>document.cookie='presence_role={role}; path=/; SameSite=Lax';</script>"
        elif self.path.startswith("/notifications"):
            body = """<title>Notification check</title><h1>Notification check</h1><p id="status">Waiting…</p><script>
              setTimeout(async () => {
                const permission = await Notification.requestPermission();
                if (permission === 'granted') {
                  window.probe = new Notification('Figma GTK notification diagnostic', {body: 'Private test bus only'});
                  document.title = 'AUTH PASS'; document.querySelector('#status').textContent = 'Notification permission granted and notification sent.';
                } else document.title = 'Notification permission failed';
              }, 300);
            </script>"""
        elif self.path.startswith("/popup"):
            finish = "location.replace('about:blank')" if mode == "blank" else "window.close()"
            body = f"""<title>Local sign-in</title><p>Completing local sign-in…</p>
              <script>setTimeout(() => {{
                document.cookie = 'signed_in=yes; path=/; SameSite=Lax';
                if (window.opener) {{
                  window.opener.postMessage('done', location.origin);
                }}
                {finish};
              }}, 300);</script>"""
        else:
            body = f"""<title>Local sign-in check</title><h1>Home</h1><p id="status">Opening local sign-in…</p>
              <script>
                console.log('fixture loaded');
                window.addEventListener('message', event => {{
                  if (event.origin === location.origin && event.data === 'done') {{ localStorage.setItem('handoff', 'yes'); location.reload(); }}
                }});
                if (document.cookie.includes('signed_in=yes') && localStorage.getItem('handoff') === 'yes') {{
                  document.title = 'AUTH PASS'; document.querySelector('#status').textContent = 'Signed in. Opener, cookie and Home refresh passed.';
                }} else setTimeout(() => console.log('popup opened: ' + !!window.open('/popup/{mode}', 'sign-in')), 200);
              </script>"""
        self.send_body(body)

    def log_message(self, *_):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()
