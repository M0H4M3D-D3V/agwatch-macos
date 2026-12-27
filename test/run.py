"""End-to-end test with made-up logins and sessions. Run: python3 test/run.py [KEEP_DIR]
Everything stays in a temporary folder and talks only to 127.0.0.1."""
import base64, json, os, shutil, sqlite3, subprocess, sys, tempfile, time, datetime
here = os.path.dirname(os.path.abspath(__file__)); sh = os.path.join(here, "..", "agwatch-macos")
T = sys.argv[1] if len(sys.argv) > 1 else tempfile.mkdtemp(); os.makedirs(T, exist_ok=True)
H, ST = f"{T}/agent home", f"{T}/state dir"; now = time.time(); fails = 0
def check(name, got, want):
    global fails; ok = got == want; fails += not ok
    print("ok  " if ok else "FAIL", name, "" if ok else f"got {got!r}, want {want!r}")
    if not ok and os.environ.get("GITHUB_ACTIONS"): print("::error title=%s::%s" % (name, f"got {got!r}, want {want!r}".replace("%", "%25").replace("\n", "%0A")))
def write(p, t):
    os.makedirs(os.path.dirname(p), exist_ok=True); open(p, "w").write(t)
def iso(t): return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.123Z")
D = lambda o: json.dumps(o, separators=(",", ":")) + "\n"
jwt = lambda exp: "h." + base64.urlsafe_b64encode(json.dumps({"exp": int(exp)}).encode()).decode().rstrip("=") + ".s"
def logins(exp):
    write(f"{H}/.claude/.credentials.json", D({"claudeAiOauth": {"accessToken": "tok-claude", "refreshToken": "NEVER-SEND", "expiresAt": int(exp * 1000)}}))
    write(f"{H}/.codex/auth.json", D({"tokens": {"access_token": jwt(exp), "refresh_token": "NEVER-SEND", "account_id": "acc"}}))
logins(now + 9999)
write(f"{H}/.local/share/opencode/auth.json", D({"zai-coding-plan": {"type": "api", "key": "zk"}, "opencode-go": {"type": "api", "key": "gk"}}))
# Two calls of 600k new input, 400k cached and 100k output, at the long-prompt rate.
long = json.load(open(f"{here}/../lib/pricing.json"))["pricing"]["gpt-6.2-sol"]["above"]
codex_cost = round(2 * (6e5 * long["input"] + 4e5 * long["cachedInput"] + 1e5 * long["output"]), 4)
def claude(mid, out, t=now - 5, cwd="/w/</script><b>p"):
    return D({"cwd": "/old", "message": {"model": "claude-opus-5-6", "id": mid, "type": "message", "role": "assistant", "content": [{"type": "text", "text": 'say "usage":{"input_tokens":999}'}],
        "usage": {"input_tokens": 1000000, "cache_creation_input_tokens": 1000000, "cache_read_input_tokens": 1000000, "output_tokens": out, "cache_creation": {"ephemeral_1h_input_tokens": 1000000, "ephemeral_5m_input_tokens": 0}}},
        "type": "assistant", "timestamp": iso(t), "cwd": cwd, "sessionId": "s1"})
cf = f"{H}/.claude/projects/p/a.jsonl"
write(cf, claude("msg_1", 10) + claude("msg_1", 100000) + claude("msg_old", 5, now - 40 * 86400) + '{"type":"user"}\n' + claude("msg_2", 1).rstrip("\n")[:-20])
tc = lambda total, t: D({"timestamp": iso(t), "type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {"input_tokens": total, "total_tokens": total},
    "last_token_usage": {"input_tokens": 1000000, "cached_input_tokens": 400000, "output_tokens": 100000}}, "rate_limits": {"limit_id": "codex", "primary": {"used_percent": 64.0, "window_minutes": 300, "resets_at": int(now + 5000)},
    "secondary": {"used_percent": 12.0, "window_minutes": 10080, "resets_at": int(now - 5)}}}})
write(f"{H}/.codex/sessions/2026/r.jsonl", D({"timestamp": iso(now), "type": "session_meta", "payload": {"id": "cx1", "cwd": "/w/codexproj"}})
    + D({"timestamp": iso(now), "type": "turn_context", "payload": {"cwd": "/w/codexproj", "model": "gpt-6.2-sol"}}) + tc(5, now - 4) + tc(5, now - 3) + tc(9, now - 2))
db = sqlite3.connect(f"{H}/.local/share/opencode/opencode.db")
db.executescript("create table message(id,session_id,time_created,data);create table session(id,project_id,directory);create table project(id,name);insert into session values('o1','g','/w/ocproj');insert into project values('g',null)")
db.execute("insert into message values('m1','o1',?,?)", (int(now * 1000) - 1000, json.dumps({"role": "assistant", "providerID": "x", "modelID": "gpt-t", "cost": 1.5, "tokens": {"input": 10, "output": 5, "reasoning": 2, "cache": {"read": 3, "write": 0}}})))
db.commit(); db.close()
if not shutil.which("sqlite3"):   # Linux box without the CLI: same query through Python's SQLite
    write(f"{T}/bin/sqlite3", '#!/usr/bin/env python3\nimport sqlite3,sys\nfor r in sqlite3.connect(sys.argv[-2],uri=True).execute(sys.argv[-1]): print("\\t".join(map(str,r)))\n')
    os.chmod(f"{T}/bin/sqlite3", 0o755)
