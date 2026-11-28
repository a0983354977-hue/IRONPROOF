# PROMETHEUS — 離線證據觀測台 / Offline Evidence Console

> **Zero LLM · Zero API · Offline First · Quality First**
> 只讀呈現 `prometheus.observation/1`，不重算判定、不改寫理由、不美化結果。
> Read-only presentation of `prometheus.observation/1`. The UI never recomputes a
> verdict, rewrites a reason, or decorates a failure.

- 版本 / Version: **v0.16**（Phase 5 第三批，方向六 / Direction 6）
- 平台 / Platforms: Windows 10/11 amd64（實測）、Linux / WSL Ubuntu（實測，無圖形介面驗證）
- 依賴 / Dependencies: Python 3（標準庫）、Nim 2.2.12（隨專案內附）、Z3（z3py）、SWI-Prolog（選用但雙引擎需要）

---

## 目錄 / Table of Contents

1. [這是什麼 / What this is](#1-這是什麼--what-this-is)
2. [不可妥協的原則 / Non-negotiable principles](#2-不可妥協的原則--non-negotiable-principles)
3. [系統架構 / Architecture](#3-系統架構--architecture)
4. [資料契約 / Data contracts](#4-資料契約--data-contracts)
5. [快速開始 / Quick start](#5-快速開始--quick-start)
6. [介面導覽：五個分區 / Console tour: five zones](#6-介面導覽五個分區--console-tour-five-zones)
7. [命令列快照匯出器 / CLI reference](#7-命令列快照匯出器--cli-reference)
8. [HTTP API](#8-http-api)
9. [一鍵快捷與桌面整合 / Shortcuts & desktop integration](#9-一鍵快捷與桌面整合--shortcuts--desktop-integration)
10. [測試與回歸 / Tests & regression](#10-測試與回歸--tests--regression)
11. [專案結構 / Repository layout](#11-專案結構--repository-layout)
12. [誠實限制與已知缺口 / Known limits & gaps](#12-誠實限制與已知缺口--known-limits--gaps)
13. [疑難排解 / Troubleshooting](#13-疑難排解--troubleshooting)
14. [清理與重置 / Cleanup & reset](#14-清理與重置--cleanup--reset)

---

## 1. 這是什麼 / What this is

**中文**
PROMETHEUS 是一套「零 LLM、零外部 API、離線可跑」的品質工程地基：把自然語言需求
轉成 IR 規格，交給 Z3 與 SWI-Prolog 兩個**真程序**推理，經過單一閘門，再進行多模組
合成或自主修復，所有證據寫進不可竄改的雜湊帳本，最後輸出凍結契約
`prometheus.observation/1`。

本目錄的 `ui/` 是這套核心的**唯讀觀測介面**：它只呼叫既有入口、讀既有 JSON 與日誌，
把「這次到底證明了什麼、哪裡被擋、還缺什麼」原樣攤開。它不是儀表板美化層，也不是
第二個判定器。

### 專案定位與適用範圍 / Positioning and intended use

PROMETHEUS 是一個**研究／工程原型**，重點不是讓自然語言理解看起來無所不知，而是把
受限需求投影成可追溯的規格，讓求解器、受控執行、測試與雜湊帳本留下可檢查的證據。
它適合用來研究「什麼條件下可以宣稱已驗證，以及缺少什麼證據時必須拒絕宣稱」；
目前不應被當成通用程式碼生成器、形式化證明器或可直接保護生產環境的安全沙箱。

| 工具類型 | PROMETHEUS 的差異 | 不代表什麼 |
|---|---|---|
| LLM／AI 程式碼助理 | 不呼叫模型或雲端 API；語言處理是受限、可列缺口的解析，合成／修復由明確規則和測試閉環限制 | 不具備通用語言理解或開放式程式碼生成能力 |
| Z3／SWI-Prolog 等求解器 | 把兩個實際引擎納入同一條路由、仲裁、閘門和證據鏈 | 不是新求解器；雙引擎一致也不等同數學正確性證明 |
| 單元測試器／CI | 除執行測試外，記錄需求、引擎結果、准入、執行與帳本證據，並把未執行／降級保留為缺口 | 不取代 CI、測試品質設計或人工審查 |
| 儀表板／監控 UI | UI 只讀凍結快照與日誌，不自行推算或美化 verdict | 不是即時監控、雲端服務或多使用者控制台 |
| 靜態分析／形式驗證工具 | 目標是串接受限 IR、真實工具執行和可稽核證據 | 不提供完整語言覆蓋、通用定理證明或已認證的安全隔離 |

目前沒有與其他工具同硬體、同任務、同資料集的獨立比較基準，因此不提供效能排名、
「零幻覺率」或通用正確率。下文數字僅是列明平台與範圍的本專案回歸／語料結果；
尤其語料由本專案整理，不能外推到任意自然語言需求。

**English**
PROMETHEUS is an offline quality-engineering foundation with zero LLM calls and zero
external APIs. It turns natural-language requirements into an IR spec, runs two **real**
reasoners (Z3 and SWI-Prolog), passes a single gate, then performs multi-module synthesis
or autonomous repair. Every piece of evidence lands in a hash-chained ledger, and the run
ends in the frozen `prometheus.observation/1` contract.

`ui/` in this repository is the **read-only observation surface** for that core. It calls
the existing entry points, reads existing JSON and logs, and shows exactly what was proven,
what was blocked, and what is still missing. It is not a presentation layer that flatters
results, and it is not a second judge.

---

## 2. 不可妥協的原則 / Non-negotiable principles

| 原則 / Principle | 實作方式 / How it is enforced |
|---|---|
| 只讀呈現 / Read-only | 前端只讀 `obs.overall` 與 `reasons`；沒有任何前端判定邏輯 / the UI reads `overall` and `reasons`; no judging code in the browser |
| 不重算 / No recomputation | 快照中的 `observation` 欄位是 `observationDocument` 的直接輸出，未加欄位、未改值 / the snapshot embeds the document verbatim |
| 不美化 / No cosmetic pass | `blocked` / `gap` / `unverified` 一律原樣顯示，不轉綠、不折疊 / shown as-is, never turned green or collapsed |
| 不假造 / No fabrication | 沒有快照就顯示 `no-snapshot`；沒實跑就是 `NOT_EXECUTED` / `UNVERIFIED` |
| 契約不符即拒信 / Fail closed | `ui.schema` 或 `observation.schema` 不符 → 顯示 `unverified` 並拒絕信任 `overall` |
| 矛盾另列 / Contradictions surfaced | `overall=verified` 但 `ledger.verify_ok=false` 或 gate 非 `allowed` → 另列紅色「契約矛盾」，**不改寫原值** |
| 離線 / Offline | 只綁 `127.0.0.1`，無 CDN、無字型、無遙測、無外部請求 / loopback only, no CDN, no telemetry |
| 解耦 / Decoupled | 介面層不含排程、閘門、帳本邏輯；那些永遠在 Nim 核心 |

「診斷」區塊（引擎回報、pipeline 自述、帳本鏡像、缺口登錄）都明確標示
**不參與判定**，只供追查。
Everything under `diagnostics`, `ledger_events` and `gap_registry` is explicitly
labelled as **not participating in the verdict**.

---

## 3. 系統架構 / Architecture

```
               自然語言需求 / natural-language requirement
                              │
                              ▼
        ┌─────────────────────────────────────────────┐
        │  nim/src/prometheus/pipeline.nim            │
        │  runPipeline（唯一端到端入口）               │
        │  NL → 語意 → IrSpec → 雙引擎 → 閘門          │
        │      → 合成／修復 → 帳本                     │
        └───────────────────┬─────────────────────────┘
                            │  prometheus.observation/1（凍結 / frozen）
                            ▼
        ┌─────────────────────────────────────────────┐
        │  nim/src/tools/prometheus_console.nim       │
        │  唯一橋樑：把 observation 原封不動寫入快照    │
        │  prometheus.ui.snapshot/1                   │
        └───────────────────┬─────────────────────────┘
                            │  nim/outs/ui/latest.json
                            ▼
        ┌─────────────────────────────────────────────┐
        │  ui/serve_ui.py（Python 標準庫 HTTP）         │
        │  GET /api/latest · POST /api/run-*          │
        │  綁定 127.0.0.1，無外部請求                   │
        └───────────────────┬─────────────────────────┘
                            │
                            ▼
        ┌─────────────────────────────────────────────┐
        │  ui/index.html（單檔、唯讀呈現）              │
        │  verdictOf() 是唯一判定顯示函式               │
        └─────────────────────────────────────────────┘
```

**單向資料流 / One-way data flow.** 介面不能寫回 observation，也不能觸發核心內的
隱藏邏輯；它只能叫用已核可的命令列入口（快照匯出、P5 兩套、全量回歸）。
The UI cannot write back into the observation and cannot trigger hidden core logic;
it may only launch the sanctioned CLI entry points.

### 為什麼每次執行用獨立 jail / Why every run gets a fresh jail

`executor` 對每個 workdir 取排他鎖 `.prometheus/.lock`。若共用同一個 workdir，
上一次殘留的鎖會讓下一次執行被誤判為 `spawn_failed`。因此
`prometheus_console` 每次產生 `nim/outs/ui/runs/run-<unix>-<pid>` 作為 `fsRoot`，
帳本則維持累積共用。
A leftover lock in a shared workdir used to make the next run look like
`spawn_failed` forever. Each run now owns a fresh jail root; the ledger stays cumulative.

---

## 4. 資料契約 / Data contracts

### 4.1 `prometheus.observation/1`（凍結 / frozen）

由 `nim/src/prometheus/observe.nim` 產生，是判定的唯一權威。重點欄位：

| 欄位 / Field | 意義 / Meaning |
|---|---|
| `schema` | 固定 `prometheus.observation/1`；不符即拒信 / mismatch ⇒ distrust |
| `overall` | `verified` · `gap` · `blocked` · `unverified`（介面唯一顯示來源） |
| `reasons` | 逐條理由，原樣照登 / verbatim reasons |
| `ledger` | `verify_ok`、`head`；鏈斷即為 false |
| `gate` | `decision`、`block_reasons` |
| `ir` | `spec_id`、`has_hard_conflicts`、`gaps`、`conflicts` |
| `reasoning` | 引擎回報、仲裁、是否降級 / engine reports, arbitration, degraded |
| `machineTasks` | 任務狀態、milestone、invalidated、preds |
| `trajectory` | TRAJ / STEPS / EVID 三層平台無關雜湊 |

### 4.2 `prometheus.ui.snapshot/1`（快照 / snapshot）

`prometheus_console` 輸出到 `nim/outs/ui/latest.json`：

```
{
  "schema": "prometheus.ui.snapshot/1",
  "observation_schema": "prometheus.observation/1",
  "generated_at": "...", "generated_unix": 0,
  "host": { "os", "cpu", "nim", "project_root", "nim_exe" },
  "request": { "mode", "policy", "required_engines", "text", "ledger_path" },
  "observation": { ... 原封不動 / verbatim ... },
  "diagnostics": {
    "pipeline_outcome", "reasons", "gaps", "engines", "arbitration",
    "degraded", "ledger_entries",
    "note": "diagnostics ... never change its overall verdict"
  },
  "ledger_events": [ ... 帳本鏡像 / ledger mirror ... ],
  "gap_registry": [ ... GAP-127～131 逐字鏡像，含 source ... ]
}
```

- `observation` 是唯一判定來源；`diagnostics`／`ledger_events`／`gap_registry`
  只供追查，且檔內自帶 `note` 說明。
- 快照以「寫 `.tmp` 再 `moveFile`」方式原子替換，避免讀到半份 JSON。
- `generated_at` 讓介面能顯示資料新舊；不會假裝即時。

---

## 5. 快速開始 / Quick start

### 5.1 需求 / Requirements

| 項目 / Item | Windows | Linux / WSL |
|---|---|---|
| Python 3 | `python` 或 `py -3`（實測 3.12.9） | `python3` |
| Nim | 內附 `nim-toolchain/nim-2.2.12/bin/nim.exe` | 內附 `nim-toolchain/nim-2.2.12-linux/bin/nim` |
| Bash（P5／回歸用） | Git for Windows（Git Bash） | 系統 `bash` |
| Z3 | `python -m pip install z3-solver`（實測 z3py 5.1.0） | 同左（實測 5.4.1） |
| SWI-Prolog | `C:\Program Files\swipl\bin\swipl.exe`（不在 PATH 也可，內建探測路徑） | 需自行安裝才有雙引擎；否則相關案例為 BLOCKED |

介面本身只需要 Python 3；沒有快照也能啟動並誠實顯示 `no-snapshot`。

### 5.2 Windows 一鍵啟動 / One-click on Windows

```bat
start_prometheus_ui.bat
```

雙擊後會：檢查 `ui/index.html` → 找 `python`／`py -3` → 啟動
`ui/serve_ui.py --open` → 瀏覽器開 `http://127.0.0.1:8765/`。

### 5.3 Linux / WSL 一鍵啟動 / One-click on Linux or WSL

```bash
./start_prometheus_ui.sh
# 或 / or
bash start_prometheus_ui.sh
```

### 5.4 手動啟動 / Manual

```bash
python ui/serve_ui.py --open              # Windows
python3 ui/serve_ui.py --open             # Linux / WSL
python  ui/serve_ui.py --port 8766 --open # 連接埠被占用時 / when the port is busy
python  ui/serve_ui.py --rebuild --open   # 先刪除再重建快照匯出器 / force rebuild
```

啟動後終端機會印出：

```
[PROMETHEUS] read-only console: http://127.0.0.1:8765/
[PROMETHEUS] project: <專案根目錄>
[PROMETHEUS] snapshot: <latest.json> (present | not yet generated)
[PROMETHEUS] zero LLM / zero external API / offline; bind 127.0.0.1
```

### 5.5 第一個觀測 / Your first observation

1. 在「執行與控制」貼上需求文字（或按 **Load Sample**）。
2. Mode 選 `reason`，Engine policy 選 `DEFAULT / BOTH`。
3. 按 **Run Pipeline**，等 `[exit 0]`。
4. 上方判定橫幅會顯示 `overall` 與 `reasons`；下方五區同步更新。

> 需要 `z3` 與 `swipl` 都真的可用，才可能得到 `overall=verified`。
> 只有單一引擎時，pipeline 會宣告降級，結果只能是 `gap`。
> `verified` requires both engines to run for real. A single-engine run is
> declared degraded and can only produce `gap`.

---

## 6. 介面導覽：五個分區 / Console tour: five zones

### ① 執行與控制 / Action & control

| 控制 / Control | 行為 / Behaviour |
|---|---|
| **Reload Observation** | 重新 `GET /api/latest`，只讀既有快照 |
| **Auto Refresh (5s)** | 每 5 秒輪詢；不是 WebSocket（GAP-133） |
| 文字框 | 需求文字，上限 8000 字元 |
| **Mode** | `reason`（語言→IR→雙引擎→閘門）／`synth`（真編譯＋差分測試）／`repair`（真 locate／patch／rollback） |
| **Engine policy** | `DEFAULT / BOTH`（require-both, 2）／`Z3_ONLY`／`PROLOG_ONLY`（真實單引擎，降級為 gap） |
| **Load Sample / Clear** | 填入範例需求／清空 |
| **Run Pipeline** | 呼叫快照匯出器；必要時先編譯 |
| **Run P5 Suites** | 跑 `test_p5_lang_context`＋`test_p5_pipeline` |
| **Run Regression** | 跑全部測試，結果落 `nim/outs/logs/` |

工作採**單一序列**：同一時間只允許一個 job，第二次請求會得到 `409 busy`。
原始輸出完整保存在 `nim/outs/ui/jobs/<id>.log`，介面只顯示尾端 40,000 字元。
Jobs run one at a time; raw output is kept verbatim on disk.

### ② 判定橫幅 / Verdict banner

- `overall` 徽章：`verified`／`gap`／`blocked`／`unverified`（取自 observation）。
- `reasons` 逐條列出，不修飾、不排序、不隱藏。
- `ledger.verify_ok`／`head`、`gate.decision`／`block_reasons`、快照時間。
- 若出現契約矛盾（`verified` 卻鏈斷或閘門未開），另外顯示紅色區塊，
  **原值仍然照登**，不靜默改寫。

### ③ 任務與排程 / Tasks & schedule

`machineTasks` 全表：`id`、`state`、`milestone`、`invalidated`、`preds`。
篩選：ALL／VERIFIED／BLOCKED／GAP／UNVERIFIED 其他。未執行的任務不會被假裝完成。

### ④ IR、雙引擎、帳本 / IR, dual engines, ledger

- **IR**：`spec_id`、`has_hard_conflicts`、`gaps`、`conflicts`。
- **引擎卡**：Z3／Prolog 各自的 `status`（ran／unknown／error／refused／unavailable）、
  `verdict`、`evidence_seq`、`gaps`，以及 routing 仲裁結論。
- **帳本**：`seq`、`subject`、`kind`、`status`、`verdict`、`tool`、`exit`、`gaps`；
  可切換「只看帶 gaps 的事件」。這是真帳本檔的鏡像，不是前端統計。

### ⑤ 軌跡雜湊與缺口看板 / Trajectory digests & gap board

- **TRAJ／STEPS／EVID** 三層雜湊，可單獨複製或 **Copy All**。
  跨宿主因引擎可得性不同而語意不同，**不宣稱逐位元相同**（GAP-131）。
- **GAP-127～131 常駐看板**：代名詞詞表、作用域界線、Prolog 整數區間、
  線性四段 pipeline、跨平台未封板。每張卡都附 `source`。
- **日誌與工程紀錄**：唯讀列出 `nim/outs/logs/**`（`.log`／`.out`／`.txt`／`.jsonl`），
  可開 `PROMETHEUS_BLUEPRINT.md`。日誌讀取有白名單，越界回 `403`；
  不提供任意檔案或任意命令。

---

## 7. 命令列快照匯出器 / CLI reference

`nim/src/tools/prometheus_console.nim` 是核心與介面之間**唯一的橋樑**。

### 7.1 編譯 / Build（cwd = `nim/`）

```bash
../nim-toolchain/nim-2.2.12/bin/nim.exe c --hints:off --warnings:off \
  --nimcache:outs/ui/nimcache -o:outs/ui/bin/prometheus_console.exe \
  src/tools/prometheus_console.nim
```

Linux 請把 `nim.exe` 換成 `../nim-toolchain/nim-2.2.12-linux/bin/nim`，
輸出檔不加 `.exe`。

### 7.2 執行 / Run

```bash
./outs/ui/bin/prometheus_console.exe --mode reason --policy default
```

| 參數 / Flag | 預設 / Default | 說明 / Meaning |
|---|---|---|
| `--text` | latency 範例句 | 需求文字 |
| `--mode` | `reason` | `reason` · `synth` · `repair` |
| `--policy` | `default` | `default`／`both`（雙引擎）· `z3-only` · `prolog-only` |
| `--out` | `outs/ui/latest.json` | 快照輸出路徑 |
| `--root` | 目前目錄 | 專案 `nim/` 根；決定 fixtures、工具鏈、jail 位置 |

### 7.3 引擎策略的誠實語意 / What the policies really mean

| Policy | 實際行為 / Actual behaviour | 可能結果 / Possible verdict |
|---|---|---|
| `default` / `both` | `cpRequireBoth`、`requiredEngines=2`；缺一個就擋 | `verified`／`gap`／`blocked` |
| `z3-only` | Prolog 指向**不存在**的路徑，製造真實單引擎；宣告 `cpAllowDegraded` | 只能 `gap`（不是假造 Z3 專屬模式） |
| `prolog-only` | Z3 的 python 指向不存在路徑，同上 | 只能 `gap` |

單引擎不是隱藏，而是**明示降級**：`degraded=true`，且永遠不可能 `verified`。
There is no fake "single-engine" mode: the missing engine is pointed at a nonexistent
path, degradation is declared, and the observation can only be `gap`.

---

## 8. HTTP API

伺服器只綁 `127.0.0.1`，所有回應 `Cache-Control: no-store`。

| Method | Path | 說明 / Description |
|---|---|---|
| GET | `/`、`/index.html` | 單檔介面 / the single-page console |
| GET | `/favicon.ico` | `204`，不載外部圖示 |
| GET | `/api/latest` | `{ok, snapshot, path}`；無快照 → `{ok:false, reason:"no-snapshot"}` |
| GET | `/api/state` | 工具鏈／快照／最近 jobs／最近回歸摘要 |
| GET | `/api/logs` | 日誌清單（最多 300 筆）＋最近 `SUMMARY` |
| GET | `/api/log?name=<rel>` | 日誌尾端（上限 200,000 字元）；越界 `403`、不存在 `404` |
| GET | `/api/job?id=<id>` | 單一 job 狀態、`tail`、`elapsed` |
| GET | `/api/blueprint` | `PROMETHEUS_BLUEPRINT.md` 尾端內容 |
| POST | `/api/run-pipeline` | body `{text, mode, policy}`；回 `{ok, job}` |
| POST | `/api/run-p5` | 跑 P5 兩套；回 `{ok, job}` |
| POST | `/api/run-regress` | 跑全量回歸；回 `{ok, job}` |

錯誤碼 / Errors：`400 bad-mode`／`bad-policy`／`empty-text`、`409 busy`、
`403 outside-logs`、`404 not-found`、`503 no-bash`。

`/api/latest` 回傳的 `snapshot` 就是 `prometheus.ui.snapshot/1`；伺服器不補值、
不推算、不排序判定。
The server never fills in, derives, or reorders a verdict.

---

## 9. 一鍵快捷與桌面整合 / Shortcuts & desktop integration

| 檔案 / File | 平台 / Platform | 用途 / Purpose |
|---|---|---|
| `start_prometheus_ui.bat` | Windows | 檢查 Python 與 `ui/index.html`，啟動介面（預設 8765） |
| `start_prometheus_ui.sh` | Linux / WSL | 同上，找 `python3` 或 `python` |
| `run_regress.bat` | Windows | 透過 Git Bash 跑 `run_regress.sh` |
| `run_regress.sh` | 兩者 | 自動偵測工具鏈，跑全量回歸，tee 出 `SUMMARY` |
| `nim/outs/p5_suites.sh` | 兩者 | 只跑 P5 兩套（`lang_context`、`pipeline`） |
| `scripts/make_shortcuts.ps1` | Windows | 建立桌面與開始功能表 `.lnk`（不需管理員） |
| `scripts/install_desktop_shortcut.sh` | Linux / WSL | 安裝 `~/.local/share/applications/prometheus-ui.desktop`，含桌面圖示 |

### 9.1 Windows 桌面／開始功能表

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\make_shortcuts.ps1
```

會建立 `PROMETHEUS Console.lnk`。**工作列釘選無法腳本化**：請右鍵該捷徑 →
「釘選到工作列」。
Taskbar pinning is a user action by design; the script only creates the shortcuts.

### 9.2 Linux / WSL 桌面項目

```bash
bash scripts/install_desktop_shortcut.sh
```

同時寫入應用程式選單與 `~/Desktop`（若存在），並嘗試設定 GNOME 的
`metadata::trusted`。WSL 內的 `.desktop` 只影響 Linux 端；Windows 端請用 `.ps1`。

### 9.3 啟動與輔助腳本逐檔說明 / Entry-point reference

| 檔案 | 做什麼 | 是否啟動服務／測試 |
|---|---|---|
| `start_prometheus_ui.bat` | Windows 啟動器：確認專案檔與 Python，建立日誌目錄後呼叫 Python UI；服務僅綁 `127.0.0.1:8765` | 啟動 UI；不會自動執行 pipeline |
| `start_prometheus_ui.sh` | Linux／WSL 啟動器：尋找 Python 3，然後以 `exec` 啟動同一 UI 伺服器 | 啟動 UI；不會自動執行 pipeline |
| `ui/serve_ui.py` | Python 標準庫 HTTP 伺服器，提供靜態頁面、快照／日誌 API 和受控 job 入口；`--open` 開瀏覽器，`--port` 改連接埠，`--rebuild` 強制重編快照匯出器 | 常駐 UI 服務；job 一次只跑一個 |
| `nim/src/tools/prometheus_console.nim` | 唯一快照匯出器；執行單一 pipeline 入口，把原始 `observation/1` 寫入快照，diagnostics 另列 | 單次 CLI 執行；支援 `reason`／`synth`／`repair` |
| `run_regress.bat` | Windows 外層包裝器；檢查 Git Bash，轉呼叫 `run_regress.sh`，保留退出碼 | 啟動全量回歸；需要 Git for Windows／Bash |
| `run_regress.sh` | 偵測內附的 Windows／Linux Nim，呼叫 `nim/outs/regress.sh` 並 tee 總輸出 | 啟動 25 套全量回歸 |
| `nim/outs/regress.sh` | 逐一編譯並執行 `nim/tests/test_*.nim`，每套使用獨立 nimcache，輸出 PASS／FAIL／SUMMARY | 測試 runner；由上層腳本傳入工具鏈與日誌路徑 |
| `nim/outs/p5_suites.sh` | 只編譯並執行 `test_p5_lang_context`、`test_p5_pipeline` | P5 快速回歸；不是全量測試 |
| `scripts/make_shortcuts.ps1` | 建立 Windows 桌面與開始功能表捷徑，指向 `.bat`；不改設定、不啟動服務 | 僅建立捷徑 |
| `scripts/install_desktop_shortcut.sh` | 建立 Linux `.desktop` 應用程式項目，桌面存在時另複製捷徑 | 僅安裝捷徑 |

啟動 UI 與執行推理是兩個步驟：先啟動 `.bat`／`.sh`，再由 UI 按 **Run Pipeline**；
若只需 CLI，可直接編譯／執行 `prometheus_console.nim`。桌面捷徑安裝器不會替使用者
安裝 Python、Z3、SWI-Prolog 或 Nim。

---

## 10. 測試與回歸 / Tests & regression

### 10.1 全量回歸 / Full regression

```bash
bash run_regress.sh [tag]        # 兩平台皆可 / works on both
```

行為 / Behaviour：

- 自動挑選 `nim-toolchain/nim-2.2.12/bin/nim.exe`（Windows）或
  `nim-toolchain/nim-2.2.12-linux/bin/nim`（Linux）。
- 逐一套件編譯＋執行，每個套件獨立 `nimcache`。
- 原始輸出 tee 到 `nim/outs/logs/<tag>-<host>-regress.out`，
  逐套件日誌在 `nim/outs/logs/<tag>-<host>-regress/`。
- 最後一行是權威摘要 / the last line is authoritative：
  `SUMMARY tag=<tag>-<host> pass=<n> fail=<m> failed:<names>`

介面只讀這行 `SUMMARY` 與日誌原文，**不解析個別 assertion、不併入判定**（GAP-134）。

### 10.2 P5 聚焦套件 / P5 focused suites

```bash
cd nim
bash outs/p5_suites.sh ui-p5 ../nim-toolchain/nim-2.2.12/bin/nim.exe .exe outs/logs/ui-p5
```

實測 / Measured：**PASS 2/2**。

### 10.3 測試清單（25 套）/ Test inventory (25 suites)

| 群組 / Group | 套件 / Suites |
|---|---|
| M3 核心 | `test_prometheus`, `test_m3_engine`, `test_m3_replay`, `test_m3_5_recovery` |
| M4 規劃／Prolog／路由 | `test_m4_planner`, `test_m4_prolog`, `test_m4_routing` |
| M5 語言 | `test_m5_lang` |
| M6 執行／合成 | `test_m6_exec`, `test_m6_synth` |
| M7 修復／驗證 | `test_m7_repair`, `test_m7_verify` |
| M8 交付 | `test_m8_delivery` |
| M9 混沌 | `test_m9_chaos` |
| M10–M14 | `test_m10_namespace`, `test_m11_orchestrator`, `test_m12_gate`, `test_m13_admission`, `test_m14_trajectory` |
| P4 真實閉環 | `test_p4a_synth_loop`, `test_p4d_e2e` |
| P5 | `test_p5_lang_context`, `test_p5_pipeline`, `test_p5_repair_search`, `test_p5_synth_plan` |

**已留存基線 / Recorded baseline（2026-11-28）**：Windows amd64 **25/25 PASS**；
Linux（WSL Ubuntu）**23/25 PASS、2 FAIL**。Linux 的兩項失敗必須如實視為測試失敗，
不是通過：

| Linux 失敗套件 | 留存日誌所見 | 影響／狀態 |
|---|---|---|
| `test_p4a_synth_loop` | POSIX 環境未觸發預期記憶體超額；結果回報 `sloVerified`，且 `peakMemBytes=0`，導致隔離與拒收斷言失敗 | Linux 記憶體配額／超額隔離尚未證實；此案例甚至顯示候選被接受，屬需優先修正的正確性缺口 |
| `test_p4d_e2e` | Prolog executable 探測失敗，執行回報 `esSpawnFailed`，閘門阻擋；測試之後因嘗試對 blocked gate 發票而未處理 `AdmissionDenied` | 此平台缺 SWI-Prolog 時無法完成雙引擎端到端；測試目前以 FAIL 結束 |

因此目前只可說 Windows 基線全綠、Linux 基線有兩個已知失敗；macOS 未測。這些是
留存回歸日誌所記錄的歷史結果，並非本次重新執行，也不保證其他主機／工具版本結果相同。

### 10.4 數據解讀與比較限制 / How to read the numbers

- 25 套是本專案 Nim 測試套件數，不是 25 個獨立客戶專案或 25 種程式語言。
- 內部語言測試的 14 例語料曾記錄 recall **1.00**、FPR **0.00**；這只描述該小型、
  專案整理的語料，沒有獨立標註者或外部盲測，不能作為通用準確率。
- P5 聚焦測試紀錄為 **2/2 PASS**；它不取代全量 25 套回歸。
- 尚未提供執行時間、吞吐量、記憶體效率的可重現 benchmark；也沒有和 LLM、CI、
  靜態分析器或求解器做同條件比較。README 不把通過率包裝成相對效能或「零幻覺」證明。
- UI 的「verified」只代表符合目前程式定義的證據契約，不保證規格完整、解析正確、
  工具鏈無缺陷或產物適用於生產環境。

### 10.5 介面實測紀錄 / Console verification (measured)

- `reason` + `default`：`overall=verified`，Z3／Prolog 皆 `ran`／`sat`、`agree_sat`；
  連續兩次皆 `verified`（獨立 jail 修復後）。
- `z3-only`：`overall=gap`（宣告降級，未假造）。
- `repair`：真的修好 `r-zero-divisor-guard`；`synth`：真編譯＋差分測試通過；
  兩者因單引擎降級仍為 `gap`。
- 頁面載入零 console error；`/api/latest`、`/api/state`、`/api/logs` 皆 `200`；
  `/api/log?name=../../src/...` → `403`。
- 顯示內容：verified 徽章、3 個任務、2 張引擎卡、3 個雜湊、5 張缺口卡。
- **未測 / Not verified**：macOS；Linux 圖形介面；全量回歸的逐套件明細。

---

## 11. 專案結構 / Repository layout

```
.
├─ README.md                     本文件 / this file
├─ PROMETHEUS_BLUEPRINT.md       地基藍圖與逐版狀態（v0.16）/ blueprint & status
├─ start_prometheus_ui.bat/.sh   一鍵啟動 / one-click launch
├─ run_regress.bat/.sh           一鍵全量回歸 / one-click regression
│
├─ ui/
│  ├─ index.html                 單檔唯讀介面（五區）/ single-file read-only console
│  └─ serve_ui.py                標準庫 HTTP 伺服器，只綁 127.0.0.1
│
├─ scripts/
│  ├─ make_shortcuts.ps1         Windows 桌面／開始功能表捷徑
│  └─ install_desktop_shortcut.sh Linux .desktop 安裝
│
├─ nim/
│  ├─ src/prometheus/            核心（36 個模組）
│  │  ├─ pipeline.nim            唯一端到端入口 runPipeline
│  │  ├─ observe.nim             凍結 observation/1
│  │  ├─ coordination.nim        Z3／Prolog 協同與仲裁
│  │  ├─ engine_z3.nim + engine_z3_driver.py
│  │  ├─ engine_prolog.nim
│  │  ├─ executor.nim            受控執行邊界（jail／timeout／digest）
│  │  ├─ ledger.nim              雜湊鏈帳本
│  │  ├─ gate.nim / admission.nim / scheduler.nim / orchestrator.nim
│  │  ├─ synth*.nim / repair*.nim / trajectory.nim / fsm.nim ...
│  ├─ src/tools/prometheus_console.nim   快照匯出器（唯一橋樑）
│  ├─ tests/test_*.nim           25 套測試
│  ├─ fixtures/                  repair repo、外部語料
│  └─ outs/
│     ├─ regress.sh              全量測試腳本
│     ├─ p5_suites.sh            P5 兩套腳本
│     ├─ logs/                   測試與回歸日誌
│     └─ ui/
│        ├─ latest.json          最新快照 / latest snapshot
│        ├─ ui.ledger.jsonl      累積帳本 / cumulative ledger
│        ├─ bin/                 快照匯出器執行檔
│        └─ jobs/、runs/         每次工作的原文日誌與 jail（可安全刪除）
│
├─ nim-toolchain/
│  ├─ nim-2.2.12/                Windows Nim 2.2.12
│  └─ nim-2.2.12-linux/          Linux Nim 2.2.12
│                                  （內附工具鏈可離線編譯；不是本專案原始碼）
│
└─ oracle/
   ├─ prometheus_oracle.py       P1–P4 的可執行 Python 契約參考實作
   └─ test_oracle.py             其測試
```

`nim/outs/ui/` 是**可重建的執行狀態**：刪掉它只會失去歷史快照與累積帳本，
不會失去任何原始碼或測試資料。
內附雙平台 Nim 發行檔約 221 MiB，能減少另行安裝編譯器的步驟，但會增加初次 clone
與 GitHub 下載量；想要較小的原始碼鏡像時，可改由使用者安裝 Nim 2.2.12（需同步修改
工具鏈路徑解析與快速開始說明）。
編譯快取、可執行測試檔、UI 執行狀態與回歸日誌已列入 `.gitignore`，不應當作原始碼
或穩定測試報告提交；本 README 的基線只記錄留存摘要中的數字與已知失敗原因。

`nim-toolchain/` 內含 Nim 上游發行檔（包含其 `copying.txt`）；散布該工具鏈時須一併
遵守上游授權。本專案目前尚未宣告自己的根目錄授權，請勿把 Nim 的上游授權誤認為
涵蓋本專案所有程式碼。

---

## 12. 誠實限制與已知缺口 / Known limits & gaps

### 12.1 常駐缺口（GAP-127～131，介面看板同步）

| ID | 限制 / Limitation |
|---|---|
| GAP-127 | 代名詞詞表有限（it/its/they/their/其上限/其下限/其值），非通用回指解析；外部語料分數只描述該語料 |
| GAP-128 | 作用域界線（exception／fallback／conditional）只投影為軟約束並顯示，不與預設分支比較，需上層規則或人工決定 |
| GAP-129 | Prolog 協同只涵蓋整數區間合取；非整數／混合算式／非 Int 排序／超出 ±1,000,000 一律具名拒絕；雙引擎一致 SAT **不是正確性證明** |
| GAP-130 | pipeline 是線性四段（語言／推理／目標／帳本），尚無 HTN 扇出、平行目標或跨階段重試 |
| GAP-131 | 跨平台未封板：Linux p4a 配額與 p4d（需 Prolog）為 BLOCKED／UNVERIFIED；macOS 未測；不宣稱跨宿主軌跡逐位元相同 |

### 12.2 本批介面缺口（GAP-132～134）

| ID | 限制 / Limitation |
|---|---|
| GAP-132 | `observation/1` 尚無版本協商；介面只做嚴格字串比對，無 major/minor 相容規則與 migration |
| GAP-133 | 單機單一快照模型：一次一份，無多專案、無歷史趨勢、無 WebSocket；Auto Refresh 是輪詢，可能看到與帳本不同瞬間的組合 |
| GAP-134 | 介面啟動的是既有腳本，結果只以 `SUMMARY` 行與日誌原文呈現；不解析個別 assertion、不併入 observation；macOS 與 Linux 圖形介面未實跑 |

### 12.3 其他限制 / Other limits

- **不是安全邊界**：伺服器只綁 loopback，但沒有身分驗證；任何能連上
  `127.0.0.1:8765` 的本機程序都能觸發工作。請勿改成對外介面。
- **不做串流**：job 日誌以輪詢尾端呈現。
- **日誌白名單**：只允許 `nim/outs/logs/` 下的檔案。
- **工作列釘選**：Windows 需使用者手動右鍵，無法腳本化。

---

## 13. 疑難排解 / Troubleshooting

| 症狀 / Symptom | 原因 / Cause | 處理 / Fix |
|---|---|---|
| `[error] cannot bind http://127.0.0.1:8765/` | 連接埠被占用 | `python ui/serve_ui.py --port 8766 --open` |
| 介面顯示 `no-snapshot` | 尚未執行 pipeline | 按 **Run Pipeline**，或跑 CLI 匯出器 |
| `503 no-bash` | 找不到 Git Bash／bash | Windows 安裝 Git for Windows；Linux 裝 `bash` |
| 一直是 `gap`、某引擎 `unavailable` | 缺 Z3 或 SWI-Prolog | `pip install z3-solver`；安裝 SWI-Prolog 後重跑 |
| 引擎 `spawn_failed` | 舊的 workdir 鎖或工具路徑錯 | 刪 `nim/outs/ui/runs`；確認 `z3`／`swipl` 可用 |
| 快照 `overall=verified` 但出現紅色矛盾 | 帳本鏈斷或閘門未開 | 這是**真實矛盾**，照實回報，不要改前端 |
| 快照過舊 | 沒有重跑 | 看 `generated_at` 並重跑；Auto Refresh 不會替你重算 |
| `[warn] Nim toolchain not found` | 工具鏈路徑不符 | 確認 `nim-toolchain/` 存在；仍可唯讀看舊快照 |
| Windows 快捷鍵沒出現 | 尚未執行安裝器 | 跑 `scripts/make_shortcuts.ps1` |
| Linux 桌面圖示點了沒反應 | GNOME 未信任 | `gio set <file> metadata::trusted true`，或右鍵「允許啟動」 |

---

## 14. 清理與重置 / Cleanup & reset

### 14.1 只重置觀測狀態 / Reset observation state only

```bash
rm -rf nim/outs/ui/runs nim/outs/ui/jobs nim/outs/ui/nimcache
rm -f  nim/outs/ui/latest.json nim/outs/ui/ui.ledger.jsonl nim/outs/ui/ui.ledger.jsonl.anchor
```

保留原始碼、測試與日誌；下次啟動會顯示 `no-snapshot`，直到你重跑。

### 14.2 清掉所有建置產物 / Remove all build artefacts

```bash
rm -rf nim/nimcache nim/out nim/outs/nimcache nim/outs/nimcache-win nim/outs/nimcache-linux
rm -rf nim/outs/bin-win nim/outs/bin-linux
rm -f  nim/tests/*.exe
rm -rf oracle/__pycache__ ui/__pycache__
```

以上全部可由測試腳本與 `prometheus_console` 重新產生。

### 14.3 重置帳本 / Reset the ledger

帳本是累積的，且帶 `.anchor`。要從零開始：

```bash
rm -f nim/outs/ui/ui.ledger.jsonl nim/outs/ui/ui.ledger.jsonl.anchor
```

下一次 pipeline 會建立新鏈；介面上的 `ledger.verify_ok` 只描述當前檔案。

### 14.4 完整還原 / Full reset

刪除 `nim/outs/ui/` 整個目錄即可（快照、帳本、jail、job 日誌）。
`nim/outs/logs/` 是工程紀錄，可保留；`nim/fixtures/` 與 `nim/tests/` 是資產，勿刪。

---

## 授權與定位 / License & positioning

本專案為離線品質工程地基的參考實作；沒有 LLM、沒有雲端、沒有遙測。
介面的價值在於**把不確定性留在畫面上**：`blocked` 就是 `blocked`，
`gap` 就是 `gap`，沒跑就是 `UNVERIFIED`。

> If a number cannot be traced to a real execution, it does not belong on the screen.
