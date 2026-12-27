"""Localhost stand-in for the providers. Usage: mock.py PORT_FILE MODE_FILE LOG_FILE"""
import datetime, http.server, json, sys, time
port_file, mode_file, log_file = sys.argv[1:]
iso = lambda s: datetime.datetime.fromtimestamp(time.time() + s, datetime.timezone.utc).isoformat()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        mode = open(mode_file).read().strip(); p = self.path[1:]; now = time.time()
        with open(log_file, "a") as f: f.write(json.dumps({"p": p, "h": dict(self.headers)}) + "\n")
        body = {
            "anthropic": {"five_hour": {"utilization": 1}, "limits": [
                {"kind": "session", "percent": 37, "resets_at": iso(7000), "scope": None},
                {"kind": "weekly_all", "percent": 81, "resets_at": iso(300000), "scope": None},
                {"kind": "weekly_scoped", "percent": 93, "resets_at": iso(300000), "scope": {"model": {"display_name": "Opus <b>x</b>"}}}]},
            "openai": {"rate_limit": {"primary_window": {"used_percent": 21, "limit_window_seconds": 18000, "reset_at": int(now + 9000)},
                "secondary_window": {"used_percent": 42, "limit_window_seconds": 604800, "reset_after_seconds": 200000}}},
            "zai": {"code": 200, "data": {"level": "pro", "limits": [
                {"type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 11, "nextResetTime": int((now + 5000) * 1000)},
                {"type": "CREDIT_LIMIT", "unit": 6, "number": 1, "percentage": 22, "nextResetTime": int((now + 90000) * 1000)},
                {"type": "TIME_LIMIT", "unit": 5, "number": 1, "percentage": 3}]}},
            "opencode-go": {"usage": {"rolling": {"status": "ok", "percent": 0, "resetsAt": iso(18000)},
                "weekly": {"status": "rate-limited", "percent": 100, "resetsAt": iso(400000)}, "monthly": {"status": "ok", "percent": 50, "resetsAt": iso(900000)}}},
        }.get(p, {})
        code = {"ok": 200, "429": 429, "401": 401, "odd": 200, "302": 302, "big": 200, "far": 200}.get(mode, 200)
        if mode == "far": body = json.loads(json.dumps(body), object_hook=lambda o: {k: 9999999999999999 if "reset" in k.lower() else v for k, v in o.items()})
        data = json.dumps(body if mode in ("ok", "far") else {"surprise": [1]}).encode()
        if mode == "big": data = json.dumps(dict(body, padding="x" * 3_000_000)).encode()
        special = {
            "noplan": {"zai": (200, {"code": 500, "msg": "\u5f53\u524d\u7528\u6237\u4e0d\u5b58\u5728coding plan", "success": False}), "openai": (200, {"plan_type": "free", "rate_limit": None}),
                       "anthropic": (200, {"five_hour": None, "seven_day": None}), "opencode-go": (403, {"type": "error", "error": {"type": "EntitlementError", "message": "OpenCode Go subscription required."}})},
            "denied": {"zai": (200, {"code": 401, "msg": "token expired or incorrect", "success": False}), "openai": (401, {"detail": "x"}), "opencode-go": (401, {}),
                       "anthropic": (403, {"error": {"type": "permission_error", "message": "OAuth token does not meet scope requirement user:profile"}})},
            "down": dict.fromkeys(("zai", "openai", "anthropic", "opencode-go"), (503, "<html>busy</html>")),
            "gone": dict.fromkeys(("zai", "openai", "anthropic", "opencode-go"), (404, {}))}.get(mode, {}).get(p)
        if special: code, data = special[0], json.dumps(special[1]).encode()
        self.send_response(code)
        if code == 302: self.send_header("Location", "/stolen")
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H); s.handle_error = lambda *a: None    # curl hangs up on oversized replies
open(port_file, "w").write(str(s.server_port)); s.serve_forever()
