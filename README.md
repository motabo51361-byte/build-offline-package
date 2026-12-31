# Azure AI Translator Offline Package Builder v2.0.2

在 Windows 選擇翻譯語言並製作離線套件，供 Windows 或 Linux 主機部署。預設為英文與繁體中文。全新建置需要可連網的建置機，以及已取得離線容器使用權的 Azure Translator 資源。部署端使用套件內的授權檔，無須輸入 API 金鑰。

**v2.0.2 會在建置及驗證都成功後自動清理建置用 Docker 映像。** 不需額外參數。建置或驗證失敗時會保留映像。清理不會刪除磁碟上的映像 TAR、模型、授權或交付套件。詳見[自動清理規則](#建置後的-docker-image)。

**直接執行即可開始新建置。** 在腳本所在目錄開啟 PowerShell，執行下列指令，先選語言，再依提示輸入 Translator 端點與金鑰。

```powershell
.\build-offline-package.ps1
```

語言選單可按 Enter 沿用英文與繁中，或輸入 `1,3,4` 選擇繁中、日文與韓文。也可以使用 `-Languages 'zh-Hant,ja,ko'` 跳過選單。英文會自動加入。

已有下載資料或 STEP 3 顯示 `other, exit 255` 時，可依[接續建置](#23-接續建置)執行 `-RecoverLocal`。即使缺少 `models.json`，只要必要檔案齊全，仍可在斷網容器內驗證並封裝。

| 要做的事 | v2.0.2 的執行方式 | 會下載嗎？ |
| --- | --- | --- |
| 沿用既有建置 | [`-RecoverLocal <Build ID>` 或 `-Resume <Build ID>`](#23-接續建置) | 不會。缺件或驗證失敗就停止。 |
| 從頭建置 | [直接執行腳本](#21-第一次建置) | 會下載映像檔、模型與授權。 |
| 新建置，已有指定的 MCR 映像檔 | [`-UseLocalImage`](#21-第一次建置) | 仍會下載模型與授權。 |
| 部署、更新或回復 | [Windows](#3-windows-離線執行下載好的-docker-image) 或 [Linux](#5-linux-離線執行下載好的-docker-image) | 使用已帶到主機的套件。 |

**從 v2.0.0 升級時請留意**，`-Resume` 已改為純本機接續，`-RefreshModels` 已移除。新建置只嘗試下載一次模型與授權。成功後保留原工作目錄和驗證副本。

## 目錄

1. [Docker Desktop 安裝指南 Windows 11 + WSL2](#1-docker-desktop-安裝指南-windows-11--wsl2)
2. [執行 build-offline-package.ps1](#2-執行-build-offline-packageps1)
3. [Windows 離線執行下載好的 Docker image](#3-windows-離線執行下載好的-docker-image)
4. [Windows 更新既有離線伺服器上的 image 與 models](#4-windows-更新既有離線伺服器上的-image-與-models)
5. [Linux 離線執行下載好的 Docker image](#5-linux-離線執行下載好的-docker-image)
6. [Linux 更新既有離線伺服器上的 image 與 models](#6-linux-更新既有離線伺服器上的-image-與-models)
7. [參考文件](#7-參考文件)

---

# 1. Docker Desktop 安裝指南 Windows 11 + WSL2

若已安裝 Docker Desktop，可直接查看第 1.6 節。安裝 WSL、Ubuntu、Docker Desktop 或首次使用 `hello-world` 都可能下載檔案。頻寬受限時可先執行 `docker version` 與 `docker compose version`，略過 `hello-world` 範例。

## 1.1 系統需求

Docker Desktop 在 Windows 11 上建議使用 WSL 2 backend。WSL 2 是 Docker Desktop 在 Windows 上執行 Linux containers 的主要後端之一，Docker Desktop 會透過 WSL 2 提供 Linux kernel、檔案系統整合與 container runtime。

基本需求。

- Windows 11 64-bit，建議 Enterprise / Pro / Education。
- WSL 2 已安裝並啟用。
- BIOS / UEFI 已開啟 hardware virtualization。
- CPU 支援 Second Level Address Translation，通常現代 Intel / AMD CPU 皆支援。
- 確認 Windows 與 Docker 的記憶體、CPU 和磁碟空間足以載入模型。請依 [Translator 容器規格](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/install-run) 與語言數量規劃。
- Docker Desktop 不支援 Windows Server 作為 Docker Desktop 執行環境。
- 企業商業使用需確認 Docker Desktop 授權條款。

檢查 Windows 版本。

```powershell
Get-ComputerInfo | Select-Object WindowsProductName, WindowsVersion, OsHardwareAbstractionLayer
```

檢查系統是否為 64-bit。

```powershell
[Environment]::Is64BitOperatingSystem
```

檢查 RAM。

```powershell
[math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 2)
```

檢查 virtualization 狀態。

```powershell
Get-CimInstance Win32_Processor |
  Select-Object Name, VirtualizationFirmwareEnabled, SecondLevelAddressTranslationExtensions
```

若 `VirtualizationFirmwareEnabled` 為 `False`，請進 BIOS / UEFI 啟用 Intel VT-x 或 AMD-V。

---

## 1.2 安裝 WSL2 必要前置

請使用系統管理員 PowerShell 執行本節指令。

開啟系統管理員 PowerShell。

```powershell
Start-Process powershell -Verb RunAs
```

### 方法 A　使用 wsl --install

使用 Microsoft 建議的一行式安裝。

```powershell
wsl --install
```

安裝完成後重新開機。

```powershell
Restart-Computer
```

重新開機後確認 WSL 狀態。

```powershell
wsl --status
```

設定 WSL 預設版本為 2。

```powershell
wsl --set-default-version 2
```

更新 WSL。

```powershell
wsl --update
```

### 方法 B　手動啟用元件

若企業映像檔、GPO 或 Windows Update 狀態導致 `wsl --install` 無法完成，可改用手動方式啟用 Windows features。

啟用 Windows Subsystem for Linux。

```powershell
dism.exe /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart
```

啟用 Virtual Machine Platform。

```powershell
dism.exe /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart
```

重新開機。

```powershell
Restart-Computer
```

重新開機後設定 WSL 預設版本為 2。

```powershell
wsl --set-default-version 2
```

確認 WSL 狀態。

```powershell
wsl --status
```

WSL2 是 Docker Desktop 使用 WSL backend 的必要條件。若 WSL 沒有啟用，Docker Desktop 可能無法啟動 Linux containers。

---

## 1.3 安裝 Linux 發行版 建議 Ubuntu

安裝 Ubuntu。

```powershell
wsl --install -d Ubuntu
```

第一次啟動 Ubuntu。

```powershell
wsl -d Ubuntu
```

第一次啟動時，Ubuntu 會要求建立 Linux 使用者名稱與密碼。這組帳號密碼是 WSL 內部使用，和 Windows 帳號密碼不同。

確認 Ubuntu 使用 WSL 2。

```powershell
wsl -l -v
```

預期輸出中，Ubuntu 的 `VERSION` 應為 `2`。

```text
  NAME      STATE           VERSION
* Ubuntu    Running         2
```

若 Ubuntu 是 WSL 1，請轉換成 WSL 2。

```powershell
wsl --set-version Ubuntu 2
```

---

## 1.4 安裝 Docker Desktop

下載 Docker Desktop 官方安裝程式。

```powershell
$installer = Join-Path $env:TEMP "Docker Desktop Installer.exe"
Invoke-WebRequest `
  -Uri "https://desktop.docker.com/win/main/amd64/Docker%20Desktop%20Installer.exe" `
  -OutFile $installer
```

執行安裝程式，需要系統管理員權限。

```powershell
Start-Process -FilePath $installer -Verb RunAs -Wait
```

安裝精靈中請確認。

- 勾選 `Use WSL 2 instead of Hyper-V` 或等效的 WSL 2 backend 選項。
- 若安裝程式要求登出、重新開機或啟用 Windows feature，請照指示完成。

完成後重新開機。

```powershell
Restart-Computer
```

---

## 1.5 啟動與設定 Docker Desktop

啟動 Docker Desktop。

```powershell
Start-Process "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
```

啟動後進入 Docker Desktop UI。

1. `Settings` → `General`
2. 勾選 `Use WSL 2 based engine`
3. `Settings` → `Resources` → `WSL Integration`
4. 啟用 `Ubuntu`
5. 按 `Apply & Restart`

確認 Docker Desktop 背後的 WSL distributions。

```powershell
wsl -l -v
```

常見會看到。

```text
docker-desktop
docker-desktop-data
Ubuntu
```

---

## 1.6 驗證安裝

確認 Docker client / server。

```powershell
docker version
```

確認 Docker daemon 可執行 container。

```powershell
docker run hello-world
```

確認 WSL distribution 版本。

```powershell
wsl -l -v
```

預期結果。

- `docker version` 能看到 Client 與 Server。
- `docker run hello-world` 顯示成功訊息。
- `wsl -l -v` 中 Ubuntu 的 `VERSION` 為 `2`。

---

## 1.7 常見問題排除

### 問題 1 Docker Desktop 安裝失敗 權限錯誤

可能錯誤。

```text
C:\ProgramData\DockerDesktop ownership
Access denied
```

請使用系統管理員 PowerShell 修復 ownership 與 ACL。

```powershell
takeown /f "C:\ProgramData\DockerDesktop" /r /d y
```

```powershell
icacls "C:\ProgramData\DockerDesktop" /grant Administrators:F /t
```

修復後重新執行 Docker Desktop installer。

```powershell
Start-Process -FilePath $installer -Verb RunAs -Wait
```

### 問題 2 WSL 沒有啟用

症狀。

```text
WSL 2 installation is incomplete
The Windows Subsystem for Linux optional component is not enabled
```

解法。

```powershell
wsl --install
```

重新開機。

```powershell
Restart-Computer
```

### 問題 3 WSL version 不是 2

確認目前版本。

```powershell
wsl -l -v
```

設定新發行版預設為 WSL 2。

```powershell
wsl --set-default-version 2
```

將既有 Ubuntu 轉成 WSL 2。

```powershell
wsl --set-version Ubuntu 2
```

### 問題 4 docker command 無法使用

症狀。

```text
docker: The term 'docker' is not recognized
Cannot connect to the Docker daemon
```

確認 Docker Desktop 是否啟動。

```powershell
Get-Process "Docker Desktop" -ErrorAction SilentlyContinue
```

若未啟動。

```powershell
Start-Process "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
```

確認 Docker daemon。

```powershell
docker info
```

若使用 WSL 內部執行 docker，請確認 WSL integration 已啟用。

```powershell
wsl -l -v
```

然後到 Docker Desktop。

```text
Settings -> Resources -> WSL Integration -> Enable Ubuntu
```

### 問題 5 docker pull 失敗

企業環境常見原因。

- Proxy 未設定。
- Firewall 阻擋 Docker registry。
- SSL inspection 造成憑證問題。

測試 registry 連線。

```powershell
Test-NetConnection registry-1.docker.io -Port 443
```

測試 Microsoft Container Registry。

```powershell
Test-NetConnection mcr.microsoft.com -Port 443
```

測試 pull。

```powershell
docker pull hello-world
```

若企業需要 proxy，請到 Docker Desktop。

```text
Settings -> Resources -> Proxies
```

設定後重新啟動 Docker Desktop。

```powershell
wsl --shutdown
Start-Process "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
```

---

## 1.8 企業環境注意事項

- Docker Desktop 商業使用需符合 Docker 授權條款。大型企業或高營收組織通常需要付費訂閱。
- Docker Desktop 不支援 Windows Server。Windows Server 應使用對應的 container runtime 與 Microsoft 文件流程。
- Proxy / Firewall / SSL inspection 可能影響 `docker pull`。
- 建議 IT 確認 `mcr.microsoft.com`、Translator 資源端點及模型下載端點可連線。`hello-world` 步驟另需 Docker Hub。
- 若企業採用 EDR / DLP / AppLocker，需確認 Docker Desktop、WSL、Hyper-V 相關元件未被阻擋。
- 建議統一 Docker Desktop 版本，避免不同工程師產出內容不一致。

---

## 1.9 最終確認 checklist

- [ ] Windows 11 64-bit。
- [ ] BIOS / UEFI virtualization 已啟用。
- [ ] WSL2 已啟用。
- [ ] 使用 Ubuntu 整合時，請先安裝 Ubuntu。
- [ ] Ubuntu 的 WSL `VERSION` 為 `2`。
- [ ] Docker Desktop 已安裝。
- [ ] Docker Desktop 已啟動。
- [ ] Docker Desktop 已啟用 WSL 2 based engine。
- [ ] Docker Desktop 已啟用 Ubuntu WSL Integration。
- [ ] `docker version` OK。
- [ ] `docker compose version` 可顯示版本。若網路允許，可選擇執行 `docker run hello-world`。

---

# 2. 執行 build-offline-package.ps1

## 2.1 第一次建置

使用 Windows PowerShell 5.1 或 PowerShell 7，啟動 Docker Desktop 並切換至 Linux 容器，確認 `docker compose` 和 `tar.exe` 可用。建議使用路徑短、權限受限的本機磁碟目錄。請勿將模型、授權或建置目錄放在 Git 或雲端同步資料夾。

如果手上已有 Build ID，請直接看[第 2.3 節](#23-接續建置)。本節的新建置範例都會連線，請擇一執行。

1. 在 Azure 入口網站開啟已獲准使用離線容器、且已設定相應承諾用量方案的 Translator 資源。從「金鑰與端點」取得資源金鑰與 HTTPS 端點。詳見 [Microsoft 離線容器設定](https://learn.microsoft.com/zh-tw/azure/ai-services/containers/disconnected-containers)。
2. 在放有 `build-offline-package.ps1` 的目錄開啟 PowerShell。範例使用 `D:\TranslatorBuild`，請依本機環境調整。
3. 在語言選單按 Enter 接受預設值，或輸入以逗號分隔的編號或語言代碼。接著依提示輸入 `TRANSLATOR_ENDPOINT_URI`，例如 `https://<resource>.cognitiveservices.azure.com`，再輸入 `TRANSLATOR_KEY`。金鑰不會顯示在畫面上。請記下本次 Build ID。

**下載映像檔、模型與授權**

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild
```

**使用本機已有的映像檔，仍下載模型與授權**

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -UseLocalImage -ImageTag latest
```

第二個範例會查找本機的 `mcr.microsoft.com/azure-cognitive-services/translator/text-translation:latest`，找不到就停止。若只有先前建置的映像 TAR 和完整模型，請使用 `-RecoverLocal`。

### 選擇下載語言

[Microsoft 的離線容器設定](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/install-run) 要求清單包含英文 `en`。腳本會自動加入英文、合併重複代碼，並要求至少選擇一種其他語言。選單提供以下捷徑。

| 編號 | 語言 | 編號 | 語言 |
| --- | --- | --- | --- |
| 1 | 繁體中文 `zh-Hant` | 6 | 德文 `de` |
| 2 | 簡體中文 `zh-Hans` | 7 | 西班牙文 `es` |
| 3 | 日文 `ja` | 8 | 越南文 `vi` |
| 4 | 韓文 `ko` | 9 | 泰文 `th` |
| 5 | 法文 `fr` | 10 | 印尼文 `id` |

可輸入 `1,3,4` 或 `zh-Hant,ja,ko`。若只要英文、日文與法文，可直接執行下列指令。

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -Languages 'ja,fr'
```

腳本接受語言代碼，也會檢查格式。實際支援的語言取決於 Translator 容器版本與可用模型。增加語言會增加所需頻寬、儲存空間及記憶體。若已同時傳入 `-Endpoint` 和 `-TranslatorKey` 且未指定語言，腳本沿用預設值，不會在自動化流程中插入選單。

## 2.2 參數與預設值

不帶參數或只指定 `-BuildRoot` 時，腳本會建立新的 Build ID 並開始建置。若要接續舊建置，請擇一使用 `-RecoverLocal` 或 `-Resume`。使用 `Get-Help .\build-offline-package.ps1 -Detailed` 可查看範例，不會啟動建置。

| 參數 | 預設值 | 用途 |
| --- | --- | --- |
| `-BuildRoot` | 目前 PowerShell 目錄 | 本機建置根目錄。同一根目錄一次只允許一個建置程序。 |
| `-RecoverLocal` | 未指定 | 以 Build ID 驗證既有下載並接續封裝。無須端點或金鑰。 |
| `-Resume` | 未指定 | 本版與 `-RecoverLocal` 相同。請勿用舊版腳本執行此指令。 |
| `-MinFreeGB` | `10` | 執行前要求的最低可用 GiB。另有封裝空間檢查。 |
| `-ReadyTimeoutSeconds` | `300` | 等待驗證容器的 `/ready`，可設 30 至 3600 秒。 |

下列參數只適用於新建置。

| 參數 | 預設值 | 用途 |
| --- | --- | --- |
| `-Languages` | 互動選單，預設 `en,zh-Hant` | 可傳入逗號分隔的字串或 PowerShell 字串陣列。不能用於接續舊建置。 |
| `-ImageTag` | `latest` | MCR 來源標籤。建置時記錄 Image ID，接續時固定使用該 ID。 |
| `-UseLocalImage` | 關閉 | 跳過 `docker pull`，仍須下載模型與授權。建置成功後保留自備的 MCR 來源標籤。 |
| `-MaxAttempts` | `3` | 僅控制拉取映像檔的總嘗試次數，包含第一次，可設 1 至 8。 |
| `-RetryDelaySeconds` | `60` | 拉取映像檔遇到暫時性錯誤時，首次重試前的等待秒數，之後每次加倍。 |
| `-DownloadWatchdogMinutes` | `90` | 模型下載期間等待 Compose 程序的上限，可設 65 至 1440 分鐘。無法延長服務本身的時限。 |
| `-Endpoint` | 互動輸入 | Translator 資源的 HTTPS 端點。 |
| `-TranslatorKey` | 互動輸入 | 僅接受 `SecureString`。自動化時請從受信任的密碼保存機制取得，避免將明文金鑰寫入指令。 |

## 2.3 接續建置

先確認使用 v2.0.2 的 `build-offline-package.ps1`。沿用原本的 `-BuildRoot`，將範例中的 Build ID 換成實際目錄名稱。請指定含有 `.translator-v2` 的上一層目錄。

```powershell
$root = 'D:\TranslatorBuild'
Get-ChildItem -LiteralPath (Join-Path $root '.translator-v2') -Directory -Force |
    Where-Object { $_.Name -match '^\d{8}_\d{6}_[a-f0-9]{8}$' } |
    Select-Object Name, LastWriteTime
```

```powershell
.\build-offline-package.ps1 -BuildRoot $root -RecoverLocal 20260508_150000_1a2b3c4d
```

本機接續讀取 `build.json` 的語言清單，不會再顯示選單。尚未記錄語言清單的舊版建置沿用 `en,zh-Hant`。若要改變語言組合，請建立新批次。

v2.0.2 可接續 v2.0.0、v2.0.1-local、v2.0.1 和 v2.0.2 的工作目錄。無法沿用 v1 的部分下載。請勿將 `local-` 前綴放入 Build ID。腳本不會呼叫 Azure 端點、執行 `docker pull`、下載模型或更新授權。

| 手上的資料 | 本機接續時的處理 |
| --- | --- |
| Image TAR、`image.json` 都在，但 Docker 快取已移除 | 先核對 SHA-256 和 TAR 標籤，再以 `docker load` 載入本機 TAR，確認 Image ID。 |
| STEP 3 回傳 255，尚無 `models.json` | 從 `models/Config` 讀取唯一的環境設定和 JSON 路由，檢查選定語言的模型、manifest 與 `license.dat`。全部通過離線實測後建立檢查點。 |
| 已有 `models.json` | 核對原有檔案雜湊，重新測試離線服務。已存在的套件只核對校驗檔，不覆寫。 |
| 只有 Image、模型未下載完、授權失效或設定無法判定 | 停止並保留資料。先找回同一次建置的完整檔案。若要重新下載，直接執行腳本建立新批次。 |

本機接續只能使用已落盤的完整檔案，不支援從網路續傳某個未完成模型的剩餘位元組。下載量或退出碼都不足以證明模型可用。

## 2.4 建置與驗證流程

全新建置先檢查端點、固定映像版本並下載模型及授權。端點回應只代表可連線，尚未證實金鑰有效。兩種建置方式共用以下驗證流程。

| 步驟 | 檢查與處理 |
| --- | --- |
| 1　環境 | 檢查 Docker、Compose、tar 與磁碟空間。新建置另檢查端點。 |
| 2　映像檔 | 驗證 `image.json` 記錄的 SHA-256、TAR 的 `manifest.json`、`translator-offline:<Image ID 前 12 碼>` 標籤與本機 Image ID。 |
| 3　模型與授權 | 下載選定語言的模型與授權，或在接續時沿用原始資料。 |
| 4　檔案驗證 | 解析環境設定中的 `MODELS` 和 `TRANSLATORSYSTEMCONFIG`，接受模型清單尾端的逗號。依選定語言驗證加密模型、對應 manifest、雙向 JSON 路由與授權。原檔留在原位。 |
| 5　離線實測 | 使用 `network_mode: none`、`--pull never`、`DOWNLOADLICENSE=false`，唯讀掛載模型與授權，不提供金鑰或計費端點。容器就緒後讀取授權到期時間。透過 `docker exec` 在容器內呼叫 `/ready`，逐一測試英文與各選定語言的雙向 `/translate`。包含繁中時，另測試漢字與拼音雙向 `/transliterate`。通過後才建立本機 `models.json`。 |
| 6　封裝 | 建立暫存壓縮檔，完整解壓，比對檔案清單和每個檔案的 SHA-256，發布後再讀取成品並核對校驗檔。驗證成功後才清理建置映像。 |

腳本不執行下載的環境檔，也不跟隨 `Config/current` 或 `Config/current.env` 連結。它會在驗證副本中，以同目錄下的 UUID 普通檔案建立兩份可跨平台使用的副本。驗證期間不開放主機連接埠。交付後請在目標主機依第 3 或第 5 章驗收。

### 查看進度與授權

一般互動式 PowerShell 主控台會以色塊標示每一步，執行中的資料在同一行更新。底下是畫面示意。主控台太窄或輸出重新導向時，改用精簡文字。詳細時間戳、診斷資料和 API 結果保留在 `archive\log-local-<Build ID>.log`。

```text
[LANG ] en, zh-Hant
[OK   ] 1/6  Environment       00:00:05  Docker, Compose, tar
[OK   ] 2/6  Image & TAR       00:00:32  translator-offline:<tag>
[RUN  ] 3/6 Models 00:02:07  RX 400.0 MiB  3.15 MiB/s  0 files saved
```

- `RX` 是下載容器非回送網卡累計接收的流量，包含協定開銷。速率依相鄰兩次取樣計算，約每 4 至 5 秒更新。容器未提供模型總量，因此不顯示推估百分比或剩餘時間。
- `files saved` 計算已在磁碟上出現的非空 `.tgz.encrypted` 檔案，完整性會在後續驗證。即使首個模型還在接收，仍能看到網路活動。若無法讀取計數器，畫面顯示 `RX unavailable`、檔案數及耗時，下載繼續進行。
- `CHECK` 表示下載容器回傳未分類的 255，腳本將繼續驗證。請以最終的 `READY` 或 `ERROR` 判斷結果。
- `LIC` 顯示隔離容器啟動日誌回報的授權到期時間。日期統一顯示為 `yyyy-MM-dd HH:mm:ss`。原文未標明時區時不換算。若無可辨識的到期日，顯示 `Expiry unavailable`，不會根據檔案日期推算或重新下載授權。

### 建置後的 Docker Image

STEP 5 結束時，腳本會用 [`docker compose down`](https://docs.docker.com/reference/cli/docker/compose/down/) 移除測試容器。**映像會保留到 STEP 6 通過為止。** 若使用 `-RecoverLocal` 或 `-Resume` 且交付套件已存在，腳本會先完成離線實測，核對既有套件的 SHA-256，再執行相同的清理流程。

1. 檢查是否有執行中或已停止的容器仍引用此映像或其衍生映像。若有，保留映像。
2. 核對完整 Image ID，再移除 `translator-offline:<Image ID 前 12 碼>` 建置標籤。若該批次曾由腳本執行 `docker pull`，也會核對並移除同一個映像的 MCR 來源標籤。若 `latest` 等來源標籤已指向其他版本，腳本會略過它。
3. 保留 `-UseLocalImage` 指定的自備來源標籤及其他無關標籤。接續舊版工作目錄時，若無法確認來源是否由腳本下載，只處理建置標籤。腳本使用 [`docker image rm --no-prune`](https://docs.docker.com/reference/cli/docker/image/rm/)，不強制刪除或執行全域清理。

| 畫面狀態 | 意義 |
| --- | --- |
| `CLEAN` | 已確認該 Image ID 不在 Docker 的本機映像清單中。 |
| `KEEP` | 仍有容器或其他標籤引用此映像，因此 Docker 保留了映像。 |
| `WARN` | 無法安全清理或確認結果。可查看本次 Log，套件仍已通過驗證，結束碼為 `0`。 |

自動清理只影響建置機的 Docker 映像。之後接續同一批次時，腳本可從已驗證的本機 TAR 以 `docker load` 還原建置標籤，不需要重抓映像。若要用 `-UseLocalImage` 開始另一批次，請先確認指定的 MCR 來源標籤仍在本機。

## 2.5 輸出與保護

以本次記錄中的 `Package` 和 `Checksum file` 路徑為準。第一份校驗檔通常為 `SHA256SUMS.txt`。若該檔屬於另一批次，腳本會建立 `SHA256SUMS-<Build ID>.txt`，保留舊檔。

```text
D:\TranslatorBuild\
  archive\
    package-azure-ai-translator-container-<Build ID>.tar.gz
    SHA256SUMS.txt 或 SHA256SUMS-<Build ID>.txt
    log-local-<Build ID>.log
  .translator-v2\
    builder.lock
    <Build ID>\           原始建置資料
    local-<Build ID>\     驗證副本、models.json 與解壓查驗目錄
```

**交付時只複製同一批次的壓縮檔和校驗檔。** 若使用帶 Build ID 的校驗檔，請將它複製到獨立的交付目錄，將交付副本命名為 `SHA256SUMS.txt`，供第 3 章及第 5 章的指令使用。請勿覆蓋建置端其他批次的校驗檔。

解壓後的交付內容如下。

```text
archive/oci-azure-translator-text-translation.tar
archive/run-disconnected-container-docker-compose.yaml
azure-ai-translator/models/
azure-ai-translator/license/
compose_config/dotnet_translate/TranslateFiles/
```

- 套件內含授權。請限制建置目錄和套件的存取權限，勿將模型、授權、金鑰或日誌提交至 Git。
- 腳本不建立或覆寫 Compose 的 `.env`。新建置只在啟動下載時透過子程序環境傳入金鑰。具有 Docker 管理權限的人員可能在下載容器存在時看見金鑰。
- 全新建置將下載結束碼、錯誤分類和幾個狀態欄位記在 `<Build ID>\download-status.json`，不保存原始 Docker 輸出。v2.0.0 的下載日誌仍在原本的 `archive\log-download-models_<Build ID>.log`。
- 成功後保留磁碟上的原始下載、驗證副本及解壓副本。請以主控台的 `READY`、日誌中的 `SUCCESS` 和結束碼 `0` 確認成功。Docker 映像的清理結果會另外顯示。

## 2.6 疑難排解

| 現象 | 建議處理 |
| --- | --- |
| `Model download failed (other)`、`exit 255` | 先確認模型、設定及授權是否已寫入。v2.0.2 遇到未分類的 255 會繼續驗證，必須通過完整檢查及離線實測。v2.0.0 留下的檔案可依第 2.3 節接續。 |
| `current`、`current.env` 在 Windows 顯示 0 bytes | 可能是 Linux 符號連結。保留原狀，確認 Config 目錄內的兩個 UUID 檔案都在，不要自行建立空白檔。 |
| `context deadline exceeded` | [Microsoft 容器 FAQ](https://learn.microsoft.com/zh-tw/azure/ai-services/containers/container-faq) 說明模型下載的一小時限制。請檢查網路與頻寬。單憑退出碼 255 無法判定逾時。 |
| `exit 124` | 檢查 Docker、網路與外層 `-DownloadWatchdogMinutes`。超過該等待時間時腳本會停止本次下載。 |
| 暫時性網路問題、HTTP 429 | 只有拉取映像檔會依設定重試。模型與授權不會自動重新下載。 |
| 401、403、`authorization` | 檢查資源金鑰、端點、資源類型及離線容器使用資格。已辨識的授權錯誤不會因結束碼為 255 而略過。 |
| 磁碟空間不足 | `-MinFreeGB` 只是啟動門檻。新建置請為來源、驗證副本、壓縮檔與解壓副本預留約四份資料的空間。封裝前另檢查可用空間是否達驗證副本大小的 2.05 倍加 256 MiB。Docker Desktop 的虛擬磁碟也需有空間。 |
| `Isolated readiness timed out` | 檢查 Docker 記憶體、模型、授權效期和映像內的 Bash、timeout、base64、cat。若模型載入較慢，可在接續時增加 `-ReadyTimeoutSeconds`。 |
| `Cleanup failed` 或主機異常關機 | 用 `docker compose ls -a` 和 `docker ps -a` 確認 `tr<Build ID>-dl` 或本次測試專案的狀態。接續不會主動清除舊專案。若金鑰已暴露，請依組織程序輪替。 |

## 2.7 自訂詞彙表與網路

部署端在解壓根目錄執行 Compose，保留 `--project-directory .`。自訂詞彙表目錄為 `compose_config/dotnet_translate/TranslateFiles/`，掛載至 `/user/local/customhotfix`。本版預設 `HotfixReloadEnabled: "false"`。若要啟用熱載入，先準備相容的自訂詞彙檔與 `version.json`，再修改部署端的 Compose 設定並重新啟動服務。

部署時使用 Compose 預設網路，主機連接埠對應為 `5000:5000`。若需加入既有網路，例如 `meebot`，先用 `docker network ls` 確認網路存在，再於解壓後的 Compose 修改下列兩處，保留其他服務設定。

```yaml
networks:
  meebot:
    external: true
services:
  azure-ai-translator:
    networks:
      - meebot
```

---

# 3. Windows 離線執行下載好的 Docker image

本章使用 PowerShell。在離線主機啟動 Docker Desktop，切換到 Linux 容器模式，確認 `docker version` 可連到伺服器，且 `docker compose version`、`tar.exe` 可用。離線端不需要輸入 Translator API 金鑰。

## 3.1 將套件帶到離線機器

依[第 2.5 節](#25-輸出與保護)準備同一次建置的 `package-azure-ai-translator-container-*.tar.gz` 和 `SHA256SUMS.txt`，放在受信任的傳輸媒體同一目錄。套件含授權檔，請限制存取權限。SHA256 可偵測傳輸損毀，若檔案和雜湊值可能同時遭竄改，請另向發行者核對雜湊值。

以下假設來源為 `E:\`。請依實際環境修改來源與版本目錄，並在同一個 PowerShell 視窗執行。每次部署都使用新的空目錄。

```powershell
$ErrorActionPreference = 'Stop'
$SourceDir = 'E:\'
$ReleaseDir = 'C:\AzureAITranslatorOffline\releases\20260505_150000'
$ComposeFile = '.\archive\run-disconnected-container-docker-compose.yaml'
$ImageTar = '.\archive\oci-azure-translator-text-translation.tar'
if (Test-Path -LiteralPath $ReleaseDir) { throw "版本目錄已存在，請另選新目錄。" }
New-Item -ItemType Directory -Path $ReleaseDir | Out-Null
Set-Location -LiteralPath $ReleaseDir
```

## 3.2 驗證套件並解壓

請整段執行。指令只複製清單指定的檔案，檢查檔名和 SHA256 後才解壓。若中途失敗，請停止部署並確認兩個檔案來自同一次建置。

```powershell
& {
    Set-Location -LiteralPath $ReleaseDir
    if (@(Get-ChildItem -Force).Count -ne 0) { throw '請使用新的空目錄。' }
    Copy-Item -LiteralPath (Join-Path $SourceDir 'SHA256SUMS.txt') -Destination .
    $lines = @(Get-Content -LiteralPath .\SHA256SUMS.txt -Encoding UTF8)
    $format = '^([a-fA-F0-9]{64})  (package-azure-ai-translator-container-[A-Za-z0-9_-]+\.tar\.gz)$'
    if ($lines.Count -ne 1 -or -not ($lines[0] -cmatch $format)) {
        throw 'SHA256SUMS.txt 必須只包含一筆有效紀錄。'
    }
    $expected = $Matches[1]
    $package = $Matches[2]
    Copy-Item -LiteralPath (Join-Path $SourceDir $package) -Destination .
    if ((Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash -ne $expected) {
        throw 'SHA256 不符，已停止解壓。'
    }
    tar.exe -xzf $package -C .
    if ($LASTEXITCODE -ne 0) { throw '解壓失敗，請檢查磁碟空間或重新取得套件。' }
}
```

## 3.3 檢查解壓內容

從解壓根目錄執行。Compose 檔放在 `archive` 內，`--project-directory .` 讓相對路徑以解壓根目錄為準。若此時就切到 `archive`，容器可能會掛載空目錄。

```powershell
Set-Location -LiteralPath $ReleaseDir
foreach ($file in @($ImageTar, $ComposeFile)) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "找不到 $file" }
}
foreach ($dir in @('.\azure-ai-translator\models', '.\azure-ai-translator\license',
                   '.\compose_config\dotnet_translate\TranslateFiles')) {
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw "找不到 $dir" }
}
docker compose --project-directory . -f $ComposeFile config --quiet
if ($LASTEXITCODE -ne 0) { throw 'Compose 設定驗證失敗。' }
```

## 3.4 載入 Docker 映像檔

v2 將映像檔標記為 `translator-offline:<映像檔 ID 前 12 碼>`。離線 Compose 使用 `pull_policy: never`。請比對 `docker load` 顯示的標籤與 Compose 指定的標籤，兩者應相同。

```powershell
docker load -i $ImageTar
if ($LASTEXITCODE -ne 0) { throw '載入映像檔失敗。' }
docker compose --project-directory . -f $ComposeFile config --images
docker image ls translator-offline
```

## 3.5 啟動離線容器

```powershell
Set-Location -LiteralPath $ReleaseDir
docker compose --project-directory . -f $ComposeFile up -d --pull never
if ($LASTEXITCODE -ne 0) { throw '容器啟動失敗。' }
docker ps --filter 'name=azure-ai-translator'
```

容器名稱預設為 `azure-ai-translator`。若服務只供本機使用，可將離線 Compose 的主機連接埠綁定為 `127.0.0.1:5000:5000` 後重新執行啟動指令。若需提供其他主機使用，請依部署環境限制可連入的來源。

## 3.6 測試本機 API

下列範例使用 `en` 與 `zh-Hant`。若選擇其他語言，請將 `zh-Hant` 及 `早安。` 換成已下載的語言代碼與該語言的測試句。

模型載入可能需要數分鐘。下列指令會先檢查 `/ready`，再分別測試英翻繁中和繁中翻英。若還沒就緒，請稍候再執行。若調整過主機連接埠，請同步修改網址。

```powershell
& {
    $base = 'http://127.0.0.1:5000'
    $ready = Invoke-WebRequest -Uri "$base/ready" -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop
    if ($ready.StatusCode -ne 200) { throw '服務尚未就緒。' }
    $tests = @(
        @{ From = 'en'; To = 'zh-Hant'; Text = 'Good morning.' }
        @{ From = 'zh-Hant'; To = 'en'; Text = '早安。' }
    )
    foreach ($test in $tests) {
        $uri = "$base/translate?api-version=3.0&from=$($test.From)&to=$($test.To)"
        $body = ConvertTo-Json -InputObject @(@{ Text = $test.Text }) -Compress
        $result = Invoke-RestMethod -Uri $uri -Method Post -TimeoutSec 60 -ErrorAction Stop `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
        $translation = $result[0].translations[0]
        if ($translation.to -ne $test.To -or [string]::IsNullOrWhiteSpace($translation.text)) {
            throw "翻譯結果不符預期，目標語言為 $($test.To)。"
        }
        "$($test.From) -> $($test.To)  $($translation.text)"
    }
}
```

請確認兩筆譯文的語意及目標語言都正確。若回傳 `503`，先查看 `docker logs --tail 100 azure-ai-translator`，確認模型是否仍在載入。

## 3.7 停止離線容器

只有需要停機時才執行。保留版本目錄，以便日後重啟。

```powershell
Set-Location -LiteralPath $ReleaseDir
docker compose --project-directory . -f $ComposeFile down
if ($LASTEXITCODE -ne 0) { throw '容器未正常停止。' }
```

## 3.8 離線執行常見問題

| 現象 | 處理方式 |
| --- | --- |
| 找不到模型或授權 | 回到版本根目錄，依第 3.3 節檢查掛載來源。啟動時保留 `--project-directory .`。 |
| `image not found` | 載入同一套件內的映像檔，核對第 3.4 節的標籤。 |
| 連接埠 5000 已占用 | 用 `Get-NetTCPConnection -LocalPort 5000` 查看 `OwningProcess`，再用 `Get-Process -Id` 搭配該編號查詢。必要時將連接埠對應改為 `5001:5000`，重新執行第 3.5 節，改用主機連接埠 5001 測試。 |
| 啟動後退出或反覆重啟 | 用 `docker ps -a` 和 `docker logs --tail 100 azure-ai-translator` 查看錯誤。檢查授權效期、映像檔與模型是否來自同一套件，以及 Docker Desktop 可用記憶體。 |

---

# 4. Windows 更新既有離線伺服器上的 image 與 models

## 4.1 準備新版

1. 記錄現行版本路徑、映像檔 ID、連接埠與自訂詞彙表設定，保留該版本的映像檔、模型、授權與 Compose 檔。
2. 依第 3.1 至 3.4 節操作，將 `$ReleaseDir` 換成新的目錄。完成雜湊驗證、解壓、檢查及載入後才安排切換。舊版此時仍可繼續服務。
3. 若有自訂詞彙表，先備份，核對新版格式後再匯入新目錄。請勿把舊版模型或授權複製到新版。

## 4.2 切換版本

新舊版共用容器名稱和連接埠，切換時會短暫中斷服務。以下假設舊版在 `20260501_120000`，新版在 `20260505_150000`。請依實際路徑修改。

```powershell
$ErrorActionPreference = 'Stop'
$OldDir = 'C:\AzureAITranslatorOffline\releases\20260501_120000'
$NewDir = 'C:\AzureAITranslatorOffline\releases\20260505_150000'
$ComposeFile = '.\archive\run-disconnected-container-docker-compose.yaml'
& {
    Set-Location -LiteralPath $OldDir
    docker compose --project-directory . -f $ComposeFile down
    if ($LASTEXITCODE -ne 0) { throw '停止舊版失敗，暫停切換。' }
    Set-Location -LiteralPath $NewDir
    docker compose --project-directory . -f $ComposeFile up -d --pull never
    if ($LASTEXITCODE -ne 0) { throw '新版啟動失敗，請依第 4.3 節回復。' }
}
```

依第 3.6 節驗證新版。後續若要使用第 3.7 節，請將 `$ReleaseDir` 設為目前實際執行的版本。保留舊版直到觀察期結束。

## 4.3 回復舊版

若切換後新版無法啟動或翻譯測試失敗，使用第 4.2 節的變數停止新版，重新載入並啟動舊版。若舊版使用 v1 的 `latest` 標籤，重新載入可還原該版本的映像檔。

```powershell
& {
    Set-Location -LiteralPath $NewDir
    docker compose --project-directory . -f $ComposeFile down
    if ($LASTEXITCODE -ne 0) { throw '請確認新版已停止，再回復舊版。' }
    Set-Location -LiteralPath $OldDir
    docker load -i .\archive\oci-azure-translator-text-translation.tar
    if ($LASTEXITCODE -ne 0) { throw '舊版映像檔載入失敗。' }
    docker compose --project-directory . -f $ComposeFile up -d --pull never
    if ($LASTEXITCODE -ne 0) { throw '舊版啟動失敗。' }
}
```

回復後再執行第 3.6 節測試，確認雙向翻譯均可用。

---

# 5. Linux 離線執行下載好的 Docker image

## 5.1 Linux 伺服器前置需求

離線端需要 Linux x86-64、Docker Engine、Docker Compose 外掛、Bash 4 以上、GNU `sha256sum`、`tar`、`gzip` 和 `curl`。請確認帳號有執行 Docker 的權限，且能在版本根目錄下建立新目錄。如需管理權限，依組織規範使用 `sudo`。

```bash
docker version
docker compose version
docker ps
```

## 5.2 將套件帶到 Linux 離線伺服器

依[第 2.5 節](#25-輸出與保護)準備同一次建置的 `package-azure-ai-translator-container-*.tar.gz` 和 `SHA256SUMS.txt`，放在受信任的傳輸媒體同一目錄。套件包含授權檔，請限制存取權限。以下假設來源為 `/mnt/usb`，版本根目錄為 `/opt/azure-ai-translator-offline/releases`。請先由管理員備妥可寫入的版本根目錄。

在同一個 Bash 工作階段執行以下指令，版本名稱依實際環境調整。

```bash
source_dir=/mnt/usb
release_dir=/opt/azure-ai-translator-offline/releases/20260505_150000
compose_file=./archive/run-disconnected-container-docker-compose.yaml
image_tar=./archive/oci-azure-translator-text-translation.tar
```

## 5.3 驗證套件並解壓

整段執行，僅在新目錄中處理。若清單格式、檔名或雜湊不符，指令會在解壓前停止。請先確認 `SHA256SUMS.txt` 來源可信。

```bash
(
  set -euo pipefail
  mkdir -m 700 -- "$release_dir"
  cd -- "$release_dir"
  cp -- "$source_dir/SHA256SUMS.txt" .
  mapfile -t sums < SHA256SUMS.txt
  [[ ${#sums[@]} == 1 ]] || { echo '清單必須只有一筆紀錄。' >&2; exit 1; }
  line=${sums[0]%$'\r'}
  pattern='^([a-fA-F0-9]{64})  (package-azure-ai-translator-container-[A-Za-z0-9_-]+\.tar\.gz)$'
  [[ $line =~ $pattern ]] || { echo 'SHA256SUMS.txt 格式錯誤。' >&2; exit 1; }
  package=${BASH_REMATCH[2]}
  cp -- "$source_dir/$package" .
  printf '%s\n' "$line" | sha256sum --check --strict -
  tar -xzf "$package" -C .
)
```

成功時應看到檔名後方顯示 `OK`，且解壓過程沒有任何錯誤。若有錯誤，請停止部署並重新取得正確的套件。

## 5.4 檢查解壓內容

請從套件根目錄使用 `--project-directory .`，讓 Compose 依照該目錄解析所有相對路徑。

```bash
(
  set -eu
  cd -- "$release_dir"
  for file in "$image_tar" "$compose_file"; do
    test -s "$file" || { echo "找不到檔案或檔案為空 $file" >&2; exit 1; }
  done
  for dir in ./azure-ai-translator/models ./azure-ai-translator/license \
             ./compose_config/dotnet_translate/TranslateFiles; do
    test -d "$dir" || { echo "找不到目錄 $dir" >&2; exit 1; }
  done
  docker compose --project-directory . -f "$compose_file" config --quiet
)
```

## 5.5 載入 Docker 映像檔

```bash
(
  set -eu
  cd -- "$release_dir"
  docker load -i "$image_tar"
  docker compose --project-directory . -f "$compose_file" config --images
  docker image ls translator-offline
)
```

確認載入的映像檔符合 Compose 指定的 `translator-offline:<映像檔 ID 前 12 碼>`。v2 設為 `pull_policy: never`，目標主機不會從登錄庫補抓映像檔。

## 5.6 啟動離線容器

若僅供本機使用，可先將 Compose 連接埠對應調整為 `127.0.0.1:5000:5000`。若需供其他主機連線，請限制可連入的來源。

```bash
(
  set -eu
  cd -- "$release_dir"
  docker compose --project-directory . -f "$compose_file" up -d --pull never
  docker ps --filter 'name=azure-ai-translator'
)
```

## 5.7 測試本機 API

下列範例使用 `en` 與 `zh-Hant`。若選擇其他語言，請將 `zh-Hant` 及 `早安。` 換成已下載的語言代碼與該語言的測試句。

請使用 UTF-8 終端機。先確認 `/ready` 回應成功，再測試兩個翻譯方向。若模型尚在載入，請稍候再執行。離線端不需要輸入 Translator API 金鑰。

```bash
(
  set -eu
  base=http://127.0.0.1:5000
  curl -fsS --max-time 10 "$base/ready" -o /dev/null
  curl -fsS --max-time 60 \
    "$base/translate?api-version=3.0&from=en&to=zh-Hant" \
    -H 'Content-Type: application/json; charset=utf-8' \
    --data '[{"Text":"Good morning."}]'
  printf '\n'
  curl -fsS --max-time 60 \
    "$base/translate?api-version=3.0&from=zh-Hant&to=en" \
    -H 'Content-Type: application/json; charset=utf-8' \
    --data '[{"Text":"早安。"}]'
  printf '\n'
)
```

請檢查兩份 JSON 回應。`translations[0].to` 應依序為 `zh-Hant` 和 `en`，且 `translations[0].text` 必須有符合原意的譯文。

## 5.8 停止離線容器

僅在需要停機時執行。保留版本目錄供日後重啟。

```bash
(
  set -eu
  cd -- "$release_dir"
  docker compose --project-directory . -f "$compose_file" down
)
```

## 5.9 Linux 離線執行常見問題

| 現象 | 處理方式 |
| --- | --- |
| 無法連接 Docker daemon | 先用 `docker version` 檢查伺服器狀態。使用 systemd 的主機可執行 `sudo systemctl status docker`。如為權限不足，請洽管理員。 |
| 找不到 `docker compose` | 透過組織核准的套件來源安裝 Docker Compose 外掛，再執行 `docker compose version`。 |
| 找不到模型或授權 | 確認工作目錄及 `--project-directory .`，檢查容器執行身分對掛載檔案的權限。啟用 SELinux 時也須確認掛載目錄的標籤。 |
| 連接埠 5000 已占用 | 執行 `sudo ss -ltnp 'sport = :5000'`。必要時將主機連接埠改成 `5001:5000`，重做第 5.6 節，改用 5001 測試。 |
| 容器立刻退出或不斷重啟 | 用 `docker ps -a` 和 `docker logs --tail 100 azure-ai-translator` 查看錯誤。確認記憶體充足、授權仍有效，且模型、授權和映像檔來自同一套件。 |

---

# 6. Linux 更新既有離線伺服器上的 image 與 models

## 6.1 準備新版

1. 保留現有版本目錄、授權、映像檔、SHA256 與 Compose 設定。記錄原本的連接埠，另行備份自訂詞彙表。
2. 依第 5.2 至 5.5 節將新版放在另一個目錄，完成雜湊驗證、解壓、檢查及載入。此時舊版仍可繼續服務。
3. 需要沿用自訂詞彙表時，確認相容性後再匯入新版目錄。請勿混用新舊版的授權與模型。

## 6.2 切換版本

由於預設容器名稱和連接埠相同，需先停止舊版才能啟動新版。請安排維護時間，並修改下列範例路徑。

```bash
old_dir=/opt/azure-ai-translator-offline/releases/20260501_120000
new_dir=/opt/azure-ai-translator-offline/releases/20260505_150000
compose_file=./archive/run-disconnected-container-docker-compose.yaml
(
  set -eu
  cd -- "$old_dir"
  docker compose --project-directory . -f "$compose_file" down
  cd -- "$new_dir"
  docker compose --project-directory . -f "$compose_file" up -d --pull never
)
```

重新執行第 5.7 節確認雙向翻譯。如果後續要使用第 5.8 節，請將 `release_dir` 設為目前實際執行的版本。確認服務穩定並完成觀察後，再依組織政策清理舊版。

## 6.3 回復舊版

若新版啟動或翻譯驗證失敗，在同一個 Bash 工作階段使用第 6.2 節的變數。重新載入舊映像檔，也適用於仍使用 `latest` 標籤的 v1 套件。

```bash
(
  set -eu
  cd -- "$new_dir"
  docker compose --project-directory . -f "$compose_file" down
  cd -- "$old_dir"
  docker load -i ./archive/oci-azure-translator-text-translation.tar
  docker compose --project-directory . -f "$compose_file" up -d --pull never
)
```

回復後再次執行第 5.7 節，確認兩個方向的譯文都正常。

---

# 7. 參考文件

- [Docker Desktop for Windows 安裝指南](https://docs.docker.com/desktop/setup/install/windows-install/) 和 [WSL 2 後端設定](https://docs.docker.com/desktop/features/wsl/)
- [Microsoft WSL 安裝指南](https://learn.microsoft.com/zh-tw/windows/wsl/install)
- [Microsoft Azure Translator 容器的安裝與離線設定](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/install-run?tabs=disconnected)
- [Translator 容器設定參數](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/configuration) 和 [容器常見錯誤與模型下載逾時](https://learn.microsoft.com/zh-tw/azure/ai-services/containers/container-faq)
- [Translator 容器文字翻譯 API](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/translate-text-parameters)
- [Docker Compose 啟動參數](https://docs.docker.com/reference/cli/docker/compose/up/) 與 [映像檔下載策略](https://docs.docker.com/reference/compose-file/container-spec/#pull_policy)
- [pichuang/azure-ai-playground 中的 Azure AI Translator Container 範例](https://github.com/pichuang/azure-ai-playground/tree/main/azure-ai-translator-container)
