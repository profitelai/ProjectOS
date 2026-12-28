"""ProjectOS web server: a password, a few JSON calls over files.py and one page."""
import hmac
import json
import os
import secrets
import shutil
import sys
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlsplit

import assistant
import files

WEB =os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "web")
PAGES = {"/": ("index.html", "text/html"), "/app.js": ("app.js", "text/javascript"),
         "/style.css": ("style.css", "text/css")}
SECURITY = {
    "Content-Security-Policy": "default-src 'self'; base-uri 'none'; form-action 'self'",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
    "Cache-Control": "no-store",
}
SYSTEM_MOUNTS = ("/proc", "/sys", "/dev", "/etc", "/run", "/tmp", "/app", "/var/log", "/var/run")
MAX_BODY = 2 * 1024 * 1024
MAX_TRIES, LOCK_SECONDS = 5, 60
SESSION_SECONDS = 7 * 24 * 3600
MIN_PASSWORD = 8


def mounted_shares(mountinfo):
    """The folders the NAS handed to this container, named after their last part."""
    points = set()
    for line in mountinfo.splitlines():
        parts = line.split()
        if len(parts) < 5:
            continue
        point = parts[4].replace("\\040", " ")
        if point != "/" and not any(point == s or point.startswith(s + "/") for s in SYSTEM_MOUNTS):
            points.add(point)
    shares = {}
    for point in sorted(points):
        stem = os.path.basename(point)
        name, number = stem, 1
        while name in shares:
            number += 1
            name = f"{stem} ({number})"
        shares[name] = point
    return shares


def configured_shares(environment, mountinfo):
    named = environment.get("PROJECTOS_SHARES", "")
    if not named:
        return mounted_shares(mountinfo)
    pairs = (item.split("=", 1) for item in named.split(";") if "=" in item)
    return {name.strip(): path.strip() for name, path in pairs}


class Jobs:
    """One copy at a time, the rest wait in line."""

    def __init__(self):
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.states = {}

    def start(self, work):
        job = uuid.uuid4().hex
        state = {"state": "waiting", "done": 0, "total": 0, "name": ""}
        self.states[job] = state

        def progress(done, total, name):
            state.update(done=done, total=total, name=name)

        def run():
            state["state"] = "running"
            try:
                state.update(result=work(progress), state="done")
            except files.Refused as refused:
                state.update(error=str(refused), state="failed")
            except Exception as problem:  # the job thread must always report an end
                print(f"job failed: {problem!r}", file=sys.stderr, flush=True)
                state.update(error="Something went wrong. See the app log.", state="failed")

        self.pool.submit(run)
        return job


class App:
    def __init__(self, roots, password):
        self.roots, self.password = roots, password
        self.jobs = Jobs()
        self.claude = assistant.find_cli(os.environ)
        self.asking = threading.Lock()
        self.sessions = {}
        self.lock = threading.Lock()
        self.failures, self.locked_until = 0, 0.0

    def sign_in(self, password):
        """Returns (status, session token or None)."""
        with self.lock:
            if time.monotonic() < self.locked_until:
                return 429, None
            if not isinstance(password, str) or not hmac.compare_digest(password.encode(), self.password.encode()):
                self.failures += 1
                if self.failures >= MAX_TRIES:
                    self.failures, self.locked_until = 0, time.monotonic() + LOCK_SECONDS
                return 401, None
            self.failures = 0
            token = secrets.token_urlsafe(32)
            self.sessions[token] = time.monotonic() + SESSION_SECONDS
            return 200, token

    def signed_in(self, token):
        return self.sessions.get(token, 0) > time.monotonic()


def _names(body, key):
    value = body.get(key)
    if not isinstance(value, list) or not value or not all(isinstance(v, str) for v in value):
        raise files.Refused("Nothing is ticked.")
    return value


def _text(body, key):
    value = body.get(key)
    if not isinstance(value, str):
        raise files.Refused("The request is not complete.")
    return value


def _copy(app, body, move):
    sources, destination = _names(body, "sources"), _text(body, "destination")
    newer = body.get("newerOnly", True) is not False
    return 202, {"job": app.jobs.start(lambda progress: files.transfer(
        app.roots, sources, destination, move=move, newer_only=newer, progress=progress))}


def _zip(app, body):
    sources, destination = _names(body, "sources"), _text(body, "destination")
    return 202, {"job": app.jobs.start(lambda progress: {"zip": files.make_zip(app.roots, sources, destination)})}


def _delete(app, body):
    return 200, {"removed": files.remove(app.roots, _names(body, "paths"))}


def _mkdir(app, body):
    files.make_folder(app.roots, _text(body, "path"), _text(body, "name"))
    return 200, {}


def _ask(app, body):
    if not app.asking.acquire(blocking=False):
        raise files.Refused("Claude is still answering the last question.")
    try:
        return 200, assistant.ask(app.roots, app.claude, body, os.environ)
    finally:
        app.asking.release()


POSTS = {"/api/copy": lambda a, b: _copy(a, b, False), "/api/move": lambda a, b: _copy(a, b, True),
         "/api/zip": _zip, "/api/delete": _delete, "/api/mkdir": _mkdir, "/api/ask": _ask}


