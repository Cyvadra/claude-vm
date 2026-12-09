# 設計決策

記錄已定案的選擇與被否決的替代方案，避免日後重複討論。

## D1　攔截點：TPROXY，而非 TUN

**選擇**：宿主側 nftables `PREROUTING` + `tproxy`，mihomo `tproxy-port`。

**理由**：TUN 模式（`auto-route` / `auto-redirect` / `strict-route`）作用於**本機產生**的流量，走 `OUTPUT`。VM 封包從 `virbr-approx` 進來，走 `PREROUTING → FORWARD → POSTROUTING`，永遠不碰 `OUTPUT`；`include-uid` 比對 socket 擁有者，轉發封包沒有 socket。所以 TUN + uid 過濾對 VM 無效，不是參數可調的問題。

**否決的替代**：客體內安裝代理客戶端（違反「不可見」，且每台 VM 都要維護）；`REDIRECT`/`redir-port`（只支援 TCP，且丟失原始目的地）。

## D2　VM 網路：獨立 NAT 網段，不橋接區網

**選擇**：`virbr-approx` / `10.66.0.0/24`，宿主為閘道，`forward mode='nat'`。

**理由**：透明代理要求宿主是 VM 的預設閘道。一旦 VM 直接橋接到宿主所在區網，封包不經宿主，沒有任何攔截點。

**代價**：VM 無法取得區網 IP，區網也無法主動訪問 VM。已確認可接受。

## D3　網關是獨立實例，不與宿主共用代理

**選擇**：`approx-gateway@.service` 樣板單元（每台 VM 一個實例，專用使用者 `approx-gw`，獨立 data dir 與控制器端口）。改版前是單一 `approx-gateway.service`。

**理由**：宿主可能已經跑著自己的代理客戶端。把 VM 網關混進去會讓兩者的設定生命週期與故障域互相牽連。獨立實例可以單獨重啟、單獨換上游、單獨回滾。

## D4　代理不由本倉庫管理，只接受上游位址

**選擇**：`config.yaml` 只描述上游位址——全域預設 `gateway.upstream`，可被每台的 `vms[].upstream` 覆寫（`http://` 或 `socks5://`，可帶帳密）。網關把該台 VM 流量全部送過去，規則為 `MATCH,UPSTREAM`。

**理由**：

- 代理的部署、訂閱、節點選擇、健康檢查屬於另一個系統，不該被複製進這個倉庫
- 國內外分流發生在**上游**：上游收到 CONNECT 請求時看到域名，自己決定直連或走節點。本倉庫不需要、也不應該知道分流規則
- 使用者換代理只要改一行設定，不必重新渲染訂閱

**修正（2026-11-02，實測）**：上面的「前提」對 approx 的 listener 不成立。26 個 listener 全部是 `type: mixed`、`proxy: <單一節點>`，是一條直通管，不含任何規則。宿主自己的 278 條規則只作用在它的主入口 `mixed-port: 7890`，與這些 listener 無關。

實測：客體查 `myip.ipip.net` 回報「美国 乔治亚州 亚特兰大」，也就是國內站點也走美國節點。

**決定**：不做分流，全量走節點。理由是分流會讓國內流量以宿主真實公網 IP 出去，與「VM 不帶可識別身分」的目標相反。代價是國內訪問繞一圈，對 Claude Code 的實際負載影響很小。

**否決的替代**：讀取代理客戶端的訂閱檔並自行渲染規則引擎（把代理管理耦合進來，且要處理 `mixed-port` 埠衝突、listener 位址衝突、節點命名等一堆與本專案無關的細節）。

## D5　儲存：virtiofs

**選擇**：`<filesystem type='mount' driver type='virtiofs'/>` + `memfd` 共享記憶體後端。

**理由**：`~/workspace` 35G，不可能複製。9p 在 metadata 密集操作（`git status`、`rg`）上明顯偏慢，而 Claude Code 的工作負載正好是這一類。

**已驗證**：QEMU 6.2 內建 `/usr/lib/qemu/virtiofsd`，Ubuntu 22.04 的 apt 無獨立套件，libvirt 會自動偵測。

**風險**：C 版 virtiofsd 在 QEMU 7.0 後被移除；`accessmode=passthrough` 要求客體 uid 與宿主一致。

## D6　宿主服務：nftables DNAT + `route_localnet`

