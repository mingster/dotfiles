[English](README.md)

# Dotfiles 與 AI 代理團隊

> [!NOTE]
> 這是個人的開發環境與多代理工程框架，公開僅供參考。歡迎自由 fork 並依需求調整，但目前不主動徵求外部的 pull request、issue 或支援請求。

## 這是什麼

這個儲存庫做兩件事：

1. **幫電腦裝好寫軟體需要的一切。** 一個指令就能在 macOS、Arch Linux 或 Debian 上安裝工具、設定和編輯器。
2. **運作一支 AI 代理團隊。** 這裡放著角色、規則、腳本和技能，讓一小群 AI 代理替任何專案開發並發布軟體，只有重要的決定才需要人來做。

## 適合誰看

* **新來的人**：想先知道這個儲存庫在做什麼，再去看程式碼。
* **專案負責人**：想讓 AI 代理處理日常的開發、測試和發布。
* **開發者**：想在每台電腦上都有一樣的環境。

## 用日常語言說明代理團隊

想像一間小軟體公司，每位員工都是 AI 代理：

* **負責人**（一個真人）決定方向，只做必須由人來做的決定，例如價格或正式上線。
* **協調者**像經理。它讀待辦清單、分派工作、回答問題，讓負責人不被打擾。
* **開發者代理**每次只接一個任務，在自己的程式碼副本上工作，彼此不會互相干擾，完成後交回一份改動。
* **審查者**檢查每一份改動。審查者一定使用和作者不同的 AI 模型，所以沒有人替自己的作業打分數。
* **發布與測試角色**每天把最新版本放到測試網站，並像使用者一樣實際檢查。其中的**麻瓜（muggle）**扮演第一天使用的普通客人，完全看不到程式碼。

團隊共有十個角色：

| 角色 | 日常工作 |
| --- | --- |
| `elon` | 協調者：負責人唯一的窗口，決定優先順序並分派工作 |
| `architect-pm` | 規劃者：把需求變成清楚的設計和小任務。一定使用和協調者不同的 AI 模型，避免有相同的盲點 |
| `fullstack-dev` | 開發者：完成一項改動並附上測試，一路負責到合併 |
| `qa-sdet` | 測試者：對改動給出通過或不通過、執行測試腳本，並確認麻瓜的發現 |
| `secops-finops` | 安全與金錢的檢查者 |
| `release-manager` | 把版本放上測試網站和正式網站 |
| `ux-uat` | 設計者：開發前製作可點擊的原型並審查設計 |
| `muggle` | 普通人：在真實畫面上使用完成的 app，看不到程式碼，說出哪裡讓人困惑 |
| `sales-marketing` | 產品定位、公開價格與行銷文案、商店頁面 |
| `support-csm` | 整理客戶訊息，草擬回覆，由負責人核准 |

