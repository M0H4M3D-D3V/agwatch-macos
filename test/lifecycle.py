"""Checks that `try` and `install` + `purge` leave nothing behind, using fake macOS commands.
Run: python3 test/lifecycle.py"""
import os, shutil, signal, subprocess, sys, tempfile, time
here = os.path.dirname(os.path.abspath(__file__)); sh = os.path.join(here, "..", "agwatch-macos"); fails = 0
def check(name, ok, info=""):
    global fails; fails += not ok; print("ok  " if ok else "FAIL", name, "" if ok else info)
    if not ok and os.environ.get("GITHUB_ACTIONS"): print("::error title=%s::%s" % (name, str(info).replace("%", "%25").replace("\n", "%0A")))
def tree(d): return sorted(os.path.relpath(os.path.join(r, x), d) for r, ds, fs in os.walk(d) for x in ds + fs)
# Behind a symbolic link, like every temporary folder on macOS.
base = tempfile.mkdtemp(); os.mkdir(f"{base}/real"); os.symlink(f"{base}/real", f"{base}/link"); T = f"{base}/link"; R = os.path.realpath(T)
try:
    for d in ("home/Library/LaunchAgents", "tmp", "bin", "agent home"): os.makedirs(f"{T}/{d}")
    fake = {"uname": "echo Darwin", "launchctl": "exit 0", "sqlite3": "exit 1", "security": "exit 44",
            # stands in for the menu bar: one refresh the way the host does it, then wait
            "osascript": f'bash "$5" collect; ls "$4" > {T}/seen; [ -e {T}/quit ] || exec sleep 30'}
    for n, c in fake.items():
        open(f"{T}/bin/{n}", "w").write(f"#!/bin/sh\n{c}\n"); os.chmod(f"{T}/bin/{n}", 0o755)
    env = {k: v for k, v in os.environ.items() if not k.startswith("AGWATCH_MACOS")}
    env.update(HOME=f"{T}/home", TMPDIR=f"{T}/tmp/", PATH=f"{T}/bin:" + env["PATH"])
    clean = tree(f"{T}/home")
    def trial(sig):
        if os.path.exists(f"{T}/seen"): os.remove(f"{T}/seen")
        p = subprocess.Popen(["bash", sh, "try", f"{T}/agent home"], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        for _ in range(200):
            if os.path.exists(f"{T}/seen") and os.path.getsize(f"{T}/seen"): break
            time.sleep(.05)
        if sig: time.sleep(.2); os.killpg(p.pid, sig)
        out = p.communicate(timeout=20)[0]
        name = sig.name if sig else "Quit in the panel"
        check(f"trial, {name}: ran from the temporary folder", "panel.html" in open(f"{T}/seen").read(), out)
        check(f"trial, {name}: nothing left in temp or home", (tree(f"{T}/tmp"), tree(f"{T}/home")) == ([], clean), out + str(tree(T)))
    trial(signal.SIGINT); trial(signal.SIGHUP); open(f"{T}/quit", "w").close(); trial(None)
    run = lambda *a: subprocess.run(["bash", sh, *a], env=env, capture_output=True, text=True)
    r = run("try", "/no/such/folder"); check("trial: wrong folder is refused", r.returncode == 1 and tree(f"{T}/tmp") == [], r.stderr)
    A = f"{T}/home/Library/Application Support/agwatch-macos"; link = f"{T}/home/.local/bin/agwatch-macos"
    plist = f"{T}/home/Library/LaunchAgents/io.github.m0h4m3d-d3v.agwatch-macos.plist"
    home_line = lambda: [l for l in open(f"{A}/config").read().split("\n") if l.startswith("AGENTS_HOME=")]
    r = run("install"); check("install: default is the user's own home", r.returncode == 0 and home_line() == ["AGENTS_HOME=~"], r.stdout + r.stderr)
    check("install: says when no agents are there", "no .claude" in r.stderr, r.stderr)
    import plistlib; args = plistlib.load(open(plist, "rb"))["ProgramArguments"]
    check("install: login item runs the installed copy", args[3] == f"{A}/app/lib/menubar.js" and all(os.path.exists(a) for a in args[3:]), str(args))
    linked = lambda *a: subprocess.run([link, *a], env=env, capture_output=True, text=True)
    version = open(os.path.join(here, "..", "VERSION")).read().strip()
    check("command works through its link", linked("version").stdout.strip() == version)
    open(f"{A}/config", "a").write("HIDE_PROVIDERS=zai\n"); os.makedirs(f"{T}/agent home/.codex")
    r = linked("home", f"{T}/agent home")
    check("home: changes the folder and keeps other settings", r.returncode == 0 and home_line() == [f"AGENTS_HOME={R}/agent home"] and "HIDE_PROVIDERS=zai" in open(f"{A}/config").read(), r.stdout + r.stderr)
    check("home: shows the folder", linked("home").stdout.strip() == f"{R}/agent home")
    linked("home", f"{T}/home"); check("home: back to the default folder", home_line() == ["AGENTS_HOME=~"], str(home_line()))
    linked("home", f"{T}/agent home")
    r = linked("install"); check("install again from the installed copy", r.returncode == 0 and home_line() == [f"AGENTS_HOME={R}/agent home"], r.stdout + r.stderr)
    r = linked("home", "/no/such"); check("home: refuses a wrong folder", r.returncode == 1 and home_line() == [f"AGENTS_HOME={R}/agent home"])

    # install.sh and update: a fake curl hands out this folder as GitHub's archive.
    src = f"{T}/src/agwatch-macos-main"; shutil.copytree(os.path.join(here, ".."), src, ignore=shutil.ignore_patterns("dev", "images", ".git")); open(f"{src}/VERSION", "w").write("9.9.9\n")
    subprocess.run(["tar", "-czf", f"{T}/main.tar.gz", "-C", f"{T}/src", "agwatch-macos-main"], check=True)
    open(f"{T}/bin/curl", "w").write(f'#!/bin/sh\ncase "$*" in *archive/main.tar.gz) cat "{T}/main.tar.gz" ;; *) exit 22 ;; esac\n'); os.chmod(f"{T}/bin/curl", 0o755)
    r = linked("update")
    check("update: new version, same settings", r.returncode == 0 and linked("version").stdout.strip() == "9.9.9" and home_line() == [f"AGENTS_HOME={R}/agent home"] and f"(was {version})" in r.stdout, r.stdout + r.stderr)
    r = subprocess.run(["bash"], stdin=open(f"{src}/install.sh"), env=dict(env, AGWATCH_MACOS_REF="v0"), capture_output=True, text=True)
    check("installer: a failed download changes nothing", r.returncode != 0 and linked("version").stdout.strip() == "9.9.9", r.stdout)
    check("installer: download folder is removed", tree(f"{T}/tmp") == [], str(tree(f"{T}/tmp")))
    open(f"{A}/mine.txt", "w").close(); r = run("purge")
    check("purge keeps files it did not create", os.listdir(A) == ["mine.txt"], r.stdout); shutil.rmtree(A)
    r = subprocess.run(["bash", "-s", "--", "--agents-home", f"{T}/agent home"], stdin=open(f"{src}/install.sh"), env=env, capture_output=True, text=True)
    check("installer: one line, custom agents' home", r.returncode == 0 and home_line() == [f"AGENTS_HOME={R}/agent home"], r.stdout + r.stderr)
    r = run("purge"); left = [p for p in tree(f"{T}/home") if p not in clean]
    check("purge removes everything else", left == [".local", ".local/bin", "Library/Application Support"], str(left))
finally: shutil.rmtree(base)
print("FAILED" if fails else "all passed", fails); sys.exit(bool(fails))
