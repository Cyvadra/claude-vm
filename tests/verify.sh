#!/usr/bin/env bash
# Isolated regression tests: no SSH, network, services, or firewall changes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export FIXTURES="$TMP" PYTHON="$(command -v python3)"
export REAL_CURL="$(command -v curl)"
sed -n '/^ipv4_normalize() {/,/^# ── audit /{ /^# ── audit /d; p; }' "$ROOT/bin/claude-vm" > "$TMP/functions"
python3 -I - "$TMP" <<'PY'
import json, pathlib, sys, copy
p = pathlib.Path(sys.argv[1])
base = {'family':'ip', 'table':'approx_gw'}
expr = [
 {'match': {'op':'==','left':{'meta':{'key':'iifname'}},'right':'virbr-test'}},
 {'match': {'op':'!=','left':{'payload':{'protocol':'ip','field':'saddr'}},'right':'@vm_src'}},
 {'drop':None}]
objects = [{'set':dict(base,name='vm_src',type='ipv4_addr',elem=['10.66.0.10','10.66.0.11'])},
           {'chain':dict(base,name='forward',type='filter',hook='forward')},
           {'rule':dict(base,chain='forward',expr=expr)}]
for case in ['good','absent','bridge','hook','verdict','extra','order','inverted','settype']:
    o = copy.deepcopy(objects)
    if case == 'absent': o.pop()
    if case == 'bridge': o[2]['rule']['expr'][0]['match']['right']='other'
    if case == 'hook': o[1]['chain']['hook']='input'
    if case == 'verdict': o[2]['rule']['expr'][2]={'accept':None}
    if case == 'extra': o[2]['rule']['expr'].insert(0,{'match':{'op':'==','left':1,'right':2}})
    if case == 'order': o.insert(2,{'rule':dict(base,chain='forward',expr=[{'accept':None}])})
    if case == 'inverted': o[2]['rule']['expr'][1]['match']['op']='=='
    if case == 'settype': o[0]['set']['type']='inet_service'
    (p/case).write_text(json.dumps({'nftables':o}))
for case, elems in {
    'members_reordered': ['10.66.0.11','10.66.0.10'],
    'members_wrapped': [{'elem': {'val': ip}} for ip in ['10.66.0.10','10.66.0.11']],
    'members_extra': ['10.66.0.10','10.66.0.11','10.66.0.99'],
    'members_missing': ['10.66.0.10'],
    'members_empty': [],
    'members_invalid': ['10.66.0.10','invalid'],
    'members_prefix': ['10.66.0.10', {'prefix': {'addr':'10.66.0.0','len':24}}],
    'members_range': [{'range': ['10.66.0.10','10.66.0.11']}],
}.items():
    o = copy.deepcopy(objects)
    o[0]['set']['elem'] = elems
    (p/case).write_text(json.dumps({'nftables':o}))
o = copy.deepcopy(objects)
del o[0]['set']['elem']
(p/'members_absent').write_text(json.dumps({'nftables':o}))
(p/'malformed').write_text('{')
PY
cat > "$TMP/curl" <<'SH'
#!/bin/sh
# Assert the real probe suppresses curlrc before any other option.
[ "$1" = -q ] || exit 90
# Assert the real probe bypasses proxies and rejects HTTP errors.
[ -z "${HTTPS_PROXY:-}${https_proxy:-}${HTTP_PROXY:-}${http_proxy:-}${ALL_PROXY:-}${all_proxy:-}" ] || exit 91
case " $* " in *' --noproxy * '*) ;; *) exit 92;; esac
case " $* " in *' -fsS '*) ;; *) exit 93;; esac
if [ "${FALLBACK:-0}" = 1 ]; then
  case "$*" in *api.ipify.org*) printf '203.0.113.9'; exit 22;; esac