代理都在 [Orca](https://github.com/stablyai/orca) 裡執行。Orca 是一個桌面應用程式，負責啟動代理、把它們並排顯示，並讓它們互相傳訊息。工作以 GitHub 的 issue 和 pull request 追蹤。

## 目標

一支在 Orca 裡運作的代理團隊，遵循 [Matt Pocock](https://github.com/mattpocock/skills) 和 [pstack](https://github.com/cursor/plugins/tree/main/pstack) 的技能與設計。每個角色都用最短的路完成工作，成功率最高、錯誤最少。

* **Orca 優先：** Orca 啟動每一個代理，也執行每一個排程。一個每 5 分鐘執行的 Orca 工作（fleet watch）負責啟動開發者、審查者和修正者。GitHub Actions 只執行自動檢查和一次冷審查（cold review）。
* **技能優先：** Matt Pocock 和 pstack 的技能是基本流程，原樣使用。團隊只在必要時修改，並記錄原因。
* **用數字衡量：** 一半的任務從開始到合併在 60 分鐘以內，第一次檢查失敗的比例在 15% 以下，合併後被重開或需要緊急修正的改動在 2% 以下，每個月沒有最高優先（P0）的錯誤進到正式環境。每週的稽核會量測這些數字。
* **獨立審查：** 沒有角色審查自己的工作。每份改動都有一次冷審查，以及一位不同 AI 模型家族的審查者給出通過或不通過。小改動（只改文件或測試，或標為小型的任務）只靠冷審查就能合併，其中只改文件或測試的改動每週會抽查。
* **AI 用量閘門：** 每一種啟動代理的方式都要通過同一個閘門，當某家供應商接近每週上限時就拒絕。沒有近期的用量讀數時也會拒絕（Antigravity 是唯一的例外）。某家供應商用完時，工作會在同一個分支上交給下一家（Claude，接著 Antigravity，再來是 Grok）。每台電腦的負載上限照樣有效。
* **收尾：** 改動合併後，它的代理會停止，程式碼副本和分支會被刪除，終端機會關閉。每台電腦每天 10:00 和 22:00 各做一次清理，補上漏掉的部分。尚未合併的工作永遠不會被刪除。
* **每日測試站：** 每天台灣時間 19:00，如果測試網站落後，最新版本就會放上測試網站（staging）。接著馬上執行自動測試，並用手機尺寸檢查有改動的頁面。每個頁面每週都會檢查一次。
* **Gate、Walk、Audit：** 腳本先確認沒有東西壞掉，再由麻瓜確認一般人真的能把事情做完。改動過的畫面只要有一處確認讓人困惑，就暫停發布。請看[改動怎麼測試](#改動怎麼測試)。
* **正式環境：** 改動要等測試網站的測試通過，才會進到正式網站。在正式網站只有測試資料的期間，必須先通過完整的回歸測試。一旦真正的商店上線，沒有負責人同意，任何東西都不會進到正式環境。正式環境每次都會先備份。
* **負責人的時間：** 負責人只決定金錢規則和價格、支出和合約、給客戶的訊息、永久刪除資料、真正的商店上線後的正式部署，以及新功能或新頁面上線前看一眼。其他的都由協調者決定並記錄下來。

### 目標數字

| 量測項目 | 目標 |
| --- | --- |
| 從開始到合併（中位數） | 60 分鐘以內 |
| 第一次檢查就失敗 | 15% 以下 |
| 合併後重開或緊急修正 | 2% 以下 |
| P0 錯誤進到正式環境 | 每月 0 件 |
| 任務就緒到開始動工 | 15 分鐘 |
| 實作 | 40 分鐘 |
| 自動檢查 | 10 分鐘 |
| 審查 | 10 分鐘 |
| 每日 staging 測試 | 15 分鐘 |

沒有資料時記為「未知」，絕不記為零。

## 一個任務怎麼跑完

```mermaid
flowchart TD
    Req["負責人或協調者提出需求"] --> Intake["受理：規劃者把問題問清楚"]
    Intake --> Design["設計（只有新功能）：一份文件，負責人核准一次"]
    Intake & Design --> Ready["Issue 就緒：寫清楚怎樣算完成"]
    Ready --> Build["開發者：做出改動並附上測試，開 pull request"]
    Build --> Checks["自動檢查與冷審查"]
    Checks --> Verdict["另一個模型家族的審查者給出通過或不通過"]
    Verdict -->|"需要修正"| Build
    Verdict --> Ship["合併，並回頭確認"]
    Ship --> Wrap["收尾：代理停止，刪除它的程式碼副本與分支"]
    Ship --> Staging["測試網站：每天 19:00，自動測試；畫面有改動時由麻瓜走查"]
    Staging --> Gates["關卡：回歸測試與走查通過；有真實店家後需負責人同意"] --> Prod["正式環境：備份、部署、快速檢查"]
```

1. 有人開一個 issue，寫清楚怎樣算「完成」。
2. 協調者派一位開發者處理，它在自己的程式碼副本上工作。
3. 開發者做出改動、測試，然後開一個 pull request。
4. 自動檢查和冷審查先執行，接著由不同模型家族的審查者給出通過或不通過（小改動略過這第二步）。
5. 通過後改動合併，開發者自己清理收尾。
6. 每天晚上最新版本會放上測試網站並接受測試。符合上面的關卡後才會進正式環境。

## 改動怎麼測試

三種測試，各自回答一個問題：

* **Gate（關卡）：有沒有壞掉？** 每份改動都會執行腳本，測試網站每次更新後會跑完整的回歸測試。
* **Walk（走查）：一般人能不能把事情做完？** 每次更新只要改到畫面，就由麻瓜在手機模擬器或瀏覽器上實際使用。測試者確認每個發現，再公布通過或暫停。完整走查每週一次，重大版本或上架商店前也會執行。
* **Audit（體檢）：這個部分對第一天使用的人會不會太難？** 需要時才做，由兩個使用不同 AI 模型的麻瓜在真實模擬器上試用同一區域。該區域的腳本全部通過才會開始，最後整理成一個決定交給負責人。

```mermaid
flowchart TD
    Change["開發者送出改動"] --> Gate["Gate：自動檢查、冷審查、通過或不通過"]
    Gate -->|"不通過"| Change
    Gate -->|"通過"| Site["合併後放上測試網站"]
    Site --> Reg["完整回歸測試"]
    Site --> Walk["Walk：麻瓜使用改動過的畫面，看不到程式碼"]
    Walk --> Conf{"確認有困惑或失敗？"}
    Conf -->|"有：HOLD（暫停）"| Change
    Conf -->|"沒有：PASS，其餘發現列為提醒"| Both{"回歸測試與 Walk 都通過？"}
    Reg --> Both
    Both -->|"否"| Change
    Both -->|"是"| Prod["正式環境；有真實店家後需負責人同意"]
    Ask["需要時啟動 Audit"] --> Area{"Area Gate：這個區域的腳本都通過？"}
    Area -->|"否：停止，先修好"| Change
    Area -->|"是"| Two["兩個不同 AI 模型的麻瓜，使用真實模擬器"]
    Two --> Owner["負責人做一個決定，再開新任務"]
    Owner --> Change
```

包含每個角色、狀態和停止規則的完整流程圖在 [Pipeline gates](docs/agents/pipeline-gates.md#testing-process-gate-walk-audit)（英文）。

## 團隊怎麼檢查自己

團隊也會測試自己的運作機制，規則一壞掉就能在拖慢工作前發現。

* **自我回歸測試：** `script/check-pipeline-regression.sh` 會在這個專案的每份改動上離線執行，八條規則只要有一條壞掉就擋下改動：
  1. 說明不完整的改動會被退回。
  2. 檢查通過後只啟動一次審查，不會重複。
  3. 嚴格審查由與開發者不同家族的 AI 模型負責。
  4. 沒通過的改動會回到原開發者手上，暫停的原因消失後就自動恢復。
  5. 待辦任務少於 15 個時會回報。
  6. 任務再多，也不會用光啟動工作者所需的時間。
  7. 卡住的補充任務流程會在 10 分鐘後自動清除。
  8. 團隊規模跟著每台電腦的實際負載調整，連續兩輪人力閒置或任務不足就發出緊急通知。
* **每日簡報：** `script/self-regression-daily-brief.py` 每天回報團隊滿載程度、可開始的任務數，以及拖慢進度的原因。
* **自動調整規模：** 目標是填滿每個空位。設為 `"auto"` 時，工作者數量會依每台電腦剩餘的處理器和記憶體調整，閒的電腦多做，忙的電腦少做。
* **任務庫存：** 隨時至少要有 15 個修改不同檔案、可以開始的任務（`ready-for-agent`）。低於這個數量時，產品經理代理會整理未完成的任務、合併修改相同檔案的小任務，再補到最多 24 個。
* **跨模型驗證：** 由一個家族的 AI 模型開發，另一個家族審查和驗證，沒有模型能核准自己的成果。

細節在 [Pipeline SLA and self-regression](docs/agents/pipeline-sla.md)（英文）。

## 開始使用

全新的 Mac 在安裝 Command Line Tools 之前無法使用 `git`。請先安裝，再 clone：

```bash
xcode-select --install   # 在對話框按「安裝」，等它完成
git --version            # 工具裝好後會印出版本
mkdir -p ~/GitHub && cd ~/GitHub
git clone https://github.com/mingster/dotfiles.git && cd dotfiles
```

請 clone 到 `~/GitHub/dotfiles`，不要放在 `~/dotfiles`：`install.sh` 會把 `~/dotfiles` 設成指向 clone 的連結，如果 `~/dotfiles` 是真的資料夾就會停止。

### 桌面 Mac（自己的電腦）

Arch Linux 同樣透過 `sh install.sh` 初始化，採用無桌面環境的代理團隊專用設定（請見 [arch/README.md](arch/README.md)，英文）。Debian 與 Ubuntu 也透過 `sh install.sh` 初始化，同樣採用無桌面環境的代理團隊專用設定（請見 [debian/README.md](debian/README.md)，英文）：

```bash
sh install.sh
```

`install.sh` 可以安全地重複執行。已經裝好的會跳過，要被取代的檔案會先備份。

### 機群電腦（macOS 伺服器或工作主機）

替團隊執行代理的 Mac（工作主機或協調者）改用伺服器安裝程式。它只安裝代理團隊需要的東西，讓 Mac 保持清醒，並開啟遠端登入、螢幕共享和檔案共享。它只在開始時詢問一次 `sudo` 密碼，不會問任何是或否的問題。機群電腦不要執行 `sh install.sh`：那是桌面安裝程式（會裝桌面 app、執行 `softwareupdate`、互動式的 `gh auth login`）。伺服器安裝程式會自己把 `~/dotfiles` 連到 clone，並執行 `agent-team.sh machine`。它也會安裝 `lazygit`，並連結儲存庫裡的 `lazygit` 和 `starship` 設定：

```bash
cd ~/GitHub/dotfiles
bash mac/install_mac_server.sh --dry-run   # 先看它會做什麼
bash mac/install_mac_server.sh
```

`sh install.sh --server`（或 `DOTFILES_MAC_SERVER=1 sh install.sh`）也會執行伺服器安裝程式，接著設定 Claude Code、Cursor、Orca、Antigravity 和 Grok，並略過桌面 app（Claude Desktop、Obsidian、VS Code、Zed）。

接著從[機群主機設定](docs/agents/fleet-host-setup.md)（英文）的 Step 2 依序進行：先登入各 CLI 並配對 Orca，再完成腳本無法代勞的系統設定，最後設定 SSH 金鑰、註冊儲存庫並做第一次實際測試。

要讓一個專案擁有自己的代理團隊，執行 `script/agent-team.sh project /path/to/project --project-name <name>`。其餘步驟請看[技術概覽](docs/technical-overview.md#adopt-the-team-in-a-project)（英文）。

如需在代理主機上安裝 Android SDK（不安裝 Android Studio），請先確認 asdf 已安裝（若尚未安裝，執行 `script/install_asdf.sh`），再執行選用的安裝腳本：

```bash
bash ~/dotfiles/script/setup-android-sdk.sh
```

加上 `--help` 可查看所有選項，包括 `--check`（唯讀驗證）、`--no-emulator`（只需建置或 adb 的主機）以及 `--create-avd <name>`（建立模擬器映像）。

## 延伸閱讀

* [技術概覽](docs/technical-overview.md)：安裝選項、機群與負載、團隊檔案、工具、工程流程、共用技能和儲存庫結構。
* [iOS 與 iPadOS UI 標準](docs/standards/ios-ui-standards.md)與 [Android UI 標準](docs/standards/android-ui-standards.md)：共用的 SwiftUI 與 Jetpack Compose（手機與 TV）檢查標準、視覺審查關卡（`Design Parity: PASS/FAIL`）、Play Store 合規項目，以及獨立的基準線檢查腳本（`script/check-ios-ui-standards.sh`、`script/check-android-ui-standards.sh`）。
* [機群主機設定指南](docs/agents/fleet-host-setup.md)：自動化 CLI 設定（`mac/install_mac_server.sh`）、唯讀主機檢查（`script/check-fleet-host.sh`），以及 macOS 與 Linux 機群電腦的人工 GUI 設定清單。
* [代理團隊參考](docs/agents/team-reference.md)：每個角色、規則、目標和工具的完整說明。
* [Pipeline gates](docs/agents/pipeline-gates.md)：從改動到正式環境的每一道檢查，包含 Gate、Walk、Audit 流程圖。
* [協調者運作](docs/agents/coordinator-operations.md)和[代理團隊架構](docs/agents/agent-team-architecture.md)：協調者如何帶領團隊。
* [RELEASE-NOTES.md](RELEASE-NOTES.md)：每週的改動，用白話寫成。
* [CHANGELOG.md](CHANGELOG.md)：完整的技術改動清單。

以上連結的文件目前只有英文版。
