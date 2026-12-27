"""End-to-end test with made-up logins and sessions. Run: python3 test/run.py [KEEP_DIR]
Everything stays in a temporary folder and talks only to 127.0.0.1."""
import base64, json, os, shutil, sqlite3, subprocess, sys, tempfile, time, datetime
here = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, here); sys.dont_write_bytecode = True
import sandbox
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
    return D({"cwd": "/old", "message": {"model": "claude-opus-5-6", "id": mid, "type": "message", "role": "assistant", "content": [{"type": "text", "text": 'say CANARY-PROMPT "usage":{"input_tokens":999}'}],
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
tools = {"security": f"{T}/bin/security"}
if not os.path.exists("/usr/bin/sqlite3"):   # Linux box without the CLI: same query through Python's SQLite
    tools["sqlite3"] = f"{T}/bin/sqlite3"
    write(f"{T}/bin/sqlite3", '#!/usr/bin/env python3\nimport sqlite3,sys\nfor r in sqlite3.connect(sys.argv[-2],uri=True).execute(sys.argv[-1]): print("\\t".join(map(str,r)))\n')
    os.chmod(f"{T}/bin/sqlite3", 0o755)
write(f"{T}/config", f'AGENTS_HOME="{H}"\nEVIL=$(touch {T}/pwned)\n')
write(f"{T}/mode", "ok"); mode = lambda m: write(f"{T}/mode", m)
srv = subprocess.Popen([sys.executable, f"{here}/mock.py", f"{T}/port", f"{T}/mode", f"{T}/log"])
try:
    while not (os.path.exists(f"{T}/port") and open(f"{T}/port").read()): time.sleep(.05)
    mock = "http://127.0.0.1:" + open(f"{T}/port").read()
    sh = sandbox.copy(f"{T}/app", tools=tools, mock=mock) + "/agwatch-macos"
    write(f"{T}/user/.sqliterc", ".mode box\n.headers on\n")    # settings of the user's own sqlite3 must not matter
    env = dict(os.environ, AGWATCH_MACOS_STATE=ST, AGWATCH_MACOS_CONFIG=f"{T}/config", HOME=f"{T}/user")
    def both(): return "".join(open(f"{ST}/{f}", errors="ignore").read() for f in ("usage.tsv", "limits.json"))
    def run(cmd="collect"):
        r = subprocess.run(["bash", sh, cmd], env=env, capture_output=True, text=True, timeout=30)
        if r.returncode or r.stderr: check("collector ends without an error or warning", (r.returncode, r.stderr[-400:]), (0, ""))
        return json.load(open(f"{ST}/data.json")), r.stdout
    def age_attempts(sec=9999):    # pretend the last requests were this long ago
        d = json.load(open(f"{ST}/limits.json"))
        for p in d["prov"].values(): p["tried"] = int(time.time()) - sec; p.pop("retry", None)
        json.dump(d, open(f"{ST}/limits.json", "w"))
    before = {p: os.stat(p).st_mtime_ns for d, _, fs in os.walk(H) for p in [os.path.join(d, f) for f in fs]}
    d, out = run("check")
    P = {p["id"]: p for p in d["providers"]}; W = lambda i: [(l["label"], l["usedPercent"]) for l in P[i]["limits"]]
    check("anthropic", W("anthropic"), [("5 hour usage limit", 37), ("Weekly usage limit", 81), ("Weekly - Opus <b>x</b>", 93)])
    check("openai", W("openai"), [("5 hour usage limit", 21), ("Weekly usage limit", 42)])
    check("zai", W("zai"), [("5 hour usage limit", 11), ("Weekly usage limit", 22), ("Monthly web tools", 3)])
    check("opencode-go", W("opencode-go"), [("5 hour usage limit", 0), ("Weekly usage limit", 100), ("Monthly usage limit", 50)])
    check("refreshes every 5 minutes by default", (d["interval"], d["nextAt"] - d["checkedAt"]), (300, 300000))
    check("menu bar, hover text", open(f"{ST}/title.txt").read().split("\n")[4:-1], ["Anthropic: 5 hour 37%, Weekly 81%, Weekly - Opus <b>x</b> 93%", "OpenAI: 5 hour 21%, Weekly 42%", "Z.AI: 5 hour 11%, Weekly 22%, Monthly web tools 3%", "OpenCode Go: 5 hour 0%, Weekly 100%, Monthly 50%"])
    check("all ready", {p["state"] for p in d["providers"]}, {"ready"})
    check("title", open(f"{ST}/title.txt").read().split("\n")[1], "AN 37%!  OA 21%  Z 11%  OC 0%!")
    a = {r["name"]: r for r in d["ranges"]["30d"]["agent"]}
    check("claude: repeated line counted once", (a["Claude Code"]["calls"], round(a["Claude Code"]["cost"], 4)), (1, 14.2))
    check("codex: repeat skipped, cached not billed twice", (a["Codex"]["calls"], round(a["Codex"]["cost"], 4)), (2, codex_cost))
    check("opencode: own cost kept", (a["OpenCode"]["calls"], a["OpenCode"]["cost"], a["OpenCode"]["outputTokens"]), (1, 1.5, 7))
    check("projects", sorted(r["name"] for r in d["ranges"]["30d"]["project"]), ["codexproj", "ocproj", "script><b>p"])
    html = open(f"{ST}/panel.html").read()
    check("page data cannot close its script", (html.count("</script>"), "Opus <b>" in html), (1, False))
    check("agent files untouched", {p: os.stat(p).st_mtime_ns for d_, _, fs in os.walk(H) for p in [os.path.join(d_, f) for f in fs]}, before)
    check("config is not executed", os.path.exists(f"{T}/pwned"), False)
    check("state is private", [oct(os.stat(f"{ST}/{f}").st_mode & 0o77) for f in ("usage.tsv", "limits.json", "data.json", "panel.html")], ["0o0"] * 4)
    log = open(f"{T}/log").read(); check("refresh tokens never sent or stored", "NEVER-SEND" in log + html + both(), False)
    check("access tokens never stored", "tok-claude" in html + both(), False)
    sent = [json.loads(l) for l in log.splitlines()]
    check("only the needed headers are sent", sorted({h.lower() for s in sent for h in s["h"]}), ["accept", "anthropic-beta", "authorization", "chatgpt-account-id", "host", "user-agent"])
    check("each login goes to its own provider only", {s["p"]: s["h"]["Authorization"].split(".")[0] for s in sent}, {"anthropic": "Bearer tok-claude", "openai": "Bearer h", "zai": "Bearer zk", "opencode-go": "Bearer gk"})
    leaks = ["CANARY", "codexproj", "ocproj", "script", "cx1", "msg_1", "/w/"]
    check("nothing from the sessions is sent", [x for x in leaks if x in log], [])
    check("prompts are not stored either", "CANARY" in html + both(), False)
    n = log.count('"anthropic"'); run(); check("claude not asked again at once", open(f"{T}/log").read().count('"anthropic"'), n)
    asked = lambda: sorted(json.loads(l)["p"] for l in open(f"{T}/log")); n = asked()
    age_attempts(170); d, _ = run(); check("before 3 min nobody is asked, next check not delayed", (asked() == n, 125 <= d["nextAt"] / 1000 - time.time() <= 131), (True, True))
    age_attempts(185); run(); check("after 3 min all four are asked together", asked(), sorted(n + ["anthropic", "openai", "zai", "opencode-go"]))
    n = len(open(f"{T}/log").readlines()); run(); run(); check("rapid restarts ask nobody again", len(open(f"{T}/log").readlines()), n)
    write(cf, open(cf).read() + claude("msg_2", 1)[-21:]); d, _ = run()
    check("half-written line picked up later", d["ranges"]["30d"]["agent"][0]["calls"], 2)
    age_attempts(); mode("429"); d, _ = run(); P = {p["id"]: p for p in d["providers"]}
    check("429 keeps old numbers", (P["anthropic"]["state"], len(P["anthropic"]["limits"])), ("busy", 3))
    check("a failed request leaves no login behind", [f for f in os.listdir(ST) if any(k in open(f"{ST}/{f}", errors="ignore").read() for k in ("tok-claude", "NEVER-SEND", "\"zk\"", "\"gk\""))], [])
    n = len(open(f"{T}/log").readlines()); d, _ = run(); check("429 backs off", len(open(f"{T}/log").readlines()), n)
    check("429 still shown as paused", (d["providers"][0]["state"], d["providers"][0]["tone"], d["providers"][0]["short"]), ("busy", "warn", "Paused"))
    age_attempts(); mode("odd"); d, _ = run(); check("unknown reply is reported", {p["short"] for p in d["providers"]}, {"Not readable"})
    age_attempts(); mode("far"); d, _ = run(); check("impossible reset times are dropped", {l["resetAt"] for p in d["providers"] for l in p["limits"]}, {None})
    age_attempts(); mode("302"); n = open(f"{T}/log").read().count("stolen"); d, _ = run()
    check("redirects are not followed", (open(f"{T}/log").read().count("stolen") - n, d["providers"][0]["short"]), (0, "Not readable"))
    age_attempts(); mode("big"); d, _ = run(); check("an oversized reply is dropped", {p["state"] for p in d["providers"]}, {"unknown"})
    shorts = lambda d: {p["id"]: (p["short"], p["tone"], len(p["limits"])) for p in d["providers"]}
    age_attempts(); mode("down"); d, _ = run(); check("provider has a problem: old numbers stay", set(shorts(d).values()), {("Unavailable", "warn", 3), ("Unavailable", "warn", 2)})
    check("and the message names it", d["providers"][0]["message"], "Anthropic has a problem right now (HTTP 503). The next refresh tries again.")
    age_attempts(); mode("denied"); d, _ = run(); check("sign-in not accepted", {k: v[:2] for k, v in shorts(d).items()}, {"anthropic": ("No access", "warn"), "openai": ("Sign-in rejected", "warn"), "zai": ("Sign-in rejected", "warn"), "opencode-go": ("Sign-in rejected", "warn")})
    age_attempts(); mode("noplan"); d, _ = run(); check("no plan is a fact, not an error", shorts(d), {k: ("No plan", "quiet", 0) for k in ("anthropic", "openai", "zai", "opencode-go")})
    check("providers not in use stay out of the menu bar", open(f"{ST}/title.txt").read().split("\n")[1], "")
    write(f"{H}/.local/share/opencode/auth.json", D({"zai-coding-plan": {"type": "api", "key": "zk2"}, "opencode-go": {"type": "api", "key": "gk"}})); mode("ok"); d, _ = run()
    check("a new key is tried at once, the others wait", {k: v[0] for k, v in shorts(d).items()}, {"zai": "", "anthropic": "No plan", "openai": "No plan", "opencode-go": "No plan"})
    write(f"{H}/.local/share/opencode/auth.json", D({"zai-coding-plan": {"type": "api", "key": "zk"}, "opencode-go": {"type": "api", "key": "gk"}}))
    dead = sandbox.copy(f"{T}/dead", tools=tools, mock="http://127.0.0.1:1") + "/agwatch-macos"; age_attempts()
    subprocess.run(["bash", dead, "collect"], env=env, check=True); d = json.load(open(f"{ST}/data.json")); check("no network", {p["short"] for p in d["providers"]}, {"Offline"})
    age_attempts(); mode("ok"); d, _ = run(); check("recovers", {p["state"] for p in d["providers"]}, {"ready"})
    logins(now - 10); shutil.rmtree(ST); n = len(open(f"{T}/log").readlines()); d, _ = run(); P = {p["id"]: p for p in d["providers"]}
    check("expired: codex falls back to session log", (P["openai"]["state"], [l["usedPercent"] for l in P["openai"]["limits"]]), ("expired", [64]))
    check("expired: claude says what to do", (P["anthropic"]["state"], P["anthropic"]["message"]), ("expired", "Use Claude Code once to renew it."))
    check("expired tokens are not sent", len(open(f"{T}/log").readlines()), n + 2)
    # The Claude login of a Mac: no file, only a Keychain item named after the folder.
    os.remove(f"{H}/.claude/.credentials.json"); mode("ok")
    import hashlib; item = "Claude Code-credentials-" + hashlib.sha256(f"{H}/.claude".encode()).hexdigest()[:8]
    good = json.dumps({"claudeAiOauth": {"accessToken": "tok-keychain", "expiresAt": int((now + 9999) * 1000)}})
    def keychain(script): write(f"{T}/bin/security", f'#!/bin/sh\necho "$3" >> {T}/items\n{script}\n'); os.chmod(f"{T}/bin/security", 0o755); write(f"{T}/items", "")
    claude_card = lambda d: [(p["state"], len(p["limits"])) for p in d["providers"] if p["id"] == "anthropic"]
    keychain(f"[ \"$3\" = '{item}' ] && echo '{good}' && exit 0; exit 44"); shutil.rmtree(ST); d, _ = run()
    check("keychain: login of this agents' home is used", (claude_card(d), "Bearer tok-keychain" in open(f"{T}/log").read()), ([("ready", 3)], True))
    check("keychain: token not stored", "tok-keychain" in both() + open(f"{ST}/panel.html").read(), False)
    keychain(f"[ \"$3\" = 'Claude Code-credentials' ] && echo '{good}' && exit 0; exit 44"); shutil.rmtree(ST); d, _ = run()
    check("keychain: another folder's account is never used", (claude_card(d), open(f"{T}/items").read().split("\n")[:-1]), ([("signed_out", 0)], [item]))
    real_home = env["HOME"]; env["HOME"] = H; shutil.rmtree(ST); d, _ = run(); env["HOME"] = real_home
    check("keychain: default folder uses the plain name", claude_card(d), [("ready", 3)])
    keychain("exit 51"); shutil.rmtree(ST); run(); d, _ = run(); check("keychain: a refusal is explained", (claude_card(d), d["providers"][0]["short"]), ([("keychain", 0)], "No access"))
    check("keychain: a refusal is not asked again right away", open(f"{T}/items").read().count("credentials"), 1)
    # Lines nobody expects. Each used to stop the collector or to spoil its cache.
    base_calls = d["ranges"]["30d"]["usage"]["calls"]; cx = f"{H}/.codex/sessions/2026/odd.jsonl"; line = lambda p, **k: D(dict({"timestamp": iso(now - 1), "type": "event_msg", "payload": p}, **k))
    info = {"total_token_usage": {"total_tokens": 77}, "last_token_usage": {"input_tokens": 10**25, "cached_input_tokens": 0, "output_tokens": 1}}
    write(cx, line(["token_count"]) + line({"type": "token_count", "rate_limits": "x", "info": None}) + line({"type": "token_count", "rate_limits": {"primary": [1], "secondary": "y"}})
        + line({"type": "token_count", "rate_limits": {"primary": {"used_percent": 5, "window_minutes": 300, "resets_at": "RESET"}}, "info": info}).replace('"RESET"', "1e999") + D({"type": "turn_context", "payload": 3}) + "{broken\n")
    write(f"{H}/.claude/projects/p/odd.jsonl", claude("msg_big", 5, cwd="/w/caf\u00e9").replace('"input_tokens":1000000,"cache', '"input_tokens":' + "9" * 25 + ',"cache').replace("\\u00e9", "\u00e9"))
    con = sqlite3.connect(f"{H}/.local/share/opencode/opencode.db")
    for i, (inp, cost, created) in enumerate([(-100, 0, now), (1e30, 1e300, now), ("x", "y", now), (1e15, 0, now), (5, 1, 9e15), (5, 1, None)]): con.execute("insert into message values(?,'o1',?,?)", (f"odd{i}", created and int(created * 1000), json.dumps({"role": "assistant", "modelID": "gpt-6.2-sol", "cost": cost, "tokens": {"input": inp, "output": 5}})))
    con.commit(); con.close(); age_attempts(); d, _ = run(); n = len(open(f"{T}/log").readlines()); d, _ = run(); d, _ = run(); u = d["ranges"]["30d"]["usage"]
    check("odd log lines: the rest still counts", (u["calls"] >= base_calls + 4, u["cost"] == u["cost"], u["inputTokens"] < 1e14), (True, True, True))
    check("odd log lines: the cache stays usable", (len(open(f"{T}/log").readlines()) - n, open(f"{ST}/usage.tsv").read().endswith("\nEND\n")), (0, True))
    check("names in any alphabet", "caf\u00e9" in [r["name"] for r in d["ranges"]["30d"]["project"]], True)
    os.remove(cx); os.remove(f"{H}/.claude/projects/p/odd.jsonl"); con = sqlite3.connect(f"{H}/.local/share/opencode/opencode.db"); con.execute("delete from message where id like 'odd%'"); con.commit(); con.close()
    good_logins = {f: open(f).read() for f in (f"{H}/.codex/auth.json", f"{H}/.local/share/opencode/auth.json")}; odd = []
    for text in ("[]", '"x"', '{"tokens":"x","openai":"x","zai-coding-plan":[],"opencode-go":{"key":{}}}', '{"tokens":{"access_token":[1],"account_id":{}},"openai":{"access":{}},"zai-coding-plan":"x"}', "", "[" * 99999):
        for f in good_logins: write(f, text)
        d, _ = run(); odd.append([p["id"] for p in d["providers"]])
    check("odd login files: only those providers are not set up", [x for x in odd if x != ["openai", "zai", "opencode-go"] and x != ["anthropic", "openai", "zai", "opencode-go"]], [])
    check("odd login files: said plainly", {p["id"]: p["short"] for p in d["providers"] if p["id"] != "anthropic"}, {"openai": "Not signed in", "zai": "Not set up", "opencode-go": "Not set up"})
    for f, text in good_logins.items(): write(f, text)
    # What is installed and signed in, from nothing to an API key.
    keychain("exit 44")
    bare = f"{T}/bare home"; os.makedirs(bare); conf0 = open(f"{T}/config").read(); write(f"{T}/config", f"AGENTS_HOME={bare}\n"); asked0 = len(open(f"{T}/log").readlines()); shutil.rmtree(ST); d, out = run("check")
    check("nothing installed: facts, no errors", ({(p["short"], p["tone"]) for p in d["providers"]}, d["providers"][0]["message"], "None of the agents" in out), ({("Not installed", "quiet")}, "Claude Code was not found in your agents' home.", True))
    for f in (".claude", ".codex", ".local/share/opencode"): os.makedirs(f"{bare}/{f}")
    d, _ = run(); check("installed, not signed in", {p["id"]: p["short"] for p in d["providers"]}, {"anthropic": "Not signed in", "openai": "Not signed in", "zai": "Not set up", "opencode-go": "Not set up"})
    write(f"{bare}/.codex/auth.json", D({"OPENAI_API_KEY": "sk-x", "tokens": None})); d, _ = run(); check("Codex with an API key", [(p["short"], p["message"]) for p in d["providers"] if p["id"] == "openai"], [("No plan", "Codex uses an API key here. Limits belong to a plan.")])
    check("and nobody was asked", len(open(f"{T}/log").readlines()), asked0); write(f"{T}/config", conf0); shutil.rmtree(ST); d, _ = run()

    # Settings: 0 switches the automatic refresh off. Changing one asks nobody.
    n = len(open(f"{T}/log").readlines()); age_attempts(); write(f"{ST}/interval", "0"); subprocess.run(["bash", sh, "collect", "--keep"], env=env, check=True); d = json.load(open(f"{ST}/data.json"))
    check("automatic refresh off", (d["interval"], d["nextAt"], open(f"{ST}/title.txt").read().split("\n")[2], len(open(f"{T}/log").readlines()) - n), (0, 0, "0", 0))
    write(f"{ST}/interval", "7"); d, _ = run(); check("strange interval: the default", d["interval"], 300); os.remove(f"{ST}/interval")

    # Large logs: a gigantic line is skipped without loading it, small additions do not rewrite the cache.
    big = f"{H}/.claude/projects/p/big.jsonl"; calls = d["ranges"]["30d"]["usage"]["calls"]
    with open(big, "w") as f: f.write(claude("msg_b1", 1)); f.write('{"type":"user","x":"'); [f.write("y" * 1_000_000) for _ in range(160)]; f.write('"}\n'); f.write(claude("msg_b2", 1))
    p = subprocess.Popen(["perl", f"{T}/app/lib/collect.pl", f"{T}/config", ST, f"{T}/app/lib"], env=env); _, status, used = os.wait4(p.pid, 0); peak = used.ru_maxrss / (1024 if sys.platform != "darwin" else 1024 * 1024)
    d = json.load(open(f"{ST}/data.json")); check("a 160 MB line is skipped, its neighbours count", (d["ranges"]["30d"]["usage"]["calls"], peak < 150 or f"{peak:.0f} MB"), (calls + 2, True)); os.remove(big)
    d, _ = run(); base_id = os.stat(f"{ST}/usage.tsv").st_ino; f = open(cf, "a"); f.write(claude("msg_n1", 1)); f.close(); d, _ = run(); one = d["ranges"]["30d"]["usage"]["calls"]; f = open(cf, "a"); f.write(claude("msg_n2", 1)); f.close(); d, _ = run()
    check("a few new lines: counted, cache file left alone", (d["ranges"]["30d"]["usage"]["calls"] - one, os.stat(f"{ST}/usage.tsv").st_ino == base_id), (1, True))
    os.utime(f"{ST}/usage.tsv", (now - 4000, now - 4000)); d, _ = run(); check("and written after half an hour", (d["ranges"]["30d"]["usage"]["calls"] - one, os.stat(f"{ST}/usage.tsv").st_ino == base_id), (1, False))

    # A login without an expiry date is simply used.
    write(f"{H}/.claude/.credentials.json", D({"claudeAiOauth": {"accessToken": "tok-claude"}})); shutil.rmtree(ST); d, _ = run()
    check("login without an expiry date", claude_card(d), [("ready", 3)])
    # Hidden providers: their logins are pipes here, so reading one would hang.
    os.remove(f"{T}/bin/security"); keychain("exit 44")
    logins(now + 9999); oc_login = f"{H}/.local/share/opencode/auth.json"; saved = open(oc_login).read()
    for f in (f"{H}/.claude/.credentials.json", f"{H}/.codex/auth.json", oc_login): os.remove(f); os.mkfifo(f)
    conf = open(f"{T}/config").read(); write(f"{T}/config", conf + "HIDE_PROVIDERS=anthropic, openai zai opencode-go\n"); shutil.rmtree(ST)
    try: d, _ = run(); hidden = (d["providers"], open(f"{T}/items").read(), d["ranges"]["30d"]["usage"]["calls"] > 0)
    except subprocess.TimeoutExpired: hidden = "a hidden login was read"
    check("hidden providers: no login read, no Keychain, usage still counted", hidden, ([], "", True))
    for f in (f"{H}/.claude/.credentials.json", f"{H}/.codex/auth.json", oc_login): os.remove(f)
    write(oc_login, saved); write(f"{T}/config", conf)

    # The cache is data. Whatever is wrong with it, it is rebuilt from the logs.
    good = open(f"{ST}/usage.tsv").read(); calls = d["ranges"]["30d"]["usage"]["calls"]
    first_event = next(l for l in good.split("\n") if l.startswith("E\t"))
    for name, text in {"random bytes": "\x00\xff" * 99, "cut off": good[:-9], "cut off between two lines": good[:good.index("\nE\t") + 1], "wrong version": good.replace("usage 3", "usage 1", 1), "text as number": good.replace(first_event, first_event.replace("\t", "\tx", 2)),
                       "too few fields": good.replace(first_event, "E\tk\t1"), "unknown line": good.replace(first_event, "Z\t1"), "empty": ""}.items():
        write(f"{ST}/usage.tsv", text); d, _ = run(); check(f"cache, {name}: rebuilt", d["ranges"]["30d"]["usage"]["calls"], calls)
    asked = len(open(f"{T}/log").readlines())
    write(f"{ST}/usage.tsv", "damaged"); run(); check("a damaged usage cache does not forget when providers were asked", len(open(f"{T}/log").readlines()), asked)
    for name, text in {"deep": "[" * 99999, "list": "[1]", "wrong types": '{"prov":{"openai":[1],"zai":{"limits":[1,{"label":[]}],"tried":"x","at":-1},"../x":{}},"prices":[],"codex_rl":3,"keychain_retry":{}}', "far future": '{"prov":{"openai":{"retry":99999999999,"tried":99999999999}}}', "numbers": '{"prov":{"openai":{"tried":1e999}}}'}.items():
        write(f"{ST}/limits.json", text); d, _ = run(); check(f"limits cache, {name}: replaced", ({p["state"] for p in d["providers"] if p["id"] in ("zai", "opencode-go")}, d["ranges"]["30d"]["usage"]["calls"]), ({"ready"}, calls))
    subprocess.run(["perl", "-MStorable=nstore", "-e", 'nstore(bless({v=>1},"Evil"), $ARGV[0])', f"{ST}/usage.db"], check=True)
    run(); check("cache of 1.0.0 is deleted, not loaded", (os.path.exists(f"{ST}/usage.db"), "Storable" in open(f"{T}/app/lib/collect.pl").read()), (False, False))

    # The code as shipped, with only curl swapped for a recorder: settings from the shell change nothing.
    logins(now + 9999); write(f"{T}/bin/recorder", f'#!/bin/sh\n{{ echo "ARGS $*"; cat; env | grep -i "proxy\\|curl_\\|ssl"; }} >> {T}/recorded\nprintf "{{}}\\n200"\n'); os.chmod(f"{T}/bin/recorder", 0o755)
    for t in ("curl", "security", "sqlite3", "perl", "mkdir", "cat"): write(f"{T}/evil/{t}", f"#!/bin/sh\necho {t} >> {T}/evil/ran\n"); os.chmod(f"{T}/evil/{t}", 0o755)
    shipped = sandbox.copy(f"{T}/shipped", tools=dict(tools, curl=f"{T}/bin/recorder")) + "/agwatch-macos"; shutil.rmtree(ST)
    subprocess.run(["bash", shipped, "collect"], check=True, timeout=30, env=dict(env, PATH=f"{T}/evil:" + env["PATH"], AGWATCH_MACOS_MOCK=mock, https_proxy=mock, ALL_PROXY=mock,
        CURL_CA_BUNDLE="/tmp/x", SSL_CERT_FILE="/tmp/x", SSLKEYLOGFILE="/tmp/x", PERL5OPT="-MEvil", PERL5LIB=f"{T}/evil"))
    rec = open(f"{T}/recorded").read(); import re
    check("shipped code asks exactly the known addresses", sorted(re.findall(r'url = "([^"]+)"', rec)), sorted(u for n, u in sandbox.HOSTS.items() if n != "zhipu"))
    check("shipped code: HTTPS only, no proxy or certificate override", (rec.count('proto = "=https"'), [l for l in rec.split("\n") if re.match(r"(?i)\w*(proxy|curl_|ssl)\w*=", l)]), (4, []))
    check("no login in the arguments of curl", {l for l in rec.split("\n") if l.startswith("ARGS")}, {"ARGS -q -K -"})
    check("programs earlier in PATH are not used", os.path.exists(f"{T}/evil/ran"), False)
    text = open(os.path.join(sandbox.ROOT, "lib/collect.pl")).read()
    check("collector holds no other address", sorted(re.findall(r"https?://[^\s'\")]+", text)), sorted(sandbox.HOSTS.values()))
    check("panel loads nothing", re.findall(r"(?:src|href)=|url\(|fetch\(|import ", open(os.path.join(sandbox.ROOT, "lib/panel.html")).read()), [])
    logins(now - 10); mode("ok"); shutil.rmtree(ST); run()
    os.makedirs(f"{ST}/lock"); write(f"{ST}/lock/pid", "999999"); t0 = open(f"{ST}/title.txt").read(); time.sleep(1.1); run()
    check("dead lock is cleared", open(f"{ST}/title.txt").read() != t0, True)
    check("menu bar shows a dash while the number is unknown", open(f"{ST}/title.txt").read().split("\n")[1], "AN \u2013  OA 64%  Z 11%  OC 0%!")
    check("icon is a PNG", open(f"{ST}/icon.png", "rb").read()[:8], b"\x89PNG\r\n\x1a\n")
    logins(now + 9999); age_attempts(); _, out = run("swiftbar"); print(out)
finally: srv.kill()
print("FAILED" if fails else "all passed", fails); sys.exit(bool(fails))
