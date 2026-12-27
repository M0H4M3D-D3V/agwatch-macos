"""Checks try, install, update and purge with fake macOS commands and a release key
made for the test: what gets installed, what is refused, what is put back.
Run: python3 test/lifecycle.py"""
import importlib.util, io, os, plistlib, shutil, signal, subprocess, sys, tarfile, tempfile, time
here = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, here); sys.dont_write_bytecode = True
import sandbox
spec = importlib.util.spec_from_file_location("build_release", f"{sandbox.ROOT}/scripts/build-release.py"); builder = importlib.util.module_from_spec(spec); spec.loader.exec_module(builder)
fails = 0
def check(name, ok, info=""):
    global fails; fails += not ok; print("ok  " if ok else "FAIL", name, "" if ok else info)
    if not ok and os.environ.get("GITHUB_ACTIONS"): print("::error title=%s::%s" % (name, str(info).replace("%", "%25").replace("\n", "%0A")))
def tree(d): return sorted(os.path.relpath(os.path.join(r, x), d) for r, ds, fs in os.walk(d) for x in ds + fs)
def ctrl_c(): signal.signal(signal.SIGINT, signal.SIG_DFL)    # ignored when the tests themselves run in the background
def write(p, t, mode=0o644):
    os.makedirs(os.path.dirname(p), exist_ok=True); open(p, "w").write(t); os.chmod(p, mode)