**選擇**：`host_fwd` 鏈把 `10.66.0.1:<port>` DNAT 到 `127.0.0.1:<port>`，端口集合宣告在 `host_svc`。

**理由**：宿主多數資料庫只綁 loopback。改它們的 `listen_addresses` 是侵入式變更，且會被套件升級覆蓋。DNAT 是純網路層，零行程開銷。

**前提**：`net.ipv4.conf.virbr-approx.route_localnet = 1`，否則核心會把 DNAT 到 127.0.0.1 的封包判定為 martian 丟棄。

## D7　元件可移植，而非另開一台網關 VM

**選擇**：網關寫成自成一體的元件（模板 + 單元 + 狀態腳本），宿主側部署只是它的一種落地方式。

**理由**：最初需求是單台 VM；現已支援多台（D11），但網關仍以元件形式部署在宿主，不另開網關 VM。多一台網關機器帶來的是可重建性，代價是多一跳與多一層維護。真正需要「跨宿主複用」的是**程式碼**，不是**機器**。

## D8　跨宿主複用：零硬編碼

**選擇**：所有可變項收斂到 `config.yaml`；`lib/render.py` 負責驗證與渲染；`bin/claude-vm` 只做系統操作。

**具體要求**：

- 不得出現特定使用者家目錄、固定網段、固定上游位址的硬編碼
- 模板用 `@@VAR@@`，渲染時檢查有無殘留佔位符
- `check` 驗證網段衝突、埠佔用、`/dev/kvm`、`virtiofsd`、核心二進位、上游可連性
- 客體 uid 由設定決定，不假設 1000

## D9　工具鏈與快取：全部讀寫共享

**選擇**：`/usr/local/go`、`~/.nvm`、`~/go`（GOPATH/GOMODCACHE）、`~/.cache/go-build`、`~/.npm` 全部以讀寫方式掛入客體，路徑與宿主一致。

**理由**：這些目錄合計約 6.9G。客體內重裝一份等於白佔磁碟，而且版本會漂移。共享後客體不需要安裝 Go 或 Node。

**權限如何解決**：`accessmode=passthrough` 讓客體 uid 直接對應宿主 uid。`config.yaml` 的 `guest.uid` 必須等於宿主檔案擁有者（本機為 1000），否則客體看到的是別人的檔案，寫入會失敗。

**修訂（2026-11-02，實測後收窄）**：原本的風險評估寫「Go 的快取是內容尋址 + 原子 rename，實務上安全；但 GOMODCACHE 的下載鎖在 virtiofs 上未必可靠」。壓測結果是**兩者都不可靠**，見 D13。

現在共享的只剩：`/usr/local/go`（實際唯讀）、`~/.nvm`、`~/programs`、`~/.kube`、`~/.docker`。`GOMODCACHE`、`GOCACHE`、npm cache 改為各 VM 本地。

**注意**：`/usr/local/go` 是 `root:root 755`，客體以 uid 1000 只能讀——即使掛載為讀寫，實際效果仍是唯讀。這是檔案權限的自然結果，不是設定。

## D10　QUIC 處理

**選擇**：上游是 HTTP 代理時，在 nft 層 `reject` UDP/443。

**理由**：HTTP CONNECT 無法承載 UDP，QUIC 必然失敗。若不主動 reject，瀏覽器會等到逾時才回退到 TCP，體感極差。`reject` 送 ICMP port unreachable，回退幾乎立即。

**若上游是 socks5 且支援 UDP**：`drop_quic: no`，QUIC 直通。

## D11　多台 VM：共用網路，per-VM 網關

**選擇**：一個網段、一張 nft 表、一組 fwmark 與路由表；每台 VM 一個 mihomo 實例、一個上游、一組埠位。分派靠 nft 的 `ip saddr`。

**理由**：REDIRECT 以 DNAT 改寫目的地址／埠；TPROXY 則保留封包目的地址／埠，指定透明 socket 的查找埠，搭配 mark 與 local route 完成本機投遞。只要每台實例監聽不同埠，`fwmark 0x1` 與 `table 100` 就能共用，不需要 per-instance 路由命名空間。這比「每台一個網段、一個網橋、一個網關」省掉 N 個 subnet、N 個 libvirt network、N 組 sysctl。

**前提**：每台 VM 需要穩定的 IP，因此用 libvirt 的 `<dhcp><host mac= ip=/>` 靜態綁定，並在 domain XML 顯式指定 MAC。

