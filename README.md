# claude-vm

為 Claude Code 準備的隔離執行環境。可跑多台 Ubuntu VM，宿主提供運算與儲存，對外流量經透明代理，每台有自己的出口。

設計目標是**可跨宿主複用**：換一台 Ubuntu 機器，clone repo、裝依賴、填設定、跑腳本，就能得到同樣的環境。

## 需求對照

| 需求 | 實作 |
|------|------|
| 對外流量走代理 | 宿主側 TPROXY 網關，`MATCH,UPSTREAM` 全量轉發 |
| 每台獨立出口 | 每台一個 mihomo 實例與上游，nft 按 `ip saddr` 分派 |
| 每台獨立時區 | `vms[].timezone`，省略時沿用 `guest.timezone`；建議與該台出口地區一致 |
| 國內外自動分流 | **不做**。上游 listener 是單節點直通、不含規則，全量走節點 |
| 代理對 VM 內使用者不可見 | 無客戶端、無環境變數、無 TUN 裝置 |
| 宿主目錄直接掛載 | virtiofs，工具鏈共用；建置快取留在各 VM 本地 |
| VM 可訪問宿主資料庫 | nftables DNAT + `route_localnet` |
| VM 不需被反向訪問 | 純 NAT 出向，無進向 port-forward |
| 每台 VM 身分獨立 | `~/.claude` 不共用；git 身分沿用宿主（D17）；`~/.ssh` 依設定共用（D15） |

## 架構

```
                    區網
                     │
            ┌────────┴─────────────────────────────┐
            │  宿主                                 │
            │                                       │
            │  approx-client（既有，不動）          │
            │                                       │
            │  approx-gateway@claude-vm    :17892/3/4 │
            │  approx-gateway@claude-vm-2  :17902/3/4 │
            │    └─ 各自 MATCH,UPSTREAM ────────────► 不同上游
            │                                       │
            │  virbr-approx  10.66.0.1/24           │
            │    ├─ nft saddr .107 → claude-vm 的埠 │
            │    ├─ nft saddr .101 → claude-vm-2 的埠│
            │    └─ virtiofsd    目錄共享           │
            └────────┬──────────────────────────────┘
                     │
        ┌────────────┴────────────┐
        │ claude-vm               │ claude-vm-2
        │  閘道 = 10.66.0.1       │  閘道 = 10.66.0.1
        │  無代理設定             │  無代理設定
        └─────────────────────────┘
```

所有 VM 共用一個網段、一張 nft 表、一組 fwmark 與路由表。分派靠 `ip saddr`：TPROXY 與 REDIRECT 把封包改寫到各自的埠，核心按埠做 socket 查找，自然落到對應的 mihomo 實例。

VM 內任何程式（含 Claude Code）不需要知道代理存在。

## 快速開始

```bash
# 1. 宿主依賴（同時安裝 sudoers drop-in，讓 sudo 保留 proxy 變數）
sudo ./host/install-deps.sh

# 2. 設定
bin/claude-vm init          # 產生 config.yaml
$EDITOR config.yaml         # 改路徑、節點、資源量、VM 清單
bin/claude-vm check         # 前置檢查，會驗證網段、埠位、資源總和

# 3. 部署
sudo bin/claude-vm up --all

# 4. 驗證
bin/claude-vm verify
```

`up` 依序執行 render → image → network → gateway → vm。每一步都可單獨執行。

**首次開機使用啟動 shell 的代理，而不是 `config.yaml` 的上游。** 在執行
`sudo bin/claude-vm up` 的 shell 設定 `all_proxy`／`https_proxy`／`http_proxy`
（小寫優先），VM 的 cloud-init 就會走這個代理；三者都沒有時走 `config.yaml` 的上游
（fail closed），只有加 `up --direct-init` 才直連。這個選擇在 `render` 時決定，寫成 `.state/rendered/vms/<name>/mihomo/config.init.yaml`。
首次開機 cloud-init 要下載套件並安裝 Claude Code，約 3–8 分鐘（視上游延遲）。

初始化期間，客體 SSH 與 console 登入都會顯示醒目的警告，`claude-vm ls`／`status`
顯示 `init`。`up`／`vm`／`start` 預設會等待 cloud-init 完成，然後自動把網關切回
`config.yaml` 的上游並移除警告；多台 VM 仍會平行開機、各自等待。不想阻塞就加
`--no-wait`，之後再執行 `sudo bin/claude-vm vm <name>`（或 `start <name>`）收尾。
若只想切換不等待，用 `sudo bin/claude-vm finalize <name>`；cloud-init 還沒完成時
要加 `--force`。

**`cloud-init done` 不等於可用。** 切回上游、寫入 `ready` 標記前，宿主會檢查客體
管理 SSH、登入 shell、免密 sudo、非互動 PATH 下的 `claude`，以及佈建腳本寫下的
`/var/lib/claude-vm/provisioned` 標記。任何一項失敗都會保留初始化設定與警告並列出
原因；`--force` 只略過 cloud-init 狀態，不會略過這些檢查。必要安裝（docker 群組、
Claude Code）以 fail-fast 腳本執行，指定 shell 不存在時保留 bash，不會讓 sshd
拒絕登入。等待逾時時會區分「cloud-init 仍在執行」與「SSH 查不到狀態」，後者會印出
專用金鑰登入命令供診斷。

