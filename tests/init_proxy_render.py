#!/usr/bin/env python3
"""First-boot proxy detection and init gateway rendering checks; no system changes."""
import contextlib
import importlib.util
import io
import pathlib
import sys
import tempfile

sys.dont_write_bytecode = True
ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("vm_render", ROOT / "lib/render.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def detect(env):
    return module.detect_shell_proxy(env, warn=False)


# all_proxy → https_proxy → http_proxy, lowercase before uppercase.
assert detect({"all_proxy": "socks5://a:1",
               "https_proxy": "http://b:2"}) == "socks5://a:1"
assert detect({"https_proxy": "http://b:2",
               "http_proxy": "http://c:3"}) == "http://b:2"
assert detect({"HTTP_PROXY": "http://upper:1",
               "http_proxy": "http://lower:2"}) == "http://lower:2"
assert detect({"HTTPS_PROXY": "http://upper:1"}) == "http://upper:1"

# Values without a scheme are treated as HTTP, matching common shell usage.
assert detect({"http_proxy": "127.0.0.1:7890"}) == "http://127.0.0.1:7890"

# Invalid values are skipped; the next variable still wins.
assert detect({"all_proxy": "ftp://bad:1",
               "https_proxy": "http://ok:1"}) == "http://ok:1"
assert detect({"all_proxy": "nope", "https_proxy": "http://x:no"}) is None
assert detect({}) is None

# Malformed bracketed IPv6 makes urlparse raise ValueError; it must be treated
# as an invalid value, not abort rendering with a traceback.
assert detect({"all_proxy": "http://[::1",
               "https_proxy": "http://ok:1"}) == "http://ok:1"
assert detect({"all_proxy": "http://[::1"}) is None

# Credentials never leak through warnings.
with contextlib.redirect_stderr(io.StringIO()) as err:
    assert module.detect_shell_proxy(
        {"all_proxy": "http://user:pass@bad"}) is None
text = err.getvalue()
assert "***" in text and "pass" not in text, text

assert module.redact_proxy("http://user:p%40ss@host:8080") == "http://***@host:8080"
assert module.redact_proxy("user:secret@host:8080") == "***@host:8080"
assert module.redact_proxy("http://host:8080") == "http://host:8080"
# Credentials embedded mid-message (no scheme) must also be redacted.
assert module.redact_proxy(
    "upstream 只支援 ['http']，收到 'user'（user:pass@host:8080）"
) == "upstream 只支援 ['http']，收到 'user'（***@host:8080）"

vm = {"upstream": "http://upstream:1080"}
# No shell proxy: fail closed to the configured upstream unless direct is opted in.
assert module.init_gateway_mode(vm, {}) is None
assert module.init_gateway_mode(vm, {"CLAUDE_VM_INIT_DIRECT": "0"}) is None
assert module.init_gateway_mode(vm, {"CLAUDE_VM_INIT_DIRECT": "1"}) == ("direct", None)
assert module.init_gateway_mode(
    vm, {"http_proxy": "http://shell:7890"}) == ("proxy", "http://shell:7890")
assert module.init_gateway_mode(vm, {"http_proxy": "http://upstream:1080"}) is None
# A different scheme to the same host:port is a different upstream.
assert module.init_gateway_mode(
    vm, {"all_proxy": "socks5://upstream:1080"}) == ("proxy", "socks5://upstream:1080")

cfg = {"gateway": {"dns_upstream": "223.5.5.5"},
       "network": {"bridge": "br-test"}}
vm = {"upstream": "http://upstream:1080",
      "ports": {"dns": 1053, "tproxy": 7893, "redir": 7892,
                "controller": "127.0.0.1:9090"}}

normal = module.build_gateway_config(cfg, vm)
assert normal["rules"] == ["MATCH,UPSTREAM"]
assert normal["proxies"][0]["server"] == "upstream"
assert normal["proxies"][0]["port"] == 1080

direct = module.build_gateway_config(cfg, vm, direct=True)
assert "proxies" not in direct
assert direct["rules"] == ["MATCH,DIRECT"]

override = module.build_gateway_config(cfg, vm, upstream="socks5://shell:1080")
assert override["proxies"][0]["type"] == "socks5"
assert override["proxies"][0]["server"] == "shell"
assert override["proxies"][0]["port"] == 1080

with tempfile.TemporaryDirectory() as tmp:
    dest = pathlib.Path(tmp) / "mihomo"

    module.write_gateway_files(cfg, vm, dest, {"http_proxy": "http://shell:7890"})
    cfg_file, init_file = dest / "config.yaml", dest / "config.init.yaml"
    assert cfg_file.stat().st_mode & 0o777 == 0o600
    assert init_file.stat().st_mode & 0o777 == 0o600
    assert module.yaml.safe_load(init_file.read_text())["proxies"][0]["server"] == "shell"

    # Same proxy as the normal upstream: stale init config must not survive.
    module.write_gateway_files(cfg, vm, dest, {"http_proxy": "http://upstream:1080"})
    assert not init_file.exists()
    assert cfg_file.stat().st_mode & 0o777 == 0o600

    # No usable shell proxy: no init config (normal upstream), never silent direct.
    module.write_gateway_files(cfg, vm, dest, {"http_proxy": "http://shell:7890"})
    module.write_gateway_files(cfg, vm, dest, {})
    assert not init_file.exists()
    # Direct egress only with explicit opt-in.
    module.write_gateway_files(cfg, vm, dest, {"CLAUDE_VM_INIT_DIRECT": "1"})
    assert module.yaml.safe_load(init_file.read_text())["rules"] == ["MATCH,DIRECT"]
    assert init_file.stat().st_mode & 0o777 == 0o600

# ── 登入 shell 與必要佈建：失敗不可被掩蓋，更不能把機器鎖在門外 ──
for shell in module.GUEST_SHELLS:
    module.validate_guest_shell(shell)
for bad in ("/bin/fish", "/nonexistent/zsh", "bash", "/bin/bash;id", "/usr/bin/zsh "):
    try:
        module.validate_guest_shell(bad)
    except module.ConfigError:
        pass
    else:
        raise AssertionError(f"guest.shell 不應接受：{bad!r}")

tmpl = (ROOT / "templates/cloud-init/user-data.yaml.tmpl").read_text()
# 必要佈建集中在一支 fail-fast 腳本，由 runcmd 呼叫。
assert "[bash, /etc/claude-vm/provision-required.sh]" in tmpl
assert "set -euo pipefail" in tmpl
assert "getent group docker" in tmpl
# 先下載再執行：curl | bash 會把下載失敗當成成功執行空腳本。
assert "install.sh | bash" not in tmpl
assert '-o "$installer" https://claude.ai/install.sh' in tmpl
# localfwd 的 DNAT 需要 route_localnet 才能重路由 loopback 來源的封包。
# runcmd 只在首次開機執行，必須另外寫進 sysctl.d 才能撐過重開機。
assert "/etc/sysctl.d/90-claude-vm-localfwd.conf" in tmpl
assert "net.ipv4.conf.all.route_localnet = 1" in tmpl
# 切換登入 shell 前必須確認存在且列入 /etc/shells，且不再有無條件 usermod。
assert "[usermod, -s," not in tmpl
assert 'grep -qxF "$shell" /etc/shells' in tmpl
# zsh 首次互動登入的精靈只能靠既存的 ~/.zshrc 跳過；不可覆寫既有設定。
assert "if [[ ! -e $zshrc ]]" in tmpl
assert tmpl.index("usermod -s") < tmpl.index("/var/lib/claude-vm/provisioned")
# 完成訊息交給宿主判定就緒，不再自行宣稱 ready。
assert "claude-vm ready" not in tmpl
assert "readiness verification pending" in tmpl

print("PASS: first-boot proxy detection, redaction and init gateway rendering")