**否決的替代**：每台獨立網段（隔離更徹底，但網段與防火牆規則數量隨台數線性增長，且對「同宿主、少台數」是過度設計）。

## D12　身分邊界：哪些可以共用，哪些不行

**已驗證的機制**（靜態分析 `~/.local/share/claude/versions/2.1.316`，見 `docs/claude-identity.md`）：

- `machineID` 與 `userID` 都是**本機 `crypto.randomBytes(32)` 隨機產生後持久化**在 `~/.claude.json`，不從 `/etc/machine-id`、hostname、MAC 或 CPU 推導
- 兩者都沒有「登入後被伺服器值覆寫」的路徑
- OpenTelemetry 的 `host.id` 另外讀 `/etc/machine-id`，與 config 的 `machineID` 是兩個欄位
- 客體的 `/etc/machine-id` 由 systemd 首次開機產生（基礎映像該檔為 0 byte），且實際上等於 libvirt 的 domain UUID

**結論**：只要 `~/.claude` 不共用，每台的 `machineID` / `userID` / `host.id` 自然不同。不需要額外處理。

**禁止掛載**（`lib/render.py` 的 `DENY_MOUNTS` 強制拒絕，包含其祖先目錄）：

```
~/.claude  ~/.config/claude  ~/.config/gh
~/.aws     ~/.config/gcloud  ~/.netrc  ~/.git-credentials
```

`~/.ssh` 原本也在名單內；D15 依使用者要求改為可共用，因此從名單移除。

**可以共用**：`/usr/local/go`、`~/.nvm`、`~/programs`、`~/.kube`、`~/.docker`。前三項是工具鏈，沒有身分；後兩項是憑證，屬於已知的取捨（見下）。快取（`GOMODCACHE`/`GOCACHE`/npm）已改為各 VM 本地（D13）。

**每台獨立**：工作目錄。宿主的 `~/.ssh` 預設共用（D15），SSH 身分因此不再是每台獨立的。git 身分自 D17（2026-12-07）起改回沿用宿主 `git config --global`。

**仍然共用的身分向量**：`~/.kube`、`~/.docker`。`~/workspace` 已改為 per-VM；上游與出口每台獨立（D11）。這些是明示的取捨，不是遺漏。

## D13　共用目錄只保證並發讀取，寫入必須獨佔

**發現（2026-11-02）**：兩台 VM 同時對共用的 `GOMODCACHE` 執行 `go build`，出現兩種錯誤：

```
open .../v1.6.0.zip169018983.tmp: no such file or directory
rename .../v0.9.1.zip605210717.tmp .../v0.9.1.zip: input/output error
```

**根因**：不是 Go 的鎖失效。同一台 VM 內 4 個並發程序跑 `go mod download all` 全部成功，證明 `flock` 在單一 virtiofs 掛載上是正常的。問題在於**兩個 virtiofsd 實例掛載同一個宿主目錄時，各自的 dentry / attribute 快取不互通**——A 建立的暫存檔在 B 的快取裡不存在，rename 也因此失敗。

**驗證**：同樣的並發建置改用各 VM 本地快取（`GOMODCACHE=/tmp/gomod GOCACHE=/tmp/gocache`），兩台各三輪全部成功。

**結論與規則**：

- 共用目錄**並發讀取**安全
- 共用目錄**並發寫入**不安全，與程式語言的鎖無關，是 virtiofs 的語意
- 因此 `GOMODCACHE`、`GOCACHE`、npm cache 一律留在各 VM 本地磁碟
- `~/workspace` 本來就 per-VM，現在理由更充分
- `~/.nvm`、`~/programs` 仍共用，但**不可從兩台 VM 同時寫入**（例如同時 `nvm install`）

**代價**：每台 VM 首次建置要自行下載模組，約 1–3 GB。換來的是正確性。

**否決的替代**：共用快取掛成唯讀 + 本地 overlay。技術上可行，但要引入 overlayfs 與兩層路徑，複雜度遠高於收益。

## D14　時區：全域預設 + per-VM 覆寫

**選擇**：`guest.timezone` 是全域預設，`vms[].timezone` 可逐台覆寫；省略時沿用全域值。兩者都必須存在於 tzdata。