**直連模式（`--direct-init`）會在首次開機期間使用宿主的真實出口。** 預設不會直連。

首次開機設定在 `image` 建立新磁碟時凍結到 `.state/pending/<name>/`，之後的 `render`
不會改變初始化中 VM 的上游；新磁碟也會清掉舊的 `ready` 標記。沒有 pending 狀態也
沒有標記的既有磁碟（舊版建立）會直接採用為 `ready`，走正常上游。等待 cloud-init
期間不持有作業鎖，`stop`／`destroy`／`finalize` 可隨時介入。

## 常用指令

```
bin/claude-vm ls                       列出 VM、狀態、IP、初始化階段、上游
bin/claude-vm status                   全域與各台狀態（phase=ready/init）
bin/claude-vm verify [name...]         驗證（多台時會比對出口 IP 與 machineID 是否相異）
bin/claude-vm audit [name...]          身分盤點：指紋、跨 VM 重複、宿主與掛載污染（只讀）
bin/claude-vm reset [name] [--yes]     淨化客體身分狀態，回到「從未登入」
bin/claude-vm sshkey [name]            印出該台客體自己產生的 SSH 公鑰
bin/claude-vm finalize <name...>       手動切回設定上游並清除登入警告（可加 --force）
bin/claude-vm destroy <name> [--purge] 只拆該台；--purge 也刪初始化標記與磁碟
bin/claude-vm teardown                 拆除全域層（網路、網關、nft）
```

只有一台 VM 時所有 `<name>` 都可省略。

登入 VM：

```bash
ssh -i .state/keys/<name> -o UserKnownHostsFile=.state/keys/<name>.known_hosts claude@<ip>
```

管理金鑰由 cloud-init 寫到客體的 `/etc/ssh/authorized_keys.d/<user>`，並以
`/etc/ssh/sshd_config.d/` 的 drop-in 納入 `AuthorizedKeysFile`。刻意不放
`~/.ssh/authorized_keys`：`~/.ssh` 通常被宿主目錄掛載覆蓋，寫在家目錄會被蓋掉，
嚴重時還會改到宿主的檔案。第一筆永遠是本專案為該台產生的管理金鑰
（`.state/keys/<name>.pub`）；`guest.ssh_keys` 預設為 `scan`，會再把宿主
`~/.ssh/*.pub` 掃到的公鑰一併注入（只讀公鑰、去重、略過解析不了的行）。
設成 `none` 就只留管理金鑰。

## 身分邊界

每台 VM 的 `machineID`、`userID`、`/etc/machine-id`、hostname、MAC、SSH host key、時區都不同。這些不是靠設定保證，是靠**不共用**：`~/.claude` 在各自磁碟上（git 身分自 D17 起沿用宿主）；時區由 `vms[].timezone` 逐台指定。`~/.ssh` 現在預設共用宿主目錄（D15），因此 **SSH 身分不是獨立的**——這是為了讓客體直接連既有伺服器而做的明示取捨。

`lib/render.py` 的 `DENY_MOUNTS` 會拒絕把下列路徑掛進 VM（含其祖先目錄）：

```
~/.claude  ~/.config/claude  ~/.config/gh
~/.aws     ~/.config/gcloud  ~/.netrc  ~/.git-credentials
```

`~/.ssh` 是唯一開放共用身分目錄的例外，設定方式見 `config.yaml` 的 `mounts`；不想要就把它從 `mounts` 移除。

仍然共用的：`~/.kube`、`~/.docker`、`~/.nvm`、`~/programs`、`/usr/local/go`、宿主 Go 工具目錄（`~/go/bin` 等，唯讀；D19）。每台的上游與出口則各自獨立。這些是明示的取捨，理由見 `docs/decisions.md` 的 D11/D12。

**共用目錄只保證並發讀取安全。** 兩個 virtiofsd 掛載同一個宿主目錄時快取不互通，並發寫入會出現 rename 失敗或找不到剛建立的檔案。因此 `GOMODCACHE`、`GOCACHE`、npm cache 與 `~/workspace` 都在各 VM 本地磁碟。見 D13。`~/.ssh` 是刻意的例外：它必須讀寫才能更新 `known_hosts` 與 `config`，多台並發寫入仍可能掉條目；私鑰是唯讀使用。見 D15。

## 目錄

```
bin/claude-vm        唯一入口
lib/render.py        設定 → 部署產物（純渲染，不改系統）
templates/           所有 @@VAR@@ 模板
host/                宿主依賴
docs/                設計、取捨、驗證、事故記錄
.state/rendered/     渲染產物（gitignored）
.state/keys/         每台 VM 的管理金鑰（gitignored）
```

## 文件

- `docs/decisions.md`　設計決策與被否決的替代方案
- `docs/network.md`　封包路徑與 nft 規則
- `docs/storage.md`　磁碟佈局與 virtiofs
- `docs/host-services.md`　宿主資料庫轉發
- `docs/verify.md`　驗證清單
- `docs/parity.md`　宿主與客體的環境對齊
- `docs/claude-identity.md`　Claude Code 的身分識別機制（靜態分析）
- `docs/identity-channels.md`　遙測以外的識別通道（動態攔截實測）
- `docs/isolation.md`　帳號隔離：audit／reset 與操作不變式
- `docs/multi-vm.md`　多台 VM 的設計、實作現況與驗收結果
- `docs/bringup-log.md`　部署事故記錄，16 個實際踩到的坑
