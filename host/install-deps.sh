#!/usr/bin/env bash
# 宿主依賴安裝（Ubuntu 22.04）
#
# 目標宿主現況：qemu 6.2 / libvirt 8.0.0 / virt-install / cloud-localds 已具備。
# 本腳本可重複執行，只補缺的部分。
set -euo pipefail

PKGS=(
  # 虛擬化
  qemu-kvm qemu-system-x86 qemu-utils
  libvirt-daemon-system libvirt-clients
  virtinst              # virt-install
  cloud-image-utils     # cloud-localds，產生 cloud-init seed

  # 網關
  nftables

  # 渲染與設定解析
  python3-yaml
  curl
)

apt-get update
apt-get install -y --no-install-recommends "${PKGS[@]}"

# virtiofsd：Ubuntu 22.04 的 apt 沒有獨立套件，
# 但 qemu-system-common 已在 /usr/lib/qemu/virtiofsd 提供（QEMU 6.2 內建 C 版）。
# libvirt 會自動從此路徑啟動它，不需要額外設定。
if [[ ! -x /usr/lib/qemu/virtiofsd ]]; then
  echo "ERROR: /usr/lib/qemu/virtiofsd 不存在，virtiofs 無法使用" >&2
  echo "       QEMU 7.0 之後已移除 C 版 virtiofsd，屆時需改用 Rust 版（crates.io/virtiofsd）" >&2
  exit 1
fi

systemctl enable --now libvirtd

# sudo 預設 env_reset 會剝離 proxy 變數與 CLAUDE_VM_INIT_TIMEOUT；render 需要從
# 「啟動 claude-vm 的 shell」取代理來產生首次開機設定，等待逾時也需要可覆寫。
# 檔名不能含 '.'，否則 sudoers.d 會忽略。
SUDOERS_DROPIN=/etc/sudoers.d/claude-vm-proxy
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
# 只對 claude-vm 本身生效（Defaults!cmnd），不影響宿主其他 sudo 命令。
CLAUDE_VM_BIN="$(realpath "$(dirname "${BASH_SOURCE[0]}")/../bin/claude-vm")"
[[ $CLAUDE_VM_BIN =~ ^/[A-Za-z0-9_./-]+$ ]] \
  || { echo "ERROR: claude-vm 路徑含 sudoers 不支援的字元：$CLAUDE_VM_BIN" >&2; exit 1; }
cat >"$tmp" <<EOF
# Installed by claude-vm. Preserve proxy variables across sudo for claude-vm
# only, so the renderer can build the first-boot init gateway from the shell.
Defaults!$CLAUDE_VM_BIN env_keep += "http_proxy https_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY CLAUDE_VM_INIT_TIMEOUT CLAUDE_VM_INIT_DIRECT"
EOF
chmod 0440 "$tmp"
visudo -cf "$tmp" >/dev/null
install -m 0440 -o root -g root "$tmp" "$SUDOERS_DROPIN"
echo "sudoers: 已安裝 $SUDOERS_DROPIN（僅 $CLAUDE_VM_BIN 保留 proxy 與 timeout 環境變數）"

echo "--- 版本確認 ---"
virsh --version
qemu-system-x86_64 --version | head -1
/usr/lib/qemu/virtiofsd --help >/dev/null 2>&1 && echo "virtiofsd: present"

echo "OK"