**理由**：時區是裝置指紋之一。兩台 VM 用同一個時區而出口在不同國家，會多出一個不必要的共同特徵。預設值 `America/New_York` 對應 us-usa 出口；走 UK 上游的 VM 設為 `Europe/London`。

**實作**：`normalise()` 把實際值寫進 `vm["timezone"]`；cloud-init 以 `timezone: @@GUEST_TZ@@` 套用；`validate()` 逐台檢查格式與 tzdata 存在性。

## D15　共用宿主 `~/.ssh`（2026-11-04 改動）

**選擇**：`mounts` 全域加入 `{ source: ~/.ssh, tag: ssh }`，掛到客體 `/home/claude/.ssh`，讀寫。`DENY_MOUNTS` 移除 `~/.ssh`。

**理由**：VM 內的 agent 要直接連既有的各台伺服器。逐台複製 `config`、私鑰與 `known_hosts`（或在每台重新產生金鑰、逐台貼到各伺服器）不現實；整份共用後，宿主 `ssh <host>` 的設定與金鑰在客體內原樣可用。

**管理金鑰不放在 `~/.ssh`**：`~/.ssh` 被宿主目錄覆蓋後，cloud-init 寫進 `~/.ssh/authorized_keys` 的內容會被蓋掉；若掛載在 cloud-init 寫入前就生效，甚至會直接改寫宿主的 `~/.ssh/authorized_keys`。因此改寫到 `/etc/ssh/authorized_keys.d/<user>`，並在 `/etc/ssh/sshd_config.d/` 加 drop-in：

```
AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys.d/%u
```

`runcmd` 會 `systemctl try-reload-or-restart ssh` 讓 drop-in 生效。

**連帶修正**：

- `gen-ssh-key.sh`：偵測 `~/.ssh` 是 virtiofs 時跳過，否則 `ssh-keygen` 會把客體金鑰寫進宿主的 `~/.ssh`。
- `reset --rotate-ssh`：同樣跳過刪除 `~/.ssh/id_ed25519`，否則會刪到宿主的金鑰。
- `chown`：改為 `find -xdev` 並逐一 `-prune` 掛載點。原本的 `chown -R ~` 在掛載已生效的開機回合會遞迴進宿主目錄，改到宿主檔案的擁有者。
- 客體加裝 `netcat-openbsd`：宿主 `~/.ssh/config` 的 `ProxyCommand nc -X connect …` 需要它。

**代價（明示的取捨）**：

- 每台 VM 不再是獨立的 SSH 身分。`~/.ssh` 內任何寫入（`known_hosts`、`config`、新金鑰）都會回寫宿主，所有 VM 共享。
- 依 D13，多台並發寫入同一個共用目錄不安全；`ssh` 同時更新 `known_hosts` 可能掉條目。
- VM 內有 `sudo` 的程式可以修改宿主的金鑰與 `config`。這是使用者要求的便利性的直接代價。
- 只要連線、不想讓 VM 改到宿主時，可把該筆 mount 設 `read_only: true`；缺點是 `known_hosts` 不更新，新主機每次連線都要確認指紋。

**既有 VM 的套用方式**：cloud-init 只跑首次開機，光 `render` + `vm --redefine`
不會長出 `/etc/fstab` 的掛載行與 sshd drop-in。兩條路：

1. 重建：`bin/claude-vm destroy <name> --purge` 後重跑 `up`。`~/workspace` 在宿主，
   資料不受影響；客體內的登入狀態會消失。
2. 原機套用（停機前先做，管理金鑰仍有效）：在客體內安裝
   `/etc/ssh/authorized_keys.d/<user>`（`.state/keys/<name>.pub` + 宿主公鑰）、
   `/etc/ssh/sshd_config.d/10-claude-vm-authorized-keys.conf`，`systemctl reload ssh`，
   並把 `ssh /home/<user>/.ssh virtiofs defaults,_netdev,nofail,x-systemd.device-timeout=10 0 0`
   追加到 `/etc/fstab`；接著宿主 `virsh shutdown` → `bin/claude-vm vm <name> --redefine`
   → `virsh start`。

## D16　forward 鏈 fail-closed：未受管來源位址一律不得轉發

**背景（2026-12-06）**：`prerouting_nat` 與 `prerouting_tproxy` 都只匹配已登記的
`ip saddr`，鏈末尾沒有兜底規則，兩個鏈的 policy 又都是 `accept`。而 libvirt 對
**整段網段**放行並做 MASQUERADE：