fi
printf '%s' "${BODY:-203.0.113.10}"
exit "${CURL_STATUS:-0}"
SH
chmod +x "$TMP/curl"
export PATH="$TMP:$PATH"
cat > "$TMP/mocks" <<'SH'
load_global() { BRIDGE=virbr-test; GATEWAY=10.66.0.1; }
do_render() {
  [[ ${RENDER_FAIL:-0} == 0 && $1 == --list ]] || return 1
  printf 'vm1\t10.66.0.10\thttp://proxy.invalid:80\nvm2\t10.66.0.11\thttp://proxy.invalid:80\n'
}
load_vm() { VM_IP=10.66.0.10; [[ $1 != vm2 ]] || VM_IP=10.66.0.11; VM_EXPECT_EXIT_IP=${EXPECT:-}; }
info() { echo "INFO: $*"; }
die() { echo "ERROR: $*"; exit 1; }
systemctl() { return 0; }
sudo() {
  [[ $* == '-n nft -j list table ip approx_gw' ]] || return 98
  printf 'nft\n' >> "$FIXTURES/nft-calls"
  if [[ ${NFT_FAIL:-0} == 1 ]]; then printf 'sudo: permission denied\n' >&2; return 1; fi
  cat "$FIXTURES/${GUARD:-good}"
}
ip() {
  case "$*" in
    'rule show') echo '100: from all fwmark 0x1 lookup 100';;
    '-j -4 route show table 100')
      [[ ${ROUTE_FAIL:-0} == 0 ]] || return 1
      local default='[{"type":"local","dst":"default","dev":"lo"}]'
      printf '%s\n' "${ROUTES-$default}";;
    *) return 98;;
  esac
}
sysctl() { echo 1; }
public_ipv4_host() { echo 192.0.2.1; }
vm_ssh() {
  local name="$1"; shift
  case "$*" in
    true) [[ ${STOPPED:-0} == 0 ]];;
    'ip -4 -o addr show scope global')
      printf '%s\n' '2: eth1 inet 172.16.0.2/24 scope global eth1' '3: eth0 inet 10.66.0.10/24 scope global eth0';;
    'ip -4 route get '*)
      [[ ${NO_ROUTE:-0} == 0 ]] || return 1
      echo "10.66.0.1 dev eth0 src ${SOURCE:-$VM_IP}";;
    *'dig +short'*) printf '%s\n' "${DNS:-203.0.113.20}"; return "${DNS_STATUS:-0}";;
    *machineID*)
      [[ ${MISSING_ID:-0} == 0 ]] || return 255
      if [[ ${ID+x} ]]; then printf '%s\n' "$ID"
      elif [[ $name == vm2 ]]; then printf '%064d\n' 2
      else printf '%064d\n' 1; fi;;
    *)
      [[ ${NO_EXIT:-0} == 0 ]] || return 1
      if [[ ${DISTINCT:-0} == 1 && $name == vm2 ]]; then export BODY=203.0.113.11; fi
      sh -c "$*";;
  esac
}
SH
passed=0
check() {
  local label="$1" expected="$2" pattern="$3" code="$4" status=0
  # A fresh process preserves errexit in cmd_verify even though we catch its exit here.
  bash -c 'set -euo pipefail; source "$FIXTURES/functions"; HOST_HELPER=$(declare -f public_ipv4_host); source "$FIXTURES/mocks"; eval "$1"' bash "$code" > "$TMP/output" 2>&1 || status=$?
  if [[ $status != "$expected" ]] || ! grep -Fq -- "$pattern" "$TMP/output"; then
    echo "FAIL: $label (exit=$status, expected=$expected)"; cat "$TMP/output"; exit 1
  fi
  passed=$((passed+1)); echo "PASS: $label"
}
check 'healthy guest / good guard' 0 '驗證通過' 'cmd_verify vm1'
for guard in absent bridge hook verdict extra order inverted settype malformed; do
  check "guard $guard" 1 '驗證未通過' "GUARD=$guard; cmd_verify vm1"
done
check 'guest ignores explicit proxies' 0 '203.0.113.10' 'export HTTPS_PROXY=http://proxy.invalid https_proxy=http://proxy.invalid ALL_PROXY=socks5://proxy.invalid; public_ipv4_guest vm1'
check 'host ignores explicit proxies' 0 '203.0.113.10' 'eval "$HOST_HELPER"; export HTTPS_PROXY=http://proxy.invalid; public_ipv4_host'
for body in '999.999.999.999' '429.1.1.1 rate limit exceeded' '1.2.3.4 5' '1.2.3' '01.2.3.4' $'1.2.3.4\n5.6.7.8'; do
  printf -v quoted '%q' "$body"
  check "invalid body $body" 1 '驗證未通過' "export BODY=$quoted; cmd_verify vm1"
