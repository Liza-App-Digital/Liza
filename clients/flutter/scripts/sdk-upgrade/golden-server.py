#!/usr/bin/env python3
"""Хост-сервер golden-БД обновления matrix SDK (задача 20 доски updateMatrix).

Генератор/харнесс бегут НА устройстве (iOS-сим, Android-эмулятор, Windows-VM) и
не видят файловую систему хоста — снимки и отчёты ходят сюда по HTTP:
  GET/PUT /golden/<схема>/<платформа>/<вариант>/<файл>  → GOLDEN_DB_ROOT (~/.liza-golden-db)
  PUT     /report/<имя>.json                            → --reports (test-results/golden-open/)
Слушает только 127.0.0.1 (Android — через `adb reverse`); для Windows-VM —
явный --bind <LAN-IP>. Пути — только [A-Za-z0-9._-] по сегментам, без «..».
"""
import argparse
import os
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SEG = re.compile(r"^[A-Za-z0-9._-]+$")


def safe_join(root, rel, depth):
    parts = rel.split("/")
    if len(parts) != depth or any(not SEG.match(x) or x in (".", "..") for x in parts):
        return None
    return os.path.join(root, *parts)


def make_handler(golden_root, reports):
    class H(BaseHTTPRequestHandler):
        def _target(self):
            path = self.path.split("?", 1)[0]
            if path.startswith("/golden/"):
                return safe_join(golden_root, path[len("/golden/"):], 4)
            if path.startswith("/report/") and self.command == "PUT":
                return safe_join(reports, path[len("/report/"):], 1)
            return None

        def _reply(self, code, body=b""):
            self.send_response(code)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            t = self._target()
            if t is None:
                return self._reply(400, b"bad path")
            if not os.path.isfile(t):
                return self._reply(404, b"not found")
            with open(t, "rb") as f:
                self._reply(200, f.read())

        def do_PUT(self):
            t = self._target()
            if t is None:
                return self._reply(400, b"bad path")
            n = int(self.headers.get("Content-Length") or 0)
            data = self.rfile.read(n)
            os.makedirs(os.path.dirname(t), exist_ok=True)
            tmp = t + ".part"
            with open(tmp, "wb") as f:
                f.write(data)
            os.chmod(tmp, 0o600)
            os.replace(tmp, t)
            sys.stderr.write("golden-server: записан %s (%d байт)\n" % (t, len(data)))
            self._reply(200, b"ok")

        def log_message(self, fmt, *args):
            pass

    return H


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bind", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--root", default=os.environ.get("GOLDEN_DB_ROOT", os.path.expanduser("~/.liza-golden-db")))
    ap.add_argument("--reports", required=True)
    a = ap.parse_args()
    os.makedirs(a.root, mode=0o700, exist_ok=True)
    os.makedirs(a.reports, exist_ok=True)
    srv = ThreadingHTTPServer((a.bind, a.port), make_handler(a.root, a.reports))
    sys.stderr.write("golden-server: %s:%d root=%s reports=%s\n" % (a.bind, a.port, a.root, a.reports))
    srv.serve_forever()


if __name__ == "__main__":
    main()
