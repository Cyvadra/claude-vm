#!/usr/bin/env python3
"""Host Go tool mount regression checks; no system changes or mounts."""
import importlib.util
import os
import pathlib
import sys
import tempfile

sys.dont_write_bytecode = True
ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("vm_render", ROOT / "lib/render.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

with tempfile.TemporaryDirectory() as tmp:
    home = pathlib.Path(tmp)
    gobin = home / "custom-bin"
    gopath = home / "gopath"
    default = home / "go" / "bin"
    for path in (gobin, gopath / "bin", default):
        path.mkdir(parents=True)

    # GOBIN wins; then first GOPATH entry + /bin; then ~/go/bin.
    assert module.pick_go_bin_dir({"GOBIN": str(gobin), "GOPATH": str(gopath)}, home) == gobin
    assert module.pick_go_bin_dir({"GOBIN": "/does/not/exist",
                                   "GOPATH": str(gopath)}, home) == gopath / "bin"
    assert module.pick_go_bin_dir({"GOBIN": "", "GOPATH": str(gopath)}, home) == gopath / "bin"
    assert module.pick_go_bin_dir({"GOBIN": "", "GOPATH": "/does/not/exist"}, home) == default
    assert module.pick_go_bin_dir({"GOPATH": f"/nope{os.pathsep}/also-nope"}, home) == default

    # No Go bin directory anywhere: skip rather than fail cross-host checks.
    empty_home = home / "empty-home"
    empty_home.mkdir()
    assert module.pick_go_bin_dir({}, empty_home) is None

    original = module.detect_host_go_bin
    module.detect_host_go_bin = lambda home_src=None: default
    try:
        shared = module.host_go_tools_mount([], home)
        assert len(shared) == 1, "host Go bin must be injected once"
        mount = shared[0]
        assert mount["source"] == str(default)
        assert mount["target"] == "/opt/claude-vm/host-go-bin"
        assert mount["tag"] == "host-go-bin"
        assert mount["read_only"] is True

        # Idempotent: re-running normalisation must not duplicate the mount.
        assert module.host_go_tools_mount(shared, home) == shared

        fstab = module.fstab_lines(shared)
        assert "/opt/claude-vm/host-go-bin" in fstab
        assert "virtiofs" in fstab and ",ro" in fstab

        xml = module.filesystems_xml(shared)
        assert f"<source dir='{default}'/>" in xml
        assert "<target dir='host-go-bin'/>" in xml

        base = {
            "vm_defaults": {"vcpu": 1, "memory_gb": 1, "disk_size_gb": 1,
                            "disk_dir": str(home), "image_url": "unused"},
            "network": {"dhcp_start": "10.66.0.100"},
            "gateway": {},
            "guest": {"user": "claude", "go_tools": "none"},
            "mounts": [],
            "vms": [{"name": "test-vm"}],
        }
        off = module.normalise(dict(base, guest=dict(base["guest"])))
        assert off["mounts"] == [], "guest.go_tools=none must not inject the mount"

        on = module.normalise(dict(base, guest={
            "user": "claude", "go_tools": "auto"}))
        assert on["mounts"][0]["tag"] == "host-go-bin", "go_tools=auto must inject"

        # A host without a Go bin directory must not fail or inject anything.
        module.detect_host_go_bin = lambda home_src=None: None
        missing = module.normalise(dict(base, guest={
            "user": "claude", "go_tools": "auto"}))
        assert missing["mounts"] == [], "missing host Go bin must be skipped"
    finally:
        module.detect_host_go_bin = original

# GOBIN pointing at a generic or foreign directory must be skipped, not shared.
with tempfile.TemporaryDirectory() as tmp:
    h = pathlib.Path(tmp)
    (h / ".local" / "bin").mkdir(parents=True)
    (h / "go" / "bin").mkdir(parents=True)
    assert module.pick_go_bin_dir({"GOBIN": str(h / ".local" / "bin")}, h) == h / "go" / "bin"
    assert module.pick_go_bin_dir({"GOBIN": "/usr/bin"}, h) == h / "go" / "bin"
    assert module.pick_go_bin_dir({"GOBIN": str(h)}, h) == h / "go" / "bin"
    only = pathlib.Path(tmp) / "only"
    (only / ".local" / "bin").mkdir(parents=True)
    assert module.pick_go_bin_dir({"GOBIN": str(only / ".local" / "bin")}, only) is None

print("PASS: host Go bin detection, read-only mount, fstab/domain rendering and go_tools gate")