def _list(app, query):
    path = query.get("path", "")
    body = {"path": path, "items": files.listing(app.roots, path)}
    if path:
        usage = shutil.disk_usage(app.roots.real(path))
        body.update(free=usage.free, space=usage.total)
    return 200, body


def _job(app, query):
    state = app.jobs.states.get(query.get("id", ""))
    return (200, dict(state)) if state else (404, {"error": "That job is gone."})


GETS = {"/api/list": _list, "/api/job": _job,
        "/api/claude": lambda app, query: (200, {"available": bool(app.claude)}),
        "/api/find": lambda app, query: (200, {"found": files.find(app.roots, query.get("q", ""))})}


class Handler(BaseHTTPRequestHandler):
    app: App
    server_version = "ProjectOS"
    sys_version = ""
    timeout = 60

    def log_message(self, *args):
        pass  # request lines carry folder names; keep them out of the NAS log

    def reply(self, status, body, kind="application/json", extra=()):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        for name, value in {"Content-Type": kind, "Content-Length": str(len(data)), **SECURITY, **dict(extra)}.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def token(self):
        cookie = SimpleCookie(self.headers.get("Cookie", "")).get("projectos")
        return cookie.value if cookie else ""

    def answer(self, work):
        try:
            self.reply(*work())
        except files.Refused as refused:
            self.reply(400, {"error": str(refused)})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as problem:  # never send the details to the browser
            print(f"request failed: {problem!r}", file=sys.stderr, flush=True)
            self.reply(500, {"error": "Something went wrong. See the app log."})

    def do_GET(self):
        url = urlsplit(self.path)
        query = {key: values[0] for key, values in parse_qs(url.query).items()}
        if url.path in PAGES:
            name, kind = PAGES[url.path]
            with open(os.path.join(WEB, name), "rb") as handle:
                return self.reply(200, handle.read(), kind + "; charset=utf-8")
        if not url.path.startswith("/api/"):
            return self.reply(404, {"error": "Not found."})
        if not self.app.signed_in(self.token()):
            return self.reply(401, {"error": "Sign in first."})
        if url.path == "/api/download":
            return self.download(query.get("path", ""))
        if url.path not in GETS:
            return self.reply(404, {"error": "Not found."})
        self.answer(lambda: GETS[url.path](self.app, query))

    def download(self, virtual):
        try:
            path = self.app.roots.real(virtual)
            if not os.path.isfile(path):
                raise files.Refused("Only a file can be downloaded.")
            with open(path, "rb") as handle:
                self.send_response(200)
                headers = {"Content-Type": "application/octet-stream",
                           "Content-Length": str(os.fstat(handle.fileno()).st_size),
                           "Content-Disposition": "attachment; filename*=UTF-8''" + quote(os.path.basename(path)),
                           **SECURITY}
                for name, value in headers.items():
                    self.send_header(name, value)
                self.end_headers()
                shutil.copyfileobj(handle, self.wfile)
        except files.Refused as refused:
            self.reply(400, {"error": str(refused)})
        except OSError:
            self.close_connection = True

    def do_POST(self):
        path = urlsplit(self.path).path
        if self.headers.get("X-ProjectOS") != "1":
            return self.reply(403, {"error": "That request did not come from ProjectOS."})
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 <= length <= MAX_BODY:
                raise ValueError
            body = json.loads(self.rfile.read(length) or b"{}")
            if not isinstance(body, dict):
                raise ValueError
        except ValueError:
            return self.reply(400, {"error": "The request could not be read."})
        if path == "/api/login":
            return self.login(body)
        if not self.app.signed_in(self.token()):
            return self.reply(401, {"error": "Sign in first."})
        if path not in POSTS:
            return self.reply(404, {"error": "Not found."})
        self.answer(lambda: POSTS[path](self.app, body))

    def login(self, body):
        status, token = self.app.sign_in(body.get("password"))
        if token:
            cookie = f"projectos={token}; HttpOnly; SameSite=Strict; Path=/; Max-Age={SESSION_SECONDS}"
            return self.reply(200, {}, extra=[("Set-Cookie", cookie)])
        message = "Too many tries. Wait a minute." if status == 429 else "Wrong password."
        self.reply(status, {"error": message})


def create_server(roots, password, host, port):
    handler = type("BoundHandler", (Handler,), {"app": App(roots, password)})
    return ThreadingHTTPServer((host, port), handler)


def main():
    password = os.environ.get("PROJECTOS_PASSWORD", "")
    if len(password) < MIN_PASSWORD:
        sys.exit(f"Set PROJECTOS_PASSWORD to at least {MIN_PASSWORD} characters.")
    mountinfo = ""
    if os.path.exists("/proc/self/mountinfo"):
        with open("/proc/self/mountinfo") as handle:
            mountinfo = handle.read()
    shares = configured_shares(os.environ, mountinfo)
    if not shares:
        sys.exit("No folders were given to ProjectOS. Choose them in the app's settings.")
    port = int(os.environ.get("PROJECTOS_PORT", "8765"))
    server = create_server(files.Roots(shares), password, os.environ.get("PROJECTOS_HOST", "0.0.0.0"), port)
    print(f"ProjectOS on port {port} with {len(shares)} shared folder(s)", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
