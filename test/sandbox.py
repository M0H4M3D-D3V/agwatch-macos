"""The shipped code has no switch for tests. This makes a copy with other tools,
addresses or release keys written into it. Each change must match exactly once."""
import os, re, shutil

ROOT = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
HOSTS = {"anthropic": "https://api.anthropic.com/api/oauth/usage", "openai": "https://chatgpt.com/backend-api/wham/usage",
         "zai": "https://api.z.ai/api/monitor/usage/quota/limit", "zhipu": "https://open.bigmodel.cn/api/monitor/usage/quota/limit",
         "opencode-go": "https://opencode.ai/inference/go/v1/usage"}


def copy(target, bin_dir=None, tools=None, mock=None, keys=None, version=None):
    """bin_dir: searched before the system folders. tools: {name: path} for collect.pl.
    mock: address that gets the provider requests. keys: release keys for install.sh."""
    shutil.copytree(ROOT, target, ignore=shutil.ignore_patterns(".git", ".github", "dev", "images", "release", "__pycache__"))

    def patch(name, *changes):
        path = os.path.join(target, name); text = open(path).read()
        for old, new in changes:
            assert text.count(old) == 1, f"{name}: {old!r} found {text.count(old)} times"
            text = text.replace(old, new)
        open(path, "w").write(text)

    line = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
    if bin_dir:
        patch("agwatch-macos", (line, f"PATH={bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin"), ("    sleep 1\n    if launchctl print", "    sleep 0.05\n    if launchctl print"))
        patch("install.sh", (line, f"PATH={bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin"))
    patch("lib/collect.pl", *((f"{tool} => '/usr/bin/{tool}'", f"{tool} => '{path}'") for tool, path in (tools or {}).items()))
    if mock:
        patch("lib/collect.pl", ("'proto = \"=https\"'", "'proto = \"=http\"'"), *((url, f"{mock}/{name}") for name, url in HOSTS.items()))
    if keys is not None:
        patch("install.sh", (re.search(r"RELEASE_KEYS='[^']*'", open(os.path.join(target, "install.sh")).read()).group(0), f"RELEASE_KEYS='{keys}'"))
    if version:
        open(os.path.join(target, "VERSION"), "w").write(version + "\n")
    return target