done
check 'HTTP error with IP-shaped body' 1 '驗證未通過' 'export CURL_STATUS=22; cmd_verify vm1'
check 'fallback after HTTP error' 0 '203.0.113.10' 'export FALLBACK=1; public_ipv4_guest vm1'
check 'surrounding whitespace' 0 '203.0.113.10' "export BODY=\$' 203.0.113.10\\n'; public_ipv4_guest vm1"
check 'gateway source ignores other interfaces' 0 '驗證通過' 'cmd_verify vm1'
check 'source drift' 1 '驗證未通過' 'SOURCE=10.66.0.99; cmd_verify vm1'
check 'missing route' 1 '驗證未通過' 'NO_ROUTE=1; cmd_verify vm1'
check 'CNAME then valid A' 0 '驗證通過' "DNS=\$'alias.invalid.\\n203.0.113.20'; cmd_verify vm1"
for answer in 198.18.0.10 198.19.255.254; do
  check "CNAME hides $answer" 1 '驗證未通過' "DNS=\$'alias.invalid.\\n203.0.113.20\\n$answer'; cmd_verify vm1"
done
check 'CNAME without A' 1 '驗證未通過' 'DNS=alias.invalid.; cmd_verify vm1'
check 'DNS failure with output' 1 '驗證未通過' 'DNS_STATUS=1; cmd_verify vm1'
check 'all guests stopped completes summary' 1 '驗證未通過' 'STOPPED=1; cmd_verify vm1 vm2'
check 'all exit probes fail completes summary' 1 '驗證未通過' 'NO_EXIT=1; cmd_verify vm1 vm2'
check 'missing IDs completes summary' 1 '驗證未通過' 'DISTINCT=1; MISSING_ID=1; cmd_verify vm1 vm2'
check 'duplicate exit IP' 1 '出口 IP 重複' 'cmd_verify vm1 vm2'
check 'duplicate machine ID' 1 'machineID 重複' 'DISTINCT=1; printf -v ID "%064d" 1; cmd_verify vm1 vm2'
check 'healthy distinct guests' 0 '驗證通過' 'DISTINCT=1; cmd_verify vm1 vm2'
check 'expected exit mismatch' 1 '驗證未通過' 'EXPECT=203.0.113.99; cmd_verify vm1'
for guard in members_extra members_missing members_empty members_absent members_invalid members_prefix members_range; do
  check "guard $guard with subset target" 1 '驗證未通過' "GUARD=$guard; cmd_verify vm1"
done
for guard in members_reordered members_wrapped; do
  check "guard $guard" 0 '驗證通過' "GUARD=$guard; cmd_verify vm1"
done
check 'configuration listing failure' 1 '無法列出 VM 設定' 'RENDER_FAIL=1; cmd_verify vm1'
check 'shared NAT is inconclusive' 0 '無法僅憑相同 IP 判定' 'export BODY=192.0.2.1; cmd_verify vm1'
check 'shared NAT expected match' 0 '出口 IP 符合預期' 'export BODY=192.0.2.1; EXPECT=192.0.2.1; cmd_verify vm1'
check 'shared NAT expected mismatch' 1 '與預期' 'export BODY=192.0.2.1; EXPECT=203.0.113.99; cmd_verify vm1'
for id in '' ' ' '?' null abc "$(printf '%063d' 1)" "$(printf '%065d' 1)" "$(printf '%064d' 1) " "$(printf 'A%.0s' {1..64})" "$(printf 'g%.0s' {1..64})" $'abc\ndef'; do
  printf -v quoted '%q' "$id"
  check 'invalid machine ID' 1 'machineID 取得失敗或格式無效' "DISTINCT=1; ID=$quoted; cmd_verify vm1 vm2"
