# 總機 Switchboard

在一個地方看到 Mac 上所有的 Claude Code session，直接跟它們對話。

> A native macOS app for people who run several Claude Code sessions at once:
> see every session (terminal, background, or started here), talk to them in a
> native chat view, approve permission requests with one click, and dispatch
> new work under any of your Claude accounts. Local only. UI in 繁體中文.

![總機主視窗：左邊是所有 session，右邊是對話與權限請求](docs/main-window.png)

<sub>截圖是示範模式的假資料。</sub>

## 它能做什麼

- **一眼看完所有 session**：不管是在終端機開的、背景跑的、還是在總機裡開的，都列在左邊。等你的排最上面。個人和公司帳號用不同的顏色和圖示（房子／大樓）分開，不會搞混。
- **直接對話**：在總機裡和 Claude 來回說話，看得到它讀了哪些檔、跑了哪些指令。工具呼叫收成一行，想看細節再點開。
- **批准權限、回答問題**：Claude 要改檔或跑指令時，輸入框上方會出現卡片，讓你允許或拒絕；它問你問題時，直接點選項回答。
- **派新工作**：選帳號、選資料夾、寫下要做的事。可以在總機裡對話，也可以丟到背景，關掉總機它還會繼續。
- **接手別處開的 session**：背景工作、終端機裡的 session、已經結束的對話，都能接到總機繼續。
- **其他機器也看得到**：如果你有架 working-dashboard 的 hub，其他機器上的 session 也會列出來（只能看，不能對話），內容和網頁看板一樣。
- **選單列提醒**：有人在等你時，選單列的圖示會顯示數字，也會跳出通知。

<p>
<img src="docs/menu.png" width="320" alt="選單列：需要你的 session 和各帳號的狀態">
<img src="docs/dispatch.png" width="440" alt="派新工作：選帳號、資料夾、要做什麼">
</p>

## 需要什麼

