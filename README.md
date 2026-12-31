# Azure AI Translator 離線套件建置與部署指南

在可連網的 Windows 電腦執行 [`build-offline-package.ps1`](./build-offline-package.ps1)（v2.0.6），選擇語言並製作離線翻譯套件。把套件和校驗檔帶到 Windows 或 Linux 主機後，即可在內網提供翻譯 API。部署端使用套件內的授權檔，無須輸入 Azure 金鑰。

| 你手上的資料 | 從哪裡開始 | 是否連線下載 |
| --- | --- | --- |
| Azure Translator 端點與金鑰 | [第一次建置](#第一次建置) | 下載 Docker 映像、模型與授權 |
| 建置機已備妥 MCR 來源映像 | [使用本機映像](#使用本機映像) | 下載模型與授權 |
| 未完成批次的 `.translator-v2` 工作目錄 | [接續建置](#接續建置) | 只使用本機資料 |
| `.tar.gz` 和 `SHA256SUMS.txt` | [Windows 部署](#windows-部署) 或 [Linux 部署](#linux-部署) | 從套件載入映像 |
| 正在運作的離線服務 | [更新與回復](#更新與回復) | 使用已帶到主機的套件 |

**查閱其他主題**　[語言選擇](#選擇語言) · [參數](#建置參數) · [進度與結果](#判讀建置結果) · [建置後的清理](#建置後的清理) · [版本與授權報告](#套件版本與授權報告) · [交付](#交付套件) · [授權管理](#授權與使用量紀錄) · [部署設定](#啟動前的部署設定) · [排錯](#疑難排解) · [安裝 Docker Desktop](#附錄-安裝-docker-desktop)

## 第一次建置

### 準備建置機

1. 準備一台可連網的 Windows x64 電腦、Windows PowerShell 5.1 或 PowerShell 7、Docker Desktop（Linux 容器模式）、Docker Compose 及 Windows 的 `tar.exe`。尚未安裝 Docker 請先看[安裝附錄](#附錄-安裝-docker-desktop)。
2. 確認 Azure Translator 資源已取得離線容器使用資格，並已設定對應的承諾用量方案。在 Azure 入口網站的「金鑰與端點」取得 HTTPS 端點及資源金鑰。請依 [Microsoft 離線容器說明](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/install-run)確認申請條件及所需 CPU 與記憶體。
3. 在 GitHub 開啟 [PowerShell 腳本](./build-offline-package.ps1)，按 **Download raw file** 下載到本機，在腳本所在目錄開啟 PowerShell。另選一個可讀寫、限制存取的本機目錄存放資料，例如 `D:\TranslatorBuild`。請避開 Git 儲存庫和雲端同步資料夾。
4. 為原始資料、驗證副本、壓縮檔和解壓副本預留約四份資料的空間，另需容納 Docker 映像。語言越多，通常需要越多磁碟空間及記憶體。

先執行以下檢查。

```powershell
docker info --format '{{.OSType}}'
docker compose version
Get-Command tar.exe
tar.exe --version
```

第一行應回傳 `linux`，其餘指令應顯示工具位置或版本。封裝會用到 `--options gzip:compression-level=1`，請確認優先找到的是支援此選項的 `tar.exe`，例如 Windows 隨附的 bsdtar。

### 開始建置

在腳本目錄執行下列指令。**這條指令每次都會建立新的 Build ID**。已有同一批次的下載資料時，請改看[接續建置](#接續建置)。

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild
```

1. 在 `Languages` 提示按 Enter，選擇英文與繁體中文，或依[語言選單](#選擇語言)輸入其他組合。
2. 輸入 `TRANSLATOR_ENDPOINT_URI`，例如 `https://<resource>.cognitiveservices.azure.com`。端點檢查通過代表可以連線，金鑰會在下載時使用。
3. 輸入 `TRANSLATOR_KEY`。畫面不會回顯金鑰。記下畫面上的 Build ID，以便查找日誌或接續建置。
4. 等到畫面出現 `READY`，從 `Report` 查看[版本與授權報告](#套件版本與授權報告)，再依 `Package` 和 `Checksums` 的路徑[準備交付](#交付套件)。若出現 `ERROR`，先看[疑難排解](#疑難排解)。

若目前的 PowerShell 工作目錄就是預定的建置根目錄，也可直接執行 `.\build-offline-package.ps1`。腳本會在該目錄建立 `.translator-v2` 和 `archive`。

**建置與驗證成功後，腳本會自動清除這次的原始下載和驗證副本。** 套件、校驗檔、版本與授權報告及日誌留在 `archive`。失敗時保留現有工作檔案以便排查或接續。詳見[建置後的清理](#建置後的清理)。

### 選擇語言

[Translator 離線容器](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/install-run)要求包含英文 `en`。腳本會自動加入英文並合併重複代碼。請至少選擇一種英文以外的語言。

| 編號 | 語言 | 代碼 | 編號 | 語言 | 代碼 |
| --- | --- | --- | --- | --- | --- |
| 1 | 繁體中文 | `zh-Hant` | 6 | 德文 | `de` |
| 2 | 簡體中文 | `zh-Hans` | 7 | 西班牙文 | `es` |
| 3 | 日文 | `ja` | 8 | 越南文 | `vi` |
| 4 | 韓文 | `ko` | 9 | 泰文 | `th` |
| 5 | 法文 | `fr` | 10 | 印尼文 | `id` |

在互動選單輸入 `1,3,4` 或 `zh-Hant,ja,ko`，都會建置英文、繁中、日文和韓文。若想跳過選單，可在開始建置時使用下列指令取代前面的建置指令。

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -Languages 'zh-Hant,ja,ko'
```

`-Languages` 只接受語言代碼，編號限互動選單使用。中文請指定 `zh-Hant` 或 `zh-Hans`，單寫 `zh` 會被拒絕。選單以外的代碼也能輸入，實際可用性取決於容器及模型。腳本會驗證每種語言與英文之間的雙向翻譯。

### 使用本機映像

若建置機已經有指定的 Microsoft Container Registry（MCR）來源標籤，可以省略拉取映像的步驟。先確認下列查詢成功。

```powershell
docker image inspect --format '{{.Id}}' mcr.microsoft.com/azure-cognitive-services/translator/text-translation:latest
```

```powershell
.\build-offline-package.ps1 -BuildRoot D:\TranslatorBuild -UseLocalImage -ImageTag latest
```

這仍會建立新批次，並向 Azure 下載模型和授權。若使用其他標籤，請同步修改兩處的 `latest`。只有 `translator-offline:<標籤>` 或映像 TAR 無法滿足 `-UseLocalImage` 的查找條件。

## 接續建置

適用於仍保有原始工作目錄的批次，例如下載完成後程序中斷、出現 `Model download failed (other)` 或封裝失敗。已成功清理的批次無法再用 Build ID 接續，請使用 `archive` 內的[交付套件](#交付套件)。接續時會沿用原始語言清單，不要求金鑰，不呼叫 Azure，也不執行 `docker pull`。若要變更語言或取得新的授權，請[建立新批次](#開始建置)。

### 確認資料是否齊全

`-BuildRoot` 指向包含 `.translator-v2` 的上一層目錄。以下以 `D:\TranslatorBuild` 為例。請先確認**同一個 Build ID** 的原始資料仍在。

```text
D:\TranslatorBuild\
├─ .translator-v2\
│  ├─ builder.lock                         協調同一根目錄內的建置程序
│  ├─ <Build ID>\                          原始建置資料
│  │  ├─ build.json
│  │  ├─ image.json
│  │  └─ package\
│  │     ├─ archive\
│  │     │  └─ oci-azure-translator-text-translation.tar
│  │     └─ azure-ai-translator\
│  │        ├─ models\
│  │        │  ├─ Config\                   環境設定與 JSON 路由
│  │        │  └─ <各模型目錄>\             加密模型及 manifest
│  │        └─ license\
│  │           └─ license.dat
│  └─ local-<Build ID>\                     驗證副本，由腳本建立
│     └─ models.json                        離線實測通過後建立
└─ archive\                                 成品、校驗檔、報告與日誌
```

- 只有 `local-<Build ID>`、映像 TAR 或零散的模型檔，無法取代原始工作目錄。若只持有交付壓縮檔和校驗檔，請直接部署。
- 缺少 `models.json` 時，腳本可以從完整的原始資料重建檢查點。若已有檢查點，腳本會核對檔案雜湊。請保留現有檔案。
- Docker 中的映像已移除時，腳本會驗證本機 TAR 的 SHA-256 和標籤，再用 `docker load` 還原並核對 Image ID。

### 指定原始批次

先在腳本目錄設定根目錄並列出可用的 Build ID。

```powershell
$root = 'D:\TranslatorBuild'
Get-ChildItem -LiteralPath (Join-Path $root '.translator-v2') -Directory -Force |
    Where-Object { $_.Name -match '^\d{8}_\d{6}_[a-f0-9]{8}$' } |
    Select-Object Name, LastWriteTime
```

在同一個 PowerShell 視窗執行下列指令，把範例 ID 換成上方列出的目錄名稱，省略 `local-` 前綴。

```powershell
.\build-offline-package.ps1 -BuildRoot $root -RecoverLocal 20260508_150000_1a2b3c4d
```

`-Resume` 與 `-RecoverLocal` 的行為相同，擇一使用即可。兩者都會重新啟動隔離容器實測，套件和報告都驗證成功後也會清除指定批次的工作資料。接續只使用已寫入磁碟的完整檔案，無法續傳下載到一半的模型。缺件或雜湊不符時會停止，請先找回同批次的原始檔案。

## 建置參數

執行 `Get-Help .\build-offline-package.ps1 -Detailed` 可查看指令範例。

| 共用參數 | 預設值 | 說明 |
| --- | --- | --- |
| `-BuildRoot` | 目前 PowerShell 目錄 | 本機磁碟上的建置根目錄。同一根目錄同時只允許一個程序建置。 |
| `-RecoverLocal` | 未指定 | 指定原始 Build ID，使用本機資料驗證與封裝。 |
| `-Resume` | 未指定 | 另一種指定本機接續的方式，不能與 `-RecoverLocal` 同時使用。 |
| `-MinFreeGB` | `10` | 初始可用空間下限，單位 GiB，可設 1 至 65,536。封裝前另檢查空間。 |
| `-ReadyTimeoutSeconds` | `300` | 等待隔離容器的 `/ready`，可設 30 至 3,600 秒。 |

| 僅限新建置的參數 | 預設值 | 說明 |
| --- | --- | --- |
| `-Languages` | 選單預設 `en,zh-Hant` | 以逗號分隔的語言代碼或 PowerShell 字串陣列。 |
| `-ImageTag` | `latest` | MCR 來源標籤。建置時固定 Image ID。 |
| `-UseLocalImage` | 關閉 | 使用本機 MCR 標籤並保留該來源標籤。 |
| `-MaxAttempts` | `3` | 拉取映像的總嘗試次數，包含第一次，可設 1 至 8。 |
| `-RetryDelaySeconds` | `60` | 拉取映像遇暫時性錯誤的首次重試間隔，可設 1 至 900 秒。之後加倍，並採用較長的 `Retry-After`。間隔超過一小時時停止重試。 |
| `-DownloadWatchdogMinutes` | `90` | 等待模型下載程序的上限，可設 65 至 1,440 分鐘。無法延長服務端的時限。 |
| `-Endpoint` | 互動輸入 | Translator 資源的 HTTPS 端點，不含帳密、查詢參數或片段。 |
| `-TranslatorKey` | 互動輸入 | 接受 `SecureString`。自動化時請從受信任的密碼保存機制取得。 |

若同時提供 `-Endpoint` 和 `-TranslatorKey` 且省略 `-Languages`，腳本會直接使用 `en,zh-Hant`。映像拉取可重試，模型和授權只會嘗試下載一次。

## 判讀建置結果

一般 PowerShell 主控台會用色塊標示狀態，進行中的數據在同一行更新。視窗較窄或輸出重新導向時會改用精簡文字。以下為選擇英文與繁中的畫面示意，時間、數值和檔名依實際結果而定。

```text
[BUILD] Translator Offline Package  |  New build
        20260508_150000_1a2b3c4d
[LANG ] en, zh-Hant
[OK   ] 1/6  Environment        00:00:05  Docker, Compose, tar
[OK   ] 2/6  Image & TAR        00:00:32  translator-offline:<tag>
[RUN  ] 3/6 Models 00:02:07  RX 400.0 MiB  3.15 MiB/s  0 files saved
[OK   ] 3/6  Models             00:17:05  4 files found
[OK   ] 4/6  File validation    00:00:48  4 models, config, license
[LIC  ] Expires 2027-06-01 00:00:00 (time zone not reported)
[LIC  ] Days remaining 389 (estimated) | As of 2026-05-08 (local +08:00)
[OK   ] 5/6  Offline service    00:00:40  5 checks passed, container removed
[OK   ] 6/6  Package            00:02:10  SHA-256 and report verified
[CLEAN] Removed Docker image translator-offline:<tag>
[CLEAN] Removed workspace for 20260508_150000_1a2b3c4d.
[READY] Package verified in 00:21:20
  Package    D:\TranslatorBuild\archive\package-azure-ai-translator-container-20260508_150000_1a2b3c4d.tar.gz
  Checksums  D:\TranslatorBuild\archive\SHA256SUMS.txt
  Report     D:\TranslatorBuild\archive\package-info-20260508_150000_1a2b3c4d.txt
  SHA-256    <雜湊值>
  Log        D:\TranslatorBuild\archive\log-local-20260508_150000_1a2b3c4d.log
```

### 六個步驟的驗證項目

| 步驟 | 處理方式 |
| --- | --- |
| 1 環境 | Docker 能執行 Linux 容器，Compose、tar 與磁碟空間符合需求。新建置另檢查端點。 |
| 2 映像與 TAR | 檢查 TAR 的 SHA-256、`manifest.json`、`translator-offline:<Image ID 前 12 碼>` 標籤和本機 Image ID。 |
| 3 模型與授權 | 新建置下載所選語言的模型及授權。`LOCAL` 表示沿用本機資料。`CHECK` 表示下載程序回傳未分類的 255，接下來必須通過檔案及服務驗證。 |
| 4 檔案驗證 | 比對模型清單、加密檔、manifest、雙向路由和 `license.dat`。在驗證副本中依據 Config 內的 UUID 檔案建立 `current` 及 `current.env`，驗證期間不修改原檔。 |
| 5 離線實測 | 啟動暫時容器，停用網路、映像拉取和授權下載，唯讀掛載模型與授權。從容器內檢查 `/ready`，逐一測試英文與各語言的雙向翻譯。選擇繁中時另測試漢字與拼音雙向轉寫。測試後移除容器。 |
| 6 封裝 | 新套件會完整解壓，逐檔比對清單和 SHA-256，再核對發布的壓縮檔與校驗檔。若同批次套件已存在，先核對校驗檔，再完整解壓並與本次實測資料逐檔比對，保留既有套件。最後寫入並回讀 TXT 報告。 |

- **`RX` 持續增加但仍顯示 `0 files saved`** 表示容器正在接收資料，第一個非空的 `.tgz.encrypted` 檔案尚未出現。`RX` 包含通訊開銷，速率約每 4 至 5 秒更新。容器未提供總下載量，因此不估算百分比。`RX unavailable` 表示暫時讀不到計數器。
- **`READY` 且結束碼為 `0`** 表示套件通過驗證。建置機不會留下常駐翻譯服務。部署後仍要在目標主機驗收。
- **`FAIL` 或 `ERROR`** 表示建置未完成。請保留 Build ID 和 `Log` 指向的日誌。下載程序結束後，可在原始批次目錄的 `download-status.json` 查看下載結束碼和錯誤分類。

### 建置後的清理

離線實測、封裝、套件驗證及報告寫入都成功後，腳本先處理建置機的 Docker 映像，再清理本次的工作資料。全新建置、`-RecoverLocal` 及 `-Resume` 都適用。若建置或驗證失敗，腳本會保留映像和已寫入的工作資料。

#### 工作目錄

| 位置 | 成功後的處理 |
| --- | --- |
| `.translator-v2\<Build ID>\` | 移除本次的原始映像 TAR、模型、授權、設定和建置紀錄。 |
| `.translator-v2\local-<Build ID>\` | 移除本次的驗證副本、檢查點、暫存檔及解壓查驗目錄。 |
| `.translator-v2\builder.lock` 與 `.translator-v2\` | 若只剩零位元組的 `builder.lock`，腳本會釋放鎖定、刪除鎖檔，再移除空目錄。下次建置會自動重建。 |
| `.translator-v2\` 內其他批次或檔案 | 保留工作目錄、鎖檔及其他資料，包括隱藏檔案。 |
| 建置根目錄下的 `archive\` | 保留交付壓縮檔、SHA-256 校驗檔、TXT 報告及建置日誌。壓縮檔內仍有部署所需的映像 TAR、模型及授權。 |

看到 `CLEAN Removed workspace for <Build ID>` 表示該批次的兩個工作目錄都已移除。若同一行顯示 `Removed empty .translator-v2.`，代表最外層工作目錄也已移除。

若出現 `WARN Workspace cleanup incomplete`，套件已通過驗證，但有部分工作檔案未能清除。請查閱 `Log` 確認原因。若其他建置正在使用鎖檔，請等候該建置完成，不要手動刪除鎖檔。

#### Docker 映像

映像清理結果與工作目錄清理分開顯示。即使 Docker 保留映像，腳本仍會清理已通過驗證的批次資料。

| 狀態 | 如何判讀 |
| --- | --- |
| `CLEAN` | 已確認該 Image ID 不在本機 Docker 映像清單中。 |
| `KEEP` | 執行中或已停止的容器仍引用映像或其衍生映像，或另有標籤保留了映像。 |
| `WARN` | 無法安全完成清理或確認結果。套件仍已驗證成功，請查閱日誌了解原因。 |

腳本先比對完整 Image ID，再使用 [`docker image rm --no-prune`](https://docs.docker.com/reference/cli/docker/image/rm/) 移除建置標籤，不會強制刪除或全域清理。若原批次記錄顯示曾執行 `docker pull`，即使當時已有快取，也會嘗試移除仍指向同一 Image ID 的 MCR 來源標籤。使用 `-UseLocalImage` 時保留自備來源標籤。已指向其他映像、來源不明的 MCR 標籤及其他無關標籤都會保留。

## 套件版本與授權報告

每次建置或接續成功，都會在壓縮檔旁產生一份 UTF-8 純文字報告。開啟 `READY` 下方 `Report` 指向的 `archive\package-info-<Build ID>.txt`，即可查閱以下資訊，無須解壓或載入 Docker 映像。

| 區段 | 可查到的資訊 |
| --- | --- |
| 開頭 | Build ID、建立批次的腳本版本、產生報告的腳本版本、語言清單、壓縮檔名及 SHA-256。 |
| `[License]` | `Valid from` 生效時間、`Expires` 到期時間、`Days remaining` 剩餘天數、`As of` 計算基準日及離線 API 實測結果。詳見[授權與使用量紀錄](#授權與使用量紀錄)。 |
| `[Container image]` | MCR 來源、映像建置編號、平台、離線標籤、完整 Image ID 及映像 TAR 的 SHA-256。若有 OCI 版本標籤也會列出。即使來源是 `latest`，仍可用 Image ID 辨識實際映像。 |
| `[Models]` | 逐一列出語言方向、用途、完整模型目錄和末尾的十位版本碼。另列出 manifest 提供的模型版本、訓練程式版本及訓練 ID。例如 `generalnn` 和 `generalnn_translit` 分別列為翻譯與轉寫模型。 |

接續同一批次時，若報告僅有產生報告的腳本版本、剩餘天數或基準日不同，腳本會保留原檔，另存為 `package-info-<Build ID>-yyyy-MM-dd.txt`。請依主控台的 `Report` 路徑查閱。

`Not reported` 表示來源未提供可辨識的值。`time zone not reported` 表示時間沒有附時區。報告不含 Azure 金鑰、端點、授權檔內容或原始日誌。請先核對報告的檔名及 `Package SHA-256` 與實際交付檔案一致。

## 交付套件

先建立一個空的交付目錄。依 `READY` 下方顯示的路徑複製同一批次的壓縮檔和校驗檔，建議一併提供版本與授權報告供查閱。

| 畫面欄位 | 交付檔名 | 用途 |
| --- | --- | --- |
| `Package` | `package-azure-ai-translator-container-<Build ID>.tar.gz` | 映像、模型、授權及部署設定。保持原檔名。 |
| `Checksums` | `SHA256SUMS.txt` | 離線主機用來核對檔名及 SHA-256。 |
| `Report` | `package-info-<Build ID>.txt` | 供部署人員核對語言、版本及效期。部署指令只需要前兩個檔案。 |

當建置根目錄的 `archive` 已有其他批次的校驗檔時，腳本可能輸出 `SHA256SUMS-<Build ID>.txt`。請只將**交付副本**改名為 `SHA256SUMS.txt`，保留建置端的原檔。

套件含授權，請使用受信任的傳輸媒體並限制檔案存取。若壓縮檔及校驗檔可能同時遭竄改，請透過另一個可信管道向建置人員核對雜湊值。不要交付 API 金鑰、工作目錄或原始日誌，也不要將它們提交到 Git。

解壓後，應直接看到下列內容。後文將這一層稱為「版本目錄」。

```text
archive/oci-azure-translator-text-translation.tar
archive/run-disconnected-container-docker-compose.yaml
azure-ai-translator/models/
azure-ai-translator/license/
compose_config/dotnet_translate/TranslateFiles/
```

## 授權與使用量紀錄

**建置時**，腳本從隔離容器的啟動日誌讀取授權日期，並在 `LIC`、日誌與 TXT 報告顯示剩餘天數。報告記錄的是查驗當天的結果，開啟 TXT 不會重新計算。

- `Valid from` 只採用容器明確回報的生效日。若只有到期日，此欄顯示 `Not reported`。腳本不使用 `license.dat` 的建立日期、下載日或建置日推算生效日。
- `Days remaining` 為到期日期減去 `As of` 日期的日曆天數，只比較日期。到期當天和已過期都顯示 0，並分別標示 `expiry date today` 或 `past expiry date`。是否仍能使用以容器判定為準。
- 到期時間有 `UTC`、`Z` 或明確時差時，採用該時區的當日日期。未提供時區時，採建置機本機日期並標示 `estimated`。若無可辨識的到期日，剩餘天數顯示 `Not reported`。
- **部署後**，可在主機查詢容器最近一次啟動的授權訊息。若查不到，請核對該批次的建置日誌及 Azure 資源資訊。
- **到期前**，確認 Azure 資源的離線授權資格與方案，使用需要的語言重新建置，確認新的效期，再依[更新與回復](#更新與回復)部署。`-RecoverLocal` 會沿用既有授權。
- **保留使用量紀錄**。Compose 將 `Mounts:Output` 指向容器的 `/logs`，對應主機的 `azure-ai-translator/logs/`。請確保容器可寫入，並在移除舊版目錄前依組織規範保存紀錄。詳見 [Microsoft 離線容器使用量說明](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/install-run)。

**Windows PowerShell**

```powershell
docker logs azure-ai-translator 2>&1 | Select-String 'Valid license file found|This license will expire after' | Select-Object -Last 2
```

**Linux Bash**

```bash
docker logs azure-ai-translator 2>&1 | grep -Ei 'Valid license file found|This license will expire after' | tail -n 2
```

## 啟動前的部署設定

先閱讀這一節，再依作業系統執行部署步驟。**解壓後、第一次啟動容器前**，編輯版本目錄內的 `archive/run-disconnected-container-docker-compose.yaml`。保留原始交付壓縮檔及校驗檔。

### 連接埠與網路

- 只供本機呼叫時，將 `ports` 下的 `"5000:5000"` 改成 `"127.0.0.1:5000:5000"`。若本機 5000 已被占用，可改成 `"127.0.0.1:5001:5000"`，並同步調整驗收網址。
- 需要提供內網服務時，指定適當的主機 IP 並限制防火牆允許的來源。`5000:5000` 在 Docker 預設設定下會發布到所有主機介面。詳見 [Docker 連接埠發布說明](https://docs.docker.com/engine/network/port-publishing/)。
- Compose 預設建立專案網路。若要使用既有的外部網路，先執行 `docker network ls` 確認名稱。以下以 `meebot` 為例，將 `networks` 設定合併到原檔的對應層級，保留現有的服務內容。

```yaml
networks:
  meebot:
    external: true
services:
  azure-ai-translator:
    networks:
      - meebot
```

### 自訂詞彙表

把相容的詞彙檔放入 `compose_config/dotnet_translate/TranslateFiles/`，容器內對應 `/user/local/customhotfix`。`HotfixReloadEnabled` 預設為 `"false"`。若需熱載入，先依容器所需格式備妥詞彙檔和 `version.json`，再將設定改為 `"true"` 並重新套用 Compose。驗收時請加測一個能辨識自訂詞彙的句子。

### 執行 Compose 的位置

所有部署指令都從版本目錄執行，保留 [`--project-directory .`](https://docs.docker.com/reference/cli/docker/compose/)。若進入 `archive` 才執行，相對路徑可能指向空目錄。部署時使用 `--pull never`，映像必須先從同一套件的 TAR 載入。預設容器名稱為 `azure-ai-translator`，同一主機切換版本時請依[更新與回復](#更新與回復)操作。

## Windows 部署

使用 Windows PowerShell 5.1 或 PowerShell 7。在離線主機啟動 Docker Desktop，依[建置機檢查指令](#準備建置機)確認 Docker 使用 Linux 容器、Compose 和 tar 可用。將壓縮檔及校驗檔放在同一個來源目錄。

以下範例從 `E:\` 讀取套件。請在同一個 PowerShell 視窗依序執行，每段都要成功才進行下一段。資料夾名稱可依實際 Build ID 調整，每次使用新的版本目錄。

### Windows 驗證與解壓

```powershell
$ErrorActionPreference = 'Stop'
$SourceDir = 'E:\'
$ReleaseDir = 'C:\AzureAITranslatorOffline\releases\20260508_150000_1a2b3c4d'
$ComposeFile = '.\archive\run-disconnected-container-docker-compose.yaml'
$ImageTar = '.\archive\oci-azure-translator-text-translation.tar'
```

整段執行以下指令。校驗檔必須只有一筆，且檔名與 SHA-256 都符合才會解壓。

```powershell
& {
    if (Test-Path -LiteralPath $ReleaseDir) { throw '請另選尚未使用的版本目錄。' }
    New-Item -ItemType Directory -Path $ReleaseDir | Out-Null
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

### Windows 載入映像

先套用[啟動前的部署設定](#啟動前的部署設定)，再執行以下檢查。若修改過 YAML，請重新執行 `config --quiet` 檢查語法。

```powershell
& {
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
    docker load -i $ImageTar
    if ($LASTEXITCODE -ne 0) { throw '載入映像失敗。' }
    $ImageRef = docker compose --project-directory . -f $ComposeFile config --images
    if ($LASTEXITCODE -ne 0 -or !$ImageRef) { throw '無法取得 Compose 映像名稱。' }
    docker image inspect --format '{{.Id}}' $ImageRef
    if ($LASTEXITCODE -ne 0) { throw '找不到 Compose 指定的本機映像。' }
    "Compose image = $ImageRef"
}
```

比對 `docker load` 顯示的標籤、Compose 指定的標籤及 Image ID 前 12 碼。若不一致，請停止部署。**若主機已有正在使用的服務，請跳到[切換版本](#切換版本)。**

### Windows 啟動

```powershell
Set-Location -LiteralPath $ReleaseDir
docker compose --project-directory . -f $ComposeFile up -d --pull never
if ($LASTEXITCODE -ne 0) { throw '啟動容器失敗。' }
docker compose --project-directory . -f $ComposeFile ps
```

### Windows 驗收

模型載入可能需要數分鐘。請把 `$languages` 改為交付清單中**英文以外**的語言。範例適用於預設的英文與繁中。若也選擇了日文和韓文，請填 `@('zh-Hant','ja','ko')`。若調整了主機 IP 或連接埠，請一併修改 `$base`。

```powershell
# Verify-WindowsAPI
& {
    $ErrorActionPreference = 'Stop'
    $base = 'http://127.0.0.1:5000'
    $languages = @('zh-Hant')
    if (!$languages.Count) { throw '請指定至少一種非英文語言。' }
    $ready = Invoke-RestMethod -Uri "$base/ready" -UseBasicParsing -TimeoutSec 10
    if ($ready.ready -ne 'ready') { throw '模型尚未就緒。' }

    function Test-TranslatorRoute($From, $To, $Sample, [switch]$Transliterate) {
        $path = "/translate?api-version=3.0&from=$From&to=$To"
        if ($Transliterate) {
            $path = "/transliterate?api-version=3.0&language=zh-Hant&fromScript=$From&toScript=$To"
        }
        $json = ConvertTo-Json -InputObject @(@{Text=$Sample}) -Compress
        $result = Invoke-RestMethod -Uri "$base$path" -Method Post -TimeoutSec 60 -UseBasicParsing `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json))
        if ($Transliterate) {
            $item = $result[0]
            $target = $item.script
        } else {
            $item = $result[0].translations[0]
            $target = $item.to
        }
        if ($target -ne $To -or [string]::IsNullOrWhiteSpace($item.text) -or $item.text.Trim() -eq $Sample) {
            throw "回應不符合預期 $From -> $To"
        }
        Write-Host "$From -> $To  $($item.text)"
        return $item.text
    }

    foreach ($lang in $languages) {
        $translated = Test-TranslatorRoute 'en' $lang 'Good morning, how are you today?'
        $null = Test-TranslatorRoute $lang 'en' $translated
    }
    if ('zh-Hant' -in $languages) {
        $null = Test-TranslatorRoute 'Hant' 'Latn' '早安' -Transliterate
        $null = Test-TranslatorRoute 'Latn' 'Hant' 'Zǎo ān' -Transliterate
    }
}
```

確認每種語言都有正反兩筆合理譯文。若含繁中，還應看到 `Hant -> Latn` 和 `Latn -> Hant`。若 `/ready` 尚未就緒或回傳 503，稍候再執行驗收區塊。持續失敗請看[疑難排解](#疑難排解)。

### Windows 停止服務

只有需要停機時才執行。確定 `$ReleaseDir` 指向目前使用的版本，並保留該目錄以便[再次啟動](#windows-啟動)。

```powershell
Set-Location -LiteralPath $ReleaseDir
docker compose --project-directory . -f $ComposeFile down
if ($LASTEXITCODE -ne 0) { throw '停止容器失敗。' }
```

## Linux 部署

準備 Linux x86-64 主機、Docker Engine、Docker Compose 外掛、Bash 4 以上、GNU `sha256sum`、`tar` 和 `gzip`。下方的權限範例使用 `setfacl`，自動驗收範例使用 Python 3 標準函式庫。請在進入離線環境前備妥所需工具。若只有 `curl`，可先做[單一語言的 API 抽測](#用-curl-抽測翻譯)。

確認帳號可以使用 Docker 並在 `/opt/azure-ai-translator-offline/releases` 建立目錄。請在同一個 Bash 工作階段依序執行，每段出錯時先停止。範例以 `/mnt/usb` 為交付來源。

### Linux 驗證與解壓

```bash
docker version
docker compose version
source_dir=/mnt/usb
release_dir=/opt/azure-ai-translator-offline/releases/20260508_150000_1a2b3c4d
compose_file=./archive/run-disconnected-container-docker-compose.yaml
image_tar=./archive/oci-azure-translator-text-translation.tar
```

每次部署都要使用新目錄。以下指令會檢查校驗檔格式與檔名，從來源複製指定檔案，核對 SHA-256 後才解壓。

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

確認校驗程式在檔名後顯示 `OK` 且解壓過程沒有錯誤，再依[啟動前的部署設定](#啟動前的部署設定)編輯解壓後的 YAML。

### Linux 載入映像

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
  docker load -i "$image_tar"
  image=$(docker compose --project-directory . -f "$compose_file" config --images)
  printf 'Compose image = %s\n' "$image"
  docker image inspect --format 'ID={{.Id}} User={{.Config.User}}' "$image"
)
```

確認載入的標籤與 Compose 一致，且 `translator-offline:` 後面的字串符合 Image ID 前 12 碼。記下 `User` 欄位。

### Linux 掛載權限

部署前請建立 `logs`、`output` 和 `hotfix` 目錄。容器需要讀取模型、設定、授權及詞彙表，並寫入 `logs`。請使用實際映像的執行身分，例如 `65532`，各映像可能不同。

以下範例適用於**未啟用 UID 重新映射的本機 Docker**，且目前帳號擁有新解壓的目錄，檔案系統支援 [POSIX ACL](https://man7.org/linux/man-pages/man1/setfacl.1.html)。若使用 Rootless Docker、[使用者命名空間重新映射](https://docs.docker.com/engine/security/userns-remap/)、具名使用者或 SELinux，請先由管理員確認主機 UID、目錄權限與安全標籤。

```bash
(
  set -eu
  cd -- "$release_dir"
  image=$(docker compose --project-directory . -f "$compose_file" config --images)
  user_spec=$(docker image inspect --format '{{.Config.User}}' "$image")
  app_uid=${user_spec%%:*}
  [[ $app_uid =~ ^[1-9][0-9]*$ ]] || { echo '請確認容器對應的主機 UID。' >&2; exit 1; }
  dir=./azure-ai-translator
  mkdir -p -m 700 "$dir"/{logs,output,hotfix}
  setfacl -m "u:$app_uid:rwx" "$dir/logs"
  setfacl -R -m "u:$app_uid:rX" "$dir"/{models,license} ./compose_config/dotnet_translate/TranslateFiles
)
```

若另有功能需要寫入 `output` 或 `hotfix`，請依實際用途授予該目錄的寫入權限。**若主機已有正在使用的服務，請跳到[切換版本](#切換版本)。**

### Linux 啟動

```bash
(
  set -eu
  cd -- "$release_dir"
  docker compose --project-directory . -f "$compose_file" up -d --pull never
  docker compose --project-directory . -f "$compose_file" ps
)
```

### Linux 驗收

先從容器內確認使用量紀錄目錄可寫入，授權與設定檔可讀取。成功時會顯示 `Mounts OK`。

```bash
docker exec azure-ai-translator bash -ec \
  'test -w /logs && test -x /logs && test -r /license/license.dat && test -r "$TRANSLATORSYSTEMCONFIG" && echo "Mounts OK"'
```

使用 UTF-8 終端機，將 `languages` 改為交付清單中**英文以外**的語言。範例適用於預設的英文與繁中。若也選擇了日文和韓文，請填 `["zh-Hant", "ja", "ko"]`。若已修改主機 IP 或連接埠，請同步調整 `base`。以下範例不需要安裝 Python 第三方套件。

```bash
# Verify-LinuxAPI
python3 - <<'PY'
import json
from urllib.request import Request, urlopen

base = "http://127.0.0.1:5000"
languages = ["zh-Hant"]
if not languages:
    raise SystemExit("請指定至少一種非英文語言。")
with urlopen(base + "/ready", timeout=10) as response:
    if json.load(response).get("ready") != "ready":
        raise SystemExit("模型尚未就緒。")

def check(src, dst, sample, transliterate=False):
    if transliterate:
        path = "/transliterate?api-version=3.0&language=zh-Hant&fromScript={}&toScript={}"
    else:
        path = "/translate?api-version=3.0&from={}&to={}"
    body = json.dumps([{"Text": sample}]).encode("utf-8")
    req = Request(base + path.format(src, dst), data=body,
                  headers={"Content-Type": "application/json; charset=utf-8"})
    with urlopen(req, timeout=60) as response:
        result = json.load(response)[0]
    item = result if transliterate else result["translations"][0]
    target = item["script" if transliterate else "to"]
    text = item["text"].strip()
    if target.lower() != dst.lower() or not text or text == sample:
        raise SystemExit("回應不符合預期 {} -> {}".format(src, dst))
    print(src, "->", dst, text)
    return text

for lang in languages:
    translated = check("en", lang, "Good morning, how are you today?")
    check(lang, "en", translated)
if "zh-Hant" in languages:
    check("Hant", "Latn", "早安", True)
    check("Latn", "Hant", "Zǎo ān", True)
PY
```

每個語言都應有正反兩筆合理譯文。含繁中時，另有兩筆漢字與拼音轉寫結果。若 `/ready` 還沒就緒或回傳 503，請等模型載入後再執行。持續失敗請看[疑難排解](#疑難排解)。

### 用 curl 抽測翻譯

若只想測試一組輸入，可在 Linux 主機執行下列指令。請將 `to=zh-Hant` 換成套件內的目標語言，並依主機設定調整網址。

```bash
curl -fsS --max-time 60 \
  'http://127.0.0.1:5000/translate?api-version=3.0&from=en&to=zh-Hant' \
  -H 'Content-Type: application/json; charset=utf-8' \
  --data '[{"Text":"Good morning."}]'
```

檢查回應中 `translations[0].to` 是否符合目標語言，以及 `translations[0].text` 是否有合理譯文。這項抽測只涵蓋一個方向，完整驗收請依上節逐一測試。其他參數見 [Translator 容器文字翻譯 API](https://learn.microsoft.com/en-us/azure/ai-services/translator/containers/translate-text-parameters)。

### Linux 停止服務

只有需要停機時才執行。確認 `release_dir` 指向目前使用的版本，保留該目錄以便[再次啟動](#linux-啟動)。

```bash
(
  set -eu
  cd -- "$release_dir"
  docker compose --project-directory . -f "$compose_file" down
)
```

## 更新與回復

更新時將兩份套件放在不同的版本目錄中。新舊服務預設共用容器名稱與連接埠，切換期間會短暫中斷，請安排維護時間。

### 停機前檢查

- [ ] 記錄現行版本目錄、Image ID、語言清單、授權效期、Compose 專案名稱、綁定位址、連接埠及 Docker 網路。
- [ ] 保留舊版壓縮檔、校驗檔、映像 TAR、Compose 檔、模型與授權。確認舊版授權仍可用，並備份自訂詞彙及使用量紀錄。
- [ ] 依 [Windows 部署](#windows-部署) 完成驗證、解壓及載入映像，或依 [Linux 部署](#linux-部署) 完成驗證、解壓、載入及掛載權限設定。此時先讓舊服務繼續運作。
- [ ] 核對新套件的語言與授權效期。把原有的 IP、連接埠、網路和詞彙設定套用到新目錄的 YAML。保留新套件自己的映像標籤、模型路徑、Config 和授權。
- [ ] 確認新舊目錄名稱不同，且兩份 Compose 設定都能通過檢查。範例使用目錄名稱作為預設專案名稱。若原本有用 `-p` 指定專案名稱，操作該服務時也要指定相同名稱。

### 切換版本

選擇主機對應的範例，先修改兩個目錄路徑。指令會在停機前核對兩邊的必要檔案和 Compose 設定，確認要啟動的映像已存在，再依序停止來源服務並啟動目標服務。請保留目前的終端機工作階段供回復時使用。

#### Windows 切換

```powershell
$OldDir = 'C:\AzureAITranslatorOffline\releases\20260501_120000_5c6d7e8f'
$NewDir = 'C:\AzureAITranslatorOffline\releases\20260508_150000_1a2b3c4d'
$ComposeFile = '.\archive\run-disconnected-container-docker-compose.yaml'
$ImageTar = '.\archive\oci-azure-translator-text-translation.tar'

function Switch-TranslatorRelease($FromDir, $ToDir, [switch]$Reload) {
    $ErrorActionPreference = 'Stop'
    Push-Location
    try {
        if ($FromDir -eq $ToDir) { throw '來源與目標目錄相同。' }
        foreach ($dir in @($FromDir, $ToDir)) {
            Set-Location -LiteralPath $dir
            if ($Reload -and $dir -eq $FromDir) { continue }
            foreach ($file in @($ComposeFile, $ImageTar, '.\azure-ai-translator\license\license.dat')) {
                if ((Get-Item -LiteralPath $file).Length -le 0) { throw "空檔案 $file" }
            }
            if (!(Test-Path -LiteralPath '.\azure-ai-translator\models\Config' -PathType Container)) {
                throw "找不到模型設定 $dir"
            }
            docker compose --project-directory . -f $ComposeFile config --quiet
            if ($LASTEXITCODE -ne 0) { throw "Compose 設定錯誤 $dir" }
        }
        Set-Location -LiteralPath $ToDir
        if ($Reload) {
            docker load -i $ImageTar
            if ($LASTEXITCODE -ne 0) { throw '重新載入映像失敗。' }
        }
        $ref = docker compose --project-directory . -f $ComposeFile config --images
        if ($LASTEXITCODE -ne 0 -or !$ref) { throw '無法取得目標映像名稱。' }
        docker image inspect --format '{{.Id}}' $ref
        if ($LASTEXITCODE -ne 0) { throw '目標映像不存在。' }

        Set-Location -LiteralPath $FromDir
        docker compose --project-directory . -f $ComposeFile down
        if ($LASTEXITCODE -ne 0) { throw '停止來源服務失敗。' }
        Set-Location -LiteralPath $ToDir
        docker compose --project-directory . -f $ComposeFile up -d --pull never
        if ($LASTEXITCODE -ne 0) { throw '啟動目標服務失敗，請檢查日誌並回復。' }
    } finally { Pop-Location }
}

Switch-TranslatorRelease $OldDir $NewDir
```

切換成功後將 `$ReleaseDir` 設為 `$NewDir`，執行 [Windows 驗收](#windows-驗收)。

#### Linux 切換

```bash
old_dir=/opt/azure-ai-translator-offline/releases/20260501_120000_5c6d7e8f
new_dir=/opt/azure-ai-translator-offline/releases/20260508_150000_1a2b3c4d
compose_file=./archive/run-disconnected-container-docker-compose.yaml
image_tar=./archive/oci-azure-translator-text-translation.tar

switch_translator_release() (
  set -eu
  [[ $1 != "$2" ]] || { echo '來源與目標目錄相同。' >&2; exit 1; }
  for dir in "$1" "$2"; do
    cd -- "$dir"
    if [[ ${3:-} == reload && $dir == "$1" ]]; then continue; fi
    for file in "$compose_file" "$image_tar" ./azure-ai-translator/license/license.dat; do
      test -s "$file" || { echo "找不到檔案或檔案為空 $dir/$file" >&2; exit 1; }
    done
    test -d ./azure-ai-translator/models/Config
    docker compose --project-directory . -f "$compose_file" config --quiet
  done
  cd -- "$2"
  if [[ ${3:-} == reload ]]; then
    docker load -i "$image_tar"
  fi
  ref=$(docker compose --project-directory . -f "$compose_file" config --images)
  docker image inspect --format '{{.Id}}' "$ref"
  cd -- "$1"
  docker compose --project-directory . -f "$compose_file" down
  cd -- "$2"
  docker compose --project-directory . -f "$compose_file" up -d --pull never
)

switch_translator_release "$old_dir" "$new_dir"
```

切換成功後執行 `release_dir="$new_dir"`，再做 [Linux 驗收](#linux-驗收)。

### 回復舊版

若停機前檢查失敗，先修正問題，讓原本服務繼續運作。若原服務已停止，而目標服務無法啟動、翻譯驗收失敗或詞彙設定異常，請先保留錯誤日誌，再於同一個終端機執行對應的回復指令。這會先從舊版 TAR 載入原映像，再停止目標服務並啟動原服務。

**Windows PowerShell**

```powershell
Switch-TranslatorRelease $NewDir $OldDir -Reload
```

**Linux Bash**

```bash
switch_translator_release "$new_dir" "$old_dir" reload
```

回復成功後，將 `$ReleaseDir` 或 `release_dir` 指回舊版，依舊版的語言清單及網址重新驗收。若已關閉終端機，請先從切換範例重新設定變數並載入函式定義，略過最後一行切換指令。保留舊版檔案，直到新服務通過驗收且觀察期結束。

## 疑難排解

### 建置時

先看 `archive\log-local-<Build ID>.log` 中最後一個步驟，再對照下表。請避免公開原始日誌、金鑰或授權檔。

| 現象 | 處理方式 |
| --- | --- |
| `Model download failed (other)` 或 `exit 255` | 下載量、經過時間和退出碼都無法證明模型完整或逾時。若畫面顯示 `CHECK`，等待後續驗證。若已停止，依[接續建置](#接續建置)檢查同批次資料。 |
| `current`、`current.env` 在 Windows 顯示 0 bytes | 可能是 Linux 符號連結。確認 `models\Config` 下兩個 UUID 設定檔都在，保留原狀，避免手動建立空白檔。 |
| `context deadline exceeded` | [Microsoft 容器 FAQ](https://learn.microsoft.com/en-us/azure/ai-services/containers/container-faq) 說明模型下載的一小時限制。請檢查連線、Proxy 和下載速度。 |
| `exit 124` | 檢查 Docker、網路和外層等待時間 `-DownloadWatchdogMinutes`。這與服務端逾時分開計算。 |
| HTTP 401、403 或 `authorization` | 核對金鑰與端點是否屬於同一資源，並檢查離線容器使用資格及方案。 |
| HTTP 429 或暫時性網路錯誤 | 映像拉取會依參數重試。若發生在模型或授權下載，先確認是否已有完整檔案可供接續。 |
| 磁碟空間不足 | 建立新套件前，可用空間需達驗證副本大小的 2.05 倍加 256 MiB。重新驗證既有套件時，解壓前需預留一份驗證副本大小加 256 MiB。另檢查 Docker Desktop 虛擬磁碟空間。 |
| `Isolated readiness timed out` | 檢查記憶體、授權、模型及映像中的 Bash、timeout、base64、cat。若模型載入較慢，可在接續時加上 `-ReadyTimeoutSeconds 600`。 |
| `Existing package checksum mismatch` | 核對同一 Build ID 的套件和校驗檔，從可信備份還原相符檔案，保留原始資料供查驗。 |
| `Package report conflict` 或報告寫入失敗 | 腳本保留同名檔案和工作資料，且不執行成功後的清理。先核對、備份衝突的報告並移到其他位置，或修正寫入權限，再用原 Build ID 接續。內容完全相同的報告可直接沿用。 |
| `Workspace cleanup incomplete` | 確認交付套件和校驗檔仍相符。依日誌檢查檔案占用、唯讀屬性、權限或非預期的連結。請勿整個移除 `.translator-v2`，其他批次可能仍需接續。 |
| `Cleanup failed` 或建置機意外關機 | 用 `docker compose ls -a` 及 `docker ps -a` 找出該批次的下載或測試專案。接續不會清理先前殘留的專案。 |

建置腳本透過子程序環境把金鑰交給下載容器，不會建立或覆寫 Compose 的 `.env`。下載期間，具備 Docker 管理權限的人員可能看見金鑰。若有外洩疑慮，請依組織程序輪替金鑰。

### 部署時

以下查詢適用於 PowerShell 和 Bash。預設容器名稱是 `azure-ai-translator`，若有更名請同步調整。

```bash
docker ps -a --filter name=azure-ai-translator
docker logs --tail 100 azure-ai-translator
```

| 現象 | 處理方式 |
| --- | --- |
| 無法連接 Docker | 確認 `docker version` 能顯示 Server。Windows 檢查 Docker Desktop 和 Linux 容器模式。Linux 檢查 Docker daemon、Compose 外掛及帳號權限。 |
| `image not found` | 重新核對同一版本的 TAR 與 Compose 標籤，從本機執行 `docker load`。 |
| 找不到模型或授權 | 確認在版本目錄使用 `--project-directory .`。Linux 另查[掛載權限](#linux-掛載權限)及 SELinux 標籤。 |
| 容器名稱或連接埠已占用 | 檢查舊服務是否仍在運作。Windows 可用 `Get-NetTCPConnection -LocalPort 5000`，Linux 可用 `ss -ltnp 'sport = :5000'`。修改連接埠後重新套用 Compose，並調整測試網址。 |
| 容器反覆重啟、持續回傳 503 | 查看日誌，核對可用記憶體、授權效期、`/logs` 寫入權限及映像、模型、設定是否來自同一套件。 |
| 部分翻譯方向失敗 | 比對交付的語言清單和驗收範例，確認每種語言都有與英文互譯的模型。若要新增語言，請重新建置並部署。 |

## 附錄 安裝 Docker Desktop

以下適用於 Windows 11 x64、WSL 2 後端及 Linux 容器。先依 [Docker Desktop 系統需求](https://docs.docker.com/desktop/setup/install/windows-install/)確認 Windows 版本、硬體虛擬化、記憶體與組織授權。Windows Server 請另選受支援的部署環境。

1. 在系統管理員 PowerShell 確認 WSL 狀態。尚未安裝 WSL 時，可依 [Microsoft WSL 指令說明](https://learn.microsoft.com/en-us/windows/wsl/basic-commands)執行 `wsl --install --no-distribution`，並依畫面提示重新開機。已安裝者可用 `wsl --update` 更新。
2. 從 [Docker 官方安裝頁](https://docs.docker.com/desktop/setup/install/windows-install/)取得 Docker Desktop，選用 WSL 2 後端並完成安裝。啟動 Docker Desktop，確認使用 Linux 容器。
3. 在 PowerShell 執行 Docker 指令無須另裝 Ubuntu。若希望從 Ubuntu 終端機操作 Docker，再安裝該發行版，依 [Docker WSL 整合說明](https://docs.docker.com/desktop/features/wsl/)啟用 WSL Integration。
4. 回到一般 PowerShell 執行以下檢查。確認 `docker version` 同時顯示 Client 和 Server，再回到[準備建置機](#準備建置機)或 [Windows 部署](#windows-部署)。

```powershell
wsl --status
wsl --version
docker version
docker info --format '{{.OSType}}'
docker compose version
tar.exe --version
```

若安裝失敗，先查安裝日誌中實際受阻的路徑、權限及公司裝置政策。若建置機無法拉取映像或連到 Azure，請確認 Docker Desktop 的 Proxy 設定、DNS、TLS 憑證及防火牆是否允許 `mcr.microsoft.com`、Translator 資源端點及模型下載端點。
