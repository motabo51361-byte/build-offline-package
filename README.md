# Azure AI Translator Offline Package Builder v2

在可連網的 Windows 建置機製作**繁體中文與英文雙向翻譯**的離線套件，供 Windows 或 Linux 主機部署。建置機需要已取得離線容器使用權的 Azure Translator 資源。部署端使用套件內的授權檔，無須輸入 API 金鑰。

**頻寬有限時，請先看第 2 章。** 首次執行會下載映像檔、翻譯模型及授權。建議在網路穩定的建置機製作，將套件與校驗檔一起帶到離線主機。只閱讀文件或使用 `Get-Help .\build-offline-package.ps1 -Detailed` 不會開始建置。

| 想做的事 | 請參考 |
| --- | --- |
| 從 v1 升級或首次建置 | [執行方式與參數](#21-第一次建置) |
| 下載逾時、建置中斷或驗證失敗 | [接續建置](#23-接續建置) 和 [疑難排解](#26-疑難排解) |
| 在 Windows 或 Linux 部署與回復 | 第 3、4 章或第 5、6 章 |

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

使用 Windows PowerShell 5.1 或 PowerShell 7，先啟動 Docker Desktop 並切換至 Linux 容器。確認電腦可使用 `docker compose` 和 `tar.exe`。請選用受信任、限制存取且空間充足的本機磁碟，建議使用較短的路徑，避免把模型、授權檔或工作目錄放到 Git 及雲端同步資料夾。

1. 到 Azure 入口網站開啟已獲准使用離線容器、且已設定相應承諾用量方案的 Translator 資源。從「金鑰與端點」取得資源金鑰與 HTTPS 端點。詳見 [Microsoft 離線容器設定](https://learn.microsoft.com/zh-tw/azure/ai-services/containers/disconnected-containers)。
2. 在放有 `build-offline-package.ps1` 的目錄開啟 PowerShell。下列範例將工作資料與成品放在 `D:\TranslatorBuild`，可依本機磁碟修改。
3. 依提示先輸入 `TRANSLATOR_ENDPOINT_URI`，例如 `https://<resource>.cognitiveservices.azure.com`，再輸入 `TRANSLATOR_KEY`。輸入金鑰時畫面不會顯示內容。

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild
```

**頻寬有限時**，建議在網路穩定的機器製作套件。下列指令只使用本機已有的指定映像檔，並將模型下載限制為一次嘗試。若找不到映像檔就停止。**此指令仍會連線下載模型與授權。**

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -UseLocalImage -ImageTag latest -MaxAttempts 1
```

v1 使用者可直接換用 v2 腳本。v2 只接續自己建立的工作目錄，無法驗證 v1 的部分下載。建置前請另存舊版 `SHA256SUMS.txt`，或指定新的 `-BuildRoot`。

## 2.2 參數與預設值

| 參數 | 預設值 | 用途 |
| --- | --- | --- |
| `-BuildRoot` | 目前 PowerShell 目錄 | 本機磁碟下的建置根目錄。同一根目錄一次只允許一個建置程序。 |
| `-ImageTag` | `latest` | 新建置使用的 MCR 標籤。下載後固定 Image ID，不在後續步驟重新抓取 `latest`。 |
| `-UseLocalImage` | 關閉 | 禁止腳本執行 `docker pull`。如有已驗證的映像 TAR，接續時仍可從磁碟載入。 |
| `-MaxAttempts` | `3` | 映像下載與模型下載各自的總嘗試次數，包含第一次，可設 1 至 8。 |
| `-RetryDelaySeconds` | `60` | 第一次重試前等候的秒數，之後每次加倍。 |
| `-MinFreeGB` | `10` | 起始及每次模型下載前，工作磁碟需有的最低可用 GiB。另有封裝空間檢查。 |
| `-DownloadWatchdogMinutes` | `90` | 每次模型下載的外層程序等待上限，可設 65 至 1440 分鐘。無法改變 Translator 自身的一小時限制。 |
| `-ReadyTimeoutSeconds` | `300` | 本機離線設定測試等待 `/ready` 的秒數，可設 30 至 3600。 |
| `-Resume` | 未指定 | 指定先前失敗的 Build ID，使用原映像版本。不能與 `-ImageTag` 一起指定。 |
| `-RefreshModels` | 關閉 | 搭配 `-Resume`，重新取得模型和授權。會產生網路流量。 |
| `-Endpoint` | 互動輸入 | Translator 資源的 HTTPS 端點。 |
| `-TranslatorKey` | 互動輸入 | 僅接受 `SecureString`。自動化時從受信任的密碼保存機制取得，避免將明文金鑰寫入指令。 |

## 2.3 接續建置

第一次執行時，畫面與記錄會列出 Build ID，例如 `20260508_150000_1a2b3c4d`。失敗後保留 `.translator-v2\<Build ID>\`。請沿用相同的 `-BuildRoot`，並把範例編號換成實際值。

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -Resume 20260508_150000_1a2b3c4d
```

| 上次完成的位置 | 接續行為 |
| --- | --- |
| 只完成映像下載 | 核對 Image ID，重新產生或驗證映像 TAR。若原映像已移除且無可用 TAR，會嘗試取得同版本，ID 不符就停止。 |
| 模型下載中斷 | 沿用已驗證的映像 TAR，隔離上一次的下載目錄，重新取得模型與授權。 |
| 模型與授權已驗證 | 逐檔核對 SHA256。檢查通過後跳過模型下載及金鑰提示，重新執行雙向翻譯和封裝驗證。 |
| 模型或授權檔遭更動 | 停止建置。確認要重新下載後，再使用下列指令。 |

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -Resume 20260508_150000_1a2b3c4d -RefreshModels
```

**接續範圍以已驗證的步驟為單位。** Microsoft 未保證容器能續傳未完成的模型檔案。重新嘗試可能從頭下載。v2 將先前未完成的資料移到 `incomplete-<識別碼>`，防止舊檔混入成品。成功後會清除此建置的工作目錄。若決定放棄建置，請先確認對應的下載容器已移除，再依組織規定處理該次工作資料。

## 2.4 建置與驗證流程

| 步驟 | 檢查與處理 |
| --- | --- |
| 0　環境 | 檢查 Docker Linux 引擎、Compose、tar 和可用空間。需要下載模型時才以 HTTPS HEAD 測試端點。收到 HTTP 回應只代表可連線，尚未證實金鑰有效。 |
| 1、2　映像檔 | 從 MCR 取得 Translator 映像或沿用本機映像，以 `translator-offline:<Image ID 前 12 碼>` 固定版本。檢查 TAR 中的 `manifest.json` 和標籤，記錄 SHA256。 |
| 3　模型與授權 | 取得 `zh-Hant,en` 的模型及離線授權。透過 `--exit-code-from azure-ai-translator` 取得服務結束碼。每 30 秒顯示已落盤容量和經過時間，容量不代表完成比例。 |
| 4　必要檔案 | 解析本次輸出的 `MODELS` 和 `TRANSLATORSYSTEMCONFIG`，逐一檢查模型目錄、設定檔及授權目錄，記錄各檔案雜湊。 |
| 5　離線設定 | 使用 `DOWNLOADLICENSE=false`、`--pull never`，不提供金鑰及計費端點。測試容器只在 `127.0.0.1` 的動態連接埠提供服務。等待 `/ready`，測試英翻繁中與繁中翻英，確認目標語言正確、譯文非空且與輸入不同。 |
| 6　封裝 | 先寫暫存檔，檢查 tar 結束碼，完整解壓並比對檔案清單與每個檔案的 SHA256。全部通過後才發布套件和校驗檔。 |
| 7　清理 | 移除本次工作目錄，保留 Docker 快取和離線映像標籤。下載與測試容器均在各自的 `finally` 區段清理。 |

步驟 5 驗證離線設定，建置主機不會被強制斷網。交付後仍應在目標主機執行第 3 或第 5 章的驗收測試。

## 2.5 輸出與保護

成功時以 `archive\SHA256SUMS.txt` 指定的檔名為準。每次成功建置都會更新這份單筆校驗檔。請將它與對應的 `.tar.gz` 一起保存，避免與先前版本混用。

```text
D:\TranslatorBuild\
  archive\
    package-azure-ai-translator-container-<Build ID>.tar.gz
    SHA256SUMS.txt
    log-download-models_<Build ID>.log
  .translator-v2\
    builder.lock
```

套件只收錄下列交付內容。原始下載輸出、工作記錄、測試用 Compose 與金鑰均不列入交付清單。

```text
archive/oci-azure-translator-text-translation.tar
archive/run-disconnected-container-docker-compose.yaml
azure-ai-translator/models/
azure-ai-translator/license/
compose_config/dotnet_translate/TranslateFiles/
```

- v2 不建立或覆寫 `.env`。僅在啟動下載時透過子程序環境提供金鑰。具有 Docker 管理權限的人員可能在下載容器存在時看到金鑰。
- 建置記錄包含步驟、嘗試次數、耗時、檔案路徑及錯誤摘要。請限制建置目錄和交付包的存取權限，不要將其中的授權、模型或日誌上傳至公開儲存庫。
- 缺少必要檔案或任一驗證失敗時，程序結束碼為 `1`。舊版校驗檔可能仍在，請先確認本次顯示 `SUCCESS` 和新的 Build ID。

## 2.6 疑難排解

| 現象 | 建議處理 |
| --- | --- |
| `context deadline exceeded` | [Microsoft 容器 FAQ](https://learn.microsoft.com/zh-tw/azure/ai-services/containers/container-faq) 說明文字翻譯模型需在一小時內下載完。此限制適用於模型下載。整次建置可超過一小時。若反覆逾時，請檢查代理伺服器、防火牆與可用頻寬，改用穩定的建置環境。 |
| 暫時性網路錯誤、HTTP 429 或服務暫時無法使用 | 預設最多嘗試三次，重試前分別等待 60、120 秒。若輸出含可解析的 `Retry-After`，採較長的等待時間。超過一小時就停止，等候指定時間後再接續。 |
| 401、403 或 `authorization` | 核對金鑰、端點、資源類型及離線授權資格。授權錯誤、磁碟不足與無法判別的錯誤均不自動重試。 |
| `outer download watchdog timed out` | 外層 Compose 程序等待過久。檢查 Docker 與網路。放寬此參數不會延長服務的模型下載時限。 |
| 磁碟空間不足 | 預留來源檔、失敗嘗試的檔案、壓縮檔及解壓驗證副本的空間。封裝前另要求可用空間至少約為當下工作套件大小的 2.05 倍加 256 MiB。Docker Desktop 的虛擬磁碟也需有空間。 |
| `Offline readiness timed out` | 檢查容器記憶體、模型及授權效期。若模型載入較慢，可在接續時增加 `-ReadyTimeoutSeconds`。 |
| `Cleanup failed` 或主機異常關機 | 檢查 `docker compose ls -a` 與 `docker ps -a`。建置用專案為 `tr<Build ID>-dl` 和 `tr<Build ID>-test`。確認 Docker 恢復後接續該編號，並檢查是否仍有含金鑰的下載容器。若金鑰已暴露，請依組織程序輪替。 |

## 2.7 自訂詞彙表與網路

部署端在解壓根目錄執行 Compose，保留 `--project-directory .`。將自訂詞彙表放在 `compose_config/dotnet_translate/TranslateFiles/`。容器內的 `HotfixDataFolder` 和掛載目標都沿用 `/user/local/customhotfix`。

預設建立 `adi-network` 橋接網路。若需加入既有網路，例如 `meebot`，先用 `docker network ls` 確認網路存在，再於解壓後的 Compose 修改下列兩處，保留其他服務設定。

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

將同一次建置的 `package-azure-ai-translator-container-*.tar.gz` 和 `SHA256SUMS.txt` 放在受信任的傳輸媒體同一目錄。套件含授權檔，請限制存取權限。SHA256 可偵測傳輸損毀，若檔案和雜湊值可能同時遭竄改，請另向發行者核對雜湊值。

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

將同一次建置的 `package-azure-ai-translator-container-*.tar.gz` 和 `SHA256SUMS.txt` 放在受信任的傳輸媒體同一目錄。套件包含授權檔，請限制存取權限。以下假設來源為 `/mnt/usb`，版本根目錄為 `/opt/azure-ai-translator-offline/releases`。請先由管理員備妥可寫入的版本根目錄。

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