```
-A LIBVIRT_FWO -s 10.66.0.0/24 -i virbr-approx -j ACCEPT
-A LIBVIRT_PRT -s 10.66.0.0/24 ! -d 10.66.0.0/24 -j MASQUERADE
```

結果是：任何不在 `vms[]` 清單上的來源位址，封包穿過兩個 prerouting 鏈而不被改寫，
落到 `forward`（同樣無匹配）→ `LIBVIRT_FWO` ACCEPT → POSTROUTING MASQUERADE →
**以宿主真實公網 IP 直接出口**。整條路徑沒有任何錯誤訊息，VM 內看起來一切正常。

**觸發條件不需要人為惡意**：

- `vms:` 清單重排或中間插入一台——`derive_ip()` 是 `dhcp_start + index`，後續 VM 的
  派生 IP 全部改變，而已開機的 VM 仍握著舊租約
- `mac: random` 輪換後，DHCP 保留依賴 hostname 匹配（`dhcp_hosts()`）；hostname 未按
  預期送進 option 12 就會從動態池取得位址
- 任何裝置接入 `virbr-approx`

**選擇**：在 `forward` 鏈加一條前置 drop，只放行 `vm_src` 集合內的來源位址。

```
set vm_src { type ipv4_addr; elements = { <各台 VM 的 ip> } }
...
iifname "<bridge>" ip saddr != @vm_src drop
```

**理由**：這是唯一一種「錯了完全沒有症狀」的失效模式。其餘所有問題都會以連不上、
驗證失敗或日誌報錯的形式暴露；這一條不會。寧可讓它完全不通，也不要靜默洩漏。

**不採用 `forward` chain policy drop**：`policy drop` 會連非本網橋的轉發一併影響，
且需要把 `bypass4`、NTP、host_svc 全部逐條放行才能維持現行行為，改動面大而收益相同。
前置 drop 只針對「來源不在清單上」這一種情況，行為其餘不變。

**配套**：`verify` 增加三項檢查——

1. `nft` 的 `vm_src` 元素與完整設定 VM IP 一致，且 forward 首條守衛規則、hook 與 bridge 正確（避免缺少／殘留來源或守衛被回滾）
2. 客體實際 IPv4 等於 `VM_IP`（漂移偵測）
3. 比對出口與宿主直連公網 IP；相同時警告可能共用 NAT 或繞過，不直接判定失敗。相同／不同 IP 都不能單獨證明代理路徑。若 `vms[].expect_exit_ip` 有設定則仍精確比對，不符失敗

第 3 項的宿主基準值必須**繞過宿主自身的代理設定**取得，否則量到的是節點 IP。
實測 `api.ipify.org` 在宿主直連時不可達，因此改為多端點輪替
（`api.ipify.org` → `ipv4.icanhazip.com` → `ifconfig.me/ip`）。

## D17　git 身分改回沿用宿主（2026-12-07 改動）

**背景**：D11 多 VM 改版時，把客體 git 身分從宿主 `git config` 改成 per-VM 的
`<name>` / `<name>@claude-vm.local`。實際使用時 `user.name` 直接等於 VM 名稱
（例如 `claude-vm-us-latest`），commit 看起來像代理節點署名；使用者要求改回自己的身分。

**選擇**：`render.py` 恢復 `detect_git_identity()`，渲染時讀宿主
`git config --global user.name` / `user.email`；宿主未設定時才退回
`<name>` / `<name>@claude-vm.local`。

**代價**：commit 作者會帶出宿主可識別身分，與 D12 原本「不洩漏宿主」的目標相反。
這是使用者明示的取捨。`~/.claude`、`~/.ssh` 等其餘隔離機制不變。

**既有 VM**：`/etc/claude-vm/gitconfig` 是 cloud-init 首次開機寫入的，不會自動更新；
需手動覆蓋，或更新該檔後再跑 `bin/claude-vm reset --scrub-git`。新渲染的 VM 直接生效。

## D18　登入 shell 可設定，補上 zsh 的 PATH（2026-12-07）

