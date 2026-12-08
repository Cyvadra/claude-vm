# 驗證清單

分階段驗證，每階段通過才進下一階段。

## Phase 0　設定與渲染（已通過）

```bash
bin/claude-vm check          # 前置條件 + 網段衝突 + 埠佔用
bin/claude-vm render
nft -c -f .state/rendered/approx-gw.nft
```

已驗證：nft 語法、XML/YAML 結構、`mihomo -t` 通過、規則為 `MATCH,UPSTREAM`。

## Phase 1　網路與網關（不建 VM）

```bash
sudo bin/claude-vm network
sudo bin/claude-vm gateway
bin/claude-vm status

# 預期
ip -br addr show virbr-approx          # 10.66.0.1/24
nft list table inet approx_gw
ip rule show | grep 'fwmark 0x1'
sysctl -n net.ipv4.conf.virbr-approx.route_localnet   # 1
ss -tlnp | grep 17893
```

**通過標準**：mihomo 進程存活、tproxy 埠監聽、nft 各鏈計數器存在。

若 mihomo 起不來，先看 `journalctl -u approx-gateway`——最常見是設定檔權限（必須是 `approx-gw` 可讀的 0600）或埠衝突。

## Phase 2　VM 與 cloud-init

```bash
sudo bin/claude-vm image --all
sudo bin/claude-vm vm claude-vm
sudo bin/claude-vm vm claude-vm-2
sudo virsh console claude-vm            # Ctrl+] 離開
```

**通過標準**：每台 `claude --version` 有輸出。這代表 apt 與安裝器都成功穿透代理。
另在客體內確認時區與該台設定一致：

```bash
timedatectl show -p Timezone --value    # 預期等於 vms[].timezone
```

若卡在 `package_update`，查 `nft list table inet approx_gw` 的計數器與 `journalctl -u approx-gateway`。

## Phase 3　virtiofs

```bash
mount | grep virtiofs
ls /home/claude/workspace
touch /home/claude/workspace/.rw-test && rm /home/claude/workspace/.rw-test
go version && go build ./...           # 在某個 Go 專案下
node -v && npm -v
rg --files | wc -l
# 宿主 Go 工具（D19）：登入與非登入 shell 都要找得到
command -v golangci-lint swag shellcheck
findmnt -no FSTYPE,OPTIONS /opt/claude-vm/host-go-bin   # virtiofs,ro
ssh <guest> 'command -v golangci-lint swag shellcheck'  # 非登入 shell 走 /usr/local/bin
```

**通過標準**：讀寫正常、宿主端檔案擁有者不變、`go build` 不因檔案鎖失敗、唯讀掛載寫入被拒。

## Phase 4　宿主服務

```bash
nc -zv 10.66.0.1 5432
nc -zv 10.66.0.1 6379
nc -zv 10.66.0.1 8123
nc -zv 10.66.0.1 8080     # 期望失敗
psql -h 10.66.0.1 -U <vm_user> -d postgres -c 'select 1'
```

## Phase 5　隱蔽性抽查

```bash
dig +short api.anthropic.com      # 真實 IP，不是 198.18.x.x
ip -6 route                        # 應為空
curl -s https://www.baidu.com >/dev/null && echo "CN 站點可達"   # 應經節點；以 expect_exit_ip 核對，不能僅憑宿主 IP 判定
nmap -p 1-10000 10.66.0.1          # 只應看到 host_services 白名單
ip neigh show                      # 閘道 MAC 不應是 52:54:00 開頭
curl -q -s https://api.ipify.org   # 出口 IP；相同／不同於宿主皆不能單獨證明代理路徑
traceroute -n 8.8.8.8 | head -3    # 預期缺第一跳，記錄下來
```

## Phase 6　端到端

```bash
bin/claude-vm verify
```

驗證前先確認所有指定 VM 名稱有效；設定渲染失敗立即停止，不沿用前一台設定。
`nft` 以單次 `sudo -n nft -j list table ip approx_gw` 讀取，需已有非互動 sudo 權限或有效憑證（必要時先執行 `sudo -v`）。讀取失敗會保留診斷並回報「無法檢查」，不直接斷言守衛缺失，也不互動提權。
策略路由除了 fwmark rule，還必須存在 IPv4 table 100 的 `local default dev lo`；無法讀取或路由錯誤皆失敗。

驗證各台網關單元、nft、策略路由、SSH 可達、出口 IP、DNS 非 fake-ip；
多台時另外比對出口 IP 與 `machineID` 是否相異。

另有三項針對「靜默繞過」的檢查（D16）：

| 檢查 | 抓什麼 |
|------|--------|
| `nft` JSON 中 IPv4 `vm_src` 元素與所有設定 VM IP 完全一致，且 forward base chain 的第一條規則精確匹配 bridge、來源不在集合與 drop | 守衛被回滾、hook／bridge／條件錯誤，或前置規則可跳過守衛；單有集合不算生效 |
| 客體通往 `GATEWAY` 的路由來源 IPv4 == `VM_IP` | VM 網路位址漂移；不會誤取其他介面的第一個 global 位址，但此檢查不代表所有客體路由皆已驗證 |
| 出口 IP 與宿主直連公網 IP 比對 | 相同時警告可能共用 NAT 或繞過，不能據此定論；不同也不單獨證明代理路徑正確 |

宿主與客體的出口探測皆以 curl 首參數 `-q` 禁用設定檔，搭配 `--noproxy '*'` 且清空代理環境變數，避免設定檔或顯式代理掩蓋透明轉送故障。
即使僅驗證指定 VM，`vm_src` 仍與完整設定清單比對，缺少或多餘位址皆失敗。
探測要求 curl 成功（含 HTTP 成功狀態），且回覆為四段 0–255 的十進位 IPv4；只移除外圍空白，不接受錯誤文字或內部空白。
`api.ipify.org` 在宿主直連時實測不可達，故多端點輪替
（`api.ipify.org` → `ipv4.icanhazip.com` → `ifconfig.me/ip`）。

若某台設定了 `vms[].expect_exit_ip`，出口 IP 另做精確比對，不符仍失敗，不受共用 NAT 警告影響。

DNS 檢查掃描全部 A 回覆（忽略 CNAME），至少需要一個有效 IPv4，且不得有任何 `198.18.0.0/15` 位址。
跨 VM 比對重用本輪已量到的出口 IP；machineID 必須為 64 字元小寫十六進位，格式無效、出口 IP 或 machineID 缺失會列為失敗，仍繼續其餘檢查並輸出最終摘要，不會把缺資料回報為「各不相同」。
宿主基準值無法取得時仍維持警告並略過宿主出口比對；因此驗證通過不代表該項已實測。

### 隔離回歸測試

```bash
bash -n bin/claude-vm
bash tests/verify.sh
python3 -I tests/nft_render.py
python3 -I tests/toolchain_render.py
```

測試使用實際函式與模擬的 SSH、curl、nft 等依賴，不連網、不變更服務、防火牆或 VM。涵蓋真實 loader 的失敗與部分輸出、未知目標、單次 nft 讀取與權限診斷，以及 table 100 路由缺失／格式／類型／介面錯誤。
`nft_render.py` 使用合成設定檢查渲染後的 DNAT 豁免、DNS priority 與 per-VM TPROXY 順序；這是結構與條件測試，不代表已在核心或部署環境實測 UDP 封包路徑。
`toolchain_render.py` 使用暫存目錄檢查宿主 Go bin 偵測順序、唯讀掛載注入、fstab/domain 輸出與 `guest.go_tools: none` 的關閉行為；不執行宿主工具，也不變更掛載。