write(f"{T}/config", f'AGENTS_HOME="{H}"\nEVIL=$(touch {T}/pwned)\n')
write(f"{T}/mode", "ok"); mode = lambda m: write(f"{T}/mode", m)
srv = subprocess.Popen([sys.executable, f"{here}/mock.py", f"{T}/port", f"{T}/mode", f"{T}/log"])
try:
    while not (os.path.exists(f"{T}/port") and open(f"{T}/port").read()): time.sleep(.05)
    env = dict(os.environ, AGWATCH_MACOS_STATE=ST, AGWATCH_MACOS_CONFIG=f"{T}/config", PATH=f"{T}/bin:" + os.environ["PATH"], AGWATCH_MACOS_MOCK="http://127.0.0.1:" + open(f"{T}/port").read())
    def run(cmd="collect"):
        r = subprocess.run(["bash", sh, cmd], env=env, capture_output=True, text=True)
        if r.returncode or r.stderr: print("exit", r.returncode, r.stderr)
        return json.load(open(f"{ST}/data.json")), r.stdout
    def age_attempts(sec=9999):    # pretend the last requests were this long ago
        subprocess.run(["perl", "-MStorable=retrieve,nstore", "-e", '$s=retrieve($ARGV[0]); for(values %{$s->{prov}}){$_->{tried}=time-$ARGV[1]; delete $_->{retry}} nstore($s,$ARGV[0])', f"{ST}/usage.db", str(sec)], check=True)
    before = {p: os.stat(p).st_mtime_ns for d, _, fs in os.walk(H) for p in [os.path.join(d, f) for f in fs]}
    d, out = run("check")
    P = {p["id"]: p for p in d["providers"]}; W = lambda i: [(l["label"], l["usedPercent"]) for l in P[i]["limits"]]
    check("anthropic", W("anthropic"), [("5 hour usage limit", 37), ("Weekly usage limit", 81), ("Weekly - Opus <b>x</b>", 93)])
    check("openai", W("openai"), [("5 hour usage limit", 21), ("Weekly usage limit", 42)])
    check("zai", W("zai"), [("5 hour usage limit", 11), ("Weekly usage limit", 22), ("Monthly web tools", 3)])
    check("opencode-go", W("opencode-go"), [("5 hour usage limit", 0), ("Weekly usage limit", 100), ("Monthly usage limit", 50)])
    check("refreshes every 5 minutes by default", (d["interval"], d["nextAt"] - d["checkedAt"]), (300, 300000))
    check("all ready", {p["state"] for p in d["providers"]}, {"ready"})
    check("title", open(f"{ST}/title.txt").read().split("\n")[1], "AN 93%!  OA 42%  Z 22%  OC 100%!")
    a = {r["name"]: r for r in d["ranges"]["30d"]["agent"]}
    check("claude: repeated line counted once", (a["Claude Code"]["calls"], round(a["Claude Code"]["cost"], 4)), (1, 14.2))
    check("codex: repeat skipped, cached not billed twice", (a["Codex"]["calls"], round(a["Codex"]["cost"], 4)), (2, codex_cost))
    check("opencode: own cost kept", (a["OpenCode"]["calls"], a["OpenCode"]["cost"], a["OpenCode"]["outputTokens"]), (1, 1.5, 7))
    check("projects", sorted(r["name"] for r in d["ranges"]["30d"]["project"]), ["codexproj", "ocproj", "script><b>p"])
    html = open(f"{ST}/panel.html").read()
    check("page data cannot close its script", (html.count("</script>"), "Opus <b>" in html), (1, False))
    check("agent files untouched", {p: os.stat(p).st_mtime_ns for d_, _, fs in os.walk(H) for p in [os.path.join(d_, f) for f in fs]}, before)
    check("config is not executed", os.path.exists(f"{T}/pwned"), False)
    check("state is private", [oct(os.stat(f"{ST}/{f}").st_mode & 0o77) for f in ("usage.db", "data.json", "panel.html")], ["0o0"] * 3)
    log = open(f"{T}/log").read(); check("refresh tokens never sent or stored", "NEVER-SEND" in log + html + open(f"{ST}/usage.db", errors="ignore").read(), False)
    check("access tokens never stored", "tok-claude" in html + open(f"{ST}/usage.db", errors="ignore").read(), False)
    n = log.count('"anthropic"'); run(); check("claude not asked again at once", open(f"{T}/log").read().count('"anthropic"'), n)
    asked = lambda: sorted(json.loads(l)["p"] for l in open(f"{T}/log")); n = asked()
    age_attempts(170); d, _ = run(); check("before 3 min nobody is asked, next check not delayed", (asked() == n, 125 <= d["nextAt"] / 1000 - time.time() <= 131), (True, True))
    age_attempts(185); run(); check("after 3 min all four are asked together", asked(), sorted(n + ["anthropic", "openai", "zai", "opencode-go"]))
    n = len(open(f"{T}/log").readlines()); run(); run(); check("rapid restarts ask nobody again", len(open(f"{T}/log").readlines()), n)
    write(cf, open(cf).read() + claude("msg_2", 1)[-21:]); d, _ = run()
    check("half-written line picked up later", d["ranges"]["30d"]["agent"][0]["calls"], 2)
    age_attempts(); mode("429"); d, _ = run(); P = {p["id"]: p for p in d["providers"]}
    check("429 keeps old numbers", (P["anthropic"]["state"], len(P["anthropic"]["limits"])), ("stale", 3))
    n = len(open(f"{T}/log").readlines()); d, _ = run(); check("429 backs off", len(open(f"{T}/log").readlines()), n)
    check("429 still shown as stale", d["providers"][0]["state"], "stale")
    age_attempts(); mode("odd"); d, _ = run(); check("unknown reply is reported", "recognises" in d["providers"][0]["message"], True)
    age_attempts(); mode("ok"); d, _ = run(); check("recovers", {p["state"] for p in d["providers"]}, {"ready"})
    logins(now - 10); shutil.rmtree(ST); n = len(open(f"{T}/log").readlines()); d, _ = run(); P = {p["id"]: p for p in d["providers"]}
    check("expired: codex falls back to session log", (P["openai"]["state"], [l["usedPercent"] for l in P["openai"]["limits"]]), ("stale", [64, 0]))
    check("expired: claude says what to do", (P["anthropic"]["state"], P["anthropic"]["message"]), ("error", "Login token expired. Open Claude Code once to renew it."))
    check("expired tokens are not sent", len(open(f"{T}/log").readlines()), n + 2)
    # The Claude login of a Mac: no file, only a Keychain item named after the folder.
    os.remove(f"{H}/.claude/.credentials.json"); mode("ok")
    import hashlib; item = "Claude Code-credentials-" + hashlib.sha256(f"{H}/.claude".encode()).hexdigest()[:8]
    good = json.dumps({"claudeAiOauth": {"accessToken": "tok-keychain", "expiresAt": int((now + 9999) * 1000)}})
    def keychain(script): write(f"{T}/bin/security", f'#!/bin/sh\necho "$3" >> {T}/items\n{script}\n'); os.chmod(f"{T}/bin/security", 0o755); write(f"{T}/items", "")
    claude_card = lambda d: [(p["state"], len(p["limits"])) for p in d["providers"] if p["id"] == "anthropic"]
    keychain(f"[ \"$3\" = '{item}' ] && echo '{good}' && exit 0; exit 44"); shutil.rmtree(ST); d, _ = run()
    check("keychain: login of this agents' home is used", (claude_card(d), "Bearer tok-keychain" in open(f"{T}/log").read()), ([("ready", 3)], True))
    check("keychain: token not stored", "tok-keychain" in open(f"{ST}/usage.db", errors="ignore").read() + open(f"{ST}/panel.html").read(), False)
    keychain(f"[ \"$3\" = 'Claude Code-credentials' ] && echo '{good}' && exit 0; exit 44"); shutil.rmtree(ST); d, _ = run()
    check("keychain: another folder's account is never used", (claude_card(d), open(f"{T}/items").read().split("\n")[:-1]), ([], [item]))
    real_home = env["HOME"]; env["HOME"] = H; shutil.rmtree(ST); d, _ = run(); env["HOME"] = real_home
    check("keychain: default folder uses the plain name", claude_card(d), [("ready", 3)])
    keychain("exit 51"); shutil.rmtree(ST); run(); run()
    check("keychain: a refusal is not asked again right away", open(f"{T}/items").read().count("credentials"), 1)
    os.makedirs(f"{ST}/lock"); write(f"{ST}/lock/pid", "999999"); t0 = open(f"{ST}/title.txt").read(); time.sleep(1.1); run()
    check("dead lock is cleared", open(f"{ST}/title.txt").read() != t0, True)
    check("menu bar skips providers without numbers", open(f"{ST}/title.txt").read().split("\n")[1], "OA 64%  Z 22%  OC 100%!")
    check("icon is a PNG", open(f"{ST}/icon.png", "rb").read()[:8], b"\x89PNG\r\n\x1a\n")
    logins(now + 9999); age_attempts(); _, out = run("swiftbar"); print(out)
finally: srv.kill()
print("FAILED" if fails else "all passed", fails); sys.exit(bool(fails))