# Behind a symbolic link, like every temporary folder on macOS.
base = tempfile.mkdtemp(); os.mkdir(f"{base}/real"); os.symlink(f"{base}/real", f"{base}/link"); T = f"{base}/link"; R = os.path.realpath(T)
try:
    for d in ("home/Library/LaunchAgents", "tmp", "bin", "agent home/.codex", "web"): os.makedirs(f"{T}/{d}")
    fake = {"uname": "echo Darwin", "security": "exit 44", "sqlite3": "exit 1",
            # tools that fail or get interrupted at a chosen moment
            "cp": f'if [ -e {T}/cpfail ]; then for l; do :; done; case "$l" in *.undo) : > "$l"; exit 1 ;; esac; fi; exec /bin/cp "$@"',
            "mv": f'case "$2" in *-first) [ -e {T}/mvfail ] && exit 1; /bin/mv "$@"; [ -e {T}/mvkill ] && kill -TERM $PPID; exit 0 ;; esac; exec /bin/mv "$@"',
            # "broken" makes the new version fail to start; "slow" holds an installation at its last step
            "launchctl": f'echo "$1" >> {T}/launchctl.log; case "$1" in bootstrap) [ -e {T}/slow ] && {{ touch {T}/waiting; sleep 20; }}; exit 0 ;; print) [ -e {T}/broken ] && [ "$(cat "{T}/home/Library/Application Support/agwatch-macos/app/VERSION")" = "$(cat {T}/broken)" ] || echo "state = running" ;; esac',
            # stands in for the menu bar: one refresh the way the host does it, then wait
            "osascript": f'bash "$5" collect; ls "$4" > {T}/seen; [ -e {T}/quit ] || exec sleep 30',
            # stands in for GitHub: files in web/, the latest version in web/latest
            "curl": f'''echo "$*" >> {T}/curl.log
out=/dev/null; while [ $# -gt 1 ]; do [ "$1" = -o ] && out="$2"; shift; done
case "$1" in */releases/latest) printf '%s' "https://github.com/M0H4M3D-D3V/agwatch-macos/releases/tag/v$(cat {T}/web/latest)" ;;
  *) f="{T}/web/$(basename "$1")"; [ -f "$f" ] || exit 22; cp "$f" "$out"; [ -e {T}/web/host ] && cat {T}/web/host || printf 'https://release-assets.githubusercontent.com/x' ;; esac'''}
    for n, c in fake.items(): write(f"{T}/bin/{n}", f"#!/bin/sh\n{c}\n", 0o755)
    for k in ("key", "other"): subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", k, "-f", f"{T}/{k}"], check=True)
    pub = " ".join(open(f"{T}/key.pub").read().split()[:2]); version = "1.1.0"
    def source(v): return sandbox.copy(f"{T}/src-{v}", bin_dir=f"{T}/bin", keys=pub, version=v)
    def sign(path, key="key", space="agwatch-macos"):
        if os.path.exists(path + ".sig"): os.remove(path + ".sig")
        subprocess.run(["ssh-keygen", "-q", "-Y", "sign", "-f", f"{T}/{key}", "-n", space, path], check=True, capture_output=True)
    def release(v, edit=None):
        src = source(v)
        if edit: edit(src)
        path = builder.build(lambda n: open(f"{src}/{n}", "rb").read(), f"{T}/web"); sign(path); write(f"{T}/web/latest", v); return path
    env = {k: v for k, v in os.environ.items() if not k.startswith("AGWATCH")}
    env.update(HOME=f"{T}/home", TMPDIR=f"{T}/tmp/")
    clean = tree(f"{T}/home"); sh = source(version) + "/agwatch-macos"

    def trial(sig):
        if os.path.exists(f"{T}/seen"): os.remove(f"{T}/seen")
        p = subprocess.Popen(["bash", sh, "try", f"{T}/agent home"], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True, preexec_fn=ctrl_c)
        for _ in range(200):
            if os.path.exists(f"{T}/seen") and os.path.getsize(f"{T}/seen"): break
            time.sleep(.05)
        if sig: time.sleep(.2); os.killpg(p.pid, sig)
        out = p.communicate(timeout=20)[0]; name = sig.name if sig else "Quit in the panel"
        check(f"trial, {name}: ran from the temporary folder", "panel.html" in open(f"{T}/seen").read(), out)
        check(f"trial, {name}: nothing left in temp or home", (tree(f"{T}/tmp"), tree(f"{T}/home")) == ([], clean), out + str(tree(T)))
    trial(signal.SIGINT); trial(signal.SIGHUP); write(f"{T}/quit", ""); trial(None)
    def run(*a, **k): return subprocess.run(["bash", sh, *a], env=env, capture_output=True, text=True, timeout=60, **k)
    r = run("try", "/no/such/folder"); check("trial: wrong folder is refused", r.returncode == 1 and tree(f"{T}/tmp") == [], r.stderr)

    A = f"{T}/home/Library/Application Support/agwatch-macos"; link = f"{T}/home/.local/bin/agwatch-macos"
    plist = f"{T}/home/Library/LaunchAgents/io.github.m0h4m3d-d3v.agwatch-macos.plist"
    home_line = lambda: [l for l in open(f"{A}/config").read().split("\n") if l.startswith("AGENTS_HOME=")]
    def linked(*a, **k): return subprocess.run([link, *a], env=dict(env, **k.pop("extra", {})), capture_output=True, text=True, timeout=60, **k)
    now = lambda: linked("version").stdout.strip()
    os.rename(f"{T}/agent home/.codex", f"{T}/codex")
    write(f"{T}/broken", version); r = run("install"); os.remove(f"{T}/broken")
    check("first install that does not start: nothing is left running", r.returncode == 1 and not os.path.exists(plist) and not os.path.lexists(f"{A}/app") and "Nothing was installed" in r.stderr, r.stdout + r.stderr)
    r = run("install"); check("install: default is the user's own home", r.returncode == 0 and home_line() == ["AGENTS_HOME=~"], r.stdout + r.stderr)
    check("install: says when no agents are there", "no .claude" in r.stderr, r.stderr)
    args = plistlib.load(open(plist, "rb"))["ProgramArguments"]
    check("install: login item runs the installed copy", args[3] == f"{A}/app/lib/menubar.js" and all(os.path.exists(a) for a in args[3:]), str(args))
    private = lambda: [p for p in [".", *tree(A)] if not os.path.islink(f"{A}/{p}") and os.lstat(f"{A}/{p}").st_mode & 0o77]
    check("install: folder and files are private", private() == [], str(private()))
    check("command works through its link", now() == version)
    open(f"{A}/config", "a").write("HIDE_PROVIDERS=zai\n"); os.rename(f"{T}/codex", f"{T}/agent home/.codex")
    r = linked("home", f"{T}/agent home")
    check("home: changes the folder and keeps other settings", r.returncode == 0 and home_line() == [f"AGENTS_HOME={R}/agent home"] and "HIDE_PROVIDERS=zai" in open(f"{A}/config").read(), r.stdout + r.stderr)
    check("home: shows the folder", linked("home").stdout.strip() == f"{R}/agent home")
    full = open(f"{A}/config").read(); write(f"{A}/config", "AGENTS_HOME=~\n"); linked("home", f"{T}/agent home"); check("home: also when it is the only setting", home_line() == [f"AGENTS_HOME={R}/agent home"], str(home_line())); write(f"{A}/config", full, 0o600)
    c = os.path.realpath(f"{A}/app") + "/lib/collect.pl"; code = open(c).read(); write(c, "exit 3;", 0o600); r = linked("home", f"{T}/agent home"); write(c, code, 0o600); check("home: a failure is reported, the menu bar item runs again", r.returncode == 1 and open(f"{T}/launchctl.log").read().strip().endswith("bootstrap"), r.stdout + r.stderr)
    linked("home", f"{T}/home"); check("home: back to the default folder", home_line() == ["AGENTS_HOME=~"], str(home_line()))
    linked("home", f"{T}/agent home")
    r = linked("install"); check("install again from the installed copy", r.returncode == 0 and home_line() == [f"AGENTS_HOME={R}/agent home"], r.stdout + r.stderr)
    r = linked("home", "/no/such"); check("home: refuses a wrong folder", r.returncode == 1 and home_line() == [f"AGENTS_HOME={R}/agent home"])

    # ---------- updates
    write(f"{T}/web/latest", version); r = linked("update"); check("update: says when there is nothing new", r.returncode == 0 and "is the latest version" in r.stdout and now() == version, r.stdout + r.stderr)
    good = release("1.1.1")
    r = linked("update", stdin=subprocess.DEVNULL); check("update: never without asking", r.returncode == 1 and "--yes" in r.stderr and now() == version, r.stdout + r.stderr)
    before = open(f"{A}/config").read(); r = linked("update", "--yes")
    check("update: signed release, same settings", r.returncode == 0 and now() == "1.1.1" and open(f"{A}/config").read() == before and f"(was {version})" in r.stdout and "releases/tag/v1.1.1" in r.stdout, r.stdout + r.stderr)
    check("update: old files are cleaned up", len(os.listdir(f"{A}/versions")) == 2 and tree(f"{T}/tmp") == [], str(os.listdir(f"{A}/versions")) + str(tree(f"{T}/tmp")))
    asks = open(f"{T}/curl.log").read().split("\n"); check("downloads: HTTPS only, curl settings ignored", all(l.startswith("-q ") and "--proto =https" in l for l in asks if l), str(asks))

    def refused(name, words, v="1.1.2", extra={}):
        log = open(f"{T}/launchctl.log").read(); r = linked("update", "--yes", extra=extra)
        ok = r.returncode == 1 and words in r.stderr and now() == "1.1.1" and open(f"{A}/config").read() == before and open(f"{T}/launchctl.log").read() == log and tree(f"{T}/tmp") == []
        check(f"refused: {name}", ok, r.stdout + r.stderr)
    bad = release("1.1.2"); original = open(bad, "rb").read(); signature = open(bad + ".sig").read()
    marker = lambda src: write(f"{src}/agwatch-macos", f"#!/bin/bash\ntouch {T}/ran\n", 0o755)
    open(bad, "ab").write(b"\0" * 512); refused("release changed after signing", "signature is wrong"); open(bad, "wb").write(original)
    sign(bad, "other"); refused("signed by somebody else", "signature is wrong")
    sign(bad, "key", "another-project"); refused("signature made for another project", "signature is wrong")
    write(bad + ".sig", "nonsense"); refused("damaged signature", "signature is wrong")
    os.remove(bad + ".sig"); refused("no signature", "could not download"); write(bad + ".sig", "")
    refused("empty signature", "missing"); write(bad + ".sig", signature)
    write(f"{T}/web/host", "https://evil.example/x"); refused("download from another site", "unexpected download address"); os.remove(f"{T}/web/host")
    write(f"{T}/web/latest", "1.0.0"); refused("older release offered as the latest", "older than yours")
    write(f"{T}/web/latest", "1.1.2;touch x"); refused("strange version", "not a version")
    shutil.copy(good, f"{T}/web/agwatch-macos-1.1.3.tar"); shutil.copy(good + ".sig", f"{T}/web/agwatch-macos-1.1.3.tar.sig"); write(f"{T}/web/latest", "1.1.3")
    refused("an older signed release under a new name", "unexpected path")
    def archive(*members):
        with tarfile.open(bad, "w") as t:
            for name, kind, target in members:
                i = tarfile.TarInfo(name); i.type = kind; i.linkname = target; data = b"1.1.2\n" if kind == tarfile.REGTYPE else b""; i.size = len(data); t.addfile(i, io.BytesIO(data))
        sign(bad)
    write(f"{T}/web/latest", "1.1.2"); V = ("agwatch-macos-1.1.2/VERSION", tarfile.REGTYPE, "")
    archive(V, ("agwatch-macos-1.1.2/lib", tarfile.SYMTYPE, "/tmp")); refused("signed, but holds a link", "something other than files")
    archive(V, ("agwatch-macos-1.1.2/../../escape", tarfile.REGTYPE, "")); refused("signed, but leaves its folder", "unexpected path")
    archive(V, ("/tmp/agwatch-escape", tarfile.REGTYPE, "")); refused("signed, but has an absolute path", "unexpected path")
    check("nothing escaped", not os.path.exists("/tmp/agwatch-escape") and not any("escape" in p for p in tree(T)))
    shutil.rmtree(f"{T}/src-1.1.2"); release("1.1.2", lambda src: write(f"{src}/lib/collect.pl", "this is not perl {")); refused("signed, but the new version is damaged", "damaged")
    shutil.rmtree(f"{T}/src-1.1.2"); release("1.1.2", lambda src: write(f"{src}/lib/collect.pl", "exit 3;")); refused("signed, but the new version does not run", "does not run")
    other = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "agwatch-macos"]); os.makedirs(f"{A}/install.lock"); write(f"{A}/install.lock/pid", str(other.pid)); refused("another installation is running", "another installation"); shutil.rmtree(f"{A}/install.lock")
    shutil.rmtree(f"{T}/src-1.1.2"); release("1.1.2", lambda src: write(f"{src}/lib/collect.pl", "exit 0;")); refused("signed, but the new version gives no results", "does not give results")
    shutil.rmtree(f"{T}/src-1.1.2"); release("1.1.2", lambda src: write(f"{src}/lib/collect.pl", "exit 3;"))
    os.makedirs(f"{A}/lock"); write(f"{A}/lock/pid", str(other.pid)); p = subprocess.Popen(["sh", "-c", f"sleep 1.5; rm -r '{A}/lock'"]); refused("a refresh in progress does not hide that the new version fails", "does not run"); p.wait()
    bad_src = f"{T}/src-1.1.2/agwatch-macos"; r = subprocess.run(["bash", bad_src, "install", "--agents-home", f"{T}/home"], env=env, capture_output=True, text=True, timeout=60)
    check("failed installation with another agents' home: settings are back", r.returncode == 1 and "does not run" in r.stderr and open(f"{A}/config").read() == before and now() == "1.1.1", r.stdout + r.stderr)
    other.kill(); other.wait(); os.makedirs(f"{A}/lock"); write(f"{A}/lock/pid", "1"); old = open(f"{A}/title.txt").read(); time.sleep(1.1); linked("check"); check("a lock left by a crash, number reused by another program", open(f"{A}/title.txt").read() != old and not os.path.exists(f"{A}/lock"))
    write(f"{T}/cpfail", ""); refused("no room for a backup of the settings", "cannot back up the settings"); os.remove(f"{T}/cpfail")
    v = os.path.realpath(f"{A}/app") + "/VERSION"; os.rename(v, v + "x"); r = linked("update", "--yes"); os.rename(v + "x", v); check("refused: update from an unknown version", r.returncode == 1 and "unknown" in r.stderr, r.stdout + r.stderr)
    keyless = sandbox.copy(f"{T}/keyless", bin_dir=f"{T}/bin", keys=""); r = subprocess.run(["bash", f"{keyless}/install.sh", "verify", good], env=env, capture_output=True, text=True)
    check("refused: a copy without a release key checks nothing", r.returncode == 1 and "no release key" in r.stderr, r.stderr)

    shutil.rmtree(f"{T}/src-1.1.2"); release("1.1.2"); write(f"{T}/broken", "1.1.2"); r = linked("update", "--yes"); os.remove(f"{T}/broken")
    check("new version does not start: the old one is back", r.returncode == 1 and now() == "1.1.1" and open(f"{A}/config").read() == before and "Kept the version you had" in r.stderr and open(f"{T}/launchctl.log").read().strip().endswith("bootstrap"), r.stdout + r.stderr)
    write(f"{T}/slow", ""); p = subprocess.Popen([link, "update", "--yes"], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True, preexec_fn=ctrl_c)
    for _ in range(200):
        if os.path.exists(f"{T}/waiting"): break
        time.sleep(.05)
    os.remove(f"{T}/slow"); os.killpg(p.pid, signal.SIGINT); out = p.communicate(timeout=30)[0]
    check("interrupted at the last step: the old one is back", p.returncode != 0 and now() == "1.1.1" and open(f"{A}/config").read() == before and not os.path.exists(f"{A}/install.lock") and tree(f"{T}/tmp") == [], out)
    r = linked("update", "--yes"); check("and the next update works", r.returncode == 0 and now() == "1.1.2", r.stdout + r.stderr)
    r = linked("update", "--yes", extra={"AGWATCH_MACOS_VERSION": "1.1.1"}); check("going back to a signed older version, when asked for", r.returncode == 0 and now() == "1.1.1" and "is older than" in r.stdout, r.stdout + r.stderr)
    r = subprocess.run(["bash", f"{sandbox.copy(f'{T}/v', bin_dir=f'{T}/bin', keys=pub)}/install.sh", "verify", good], env=env, capture_output=True, text=True); check("verify: checks a download without installing", r.returncode == 0 and "Signature is good" in r.stdout, r.stderr)

    open(f"{A}/mine.txt", "w").close(); r = run("purge")
    check("purge keeps files it did not create", os.listdir(A) == ["mine.txt"], r.stdout); shutil.rmtree(A)
    # Version 1.0.0 kept its files in app/ itself.
    os.makedirs(f"{A}/app/lib"); shutil.copy(sh, f"{A}/app/"); write(f"{A}/app/VERSION", "1.0.0\n"); write(f"{A}/config", f"AGENTS_HOME={R}/agent home\nHIDE_PROVIDERS=zai\n"); write(plist, "old"); write(f"{A}/usage.db", "old")
    write(f"{T}/broken", version); r = run("install"); os.remove(f"{T}/broken")
    check("from 1.0.0, failed: 1.0.0 is back", r.returncode == 1 and open(f"{A}/app/VERSION").read() == "1.0.0\n" and open(plist).read() == "old", r.stdout + r.stderr)
    legacy = lambda: (open(f"{A}/app/VERSION").read(), open(plist).read(), open(f"{A}/config").read())
    shutil.rmtree(A); os.makedirs(f"{A}/app/lib"); shutil.copy(sh, f"{A}/app/"); write(f"{A}/app/VERSION", "1.0.0\n"); write(f"{A}/config", f"AGENTS_HOME={R}/agent home\nHIDE_PROVIDERS=zai\n"); write(f"{A}/usage.db", "old"); was = legacy()
    write(f"{T}/mvfail", ""); r = run("install"); os.remove(f"{T}/mvfail"); check("from 1.0.0, files cannot be moved: nothing changed", r.returncode == 1 and legacy() == was and "Kept" in r.stderr, r.stdout + r.stderr)
    write(f"{T}/mvkill", ""); r = run("install"); os.remove(f"{T}/mvkill"); check("from 1.0.0, interrupted right after the move: 1.0.0 is back", r.returncode != 0 and legacy() == was, r.stdout + r.stderr)
    r = run("install"); check("from 1.0.0: updated, settings kept", r.returncode == 0 and now() == version and "(was 1.0.0)" in r.stdout and "HIDE_PROVIDERS=zai" in open(f"{A}/config").read() and not os.path.exists(f"{A}/usage.db"), r.stdout + r.stderr)
    run("purge")
    r = subprocess.run(["bash", "-s", "--", "--agents-home", f"{T}/agent home"], stdin=open(f"{T}/src-1.1.1/install.sh"), env=env, capture_output=True, text=True)
    check("installer: one line, custom agents' home", r.returncode == 0 and home_line() == [f"AGENTS_HOME={R}/agent home"] and now() == "1.1.2", r.stdout + r.stderr)
    r = run("purge"); left = [p for p in tree(f"{T}/home") if p not in clean]
    check("purge removes everything else", left == [".local", ".local/bin", "Library/Application Support"], str(left))
    one, two = (open(builder.build(lambda n: open(f"{sandbox.ROOT}/{n}", "rb").read(), f"{T}/{d}"), "rb").read() for d in ("b1", "b2")); check("a release is always built the same", one == two)
    names = tarfile.open(fileobj=io.BytesIO(one)).getnames(); check("a release holds no tests or notes", not [n for n in names if any(x in n for x in ("test", "dev/", ".git", "scripts"))], str(names))
finally: shutil.rmtree(base)
print("FAILED" if fails else "all passed", fails); sys.exit(bool(fails))