**背景**：客體內安裝 zsh 並 `chsh` 之後，`claude` 變成找不到。執行檔其實在
`~/.local/bin/claude`，問題在 PATH：工具鏈全部寫在 `/etc/profile.d/claude-vm-toolchain.sh`，
而 zsh 不讀 `/etc/profile`。Ubuntu 的 `/etc/zsh/zprofile` 只有註解，沒有載入
`/etc/profile`，於是 zsh 登入 shell 只繼承 sshd 的最小 PATH，`~/.local/bin`、
`GOROOT`、nvm、conda 全部消失。只有 bash 登入 shell 正常。

**選擇**：

1. `guest.shell`（預設 `/bin/bash`）可設為 `/usr/bin/zsh`，並把 `zsh` 納入安裝套件。
   使用者仍由 cloud-init 的 `users` 模組以 `/bin/bash` 建立：該模組在 `packages`
   之前執行，當時 zsh 尚未安裝，直接指定會建立失敗。runcmd 最後再 `usermod -s`
   切換。
2. 寫入 `/etc/zsh/zprofile`：`emulate sh -c '. /etc/profile'`，讓 zsh 登入 shell
   也載入 `/etc/profile.d`。不寫 `~/.zprofile`，避免每個使用者各一份，且家目錄
   有可能被宿主目錄掛載覆蓋。
3. cloud-init 最後建立 `/usr/local/bin/claude -> /home/<user>/.local/bin/claude`，
   與 `go` 相同做法。非登入 shell（`ssh host cmd`、腳本、systemd）不載入 profile.d，
   只能靠固定的 PATH 位置。

**代價**：`/usr/local/bin/claude` 指向客體使用者的安裝，專案本來就是單一 guest 使用者，
多使用者需要另做。原生安裝器自動更新只會重指 `~/.local/bin/claude`，外層連結
跟著走，不需維護版本。

**既有 VM**：cloud-init 只在首次開機執行。已存在的 VM 需手動補
`/etc/zsh/zprofile` 與 `/usr/local/bin/claude` 連結，或重建；`~/.zprofile` 也可
臨時補救，但只影響單一使用者。

**補充（2026-12-09）**：zsh 在互動登入且家目錄沒有任何 startup 檔時，會執行
`zsh-newuser-install` 精靈。這是 zsh 本身的行為，`/etc/zsh/zprofile` 無法阻止。
佈建腳本在切換到 bash 以外的 shell 時，若 `~/.zshrc` 不存在就寫入一行註解；
已存在則不覆寫。僅建立單一檔案，仍不維護逐使用者的 shell 內容。

## D19　共用宿主 Go 工具（唯讀）與 shellcheck（2026-12-08）

**背景**：VM 內只找得到 `go`。`/usr/local/go` 已共享，`profile.d` 的 PATH 也有
`$GOPATH/bin`，但 `GOPATH=$HOME/go` 是客體本地路徑；宿主用 `go install` 裝的
`golangci-lint`、`swag`、`gopls` 等都在宿主 `~/go/bin`，從未掛進 VM。
`shellcheck` 宿主本身沒有安裝。

**選擇**：

1. `render.py` 自動偵測宿主 Go 工具目錄：`GOBIN` → `GOPATH` 第一項 `/bin` →
   `~/go/bin`。偵測不到就略過，`claude-vm check` 仍須通過。
   候選目錄必須在家目錄之下，且不是 `~/.local/bin`、`~/bin` 或 `DENY_MOUNTS`
   內的路徑；不合格就警告並略過，不讓 `check` 失敗。
2. 偵測到時以**唯讀** virtiofs 掛到客體 `/opt/claude-vm/host-go-bin`，
   tag 固定為 `host-go-bin`。不掛在客體 `$HOME/go/bin`：那裡是 `GOPATH/bin`，
   `go install` 要寫入，且共用目錄不可並發寫入（D13）。掛在 `/opt` 也讓
   `chown_cmd` 不必處理家目錄內的宿主檔案。
3. `guest.go_tools` 可設 `auto`（預設）或 `none`，比照 `guest.ssh_keys`。
4. PATH 把 `/opt/claude-vm/host-go-bin` 放在最後，客體自行 `go install` 的版本
   與系統套件（apt 的 `gh`、`shellcheck` 等）都優先。非登入 shell 不讀 profile.d，改由
   `/etc/claude-vm/link-host-go-tools.sh` 把工具 `ln -sf` 到 `/usr/local/bin`；
   `claude-vm-host-go-tools.service` 每次開機刷新。既有檔案、非本腳本管理的
   連結、以及 `go`/`gofmt` 一律不覆蓋。
