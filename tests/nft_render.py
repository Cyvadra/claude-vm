#!/usr/bin/env python3
"""Structural firewall regression checks; no kernel rules or network changes."""
import importlib.util
import pathlib
import re
import sys

sys.dont_write_bytecode = True
ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("vm_render", ROOT / "lib/render.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
cfg = {
    "network": {"bridge": "virbr-test"},
    "gateway": {"drop_quic": False},
    "vms": [
        {"ip": f"10.66.0.{10+i}", "upstream": "socks5://proxy.invalid:1080",
         "ports": {"redir": 17892+i*10, "tproxy": 17893+i*10, "dns": 17894+i*10}}
        for i in range(2)
    ],
}
values = module.nft_fragments(cfg)
values.update(BRIDGE="virbr-test", GATEWAY="10.66.0.1", HOST_SVC="5432", HOST_LAN="192.168.1.0/24")
text = module.render(ROOT / "templates/approx-gw.nft.tmpl", values)
# Remove comments and normalize whitespace before structural assertions.
text = re.sub(r"\s+", " ", re.sub(r"#[^\n]*", "", text))
chain = text.split("chain prerouting_tproxy {", 1)[1].split("chain input {", 1)[0]
exemptions = re.findall(r"([^;{}]*ct status dnat[^;]*?) return", chain)
assert len(exemptions) == 1, "require exactly one DNAT-qualified listener exemption"
exemption = exemptions[0]
assert "meta l4proto { tcp, udp } th dport { " + values["GATEWAY_PORTS"] + " }" in exemption
assert chain.count("th dport { " + values["GATEWAY_PORTS"] + " } return") == 1
assert chain.index("ct status dnat") < chain.index("tproxy ip to")
assert "type nat hook prerouting priority -160" in text
assert "type filter hook prerouting priority mangle" in chain
for vm in cfg["vms"]:
    assert f'ip saddr {vm["ip"]} meta l4proto udp tproxy ip to :{vm["ports"]["tproxy"]}' in chain
    assert f'th dport 53 redirect to :{vm["ports"]["dns"]}' in text
# Evaluate only the extracted exemption predicate; this is not kernel packet testing.
match = re.search(r'ct status (\w+) meta l4proto \{ ([^}]+) \} th dport \{ ([^}]+) \}', exemption)
assert match is not None
status, protocols, port_text = match.groups()
protocols = {p.strip() for p in protocols.split(',')}
ports = {int(p.strip()) for p in port_text.split(',')}
def exempt(protocol, port, dnat):
    return status == 'dnat' and dnat and protocol in protocols and port in ports
for vm in cfg['vms']:
    for port in vm['ports'].values():
        assert not exempt('udp', port, False), 'untranslated public UDP must not be exempt'
    for protocol in ('tcp', 'udp'):
        assert exempt(protocol, vm['ports']['dns'], True), 'redirected DNS remains exempt'
print("PASS: rendered DNAT exemption, DNS ordering and per-VM TPROXY structure")
