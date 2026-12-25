#!/usr/bin/env python3
# The player test's file server (stdlib only): /<rule>/<run>/<episode>.mkv answers by its rule, and /_asks/<run> says which
# episodes that run was asked for and when. One source body. Many apertures. No compulsory simultaneity.
import json, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA = open(sys.argv[1], "rb").read()
lock = threading.Lock()
asks = {}      # run → [(episode, seconds)]
busy_from = {}


def status(rule, run, ep, n):
    """the answer to episode ep's n-th ask: a status (200: the file), and a Retry-After or None"""
    if rule.startswith("all"): return int(rule[3:]), None
    if rule == "once": return (404 if n == 1 else 200), None
    if rule == "next": return (200 if ep == 1 else 404), None
    if rule == "busy": return (429 if n <= 2 else 200), None
    if rule == "after": return (429 if n == 1 else 200), "3"
    if rule == "hour": return 429, "3600"
    if rule == "midgone": return (429 if n >= 5 else 200), None
    if rule == "mid":
        if n >= 5:
            t = busy_from.setdefault(run, time.monotonic())
            if time.monotonic() - t < 5: return 429, None
        return 200, None
    if rule == "hang":
        if n == 1: time.sleep(25)
        return 200, None
    return 200, None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def say(self, code, body=b"", **heads):
        self.send_response(code)
        for k, v in heads.items(): self.send_header(k.replace("_", "-"), v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)
    def do_HEAD(self): self.do_GET()
    def do_GET(self):
        try:
            p = self.path.split("?")[0].split("/")
            if p[1] == "_asks":
                with lock: body = json.dumps(asks.get(p[2], [])).encode()
                return self.say(200, body)
            rule, run, ep = p[1], p[2], int(p[3].split(".")[0])
            with lock:
                l = asks.setdefault(run, [])
                l.append((ep, time.monotonic()))
                n = sum(1 for e, _ in l if e == ep)
            code, after = status(rule, run, ep, n)
            if code != 200: return self.say(code, **({"Retry_After": after} if after else {}))
            a, b = 0, len(DATA) - 1
            rh = self.headers.get("Range")
            if rh and rh.startswith("bytes="):
                x, y = rh[6:].split(",")[0].split("-")
                a = int(x); b = min(b, int(y)) if y else b
                return self.say(206, DATA[a:b + 1], Content_Type="video/x-matroska", Content_Range="bytes %d-%d/%d" % (a, b, len(DATA)))
            self.say(200, DATA, Content_Type="video/x-matroska")
        except OSError:
            self.close_connection = True


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128


srv = Server(("127.0.0.1", 0), Handler)
print("PORT %d" % srv.server_address[1], flush=True)
srv.serve_forever()