5. `shellcheck` 宿主沒有，直接加入 cloud-init 的 apt 套件（noble `universe`）。

**架構前提**：樂觀假設客體 CPU 架構與宿主相同（目前映像固定 amd64）。
架構不同或客體 glibc 較舊時，共享 binary 會 `Exec format error` 或
`GLIBC_... not found`；fallback 是在客體自行 `go install`。

**安全性**：宿主 binary 變成可在 VM 內執行，這是新的信任面；但 `/usr/local/go`
與 `~/.ssh` 本來就共享，隔離等級沒有再下降。fstab 的 `ro` 是一般掛載選項，
有 root 的客體仍可 remount；本設計防的是正常寫回，不是對抗惡意客體。
libvirt `<readonly/>` 需要較新的 virtiofsd，這裡不依賴它。

**既有 VM**：cloud-init 不重跑，重建（`destroy --purge` 後 `up`）是乾淨路徑；
`~/workspace` 在宿主，專案資料不受影響，客體本地登入與快取會消失。

**否決的替代**：掛在客體 `~/go/bin`（與 `go install` 衝突、違反 D13）；
共享整個 `~/.local/bin`（含大量宿主專屬 Python entry-point 與絕對路徑）；
在每台 VM 用 `go install` 重裝（每台下載、耗時、佔空間）。

## D20　首次開機走啟動 shell 的代理，完成後切回設定上游（2026-12-08）

**背景**：`config.yaml` 的 `gateway.upstream`／`vms[].upstream` 是**穩定狀態**的出口。
但首次開機的 cloud-init 要 apt 更新、下載 Claude Code，使用者要求這段期間改用
「執行 `bin/claude-vm` 的宿主 shell」的 `all_proxy`／`https_proxy`／`http_proxy`，
因為設定檔裡的節點可能還沒準備好、或不是當下可用的出口。完成後再切回設定上游。

**選擇**：

1. **三種首次開機模式**，在 `render` 時決定：
   - shell 有可用代理且與該台 `upstream` 不同 → `config.init.yaml` 指向 shell 代理，
     規則 `MATCH,UPSTREAM`。
   - shell 沒有可用代理（或值無效） → `config.init.yaml` 為 `MATCH,DIRECT`，
     不設 `proxies`。**直連是明示的 fallback，不中止部署。**
   - shell 代理與該台 `upstream` 相同 → 不產生 init 設定，直接用正常設定。
   取值順序 `all_proxy` → `https_proxy` → `http_proxy`，同名小寫優先；沒有
   `://` 補 `http://`；用既有的 `parse_upstream()` 驗證，無效值警告後跳過。
   `no_proxy` 不參與：VM 只有單一上游，不是逐目的地直連。
2. **切換靠換 per-VM mihomo 的上游**，不引入第二個代理或客體 env。客體仍然
   完全不知道代理存在，apt／curl／安裝器不必改設定。
3. **狀態由宿主 marker 驅動**：`.state/initialized/<name>` 只在網關成功切回
   `config.yaml` 上游後寫入。客體另有 `/var/lib/claude-vm/initializing`。
   `cmd_image` 建立新磁碟時寫 `.state/pending/<name>/`（清掉舊 marker、凍結當下的
   `config.init.yaml`）；`desired_gateway_src()` 只在 pending 且無 marker 時用凍結的
   init 設定。兩者皆無的舊版磁碟由 `adopt_legacy()` 直接標記為已初始化。
4. **警告由宿主在切換後移除，不讓 cloud-init 自己移除**。警告掛在
   `/etc/issue`（console 登入前）、`/etc/issue.net` + sshd `Banner`（SSH 登入前）、
   `/etc/update-motd.d/00-claude-vm-init`（登入後，讀客體旗標）。若 cloud-init 完成
   就自行移除，而宿主等待逾時／中斷，會留下「看起來可用、實際仍走啟動代理」的狀態。
5. **`up`／`vm`／`start` 預設等待**（`CLAUDE_VM_INIT_TIMEOUT`，預設 1800 秒），
   `--no-wait` 只開機。多台 `up` 先全部開機，再同時輪詢，各自獨立 deadline；
   一台卡住不延後其他台的切換。逾時或 cloud-init error 時保留 init 設定與警告，
   並提示用 `finalize --force` 逃生。