- macOS 15 以上
- [Claude Code](https://docs.claude.com/en/docs/claude-code)，而且已經登入（在終端機打 `claude` 能用）
- `wd`：本專案的指令列工具，總機用它讀取這台電腦上的 session
- Xcode Command Line Tools，用來編譯總機；不需要完整的 Xcode

## 安裝（約 5 分鐘）

1. 安裝 Command Line Tools（裝過就跳過）：

   ```sh
   xcode-select --install
   ```

2. 安裝 [uv](https://docs.astral.sh/uv/)（裝過就跳過），再用它安裝 `wd`：

   ```sh
   brew install uv        # 或照 uv 官網的安裝方式
   uv tool install git+https://github.com/lzrong0203/working-dashboard
   wd sessions            # 會列出這台電腦上正在跑的 session
   ```

3. 下載原始碼並編譯總機：

   ```sh
   git clone https://github.com/lzrong0203/working-dashboard
   cd working-dashboard
   macos/build.sh         # 編好後裝到 ~/Applications/Switchboard.app
   open ~/Applications/Switchboard.app
   ```

4. 總機的主視窗會打開，選單列和 Dock 也會出現它的圖示，之後可以用 ⌘Tab 切換過來。第一次打開時，macOS 會問能不能發通知，請按「允許」。
5. 點圖示 → 右上角齒輪 → 勾「登入時開啟總機」，以後開機就會自動出現。

只用一個 Claude 帳號的話，到這裡就裝完了，不用任何設定。

## 有好幾個 Claude 帳號（訂閱）？

每個帳號在 Claude Code 裡是一個設定資料夾，用 `CLAUDE_CONFIG_DIR` 指定。例如第二個帳號：

```sh
CLAUDE_CONFIG_DIR=~/.claude-work claude    # 第一次會請你登入
```

接著在 `~/.config/wd/config.toml` 列出你的帳號，並寫明每個帳號屬於哪一邊（realm）：

```toml
[[profiles]]
label = "personal"            # 你給這個帳號取的名字
config_dir = "~/.claude"
realm = "personal"            # 屬於哪一邊

[[profiles]]
label = "work"
config_dir = "~/.claude-work"
realm = "work"

[view.browser_labels]         # 選填：每一邊顯示的名字
personal = "個人"
work = "公司"
```

存檔後，總機幾秒內就會更新。同一邊的帳號顯示同一種顏色（personal 藍色、work 紫色），派新工作時，送出按鈕上會寫明用的是哪一邊的帳號。

## 每天怎麼用

### 看狀態

- **選單列**：點圖示會看到「需要你」的清單和每個帳號的概況，點任何一列就會打開總機主視窗。
- **主視窗**：左邊依「需要你／各帳號／最近結束」分組，右邊顯示選到的 session。

session 的狀態有四種：

| 符號 | 意思 |
|---|---|
| 橘色驚嘆號 | 在等你：要你批准權限，或回答它的問題 |
| 綠色 | 工作中 |
| 藍點 | 有新回覆，你還沒看 |
| 灰色 | 閒置，等你說下一句 |
| 方塊 | 已經結束，對話還在（列在「最近結束」） |

### 派新工作

1. 按 **＋**（或 ⌘N）。
2. 選帳號，再選資料夾。只能選這個帳號信任過的資料夾；新資料夾要先在終端機進到那裡，用這個帳號開一次 `claude`，按「信任」。
3. 寫下要做什麼，按 **⌘↩**。

預設會在總機裡開一段對話。如果要它在背景做、你關掉總機也不停，打開「更多選項」，勾「在背景執行」。

### 跟 Claude 對話

在對話下方的輸入框打字，按 **⌘↩** 送出。輸入框上方會寫明這則訊息要「傳給」哪個帳號、哪個資料夾。每段對話的草稿分開保存，切到別的 session 再回來，打到一半的字還在。

Claude 工作時，標題列會出現「停止這一輪」（⌘.），按下去會中斷它手上的事，對話會保留。你往上捲看舊內容時，畫面不會自己跳回底部，有新內容時會出現「↓ 新訊息」按鈕。

### 批准權限

Claude 想改檔、跑指令或上網時，輸入框上方會出現橘色卡片，寫明它要做什麼。如果是跑指令，會完整列出那一行指令。

- **允許一次**：只允許這一次。
- **這段對話都允許**：同一類動作在這段對話裡不再問。只有 Claude Code 提供建議規則時才會出現。
- **拒絕**：可以在旁邊寫一句理由，Claude 會看到，再改用別的做法或停下來問你。

為了避免誤按，卡片出現後要過一下下才能按；「允許」也沒有綁 ↩ 快捷鍵。

### Claude 問你問題

Claude 需要你決定時（例如二選一），卡片上會列出選項，點選後按「送出回答」。選項都不合適的話，可以在「其他」欄自己寫。

### 接手別處開的 session

| 這個 session… | 在總機可以 |
|---|---|
| 在背景執行（`claude --bg`） | **在總機接手**：先停下背景執行，在總機接著對話（同一段對話） |
| 開在終端機裡 | **切到終端機**：跳到那個 Terminal 分頁<br>**網頁接手**：在 claude.ai 上打字（要開 Remote Control）<br>**分出一份接著聊**：複製到目前為止的對話，在總機繼續，終端機那邊不受影響 |
| 已經結束（列在「最近結束」） | **在總機接著做** |

想把終端機裡的 session 完整搬進總機：在那邊打 `/exit`，它會移到左邊的「最近結束」，再按「在總機接著做」。

### 鍵盤快捷鍵

| 按鍵 | 動作 |
|---|---|
| ⌘N | 派新工作 |
| ⌘J | 跳到下一個需要你的 session |
| ⌘↩ | 送出訊息 |
| ⌘. | 停止這一輪 |
| ⌘R | 重新整理 |
| ⌘+ / ⌘- / ⌘0 | 放大字體／縮小字體／實際大小 |
| ⌘Tab | 切換到總機（關掉主視窗後，點 Dock 圖示就會再打開） |
| ⌘O | （選單裡）打開總機 |

## 在總機對話 vs 在背景執行

| | 在總機對話（預設） | 在背景執行 |
|---|---|---|
| 看得到它在做什麼 | 即時 | 看得到紀錄（每幾秒更新） |
| 直接對話、批准權限 | 可以 | 先「在總機接手」 |
| 關掉總機之後 | 停下來，對話保留，可以再接手 | 繼續執行 |

## 隱私與安全

- **只在這台電腦上運作**：總機不開任何連線埠，也不經過任何伺服器。唯一的對外連線是 Claude Code 本身連到 Anthropic。
- **帳號不會混用**：每個帳號用自己的設定資料夾啟動；派工和接手時，畫面上都會標出是哪一邊的帳號。
- **不替你在終端機打字**：「切到終端機」只會把分頁切到前面。
- **紀錄檔不寫指令內容**：`~/Library/Logs/Switchboard.log` 只記錄什麼時候、在哪個資料夾、用哪個帳號開了什麼，以及結果。
- **登入 Mac 就是驗證**：總機不另外要密碼或指紋。離開座位時請鎖定螢幕。

## 常見問題

**選單顯示「還連不上 wd」**
在終端機跑 `wd sessions`。如果顯示「找不到指令」，回到安裝的第 2 步。

**「這個帳號還沒信任這個資料夾」**
在終端機進到那個資料夾，用那個帳號開一次 `claude`（例如 `CLAUDE_CONFIG_DIR=~/.claude-work claude`），按「信任」，再回總機送出。

**某個 session 沒出現**
它用的帳號不在 `~/.config/wd/config.toml` 裡。總機只顯示能確定是哪個帳號開的 session，確定不了就不顯示，不會用猜的。

**收不到通知**
到「系統設定 › 通知 › 總機」打開通知。

**「切到終端機」沒反應**
到「系統設定 › 隱私權與安全性 › 自動化」，允許總機控制 Terminal。這個功能目前只支援 macOS 內建的 Terminal。

**看不到其他機器的 session**
其他機器的 session 是從 working-dashboard 的 hub 讀來的，要先架好 hub，並在設定檔設定 `view_port`。只用總機的話，只會看到這台電腦的 session。

**沒有「看板」按鈕**
看板是 working-dashboard 跨機器的網頁版，要另外架設 hub 才會出現。只用總機的話不需要。

## 解除安裝

1. 齒輪 → 取消「登入時開啟總機」，再按「結束總機」。
2. 刪除 `~/Applications/Switchboard.app`。
3. 清掉紀錄和設定（選做）：

   ```sh
   rm -f ~/Library/Logs/Switchboard.log
   defaults delete io.github.workdash.switchboard
   ```

## 給開發者

- **原始碼**：`macos/Switchboard/`，SwiftUI，沒有第三方套件。
  - `Chat.swift`：對話引擎。
  - `Transcript.swift`：解析對話紀錄。
  - `Runner.swift`：執行 `wd` 和 `claude`。
  - 介面在 `*View.swift` 和 `MainWindow.swift`。
- **示範模式**：

  ```sh
  ~/Applications/Switchboard.app/Contents/MacOS/Switchboard --demo --open main
  ```

  只用假資料、不執行任何東西，適合截圖或試用介面。
- **對話怎麼接**：用 Claude Code 的串流 JSON 模式，也就是 Agent SDK 用的那一套。

  ```
  claude -p --input-format stream-json --output-format stream-json --verbose \
         --permission-prompt-tool stdio [--resume <id> [--fork-session]]
  ```

  訊息以 JSON 一行一則送進 stdin。權限請求從 stdout 以 `control_request`（`can_use_tool`）傳出，總機用 `control_response` 回覆允許或拒絕。
- **session 清單**：來自 `wd sessions --watch`。這是一個常駐的子程序，狀態有變就輸出一行 JSON；總機結束時，它也跟著結束。
- **設計原則**：
  - 子程序一律用參數陣列執行，不經過 shell。
  - 啟動 `claude` 前，先清掉繼承來的 `CLAUDE*`、`ANTHROPIC*` 和 `WD_REALM` 環境變數。
  - 預設帳號啟動時不設定 `CLAUDE_CONFIG_DIR`。