done
# Run the real production probe with only its endpoint list replaced. No network.
check 'real curl ignores isolated curlrc output' 0 '203.0.113.10' '
  mkdir -p "$FIXTURES/curl-home"
  export HOME="$FIXTURES/curl-home" CURL_HOME="$FIXTURES/curl-home" XDG_CONFIG_HOME="$FIXTURES/curl-home"
  printf "203.0.113.10" > "$FIXTURES/ip-body"
  printf "output = \"%s/captured\"\n" "$FIXTURES" > "$CURL_HOME/.curlrc"
  cp "$CURL_HOME/.curlrc" "$XDG_CONFIG_HOME/curlrc"
  probe=$(declare -f public_ipv4_probe)
  probe=${probe/https:\/\/api.ipify.org https:\/\/ipv4.icanhazip.com https:\/\/ifconfig.me\/ip/file:\/\/$FIXTURES\/ip-body}
  eval "$probe"
  mkdir -p "$FIXTURES/real-bin"
  ln -s "$REAL_CURL" "$FIXTURES/real-bin/curl"
  export PATH="$FIXTURES/real-bin:$PATH"
  public_ipv4_probe
  [[ ! -e "$FIXTURES/captured" ]]
'
check 'nft inspection failure is not guard mismatch' 0 'inspection classified correctly' '
  status=0; (NFT_FAIL=1; cmd_verify vm1) > "$FIXTURES/inspection" 2>&1 || status=$?
  [[ $status == 1 ]]; grep -q "無法檢查 nft" "$FIXTURES/inspection"
  ! grep -q "守衛缺失或不符" "$FIXTURES/inspection"
  grep -q "permission denied" "$FIXTURES/inspection"
  echo "inspection classified correctly"
'
check 'single nft snapshot' 0 '驗證通過' ': > "$FIXTURES/nft-calls"; cmd_verify vm1; [[ $(wc -l < "$FIXTURES/nft-calls") == 1 ]]'
check 'unknown target fails before probes' 1 '找不到 VM：typo' 'systemctl() { echo UNEXPECTED_PROBE; exit 99; }; cmd_verify vm1 typo'
for routes in '[]' '{}' '{' '[{"type":"unicast","dst":"default","dev":"lo"}]' '[{"type":"local","dst":"default","dev":"eth0"}]' '[{"type":"local","dst":"10.0.0.0/8","dev":"lo"}]'; do
  printf -v quoted '%q' "$routes"
  check 'invalid local route' 1 'TPROXY table 100 缺少' "ROUTES=$quoted; cmd_verify vm1"
done
check 'route read failure' 1 'TPROXY table 100 缺少' 'ROUTE_FAIL=1; cmd_verify vm1'
check 'equivalent default with extra fields' 0 '驗證通過' 'ROUTES='"'"'[{"dst":"10.0.0.0/8","dev":"eth0"},{"type":"local","dst":"0.0.0.0/0","dev":"lo","scope":"host"}]'"'"'; cmd_verify vm1'
# Exercise production loaders, not the verification mocks.
python3 -I - "$ROOT/bin/claude-vm" "$TMP/loaders" <<'PY'
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text()
pathlib.Path(sys.argv[2]).write_text(text[text.index('load_global() {'):text.index('\nvm_names()')])
PY
check 'real loaders success' 0 'loaded correctly' 'source "$FIXTURES/loaders"; CONFIG="$FIXTURES/good"; do_render() { printf "VM_IP=10.66.0.10\n"; }; load_global; load_vm vm1; [[ $VM_IP == 10.66.0.10 ]]; echo "loaded correctly"'
for loader in 'load_global' 'load_vm typo'; do
  check 'real loader rejects partial failed render' 1 '無法載入' "source \"\$FIXTURES/loaders\"; CONFIG=\"\$FIXTURES/good\"; VM_IP=old; do_render() { printf 'echo UNSAFE_EVAL\\nVM_IP=new\\n'; return 1; }; $loader; echo UNEXPECTED_CONTINUATION"
  ! grep -qE 'UNSAFE_EVAL|UNEXPECTED_CONTINUATION' "$TMP/output"
done
check 'real loader valid then unknown' 1 '無法載入 VM 設定：typo' 'source "$FIXTURES/loaders"; do_render() { if [[ $* == "--env --only vm1" ]]; then printf "VM_IP=10.66.0.10\n"; else return 1; fi; }; load_vm vm1; load_vm typo; echo UNEXPECTED_CONTINUATION'
echo "All $passed regression cases passed."