6. **sudoers drop-in**：本機 `/etc/sudoers` 的 proxy `env_keep` 是註解掉的，
   `sudo bin/claude-vm` 會在 `render.py` 執行前剝離 proxy 變數。`host/install-deps.sh`
   安裝 `/etc/sudoers.d/claude-vm-proxy`（`0440 root:root`，先 `visudo -cf` 驗證），
   以 `Defaults!<bin/claude-vm>` 限定只對 claude-vm 生效，只 `env_keep` proxy 變數、
   `CLAUDE_VM_INIT_TIMEOUT` 與 `CLAUDE_VM_INIT_DIRECT`，不授予額外權限。
7. **無 shell 代理時 fail closed**：沿用設定上游，不產生 init 設定；直連需
   `up --direct-init`（`CLAUDE_VM_INIT_DIRECT=1`）明確選擇。副作用是 `image` 下載也會走 shell
   代理，可用 `no_proxy` 控制。

**安全性**：代理 URL 可能含 `user:pass`。所有警告與 `--check` 輸出都經
`redact_proxy()`；不當命令列參數傳遞；憑證只存在 0600 的
`.state/rendered/vms/<name>/mihomo/config.init.yaml`、`.state/pending/<name>/config.init.yaml` 與安裝後的
`/etc/approx-gateway/<name>/config.yaml`（`approx-gw` 擁有）。切換後 normal 設定
覆蓋 init，marker 阻止再次安裝 init。直連模式會在首次開機期間使用宿主真實出口，
終端與文件都明確提示。

**既有 VM／marker 遺失**：沒有 pending 狀態的磁碟（本功能之前建立）直接採用為已初始化，
不會切到 init 設定，也不要求客體佈建標記。pending 中的 VM 若已在執行且 `cloud-init`
為 `done` 就補 finalize；停止中的會安裝凍結的 init 設定再開機，完成後切回。手動 `virsh start`
不經工具，警告與 init 設定會保留——這是刻意的 fail-safe。

**否決的替代**：讓 cloud-init 依 `config.yaml` 的代理下載，完成後再切換（違反需求，
且第一次開機就可能因節點不可用而失敗）；在客體寫 proxy env／apt.conf（只覆蓋
會讀 env 的工具，且客體會知道代理存在）；沒有 shell 代理時中止部署（使用者明確
選擇直連）；用 `no_proxy` 逐目的地直連（VM 是單一上游，無法表達）。

## D21　就緒由客體健康檢查決定，不由 cloud-init 狀態決定（2026-12-09）

**問題**：一次首次開機中，DNS 解析逾時導致套件與 Claude Code 安裝失敗，cloud-init
仍把 lifecycle 標成 `done`；runcmd 的 `curl | bash` 在沒有 `pipefail` 時把下載失敗
當成執行空腳本，後續的無條件 `usermod -s /usr/bin/zsh` 又把登入 shell 指到未安裝的
zsh，sshd 直接拒絕所有登入。宿主只解析 `status: done`，於是標記 `ready` 的同一條路徑
也無法再被 SSH 診斷，等待端只能顯示「仍在初始化」。

**選擇**：
1. 必要佈建（docker 群組、Claude Code 安裝與 PATH 連結、登入 shell）集中在一支
   `set -euo pipefail` 腳本，成功後才寫 `/var/lib/claude-vm/provisioned`。下載與執行
   分離，`curl` 失敗直接中止。kubectl、Miniconda 維持可選。
2. 登入 shell 只在目標存在、可執行且列入 `/etc/shells` 時切換，否則保留 bash 並
   讓佈建失敗。`guest.shell` 只接受 bash／zsh 的四個標準路徑。
3. `finalize_vm()` 在切換上游與寫 marker 前檢查：管理 SSH、登入 shell、免密 sudo、
   非互動 PATH 下的 `claude`，以及佈建標記（已初始化的 VM 略過標記）。所有自動與
   手動入口共用此檢查；`--force` 只略過 cloud-init 狀態，不能略過健康檢查。
4. 等待逾時區分 cloud-init 仍在執行與 SSH 查不到狀態，後者印出專用金鑰命令。

**否決的替代**：信任 cloud-init `status`；用 `finalize --force` 當安裝修復；讓客體
自行移除警告或宣稱 ready；把 kubectl／conda 升格為必要條件（會讓可選工具的網路
波動擋住就緒）。
