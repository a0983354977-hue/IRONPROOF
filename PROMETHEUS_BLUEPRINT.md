# PROMETHEUS 地基藍圖

> 版本：v0.16 · 日期：2026-11-28（**Phase 5 第三批：唯讀證據觀測介面（方向六）**——
> 新增 `ui/`（單檔唯讀主控台＋Python 標準庫 HTTP）與
> `nim/src/tools/prometheus_console.nim`（唯一快照匯出器，`observation` 欄位
> 原封不動）、Windows／WSL 一鍵啟動與桌面捷徑；reason／synth／repair 三 mode
> 實跑。介面只讀 `prometheus.observation/1`、不重算 overall，schema 不符即
> 拒信；新增 GAP-132～134。方向五與 GAP-130 未開工。
> v0.15 標頭：版本：v0.15 · 日期：2026-11-28（**Phase 5 第二批：語意入口、雙引擎協同、單一端到端**——
> P5-C（一）`lang_context.nim`：跨句指涉（宣告式代名詞→唯一先行詞，否則 A1）＋
> 複合條件（conditional／exception／fallback／priority 四種子句具名入帳）＋
> 投影為真 IrSpec（無條件界線→硬約束、作用域界線→軟約束、矛盾→硬衝突）＋
> 外部語料檔（每例標註來源文獻家族，14 例，recall 1.00／FPR 0.00）。
> P5-C（二）`coordination.nim`：Z3 與 Prolog 對同一 slice 真跑、真入帳、
> `routing.arbitrate` 仲裁，缺引擎／timeout／unknown 一律阻擋；
> `cpRequireBoth`（預設）需兩個結論，`cpAllowDegraded` 只允許單引擎前進但
> observation 降級為 `gap`、永不 `verified`。
> P5-C（三）`pipeline.nim`：NL→語意→IrSpec→雙引擎→單一閘門→
> 多模組合成或自主修復→帳本→`prometheus.observation/1` 的單一入口；
> 每個階段是合法 FSM 軌跡，閘門未開則不啟動編譯器／修復迴圈。
> 新測試 17 項全綠；**25 套測試於 Windows amd64 全綠**；Linux（WSL Ubuntu）
> 23 套全綠，`p4a` 配額案例與 `p4d`（需 SWI-Prolog）依現有平台限制維持
> BLOCKED/UNVERIFIED。Z3 實測可用（Windows z3py 5.1.0／Linux 5.4.1）。
> v0.14 標頭：版本：v0.14 · 日期：2026-11-28（**Phase 5 第一批：補強「不夠強大」的兩塊肌肉**——
> P5-A 規則驅動**自主修復搜尋**（`repair_search.nim`，不再由呼叫端提供候選：
> 從真失敗輸出×規格文字×原始碼推導四類受限修補、確定性排序、交給既有
> 真編譯／真測試／逐位元回滾閉環）；P5-B **多函式／多模組合成**
> （`synth_plan.nim`：骨架展開、宣告式邊界檢查自動補齊、模組依賴拓撲、
> 契約合取式跨模組協作、精確中止）。兩套新測試 12 項全綠，M6／M7／P4-A
> 四個既有套件回歸全綠。**本輪未動方向一、四、五、六**，依藍圖節奏列下一批。）
> v0.13 標頭：
> 版本：v0.13 · 日期：2026-11-28（**Phase 4：真實端到端閉環落地與外部硬阻塞解鎖**——
> 四子階段 A→D 依序完成。P4-A `synth_loop.nim`＋`test_p4a_synth_loop.nim`：合成候選
> 在命名空間隔離工作區**真編譯＋真測試**，失敗／逾時／超配額全數隔離進 quarantine
> 且 `synthLoopCanMarkVerified` 恆閉。P4-B 沿用 M7 `repair_loop.nim` 真實 repo 修復
> 回滾閉環（已驗）。P4-C 補強：`executor.isUnderRoot` 加 canonical 複檢（Windows
> `GetFinalPathNameByHandleW` 全鏈 reparse 解析，junction 逃逸反例實測攔截）；
> SWI-Prolog 於 `C:\Program Files\swipl` 實測可用（P4-D 端到端以真實
> `ancestor(tom,X)` 推導取證）。P4-D 新增 `observe.nim` 凍結唯讀觀測契約
> （`prometheus.observation/1`）＋`test_p4d_e2e.nim`：IrSpec→analyze→真 Prolog
> →ledger→admission→HTN 排程→准入執行→FSM→trajectory→observation 全鏈實跑，
> `overall=verified` 僅在全鏈真實時成立；blocked/gap/unverified 反例各自誠實呈現。
> 前次版本 v0.12 內容見下）
> 舊版標頭：v0.12 · 日期：2026-11-28（**Phase 3 · Step 5：雙平台可重現軌跡**——
> 五步走計畫**全部完成**。新增低階模組 `trajectory.nim`：把 FSM 事件日誌與
> 證據帳本**投影**為平台無關的「軌跡」——狀態轉移序列（kind/from/to/payload）
> 與證據語意鏈（subject/kind/status/verdict/digests），**剝除**時鐘（`ts`／
> `started_unix_ns`／`duration_ns`）、env 指紋、run 身分與 tool 版本等跨宿主雜訊。
> 反例測試 `test_m14_trajectory.nim` 雙向證明：**免疫**於基礎設施自身發出的平台
> 雜訊（注入 wall-clock 使原始 FSM 鏈雜湊改變、軌跡雜湊不變），**敏感**於任何
> 語意變動（payload／verdict／順序）。真實受控執行（admission→executor→ledger→
> FSM）產出的 **TRAJ-HASH 於 Windows amd64 與 Linux（WSL Ubuntu）逐位元相同**
> （`93d90756…`）；可重現**建置**雜湊與其並列（各平台 `3594c2b7…`／`b164fd52…`，
> 屬 per-platform）。19 套測試於**兩平台各自全綠**。
> Step 4 之 `admission.nim`、Step 3 之 `gate.nim`、Step 2 之 `orchestrator.nim`、
> Step 1 之 `workspace.nim` 命名空間隔離與缺口 28–32 見 §7/§8）
> 狀態聲明（依零模擬鐵律，誠實標記；平台差異逐項註明）：
>
> | 組件 | 狀態 | 證據 |
> |---|---|---|
> | 契約語義（四支柱） | **VERIFIED** | `oracle/` Python 範本，30/30 測試實際通過 |
> | Nim 核心骨架（core/codec/fsm/ledger/sha256） | **VERIFIED（雙平台）** | `nim/tests/test_prometheus.nim` 於 Windows amd64 與 Linux（WSL Ubuntu）各自全數通過（Nim 2.2.12，Windows 版 / `nim-2.2.12-linux`，0 失敗） |
> | Windows 執行隔離（Job Objects） | **VERIFIED** | 實測：逾時殺行程、**行程樹連坐**（孫行程標記檔未出現）、80MB 記憶體配額使 200MB 配置失敗、500ms CPU 配額提前終止、路徑越界/鎖定/env 洩漏全數攔截並可入帳稽核 |
> | Linux/POSIX 執行隔離（osproc fallback） | **VERIFIED（隔離與回收）／配額 UNVERIFIED** | `test_prometheus.nim` 於 Linux 實測：真實成功＋輸出 digest 落 jail、逾時殺行程並回報 reason、**行程樹連坐**（`poDaemon` + `killpg`，孫行程無法逃過逾時）、path jail 越界在 spawn 前攔截、env 白名單外變數不在子行程、**可強制配額缺席時 `cpu_ms`/`mem_bytes` 誠實列入 `unverifiedQuotas`（不假裝已限）** |
> | 多任務排程契約（scheduler.nim） | **VERIFIED** | 依賴門控、菱形釋放、上游失敗連坐下游中止＋invalidations 稽核、環檢測拒絕 |
> | 核心 IR 骨架（ir.nim） | **VERIFIED** | 追溯鏈、未知引用→gaps、hard 降級→conflicts、codec 往返無損 |
> | M3：Z3 引擎介面卡（engine_z3.nim） | **VERIFIED（雙平台）** | 兩平台各 76 項實際通過（M3 引擎 22 + 重播 17 + 既有 37，0 失敗）：sat 回模型、unsat core 恰為衝突 constraint id、timeout/resource → UNKNOWN 且無法通過 `canMarkVerifiedFor`、rollback 帳本完整、重播紀錄同 key 同 verdict、截斷可由錨點偵測 |
> | `peakMemBytes` 語意 | **UNVERIFIED 精度** | Windows PeakJobMemoryUsed 與 commit 上限口徑不同（實測回報值可高於配額），僅作趨勢參考；配額「是否生效」以行為證據（提前失敗/終止）判定 |
> | M3.5：崩潰重放 | **VERIFIED（本機）** | `test_m3_5_recovery.nim` 8 項：撕裂尾行在錨點同意下丟棄、錨點領先時拒絕修復、錨點落後時前推、快照封印往返、復原到最新 seqAt、竄改快照被拒、真實 python 子行程被 timeout 殺掉後帳本可復原 |
| M4.1：HTN 規劃器 | **VERIFIED** | `test_m4_planner.nim` 24 項：方法庫契約拒絕（無 rationale／重複 compound／方法內環／未知端點）、8 節點分解、遞迴 PlanCycle、depth/nodes 預算、milestone 語意、ready 只認 VERIFIED、因果鏈、spec digest 不變 |
| M4 路由與仲裁 | **VERIFIED** | 單引擎側 15 項：無 rationale 路由被拒、同類別重複路由被拒、sat/unsat 衝突阻擋、UNKNOWN 一律阻擋、`c1` 不得連到 `c10`。**雙引擎（z3 + prolog）於 Windows 實測**：兩真實引擎各自 slice 上 SAT 一致、真實 sat vs 真實 closed-world unsat 衝突阻擋、真實 engine error 阻擋；Linux 無 swipl → 雙引擎路徑誠實標記 incomplete |
| M4.2：Prolog 引擎 | **VERIFIED（Windows）／BLOCKED（Linux 誠實降級）** | Windows 裝有 SWI-Prolog：`ancestor(tom,X)` 全部解回綁定、ground goal true/false = SAT/closed-world UNSAT、未定義述詞 = ERROR（非靜默無解）、發散目標 timeout = UNKNOWN、真實推導入帳滿足 SAT 閘門。Linux host 無任何 Prolog → 缺席 executable → `esSpawnFailed`、空 outputDigest、閘門 false、缺口具名（GAP-109 於 Linux 維持誠實未解） |
| M5：語言→IrSpec | **VERIFIED（受限文法）** | `test_m5_lang.nim` 21 項：A1–A5 偵測、100 句零捏造、span 逐字對回、衝突語料 recall 1.00 / FPR 0.00（自家語料，GAP-110） |
| M6：合成與多後端 | **VERIFIED（契約 + 真實編譯閉環）** | `test_m6_synth.nim` 16 項契約（綁定覆蓋、5 種中止、SPEC_TOO_LOOSE、雙後端綁定一致、非 CANDIDATE 不得帶檔、capability 分權）；`test_m6_exec.nim` 於隔離沙箱**真編譯** Nim/Python 候選並跑差分護欄，通過才開閘門；語法錯=編譯失敗零交付、語意不符=差分抓出、非候選/未綁定/被竄改一律拒編譯（GAP-116 收斂） |
| M7：驗證矩陣與修復 | **VERIFIED（契約 + 真實 repo 修復閉環）** | `test_m7_verify.nim` 22 項契約（無證據 PASS 被拒、覆蓋誠實、3 次收斂、spec/tests 不可變、seed 重播一致、最小化決定性）；`test_m7_repair.nim` 在真實 fixture repo 演練「定位→改碼→重跑測試→失敗回滾」：錯候選回滾、次候選修好、全失敗則 tree 逐位元還原、動到 tests tree 即中止（GAP-117 收斂） |
| M8：交付與隔離 | **VERIFIED（雙平台）** | `test_m8_delivery.nim` 15 項：deliveryKey 可重現（改 1 byte 即變）、誠實條款掃描、缺口雙向同步、真實 timeout 觀測 `esTimeout`；**兩平台各一次真實二進位可重現建置**：Windows `-Wl,--no-insert-timestamp` → `78652a16…`、Linux（ELF 無時間戳）→ `41c6525a…`，各自兩次 byte-identical（GAP-118/119 收斂） |
> | M9：對抗性測試（混沌） | **VERIFIED（雙平台）** | `test_m9_chaos.nim`：200 隨機事件風暴零狀態分裂、帳本逐位元組截斷掃描（每個切點必為硬拒絕或合法記錄前綴）、rollback 冪等、restore 收斂同一 tree digest；**Phase 2.5 擴充**：100 次隨機 deadline 真實 kill 注入（真子行程在真實 append 協定中途被殺，復原必落 honest 狀態集且帳本內部一致）、200 round 排程器隨機風暴（含 `ekFail`）逐步行檢查依賴不變式 S1–S4、帳本敵意輸入（換行／引號／UTF-8／5KB）逐位元組往返一致與無 digest 拒絕／記錄對調=硬篡改 |
> | M10：工作區／帳本命名空間隔離（Phase 3·S1） | **VERIFIED（雙平台）** | `test_m10_namespace.nim` 12 項：共用帳本路徑必產生 seq-0 複製（反例）、相異命名空間各擁獨立可驗帳本、跨宿主 osTag 使 Windows/WSL 不撞同一命名空間、獨佔 bind guard 擋第二綁定者（釋放後可重用）、未綁定即拒開帳本；**執行身分單一來源**：同一身分同時推導帳本／快照檔／暫存工作區且全落同一 identity root；**path jail**：命名空間逸出宣告 `fs_root` 於建構期即拒、未綁定不得取用 scratch；**真並行**：4 真子行程各寫 4 命名空間各 25 筆全數完好、5 真子行程爭同一命名空間恰 1 勝 4 拒且帳本完好。兩平台各自全綠 |
| M11：HTN 任務圖↔排程/FSM 因果閉環（Phase 3·S2） | **VERIFIED（雙平台）** | `test_m11_orchestrator.nim` 7 套：物化（每節點一 Machine＋去重依賴、建構期不釋放任何任務、環狀計畫於建排程器前被拒）；單一因果主線（R2 釋放只給無依賴 primitive、呼叫者不得搶先釋放、milestone 不得手工驅動）；預算超限（R6 depth/nodes 逾限 raise `BudgetExceeded` 無殘缺圖、`planAndBuild`≡`decompose`+物化）；R3（失敗非終態且不釋放下游、`ekRetry` 重開不造假）；R4（顯式終結連坐可稽核 cause、`onTerminal(id,true)` 需已 VERIFIED）；R5（milestone 於全部輸入 VERIFIED 才閉合、全跑時頂層最後閉合）；R1（plan digest 編排前後一致）與確定性（同計畫同事件腳本得同 log）。兩平台各自全綠 |
| M12：IrSpec 約束／缺口／衝突硬閘門（Phase 3·S3） | **VERIFIED（雙平台）** | `test_m12_gate.nim` 13 項（10 suite）：G1「unknown（含 timeout）絕不當 sat」以真實逾時帳本條目反例、G2「sat 無可追溯 `evidenceSeq` 一律拒」另加「同 subject 但異 engine input digest 不可追溯」反例、G3「gaps／硬衝突（同 constraint 既 hard 又 soft）／unsat／engine 不足數」於合成前阻擋、G4「GateTicket 綁 spec digest，換 rev 即 `AdmissionDenied`」；FSM 橋接 `evidenceGateFor` 拒結構性捏造 attestation、只認可由已准入 sat claim 追溯的 `evidenceSeq`；同信號同 gate 同 ticket（確定性）。兩平台各自全綠 |
| M13：admission 票證接入受控執行入口（Phase 3·S4） | **VERIFIED（雙平台）** | `test_m13_admission.nim` 5 項：**E1** 未發票 → `runAdmitted` raise `AdmissionDenied` 且 `workdir` 從未建立（無行程被建立）；**E2** 票證綁 A rev、present B rev → 拒（`specDigestOf` 不同）；**E3** 對 ALLOWED gate 發票後程序真跑（`esCompleted`＋stdout 落地）；**S1** 無票 → 准入版 `compileAndTest` 拒且沙箱根目錄／materialise 全未發生；**S2** 已准入 ticket → 沙箱真編譯＋差分通過。兩平台各自全綠 |
| M14：雙平台可重現軌跡（Phase 3·S5） | **VERIFIED（雙平台）** | `test_m14_trajectory.nim` 8 項（3 suite）：**雜訊免疫**——注入 wall-clock 後原始 FSM 鏈雜湊改變（`headHash` 不同）而軌跡雜湊不變、帳本時間/env/tool 差異使原始 `entryHash` 改變而證據鏈不變；**語意敏感**——payload／verdict／順序任一改變即改變軌跡雜湊（`compareTrajectories` 指名首個分歧）；**真實閉環**——經 `runAdmitted` 的受控執行落帳、FSM 經真實 executed 證據閘門達 `tsVerified`，`TRAJ-HASH` 於兩平台**逐位元相同**（`93d90756…`）、`STEPS-HASH`／`EVID-HASH` 亦同，可重現 `BUILD-HASH` 與其並列（`3594c2b7…`／`b164fd52…` per-platform）。兩平台各自全綠 |
| P4-A：合成產物真編譯/真測試閉環（synth_loop.nim） | **VERIFIED（Windows）** | `test_p4a_synth_loop.nim` 10 項：happy path 綁定真實 toolchain 版本入帳；語法錯／型別錯＝COMPILE_FAILED、斷言失敗＝TEST_FAILED、逾時＝TIMEOUT、爆記憶體配額＝OVER_QUOTA——全數進 quarantine 且 `synthLoopCanMatchVerified` 恆閉；被拒候選不 materialise 任何檔 |
| P4-B：專案修復/回滾演練（repair_loop.nim） | **VERIFIED（Windows）** | 沿用 M7 `test_m7_repair.nim` 5 項：真實 fixture repo 定位→改碼→重跑→失敗 tree 逐位元還原、動 tests tree 即中止（GAP-117 收斂） |
| P4-C：外部引擎/跨平台實證 | **PARTIAL** | SWI-Prolog 於 `C:\Program Files\swipl\bin` 實測可用並於 P4-D 端到端正向推導取證；Z3 仍缺執行檔（`esSpawnFailed` 誠實標記）；path jail 補 canonical 複檢（junction 逃逸實測攔截，缺口 29 部分收斂）；POSIX swipl 路徑 BLOCKED 維持 |
| P5-A：規則驅動自主修復搜尋（repair_search.nim） | **VERIFIED（Windows）** | `test_p5_repair_search.nim` 7 項：從**真實失敗輸出**＋規格＋原始碼診斷並自行產生候選（上界 clamp／零除數／nil 解參考三類各在真實 fixture 上修好並跑過兩次）；無規則可用＝`NO_CANDIDATE` 且零候選；已滿足的規格不產生幽靈修補；同輸入產生同排序與同 digest；候選預算 0 → 中止且樹未動；規格推導的候選若無法滿足凍結測試 → 全套候選失敗、tree 逐位元還原、閘門關閉。八個候選／中止原因皆入帳 |
| P5-B：多函式／多模組合成（synth_plan.nim） | **VERIFIED（Windows）** | `test_p5_synth_plan.nim` 5 項：兩模組（`modApi` import `modCore`）拓撲排序、真 import、跨模組契約呼叫、宣告式 domain 自動生成雙邊界檢查；Nim 與 Python 兩後端皆**真編譯＋差分**通過並開帳本閘門；環／未知 import／未綁定 unit／重複符號／型別衝突／預算／空計畫七種中止皆具名且**零檔案**（`validateArtifact` 複驗） |
| P4-D：端到端證據鏈＋觀測契約凍結（observe.nim） | **VERIFIED（Windows）** | `test_p4d_e2e.nim` 5 項：IrSpec→analyze→真 Prolog `ancestor(tom,X)`（2 解）→ledger→gate→ticket→HTN 排程驅動→准入執行→FSM VERIFIED→trajectory→`observationReport` 輸出 `prometheus.observation/1` 且 `overall=verified`；同邏輯軌跡 digest 跨執行重現；gate blocked→`blocked`、ledger 竄改→`unverified`（verify_ok=false）、未完成→非 verified，皆帶 reasons |
| P5-C（一）：M5 語境解析（lang_context.nim） | **VERIFIED（雙平台語言層）** | `test_p5_lang_context.nim` 9 項：唯一先行詞才解析（代名詞→來源句主體，provenance 帶 `declared-pronoun-resolution`）；0／2 個候選一律 A1 且零節點；conditional／exception／fallback／priority 皆具名、帶 span 與狀態；缺回退值／優先級數字→gap，不預設；投影後無條件界線為 hard、作用域界線為 soft、矛盾為硬衝突並被 gate 阻擋；外部語料檔 14 例（每例標來源文獻家族）recall 1.00、FPR 0.00 |
| P5-C（二）：雙引擎協同（coordination.nim） | **VERIFIED（Windows 雙引擎）／PARTIAL（Linux 單引擎誠實降級）** | 同一 IrSpec slice 上真跑 Z3（z3py 5.1.0）與真跑 SWI-Prolog 11.0.1、各寫入帳本、`arbitrate` 只認一致 SAT；Prolog 轉譯只接受整數區間合取，其餘具名拒絕；`cpRequireBoth` 缺一即 `incomplete-engines` 阻擋；`cpAllowDegraded` 單引擎可前進但 reasoning 帶降級缺口 |
| P5-C（三）：單一端到端入口（pipeline.nim） | **VERIFIED（Windows）／PARTIAL（Linux：Prolog 缺席→嚴格模式阻擋）** | `test_p5_pipeline.nim` 8 項：雙引擎齊備時 NL→…→observation `verified`；同邏輯軌跡 digest 可重現；乾淨規格真編譯＋差分通過多模組；矛盾規格在閘門前阻擋且零編譯；未解析指涉→gap 阻擋；嚴格模式缺引擎→`incomplete-engines`；降級模式可執行但 observation 為 `gap`；修復搜尋（`r-zero-divisor-guard`）經同一入口真修好 |
| P5-D（方向六）：唯讀觀測介面（ui/＋prometheus_console.nim） | **VERIFIED（Windows，唯讀消費）／UNVERIFIED（macOS、Linux 介面實跑）** | 快照匯出器實跑 reason／synth／repair 三 mode：`reason`＋雙引擎→`overall=verified`（z3 sat／prolog sat）；`z3-only`→`gap`（`degraded-single-engine`），即使 `pipeline:target=verified` 也**不**升為 verified；repair 真修好 `r-zero-divisor-guard`、synth 真編譯＋差分通過，兩者因降級仍為 `gap`。介面以 `/api/latest` 讀凍結文件，schema 不符即拒信 overall；實測零 console error、logs／blueprint／path-traversal(403) 正常 |
| 跨引擎介面卡（Lean/LLVM/Rust） | **NOT_EXECUTED** | 僅有契約設計，無實作 |

---

## 0. 地基鐵律（不可妥協）

1. **零模擬**：系統內禁止 Mock / Stub / 假資料 / 假通過。沒有實際跑過的檢查
   一律標記 `NOT_EXECUTED` 或 `UNVERIFIED`；沒有實際產出的雜湊或結果
   不得填寫占位值。`esNotExecuted`、`esUnverified` 是**一等公民狀態**，
   不是錯誤路徑。
2. **精簡強核**：地基只定義結構、狀態轉換、隔離邊界與證據契約。
   文法規則、求解邏輯、語言生成細節一律不進核心。
3. **版本化單一事實來源**：每個需求、規格、IR、任務狀態、證據條目都帶
   `Version` + `Provenance`；因果鏈可回溯、可回滾、可重播。
4. **拒絕偽確定性**：未涵蓋的邊界、逾時、中斷、求解失敗 → 明確失敗／
   未完成狀態 + 原因入帳；禁止靜默吞掉或降級成「看似成功」。

---

## 1. 七類極限邊界 → 強制機制對照

| 邊界 | 強制機制 | 落點 | 現況 |
|---|---|---|---|
| 語意/規格失真 | `SchemaViolation` 前置拒絕；缺 provenance/specRef 直接擋；`BLOCKED` 狀態要求釐清事件 | `core.nim` 驗證層、`fsm.nim` | VERIFIED（oracle 測試覆蓋） |
| 組合爆炸/算力失控 | `Budget`（wall/candidates/depth/iterations）每階段強制 `chargeBudget`，超限 → `BudgetExceeded` → `ABORT` 入帳 | `core.nim`、`fsm.nim` | VERIFIED |
| 修復迴圈震盪 | `maxIterations` 硬上限；`VERIFY_FAIL` 超限自動轉 `FAILED`；禁止放寬 `csHard` 約束（僅強度欄位區分，無放寬 API） | `fsm.nim` | VERIFIED |
| 證據造假/失真 | 追加式 JSONL + 全鏈 SHA-256；`verify()` 從磁碟重算整鏈，竄改/重排/截斷可偵測；`canMarkVerified` 是唯一 VERIFIED 閘門 | `ledger.nim` | VERIFIED（竄改測試實測） |
| 執行隔離/主機安全 | **Windows**：工作目錄 jail（spawn 前＋mkdir 後雙重檢查）＋**獨佔鎖**（`.prometheus/.lock` CREATE_NEW）、env 白名單→UTF-16 env block、CREATE_SUSPENDED→Job 指派→Resume（無逃逸窗口）、**Job Object**：記憶體上限/CPU 時間上限/KILL_ON_JOB_CLOSE（**整棵行程樹連坐**）、逾時 TerminateJobObject。**POSIX**：path jail＋env 白名單、`poUsePath` 解析 argv[0]、`poDaemon` 使子行程自成 process group、逾時以 `killpg(pgid)` 連坐孫行程（`killTree` 以 pgid 守衛避免誤殺自身群組）；**無 inter-run 獨佔鎖、無 setrlimit 配額 → 誠實列入 `unverifiedQuotas`**。共同：stdout/stderr 檔案重導向＋全量 digest、拒絕結果可入帳稽核 | `executor.nim` | VERIFIED（Windows，含硬配額）；VERIFIED（POSIX 隔離/回收）／配額 UNVERIFIED |
| 崩潰/斷電/中斷 | `StateSnapshot` 完整性封印（state_digest）+ `rollback` 本身入事件鏈；事件日誌 hash-chain；帳本 fsync 追加 | `fsm.nim`、`ledger.nim` | VERIFIED（快照竄改、日誌竄改實測）；斷電中途落盤語意待整合測試 |
| 跨語言/多引擎 | 版本化 envelope（major 不符硬拒絕）、canonical JSON、外部引擎崩潰 → `esSpawnFailed`/`esKilled` 明確狀態不外溢 | `codec.nim` | 契約 VERIFIED；各引擎介面卡 NOT_EXECUTED |

---

## 2. 四支柱：目標與驗收

### 支柱 1 — 核心資料與版本化 IR 契約

**目標**：統一強型別、可序列化、可追溯來源的核心模型：
`Requirement / Constraint / TaskNode / DepEdge / IRNode / StateSnapshot /
EvidenceEntry / ExecSpec / ExecOutcome`。

**契約要點**：
- 每個節點必帶 `Provenance{source, version}`；`specRef`/`parents`
  提供 IR 回溯鏈。
- `payloadJson` 為 canonical JSON，形狀由 `schemaRef`（如 `ir/expr@1`）
  治理——核心不理解領域語義，只保證版本與來源。
- 跨模組一律走 `packEnvelope`/`unpackEnvelope`：攜帶
  `schema_version`，major 不符 → `SchemaViolation`，絕不強轉。

**驗收**：序列化往返不掉欄位 ✓（oracle 測試）· 缺欄位前置拒絕 ✓ ·
節點可回溯上游 ✓（parents/specRef）· 依賴圖無環 ✓（Kahn 演算法實測）

### 支柱 2 — 確定性狀態機與快照回滾

**狀態集**：`planned ready running verifying repairing blocked failed
verified aborted`

**轉換表**（唯一合法來源，`fsm.nim legalTarget`）：

```
planned   +release→ready        +abort→aborted
ready     +start→running        +block→blocked     +abort→aborted
running   +suspend→verifying    +fail→failed       +block→blocked     +abort→aborted
verifying +pass→verified¹       +fail→repairing²   +block→blocked     +fail→failed     +abort→aborted
repairing +requeue→ready        +fail→failed       +abort→aborted
blocked   +unblock→ready        +abort→aborted
failed    +retry→ready          +abort→aborted
verified / aborted：終態，拒絕一切事件（verified 另加 seal 保護）

¹ 需 attestation（證據帳本 entry id）；接上 evidenceGate 時閘門實查帳本
² iteration > maxIterations 時改落 FAILED（reason=max_iterations_exceeded）
```

**驗收**：非法跳轉攔截 ✓ · 快照回滾精準定位＋重跑一致 ✓ ·
歷程完整（每事件記 from/to/kind/payload/ts，hash-chain）✓ ·
快照竄改偵測 ✓ · VERIFIED 封存不可回滾 ✓

### 支柱 3 — 不可竄改工程證據帳本

**Entry 綁定欄位**：`seq, run_id, subject, kind, status, tool,
tool_version, env_fingerprint, input_digest, output_digest, exit_code,
started_unix_ns, duration_ns, gaps[], prev_hash, entry_hash`

**規則**：
- 只能 append；無 update/delete API。
- `entry_hash = SHA256(canonical(entry 無 hash 欄位) + prev_hash)`；
  `verify()` 從磁碟重算全鏈，任何竄改/重排 → `LedgerTampered`。
- `status` 一等公民：`completed | timeout | out_of_memory | killed |
  spawn_failed | path_violation | not_executed | unverified`。
- **VERIFIED 唯一閘門** `canMarkVerified(subject)`：必須存在
  executed-status 且 `output_digest` 非空的 entry。
- `unverifiedGaps(subject)`：明確列出「尚未證明什麼」，供風險清單。

**驗收**：無執行紀錄不得標通過 ✓ · 歷史僅追加 ✓ ·
竄改可偵測 ✓（實測改 exit_code 觸發 LedgerTampered）·
交付物可回查依賴證據 ✓

### 支柱 4 — 受控執行與隔離邊界

**ExecSpec 攜帶一切**：`argv, workdir, fsRoot, timeoutMs, envAllowlist,
extraEnv, maxOutputBytes, memBytes, cpuMs, runId`——無隱式全域。

**強制行為**：
1. Path jail：`workdir` 解析後必須在 `fsRoot` 內；spawn 前檢查一次、
   mkdir 後再查一次（防 symlink 競態）。違規 → `esPathViolation`，
   不 spawn、不留痕跡檔案。
2. Env 清洗：只傳白名單變數 + 顯式 `extraEnv`；`env_fingerprint`
   （SHA-256）入帳，環境可重現可稽核。
3. Timeout：`poll()` 迴圈 + deadline；逾時 → kill → `esTimeout`，
   `term_reason="timeout"`，不殘留行程（單層；樹狀回收 UNVERIFIED）。
4. 輸出回收：stdout/stderr 落盤於 jail 內 `.prometheus/`，digest 對
   **全量串流**計算；超 `maxOutputBytes` 截斷並標 `truncated=true`
   （digest 仍覆蓋全量——誠實語意）。
5. 配額誠實制：posix 可用 setrlimit；Windows 需 Job Objects。
   介面卡未落地前，mem/cpu 維度列入 `unverifiedQuotas`，**不假裝已限**。
6. 非零退出 ≠ 失敗：executor 回報 `esCompleted + exit_code`；
   pass/fail 由驗證器依證據判定，執行層不越權背書。

**驗收**：逾時/越界穩定中止＋明確原因 ✓（實測）·
耗時/狀態/輸出完整回收 ✓ · 未授權動作預設阻擋 ✓ ·
配額維度誠實標記 ✓

---

## 3. 模組責任紅線

| 模組 | 只做 | 絕不做 |
|---|---|---|
| 核心狀態/調度層 (`fsm.nim`) | 狀態合法性、事件分發、快照/回滾、預算控管 | 文法規則、求解邏輯、語言生成細節 |
| IR/規格層 (`core.nim`+`codec.nim`) | 結構表達、版本演進、依賴關聯、來源連結 | 執行外部程式、修改使用者原始限制 |
| 證據帳本層 (`ledger.nim`) | 忠實保存與關聯「事實/輸入/輸出/版本/缺口」 | 替任何模組背書、偽造通過結論 |
| 執行隔離層 (`executor.nim`) | 邊界內啟動、監控、限流、終止、回收 | 判定驗證結果、繞過 jail |

新增領域能力（Prolog/Z3/Lean/LLVM/Rust 介面卡、文法、合成器）一律
掛在四支柱**之外**，透過 envelope + ExecSpec + ledger 進出，
不得反向污染核心契約。

---

## 4. 序列化與跨引擎協定

- **Canonical JSON**：key 排序、緊湊分隔、UTF-8；所有 digest
  計算前必經 canonicalize——同物件不同寫法產生同 digest。
- **Envelope**：`{schema_version, kind, payload, provenance}`；
  major 版本不符 → 硬拒絕。minor/patch 演進必須向後相容，
  不相容 → major+1 並保留舊版解析器路徑（回放需求）。
- **外部引擎邊界**：每個引擎 = 一個 `ExecSpec` + ledger kind
  （如 `kind="verify"`, `tool="z3"`, `tool_version=...`）。
  引擎崩潰 → `esSpawnFailed/esKilled`，核心狀態機只見明確狀態；
  引擎 stdout/stderr 為不可信資料，只以 digest+artifact 保存，
  絕不 eval/執行其內容。
- **型別邊界**：跨界一律字串/digest/JSON；int 寬度在 codec 層
  明確收斂（int64），不依賴各語言預設整數寬度。

---

## 5. 錯誤分類法（全部明確、可機器判讀）

| 錯誤 | 語意 | 處置 |
|---|---|---|
| `SchemaViolation` | 結構非法/缺欄位/版本不符 | 拒絕進入核心，回報欄位 |
| `IllegalTransition` | 非法狀態跳轉 | 攔截，不產生未定義狀態 |
| `UnverifiedError` | 無執行證據就想 VERIFIED | 拒絕 |
| `BudgetExceeded` | 配額超限 | 中止＋原因入帳 |
| `SnapshotNotFound/Tampered` | 快照缺失/被竄改 | 拒絕回滾 |
| `LedgerTampered` | 證據鏈斷裂 | 帳本拒絕開啟/驗證 |
| `PathViolation` | 越出 jail | 不 spawn |
| `PrometheusError` | 其餘基礎錯誤 | 明確上拋，禁吞 |

---

## 6. 目錄結構

```
IRONPROOF/
├── PROMETHEUS_BLUEPRINT.md      ← 本文件
├── oracle/
│   ├── prometheus_oracle.py     ← 可執行契約範本（VERIFIED 語義）
│   └── test_oracle.py           ← 30 測試，已實測全過
└── nim/
    ├── src/prometheus/
    │   ├── prometheus.nim       ← façade（export 四支柱）
    │   ├── core.nim             ← 型別/列舉/驗證/預算（支柱1）
    │   ├── codec.nim            ← canonical JSON + envelope（支柱1）
    │   ├── fsm.nim              ← 狀態機/事件鏈/快照（支柱2）
    │   ├── scheduler.nim        ← 多任務依賴圖/就緒/失敗連坐（目標3）
    │   ├── ir.nim               ← 核心 IR 骨架/追溯模型（目標4）
    │   ├── ledger.nim           ← 證據帳本（支柱3）
    │   ├── executor.nim         ← 執行 jail：Windows Job Objects / POSIX osproc（支柱4）
    │   ├── workspace.nim        ← Phase3·S1 工作區/帳本命名空間隔離（token＋bind guard）
    │   ├── engine_z3.nim        ← M3 Z3 介面卡（轉譯/執行/證據綁定）
    │   ├── engine_z3_driver.py  ← 引擎內唯一接觸 z3 的位置（manifest→JSON）
    │   ├── replay.nim           ← 重播紀錄 + 工具指紋 + append-only store
    │   ├── recovery.nim         ← M3.5 撕裂尾修復 / 錨點權威 / 快照復原
    │   ├── planner.nim          ← M4.1 HTN 方法庫 / 分解 / ready / 連坐
    │   ├── orchestrator.nim     ← Phase3·S2 單一因果主線（planner×scheduler×FSM 協調層，R1–R6）
    │   ├── gate.nim             ← Phase3·S3 單一證據審查規則（admission 硬閘門，G1–G4）
    │   ├── admission.nim        ← Phase3·S4 准入票證/守衛（低階，無引擎依賴，避循環）
    │   ├── trajectory.nim       ← Phase3·S5 雙平台可重現軌跡（平台無關投影＋指紋）
    │   ├── synth_loop.nim       ← P4-A 合成候選受控編譯/測試契約＋quarantine
    │   ├── observe.nim          ← P4-D 唯讀觀測契約 prometheus.observation/1
    │   ├── synth_plan.nim       ← P5-B 多模組合成（拓撲／契約展平／邊界自動補齊）
    │   ├── repair_search.nim    ← P5-A 規則驅動自主修復搜尋＋修復帳本閘門
    │   ├── routing.nim          ← M4 路由表 / 仲裁 / 精確 id 連結
    │   ├── engine_prolog.nim    ← M4.2 Prolog 邊界（Windows 已實證正向推導）
    │   ├── lang.nim             ← M5 文法邊界 / 擷取 / 歧義 / 語料評分
    │   ├── lang_context.nim     ← P5-C 跨句指涉 / 複合條件 / IrSpec 投影
    │   ├── coordination.nim     ← P5-C 雙引擎協同 / 降級契約 / 仲裁入帳
    │   ├── pipeline.nim         ← P5-C 單一端到端入口（NL→…→observation/1）
    │   ├── synth.nim            ← M6 合成 / 綁定 / 中止 / 多後端
    │   ├── sandbox.nim          ← M6 真編譯/真差分執行的隔離沙箱
    │   ├── authority.nim        ← I6 capability 分權（執行期守衛）
    │   ├── verify_matrix.nim    ← M7 驗證矩陣 / 修復守衛 / fuzz 重播
    │   ├── repair_loop.nim      ← M7 真實 repo「定位→改碼→重跑→回滾」閉環
    │   ├── delivery.nim         ← M8 交付報告 / 誠實閘門 / 缺口同步
    │   └── sha256.nim           ← 自含 SHA-256（KAT 已驗）
    ├── tests/                   ← 21 套，Windows amd64 全綠（Linux 見各項註記）
    │   ├── test_prometheus.nim    ← 核心四支柱（雙平台）
    │   ├── test_m3_engine.nim     ← M3 引擎
    │   ├── test_m3_replay.nim     ← M3 重播/錨點
    │   ├── test_m3_5_recovery.nim ← M3.5 崩潰重放
    │   ├── test_m4_planner.nim    ← M4.1 HTN
    │   ├── test_m4_routing.nim    ← M4 路由/仲裁/雙引擎
    │   ├── test_m4_prolog.nim     ← M4.2 Prolog（Windows 正向；Linux 拒絕路徑）
    │   ├── test_m5_lang.nim       ← M5 語言
    │   ├── test_m6_synth.nim      ← M6 合成契約
    │   ├── test_m6_exec.nim       ← M6 真編譯+差分執行閉環
    │   ├── test_m7_verify.nim     ← M7 矩陣/修復守衛
    │   ├── test_m7_repair.nim     ← M7 真實 repo 修復閉環
    │   ├── test_m8_delivery.nim   ← M8 交付/可重現性
    │   ├── test_m9_chaos.nim      ← M9 對抗性：事件風暴/截斷掃描/收斂
    │   ├── test_m10_namespace.nim ← Phase3·S1 命名空間隔離＋真並行反例
    │   ├── test_m11_orchestrator.nim ← Phase3·S2 單一因果主線（R1–R6 反例）
    │   ├── test_m12_gate.nim     ← Phase3·S3 硬閘門（G1–G4 反例）
    │   ├── test_m13_admission.nim ← Phase3·S4 准入接入執行入口（E1–E3／S1–S2 反例）
    │   ├── test_m14_trajectory.nim ← Phase3·S5 雙平台可重現軌跡（雜訊免疫／語意敏感反例）
    │   ├── test_p4a_synth_loop.nim ← P4-A 合成真編譯/測試閉環（6 反例＋gate 恆閉）
    │   ├── test_p4d_e2e.nim     ← P4-D 端到端證據鏈＋觀測誠實反例
    │   ├── test_p5_repair_search.nim ← P5-A 自主修復搜尋（三類真修復＋回滾反例）
    │   ├── test_p5_synth_plan.nim    ← P5-B 多模組合成（兩後端真編譯＋七種中止）
    │   ├── test_p5_lang_context.nim  ← P5-C 語境解析＋外部語料（指涉／子句／投影）
    │   ├── test_p5_pipeline.nim      ← P5-C 單一入口（雙引擎／降級／合成／修復）
    │   └── fixtures/              ← repair_repo 等真實測試 fixture
    └── outs/logs/                 ← windows_full.log / linux_full.log 等實跑紀錄
```

## 7. 里程碑與驗收閘門

- **M0（完成）**：契約語義以 Python oracle 鎖定並實測通過（30/30）。
- **M1（完成）**：Nim 2.2.12 首跑收斂，SHA-256 KAT、FSM、ledger、
  schema 全數通過——支柱 1–3 在 Nim 側 VERIFIED。
- **M1.5（完成）**：Windows Job Objects 落地——行程樹連坐、
  mem/cpu 硬配額、工作目錄鎖、拒絕稽核全部實測通過。
- **M2（完成）**：scheduler.nim 多任務依賴契約 + ir.nim 核心 IR
  骨架，測試全過。
- **M3（完成，VERIFIED）**：Z3 介面卡走通
  IrSpec→manifest→ExecSpec→z3py→ledger→FSM→scheduler 全鏈。
  四條判定路徑皆有反例測試：sat / unsat（core 對應 constraint id）/
  executor timeout / resource 耗盡 → UNKNOWN。
  收尾已補：`replay.nim` 重播紀錄（同 key 同 verdict，指紋含
  engine/python/driver digest）、verdict 改為 additive 欄位（舊鏈
  hash 不變，以真實舊帳本 fixture 迴歸）、ledger head 錨點
  （截斷時錬仍自洽，錨點是唯一線索）。
- **M3.5（完成，VERIFIED）**：`recovery.nim`。撕裂尾行只在錨點同意
  的筆數下丟棄（實測丟 18 bytes）；錨點領先＝拒修並回報；錨點落後＝
  前推；快照 JSONL 自帶 digest，復原取最大 `seqAt` 並以 rollback 事件
  延長日誌（不回溯刪除）。真實 python 子行程被 executor timeout 殺掉
  後，檔案仍可復原到 2 筆已提交條目。
- **M4.1（完成，VERIFIED）**：`planner.nim`。方法庫載入即拒絕無
  rationale／重複 compound／方法內環／未知端點；分解產生 8 節點、
  5 primitives、milestone(child→parent) 邊；遞迴→`PlanCycle`；
  depth/nodes 超限→`BudgetExceeded`；`ready()` 只認 VERIFIED；
  失敗只連坐可達後代且 `causeChain` 可回溯根因；planner 無 IrSpec
  寫入路徑（digest 前後相同）。
- **M4.2（Windows VERIFIED／Linux 誠實降級）**：`engine_prolog.nim`。
  **Windows 已裝 SWI-Prolog 並實測正向推導**：`ancestor(tom,X)` 回傳
  全部解與其綁定；ground goal true/false → SAT／closed-world UNSAT；
  未定義述詞 → ERROR（不是靜默無解）；發散目標 → timeout 判 UNKNOWN
  （絕不判 pass）；真實推導入帳並滿足 SAT 閘門。`test_m4_routing.nim`
  的**雙引擎仲裁以真實 z3 + 真實 swipl 實測**：各自 slice 上 SAT 一致、
  真實 sat vs 真實 closed-world unsat 阻擋、真實 engine error 阻擋。
  **Linux host 無任何 Prolog**：缺席 executable → `esSpawnFailed`、
  空 `outputDigest`、`canMarkVerifiedFor` 恆 false、缺口具名——維持
  GAP-109 於該平台誠實未解（見缺口 16/17）。
- **M5（完成，VERIFIED 但受限）**：`lang.nim`。宣告式文法邊界
  （`prometheus/req-grammar@1` + digest）；A1–A5 各有偵測器與反例；
  100 句生成需求 → 100 節點、0 provenance 違規；衝突語料 4 正 8 負，
  recall 1.00、FPR 0.00（僅對該語料成立，缺口 18）。超出邊界一律
  拒絕或 `ClarificationRequest`。
- **M6（完成，VERIFIED 契約層 + 真實編譯閉環）**：`synth.nim` +
  `sandbox.nim`。契約層：每個 unit 必綁 IR node ids + constraint ids；
  五種中止（conflict / search space / unsat / budget / too loose）全為
  空產物；雙後端（Nim/Python）綁定一致；非 CANDIDATE 帶檔即被
  `validateArtifact` 拒絕。**真實閉環**（`test_m6_exec.nim`，雙平台）：
  合成候選在隔離沙箱內**真編譯** Nim/Python 並跑**真差分護欄**，
  通過才開證據閘門；語法錯＝編譯失敗且零交付；語意不符由差分抓出；
  非候選／未綁定／被竄改的 artifact 一律拒編譯（GAP-116 收斂）。
- **M7（完成，VERIFIED 契約層 + 真實 repo 修復閉環）**：
  `verify_matrix.nim` + `repair_loop.nim`。契約層：PASS 無
  `evidenceSeq` → SchemaViolation；UNVERIFIED 帶證據 → 拒絕；
  覆蓋不足的 requirement 逐條列出；收斂需 3 次同結果；fuzz 同 seed
  三次同 crash input 與 digest。**真實閉環**（`test_m7_repair.nim`，
  雙平台）：在真實 fixture repo 上演練「定位 → 產出修補 → 重跑測試／
  回歸 → 失敗時回滾」：錯候選被回滾、次候選修好測試、全部失敗則
  tree 逐位元還原、任何動到 tests tree 的修補在寫入前即中止
  （GAP-117 收斂）。
- **M8（完成，VERIFIED 雙平台）**：`delivery.nim`。`deliveryKey` 由
  code digest + spec mapping + 驗證狀態算出（同輸入同 key、改 1 byte
  即變）；報告閘門拒絕無證據 PASS、未知 gap、未揭露的 blocking gap、
  佔位限制、以及「絕對無 Bug」類斷言；帳本 gap 必須在報告中出現。
  真實 timeout 觀測為 `esTimeout`。**G8.1 二進位可重現性於兩平台各
  實測**：Windows 預設 `-d:release` 連編兩次 digest 不同（PE
  TimeDateStamp），加 `-Wl,--no-insert-timestamp` 後兩次皆
  `78652a16…`；Linux（ELF 無連結時間戳）兩次皆 `41c6525a…`。兩平台
  各自有配方與雜湊，互不推論（GAP-118 收斂，多 target/多工具鏈仍為
  缺口 26）。**G8.4 跨平台已有 Windows + Linux 兩平台真實執行**
  （GAP-119 自 PARTIAL 收斂為 VERIFIED-on-2-platforms）。
- **M9（完成，VERIFIED 雙平台）**：對抗性測試，超出自撰語料與單一
  構造案例。200 隨機事件風暴下 `state` 恆等於日誌末筆 `toState`
  （零狀態分裂）、封存態拒絕回滾；帳本逐位元組截斷掃描——每個切點
  必為**硬拒絕**或**合法記錄邊界前綴**（無第三類「短真」）；rollback
  到同一快照三次冪等；三次弄髒後 restore 皆收斂同一 tree digest。
  **Phase 2.5 對抗性擴充（GAP-114 收斂）**：
  (1) 隨機 kill 注入 100 次——子行程依**真實帳本 append 協定**（逐位元組
  寫 record → LF → 錨點）在小隨機 deadline 被 timeout 真殺，復原必落在
  `{rsClean, rsTornTailRepaired, rsAnchorStaleRepaired, rsAnchorMismatch,
  rsBlocked}` 且排除「interior 損壞被修復」的假通過；復原後帳本
  `verify()` 與 `checkAnchor()` 內部一致。實測（時序非決定、分佈逐次
  變動）：Windows `clean≈80/stale≈6/torn≈14/mismatch 0/blocked 0`、
  Linux `clean≈90/stale 0/torn≈10/blocked 0`，`committed>0`。
  (2) 200 round 排程器隨機事件風暴（含 `ekFail`，觸發真依賴連坐）逐步行
  檢查不變式 S1–S4：ready/running/verifying/repairing/verified 必有全部
  前驅已 verified、被 invalidate 者必為終態、每任務事件鏈不斷裂。
  (3) 帳本敵意輸入（換行、引號+brace、UTF-8 漢字/é/✓、tab+尾隨空白、
  5KB 長字串）逐位元組往返一致；executed 無 output digest 於寫入前被
  `SchemaViolation` 拒絕且檔案零變動；記錄對調視為硬篡改。
- **M10（完成，VERIFIED 雙平台）· Phase 3 · Step 1：工作區與帳本命名空間隔離**
  （`workspace.nim`）：此前每個 run／測試計算**固定**帳本路徑（如
  `out/m3/fsm-rollback.ledger.jsonl`）；兩個 run 碰同一物理檔——最尖銳的是
  Windows 與 WSL 共用 `/mnt/c` 掛載——各自 `removeFile`＋`open` 同一條鏈再
  `append`，產生兩筆 `seq==0` 與斷裂雜湊鏈（`LedgerTampered: seq gap/reorder
  at index 1`）。命名空間根除這整類碰撞：每個 run 擁有可辨識唯一目錄
  `<baseRoot>/<label>/<token>/`（token = `<osTag>-<pid>-<counter>`，內嵌
  `osTag` 使兩宿主即使 PID 相同也必落在不同命名空間），唯一帳本
  `evidence.jsonl` 與獨佔 bind guard `.ns.lock`；`openWorkspaceLedger`
  未綁定即拒開（`SchemaViolation`）。`test_m10_namespace.nim` 以反例驅動：
  先重現「共用路徑 seq-0 複製」必被 `openLedger` 拒絕，再證明機制擋下；
  **真並行**以本二元檔自重入 `--ws-writer` 子行程實測——4 真子行程寫 4 命名
  空間各 25 筆全數完好、5 真子行程爭同一命名空間恰 1 勝 4 拒
  （`O_EXCL`／`CREATE_NEW` 原子性）且帳本完好，兩平台各自全綠。同步補齊
  **POSIX inter-run 獨佔鎖**（`runControlledPosix` 加 `.prometheus/.lock`
  `O_CREAT|O_EXCL`，與 Windows `CREATE_NEW` 對等；`test_prometheus.nim` 之
  鎖測試由 windows-gated 改為雙平台），收斂 GAP 1(b)。**再補強（對齊「執行身分
  單一同源＋path jail」架構重點）**：`Workspace` 由同一 `<label>/<token>` 身分
  推導帳本 `evidence.jsonl`、快照檔 `snapshots.jsonl` 與暫存工作區 `scratch/`
  三條 durable 路徑（杜絕「一身分寫帳本、另一身分寫 scratch」），並以 executor 的
  `isUnderRoot`（非自製前綴比對）在**建構期**檢查命名空間落在宣告 `fs_root` 內，
  `scratchWorkdir()` 取用時再查一次且未綁定即拒；`test_m10_namespace.nim` 增 4 項
  （單一同源、scratch jail、逸出 `fs_root` 建構期拒絕反例、未綁定不得取 scratch），
  全套 12 項。殘留：path jail 為字串前綴比對（symlink/canonical 待補，見缺口 29）；
  鎖生命週期與跨宿主限制見缺口 28。
- **M11（完成，VERIFIED 雙平台）· Phase 3 · Step 2：HTN 任務圖與排程／FSM 因果
  閉環**（`orchestrator.nim`）：把 `planner.nim` 的階層拆解／依賴／里程碑結構、
  `scheduler.nim` 的就緒與連坐、`fsm.nim` 的唯一合法轉移綁成**單一因果主線**。
  `orchestrator.nim` 為唯一協調層：`newOrchestrator` 先 `validatePlan`（拒絕
  cycle/malformed）再把每個 plan 節點物化為一個 `Machine`，plan-edge 以
  distinct `(src,dst)` 折疊為排程依賴（precondition 邊記為 control）。規則
  R1–R6（每條在 `test_m11_orchestrator.nim` 有反例）：**R1** planner 永不改狀態
  （`assertPlanUnchanged` 以 plan digest 前後比對機器查核）；**R2** READY 僅由
  scheduler 的依賴閘門釋放（呼叫者直接 `ekRelease` 被 `GuardDenied` 拒）；**R3**
  `tsFailed` 非終態、可 `ekRetry` 重開、且永不滿足下游依賴（只有 `tsVerified`
  放行），故「僅失敗」的上游不可能被下游誤判為已完成；**R4** 終結須顯式
  `onTerminal(id, ok)`——`ok=false` 先 `ekAbort` 再經 scheduler 連坐，每個後代
  記可稽核 cause；**R5** milestone（compound 節點）以結構性 attestation（已驗證
  輸入集的 digest）自動閉合、不得被手工驗證；**R6** 深度／節點數／預算超限由
  `decompose` raise `BudgetExceeded`，**完整中止、不留殘缺子樹入可調度圖**。
  `test_m11_orchestrator.nim` 7 個 suite（`HTN-MATERIALIZE/GATE/BUDGET/FAILED/
  RETRY/CASCADE/MILESTONE/DETERMINISM` 證據標記）於 Windows amd64 與 Linux
  （WSL Ubuntu）各自全綠；全套擴為 16 套。誠實極限：orchestrator 證明因果**順序**
  健全，不證明 HTN 分解本身正確（GAP-002），且它不執行引擎——primitive 僅在
  呼叫者提供真實 attestation 時推進。
- **M12（完成，VERIFIED 雙平台）· Phase 3 · Step 3：IrSpec 約束／缺口／衝突
  硬閘門接入**（`gate.nim`）：把先前**各自為政**的四種訊號——IrSpec 的
  `gaps`／`conflicts`（`analyzeIrSpec`）、Z3 的 sat/unsat/unknown/error、
  Prolog 的 closed-world UNSAT 與 BLOCKED、以及 Evidence Ledger——收斂成**單一
  admission 判定**。核心規則 `traceableEvidence(l, subject, inputDigest, verdict)`
  ：一筆聲稱通過（sat）**只有**當帳本存在一條 `(a)` 同 subject、`(b)` 為 executed
  狀態、`(c)` 有 outputDigest、`(d)` 帶期望 verdict、`(e)` 綁同一 engine input
  digest（連動 IrSpec 身分）的條目時才可追溯；否則回 -1。`admit` 先 **MERGE**
  呼叫者既有的 gaps／conflicts（不丟失）再 `analyzeIrSpec`，據此判 gaps／硬衝突／
  engine 不足數，並逐 claim 裁決：sat→`traceableEvidence`（無則 `gbUnbacked`）、
  unsat→`gbUnsat`、unknown/error→`gbUndetermined`；任何 block 即 `gdBlocked`。
  `issueTicket` 僅在 `gdAllowed` 時發票，票面綁 `specDigestOf(spec)`；`requireAdmission`
  在 spec rev 不符即 raise `AdmissionDenied`。反例保證 **G1–G4**（每條在
  `test_m12_gate.nim` 有反例）：**G1** unknown（含 timeout／undecidable）絕不當
  sat；**G2** sat 無可追溯 `evidenceSeq` 一律拒（並含「同 subject 但異 engine input
  digest」不可追溯反例）；**G3** gaps／硬衝突／unsat／undetermined 於**合成或執行
  之前**阻擋；**G4** ticket 綁確切 spec digest，換 rev 即 `AdmissionDenied`。
  另提供 FSM 橋接 `evidenceGateFor(l, claims)`：`VERIFY_PASS` 的 attestation 須為
  一真實且可由已准入 sat claim 追溯的 `evidenceSeq`，結構性／捏造者一律拒（接
  `fsm.nim` 的 `EvidenceGate`）。`test_m12_gate.nim` 13 項（10 suite，`GATE-CLEAN/GAPS/
  CONFLICT/UNSAT/UNKNOWN/TIMEOUT/UNBACKED/DIGEST/INCOMPLETE/TICKET/FSM/
  DETERMINISM` 證據標記）於 Windows amd64 與 Linux（WSL Ubuntu）各自全綠；全套
  擴為 17 套。誠實極限：gate 只依**餵入的訊號**裁決，它**不自行跑引擎**，也不證明
  HTN 分解本身正確（GAP-002）；把 `requireAdmission` 正式接入 controlled-execution
  入口留待 Step 4（屆時帳本貫穿全鏈），FSM 層橋接 `evidenceGateFor` 現已可用
  （見缺口 31）。
- **M13（完成，VERIFIED 雙平台）· Phase 3 · Step 4：admission 票證正式接入受控
  執行入口**：為讓 `executor.nim` 能**強制**准入而不 import `gate`（否則形成
  `gate → engine_z3 → executor` 循環），把票證型別與守衛**下沉**到全新低階模組
  `admission.nim`（`GateTicket`／`AdmissionDenied`／`newAdmissionDenied`／
  `specDigestOf`／`requireAdmission`）；`gate.nim` 改為 `import ./admission`＋
  `export admission`，`issueTicket` 仍只對 `gdAllowed` 發票並綁 `specDigestOf(spec)`。
  新增兩個**已准入入口**：`executor.runAdmitted(spec, ticket, irSpec)` 在**建立任何
  行程之前**要求合規票證；`sandbox.compileAndTest(a, units, cfg, ticket, spec)` 准入
  overload 在 **materialise／compile／run 之前**要求合規票證。無票（`digest` 空）、
  未發票或錯 spec rev 一律 raise `AdmissionDenied` 且**不建立行程、不寫任何檔案**。
  分層刻意保留：`runControlled`／3-arg `compileAndTest` 仍是 raw primitive——Z3／
  Prolog 證據生產者**必須在 admission 存在之前**執行，故 jail primitive 與已准入
  入口分層。反例保證在 `test_m13_admission.nim`（`M13-EXEC-DENY/MISBIND/OK`、
  `M13-SBX-DENY/OK`）：**E1** 未發票 → 拒且 `workdir` 從未建立；**E2** 跨 rev 票證
  → 拒且無工作目錄；**E3** 對 ALLOWED gate 發票後真跑（`esCompleted`＋stdout 落地）；
  **S1** 無票 → 准入版 `compileAndTest` 拒且沙箱根目錄未建立（未寫任何檔）；**S2**
  已准入 ticket → 沙箱真編譯＋差分通過。於 Windows amd64 與 Linux（WSL Ubuntu）各自
  全綠；全套擴為 18 套。誠實極限：票證為**結構性**比對（`specDigest`）、**非簽署**
  ——持正確 spec digest 的手工偽票仍可通過；Ed25519 簽章硬化列入缺口 31 殘餘項。
- **M14（完成，VERIFIED 雙平台）· Phase 3 · Step 5：雙平台可重現軌跡**：Phase 3
  五步走計畫之**最後一步**。此前 FSM 事件鏈（`fsm.nim`）把 wall-clock（`ts`）折入
  事件雜湊、證據帳本（`ledger.nim`）把 `started_unix_ns`／`duration_ns`／env 指紋／
  run 身分／tool 版本折入 entry 雜湊——故**原始鏈雜湊是平台相關的**：同一邏輯執行在
  Windows 與 Linux 產生不同鏈雜湊（這對防篡改是正確的，對跨宿主比對無用）。
  `trajectory.nim` 定義「軌跡」＝一次執行的**平台無關投影**：`stepsOf(Machine)` 抽出
  狀態轉移序列（kind／from／to／payload），`evidenceOf(Ledger)` 抽出證據語意鏈
  （subject／kind／status／verdict／input/output digest／gaps），`stepsChainDigest`／
  `evidenceChainDigest` 為**正規化雜湊鏈**（仍可偵測重排與任一欄位變動，但無時鐘），
  `trajectoryDigest` 綁定二者與 task 身分，`compareTrajectories` 以**語意**比對並
  **指名首個分歧**，`trajectoryReport` 產出可稽核文件（不變量軌跡 digest ＋
  per-platform 可重現建置雜湊並列）。反例測試 `test_m14_trajectory.nim` 共 8 項
  （3 suite，`M14-NOISE-CLOCK/NOISE-TIME/SENS-PAYLOAD/SENS-VERDICT/SENS-ORDER/
  TRAJ-REAL/BUILD-REPRO/REPORT` 證據標記）雙向保證：**雜訊免疫**——把同一事件腳本的
  全部 `ts` 注入偏移並重鏈後，`verifyLogChain` 仍真、`headHash` **改變**（時鐘確在原始
  雜湊中）而 `trajectoryDigest` **不變**；帳本時間／env／tool 版本差異使 `entryHash`
  改變而 `evidenceChainDigest` 不變。**語意敏感**——改 payload、改 verdict、改順序
  任一必使對應雜湊改變。**真實閉環**：一個經 `admit`→`issueTicket`→`runAdmitted`
  的**真實**受控執行（確定性 child 以 `sys.stdout.buffer.write` 輸出平台一致的位元組）
  落帳為真實 evidence entry，FSM 經「真實 executed 且帶 output digest 的證據閘門」
  達 `tsVerified`，`trajectoryOf` 產出軌跡。**跨平台實證**：`TRAJ-HASH[windows]` ＝
  `TRAJ-HASH[linux]` ＝ `93d90756…`（逐位元相同），`STEPS-HASH`
  （`6344cfc1…`）與 `EVID-HASH`（`32d58e98…`）亦兩平台相同；可重現 `BUILD-HASH`
  （Windows `3594c2b7…`／Linux `b164fd52…`）為 per-platform 並列，**不以建置雜湊
  冒充不變量**。於 Windows amd64 與 Linux（WSL Ubuntu）各自全綠；全套擴為 19 套。
  **Phase 3 五步走（S1 命名空間隔離／S2 HTN×FSM 因果閉環／S3 IrSpec 硬閘門／
  S4 admission 接入受控執行／S5 雙平台可重現軌跡）至此全部完成。** 誠實極限：投影
  只保證**基礎設施自身發出**的雜訊被剝除；若呼叫端把宿主路徑／OS tag 注入 payload
  即重新引入雜訊（見缺口 32）。

## 8. 誠實缺口清單（目前 NOT_EXECUTED / UNVERIFIED）

1. posix 執行路徑（osproc fallback）**已於 Linux 實測（隔離與回收）**：
   逾時殺行程、`poDaemon`+`killpg` 行程樹連坐、path jail 越界攔截、
   env 白名單、輸出 digest 落 jail 皆通過。**未解**：(a) mem/cpu
   配額無核心強制機制，`cpu_ms`/`mem_bytes` 一律列入 `unverifiedQuotas`，
   待 setrlimit/cgroup 介面卡落地並實測；(b) **已收斂（Phase 3·S1）**：
   POSIX 已補 inter-run 獨佔鎖（`.prometheus/.lock` `O_CREAT|O_EXCL`，與
   Windows `CREATE_NEW` 對等），雙平台實測第二並行 run 被拒
   （`esSpawnFailed`＋`termReason` 含 "locked"）；鎖生命週期與跨宿主限制
   見缺口 28。
2. `peakMemBytes` 語意：Windows PeakJobMemoryUsed 與 commit
   上限口徑不同（實測可高於配額值）——配額生效與否以行為
   證據判定，peak 僅作趨勢參考。
3. 環境變數區塊排序為 ordinal；Windows 要求 case-insensitive
   排序——ASCII 鍵下等價，非 ASCII 鍵待補強。
4. 子行程 stdin 為 NULL（無輸入管道）；需要 stdin 的引擎
   介面卡須先擴充 STARTUPINFO/pipe 機制。
5. ledger 檔案遭「合法前綴截斷」時鏈仍自洽——完整性依賴
   head-hash 與外部錨點比對，待 M4 補強。
6. 語意衝突偵測目前為結構層（未知引用/降級嘗試/重複 id）；
   領域語義矛盾（如兩條 hard 約束邏輯互斥）由推理層寫入
   `conflicts[]`，IR 層不猜。
7. scheduler 的「上游重試成功後下游復活」語意：下游一旦被
   連坐中止即終態，復活需新版本任務——已定案並測試，
   若要支援自動重排需另立契約。
8. oracle（Python）與 Nim 核心為同一契約的兩個實作；
   scheduler/IR 目前僅 Nim 側實作，oracle 未鏡像——
   差異已記錄，後續若要跨語言一致性需補 oracle 版。
9. 語意失真邊界目前只有結構層把關；需求層「模糊→釐清」流程
   （BLOCKED 事件的實際驅動者）待上層編排定義。
10. M3 的 z3 走 Python 綁定（本機無 z3 CLI）：工具指紋含 Python 與
    site-packages，換環境即不同工具鏈（GAP-104）；已列入交付指紋。
11. M3 不轉譯 soft 約束：含 soft 的規格只能部分求解，`skipped`
    已寫入證據 gaps，不靜默丟棄（GAP-105）。
12. M3 僅支援 Int/Bool/Real 的無量詞項；arrays / bit-vector /
    string / 量詞一律 refusal，不approximate（GAP-106）。
13. M3 的時間與 peak memory 僅為趨勢數據，不構成 containment 證明
    （沿用缺口 2），配額是否生效以行為證據判定。
14. 藍圖 v0.2 記載「39 項測試全過」，實際宣告為 37 項
    （37 OK / 0 FAILED）——舊計數有誤，已於 v0.3 更正。
15. 帳本錨點為本機檔案：帳本與錨點若同時被截斷仍無法察覺；
    離機見證留待 M8（GAP-108）。
16. **Prolog 供應狀態（Windows vs Linux）**：Windows host 已安裝
    SWI-Prolog，M4.2 正向推導已實證（見缺口 17）。**Linux host 仍無
    任何 Prolog**（swipl / scryer-prolog / gprolog / trealla / yap
    全無）：該平台 M4.2 維持誠實降級（缺席 executable →
    `esSpawnFailed`、閘門 false、缺口具名），不得以自製求解器冒充。
17. GAP-109（**Windows 已收斂；Linux 未解**）：Windows 上
    `test_m4_prolog.nim` 正向案與 `test_m4_routing.nim` 雙引擎仲裁
    已以真實 swipl 通過（見 §7 M4.2）。Linux 上正向推導仍
    NOT_EXECUTED——再評估：於該平台安裝 SWI-Prolog 後跑同一正向案。
18. GAP-110：M5 衝突語料由規則作者自撰，recall 1.00 只描述該語料，
    不是英文/中文的一般召回率。再評估：獨立標註語料 ≥ 200 句。
19. GAP-111：M5 文法僅英中關鍵詞；無代詞消解、無巢狀子句、無小數、
    無單位換算。超出即拒絕。再評估：出現真實需求語料。
20. GAP-112：句子切分把小數點與縮寫點視為句界，`3.5` 會被切開；
    已知且已用拒絕行為兜住。再評估：需要支援小數時改用詞法掃描。
21. GAP-113：capability 分權是**同一行程內的執行期守衛**（nonce +
    store），不是 OS 權限邊界；能改記憶體的程式碼可繞過。
    再評估：需要跨行程權責隔離時改用獨立 verifier 服務。
22. GAP-114（**已收斂，雙平台**）：`test_m9_chaos.nim` 隨機 kill 注入
    100 次——子行程依**真實帳本 append 協定**（逐位元組寫 record →
    LF → 錨點）在小隨機 deadline 被 timeout 真殺，復原結果必為 honest
    狀態之一，且復原後帳本 `verify()`／`checkAnchor()` 內部一致
    （Windows `clean≈80/stale≈6/torn≈14`、Linux `clean≈90/torn≈10`，
    `committed>0`）。**殘留**：(a) kill 點由 OS 排程時序決定而非逐位元組
    強制，分佈逐次變動，不保證覆蓋每個 byte offset（逐位元組覆蓋仍由
    截斷掃描提供）；(b) 「帳本與錨點同時被截斷」的本地盲點仍存在
    （見缺口 8，需異機見證）。
23. GAP-115：快照只保留到最後一次 `saveSnapshots`；兩次快照之間的
    工作會在崩潰時遺失，且不做推測性重建。再評估：需要更細粒度時
    改為每次狀態轉移落盤（成本待量測）。
24. GAP-116（**已收斂，雙平台**）：M6 候選已在隔離沙箱通過
    `test_m6_exec.nim` 的**真編譯 + 真差分執行**；語法錯＝編譯失敗
    零交付、語意不符由差分抓出。**殘留**：差分護欄覆蓋的輸入空間
    有限，不等於函式全定義域正確（合成「對」才是證明，見 GAP-110
    同類限制）。
25. GAP-117（**已收斂，雙平台**）：`test_m7_repair.nim` 已在真實
    fixture repo 演練完整「定位→改碼→重跑→失敗回滾」閉環，
    tests tree 不可變守衛在寫入前生效、全失敗則逐位元還原。
    **殘留**：fixture repo 為小型自撰專案，未在外部真實專案演練。
26. GAP-118（**已收斂至兩平台單 target**）：Windows 加
    `-Wl,--no-insert-timestamp` 後兩次皆 `78652a16…`（161,622 bytes）；
    Linux（ELF 無連結時間戳）兩次皆 `41c6525a…`。兩平台各有配方與
    雜湊，不互相推論。**仍只測一個 trivial target 與各平台預設連結器**。
    再評估：多 target、多工具鏈各兩次。
27. GAP-119（**已收斂，2 平台**）：G8.4 於 Windows amd64 與 Linux
    （WSL Ubuntu）各取得真實執行（v0.8 起 15 套全綠）與二進位可重現雜湊。
    **殘留**：macOS 未測；兩平台之差異（POSIX 無硬配額、inter-run 鎖已於
    Phase 3·S1 補齊）已逐項標記於缺口 1，不以一平台推論另一平台。
28. **新增（Phase 3·S1）：命名空間鎖的跨宿主與 stale 生命週期限制**。
    `workspace.nim` 的 bind guard（`.ns.lock`）與 executor 的 workdir 鎖
    （`.prometheus/.lock`）同為**本機檔案系統鎖**（獨佔建立），權威範圍僅限
    **同一 host/kernel 上的協作行程**。跨 Windows↔WSL 共用 `/mnt/c` 掛載時，
    兩核心各自維護鎖狀態，該鎖**不是跨宿主互斥鎖**——跨宿主隔離改由 token
    內嵌的 `<osTag>` 保證（永遠落在不同命名空間），**不支援兩宿主對同一命名
    空間並寫**。此外，寫入者若崩潰會留下 stale `.ns.lock`：自動 token 因含
    `(os,pid,counter)` 每次唯一故不受影響；僅當呼叫端**重用顯式 token** 時需
    由操作者清理，與 executor workdir 鎖同生命週期。再評估：需要真正的跨宿主
    互斥或崩潰後自動回收時，改用具心跳租約的鎖（lease）或 OS 級具名互斥體。
29. **新增（Phase 3·S1 補強；Phase 4·C 部分收斂）：path jail 字串前綴＋canonical 複檢**。
    `executor.isUnderRoot` 先以 `absolutePath().normalizedPath` 做字串前綴快篩，
    **Phase 4 起加第二道 canonical 複檢**：路徑存在時以 `canonicalPath` 解析
    全鏈 reparse point（Windows 用 `GetFinalPathNameByHandleW`，可解析巢狀
    junction/symlink；POSIX 以 `expandSymlink` best-effort），解析結果必須仍
    落在解析後 root 之內。反例 `test_prometheus.nim`「junction escape caught by
    canonical jail check」以真實 `mklink /J` 證明：jail 內指向外部的 junction
    被 `esPathViolation` 攔截。**殘餘**：尚未存在的路徑無法 canonical 化（沿用
    字串判定）；POSIX 端 expandSymlink 對非連結路徑行為依平台而異，僅
    best-effort。
30. **新增（Phase 3·S2）：orchestrator 證因果順序、不證分解正確，也不執行引擎**。
    `orchestrator.nim` 保證的是**單一因果主線的順序健全**（R1–R6）：planner 結構
    不可被改、READY 只由依賴閘門釋放、`tsFailed` 非終態、終結連坐可稽核、milestone
    結構性閉合、超限完整中止。其**不**主張：(a) HTN 分解本身「對」（分解正確性仍屬
    GAP-002，需上層規劃品質證明）；(b) 任何引擎被執行——primitive 節點僅在呼叫者
    提供**真實 attestation** 時才經 `applyPrimitive` 推進，orchestrator 不內建引擎；
    (c) 自動重排——下游一旦被連坐中止即終態，復活需新版本任務（沿用缺口 7）。
    再評估：需要規劃正確性保證時，於分解後加獨立可滿足性／目標達成檢查並入帳；需要
    自動重排時另立契約。
31. **新增（Phase 3·S3）：admission gate 不自行跑引擎，執行入口尚未貫穿准入票**。
    `gate.nim` 的 `admit`／`traceableEvidence` 只依**餵入的 claims 與帳本**裁決：它
    (a) 不自行呼叫 Z3/Prolog（引擎執行仍由 `engine_z3.nim`／`engine_prolog.nim` 負責，
    gate 只審其入帳結果）；(b) 不證明 HTN 分解本身正確（沿用缺口 30 與 GAP-002）；
    (c) `requireAdmission(GateTicket, spec)` 目前為可呼叫的**契約**，但**尚未**強制
    掛進 controlled-execution 的入口（`executor.nim`／`sandbox.nim` 尚未在 spawn 前
    要求合規票證）——此綁定列入 **Phase 3 · Step 4**，屆時帳本與票證一併貫穿
    execute→synth→sandbox 全鏈。現階段 FSM 層已可透過 `evidenceGateFor` 橋接，將
    准入結果轉為 `evidenceGate` 並拒絕結構性 attestation。再評估：Step 4 完成後，於
    入口處對「無票即 spawn」加反例測試並收斂本缺口。

    **→ (c) 已收斂（Phase 3·S4，M13）**：`requireAdmission` 已硬掛進受控執行入口
    ——`executor.runAdmitted`（spawn 前）與 `sandbox.compileAndTest` 准入 overload
    （materialise／compile／run 前）；票證型別與守衛下沉至低階 `admission.nim` 以
    避開 `gate→engine_z3→executor` 循環，帳本與票證貫穿 execute→synth→sandbox 全鏈。
    反例 `test_m13_admission.nim`（`M13-EXEC-DENY/MISBIND/OK`、`M13-SBX-DENY/OK`）證明
    「無票／錯 rev 即拒且不建立行程、不寫任何檔」。**殘餘（未解）**：票證為**結構性**
    比對（`specDigest`）、**非簽署**——持正確 spec digest 的手工偽票仍可通過；Ed25519
    簽章硬化待後續。FSM 層 `evidenceGateFor` 橋接亦已可用。
32. **新增（Phase 3·S5）：軌跡投影只涵蓋基礎設施自發雜訊；建置雜湊僅單一 target**。
    `trajectory.nim` 保證剝除的是**基礎設施自身發出**的跨宿主雜訊（FSM 事件
    `ts`、帳本 `started_unix_ns`／`duration_ns`／env 指紋／run 身分／tool 版本），
    故不變量軌跡 digest 於 Windows/Linux 逐位元相同（`93d90756…`）。其**不**主張：
    (a) 呼叫端若把宿主路徑／OS tag 注入事件 payload 或證據 subject，即**重新引入**
    平台相關性而破壞不變量——投影只保證「自身」雜訊被剝除，不保證任意 payload 的
    平台無關；(b) 可重現 `BUILD-HASH` 仍只測一個 trivial target 與各平台預設連結器
    （沿用缺口 26 殘留），且**不以建置雜湊冒充決策不變量**——兩者並列而非替代。
    再評估：需要跨 target／多工具鏈建置可重現性時，擴充 `test_m14_trajectory.nim`
    的 build 案例矩陣；需要保證呼叫端 payload 平台無關時，於軌跡層加欄位白名單或
    雜訊欄位宣告契約。

---

## 9. Phase 4：真實端到端閉環落地與外部硬阻塞解鎖（v0.13）

P4 不新增抽象層，只把仍停在「契約／結構層」或「外部條件受限」的環節推向真實
編譯、測試、修復、回滾與證據留存閉環。四子階段依序驗收。

### P4-A：合成產物真編譯／真測試／零半成品 — VERIFIED（Windows）

`synth_loop.nim` 把 M6 沙箱包成**受控契約**：每個候選在
`workspace.nim` 命名空間隔離目錄內跑真實 compile＋differential test 兩步
ExecSpec（逾時／記憶體／CPU 上限入 ExecSpec），工具鏈版本先 probe 再入帳。
失敗路徑全部實測：

- 語法錯／型別錯 → `sloCompileFailed`，workspace 整體搬入 quarantine
  （含被拒產物的 tree digest），`acceptedFiles` 為空；
- 測試斷言失敗 → `sloTestFailed`，同上隔離；
- 子行程不終止 → `sloTimeout`；爆記憶體配額 → `sloOverQuota`；
- 上游 synth 已中止 → `sloRefused`，不 materialise 任何檔；
- `synthLoopCanMarkVerified` 要求「帳本閘門 ∧ compile 過 ∧ test 過 ∧
  工具鏈已 probe ∧ 無 quarantine 紀錄」——任一不成立即關。

`test_p4a_synth_loop.nim` 10 項全綠（含 gate-closed 兩個反例）。

### P4-B：真實專案修復與回滾 — VERIFIED（Windows）

沿用 M7 `repair_loop.nim`＋`test_m7_repair.nim`（5 項）：真實 fixture repo
上演練「跑測試定位失敗→快照→候選修補→重跑→收斂或逐位元還原」。守衛：
spec tree 與 tests tree 前後 digest 比對，動到即中止；restore 必須重現
snapshot digest 否則大聲中止；全失敗則 tree 還原＋FSM/帳本一致。
殘留誠實標記：fixture 為自家樣本，未在外部真實專案演練（GAP-117 殘留）。

### P4-C：外部引擎與跨平台實證 — PARTIAL

- **SWI-Prolog**：`C:\Program Files\swipl\bin\swipl.exe` 實際存在，
  `probeProlog` 的知名安裝路徑命中；P4-D 端到端以真實
  `ancestor(tom,X)` 推導（2 組解）取證通過閘門。Z3 執行檔仍缺 →
  `esSpawnFailed`＋具名缺口，未假裝。
- **path jail 補強**：`executor.isUnderRoot` 加 canonical 複檢——
  Windows `GetFinalPathNameByHandleW` 解析全鏈 reparse point，
  `mklink /J` junction 逃逸反例實測被 `esPathViolation` 攔截
  （`test_prometheus.nim` P4-C 案例）。殘餘：不存在路徑無法 canonical
  化；POSIX expandSymlink 僅 best-effort（缺口 29 已改寫）。
- **跨平台**：本輪實測僅 Windows amd64；Linux/POSIX swipl、Z3、
  Job Objects 對應物維持原狀標記，未宣稱收斂。

### P4-D：端到端證據鏈整合與介面前置凍結 — VERIFIED（Windows）

新模組 `observe.nim`：`observationReport` 輸出凍結唯讀契約
`prometheus.observation/1`——tasks[]（id/state/milestone/invalidated/preds）、
ledger（entries/head/verify_ok）、gate（decision/block_reasons）、
ir（gaps/conflicts/has_hard_conflicts）、trajectory 三層 digest、
overall（verified|blocked|gap|unverified）＋reasons[]。
介面層只讀此文件，不得繞過。

`test_p4d_e2e.nim` 5 項全綠：

1. **全鏈實跑**：IrSpec→analyzeIrSpec→真 SWI-Prolog 查詢入帳→
   `admit`→`issueTicket`→`planAndBuild` HTN 排程→`runAdmitted`
   真 python 子行程→帳本→驅動全部 primitive 至 VERIFIED→
   trajectory→observation `overall=verified`（digest
   `4c9048f2…`，屬本次執行實測值）。
2. **重現性**：同邏輯證據序列（僅時鐘/env/runId 不同）產生相同
   trajectory digest。
3. **blocked**：gate 拒絕＋ir gaps → `overall=blocked`，reasons 帶出。
4. **竄改**：帳本檔案被改 → `verify_ok=false`、`overall=unverified`
   ——竄改被呈現，不被美化。
5. **未完成**：任務未全 VERIFIED → 不得為 verified。

### P4 殘留缺口（誠實登記）

33. **P4-C 殘留**：Z3 執行檔未裝（BLOCKED，解鎖條件＝安裝 z3 並
    將 driver 指向）；POSIX Prolog 路徑未實測；canonical jail 對
    「尚未存在的路徑」仍靠字串判定。
34. **P4-D 殘留**：`prometheus.observation/1` 已凍結欄位但尚無版本
    協商／消費端；票證仍為結構性比對非簽章（沿用缺口 31 殘留）；
    端到端僅 Windows amd64 實測，跨平台軌跡一致性未在 P4 重驗。
35. **P4-B 殘留（P5-A 已部分收斂）**：修復演練仍為自家 fixture repo；
    但候選修補**不再由呼叫端腳本提供**——P5-A `repair_search.nim` 已能
    從失敗輸出×規格×原始碼自行診斷與產生候選（見 §10）。殘留：規則
    家族有限、無 AST／型別推論（GAP-124/125）。

---

## 10. Phase 5 第一批：自主修復搜尋與多模組合成（v0.14）

本批只做藍圖建議順序的第一組（方向三 + 方向二），不與其餘四方向同時開工。
兩者都完全留在符號／規則／形式化與受控執行的世界：沒有大模型、沒有外部
API、沒有假模擬；任何未跑過的路徑仍是 `NOT_EXECUTED`／具名缺口。

### P5-A：規則驅動自主修復搜尋 — VERIFIED（Windows）

新增 `repair_search.nim`，把 M7 從「守衛很硬、但候選靠外部給」推進到
「自己定位、自己產生受限候選」：

1. **locate**：對真實 fixture 跑一次真測試；未執行或已通過都如實回報
   （`NO_FAILURE`），不進入修補。
2. **diagnose**：只讀三種真實產物——失敗輸出、規格文字、原始碼。以
   `splitComment` 剝除註解後再判斷結構（避免把 `# BUG: nil` 當成已守衛），
   產生具名診斷。
3. **propose**：四條**宣告式改寫規則**，每條都計算新內容而非套固定字串：
   - `r-upper-clamp`：規格 `min(<expr>, <bound>)`、原始碼回傳裸算式；
   - `r-lower-clamp`：對稱的 `max(<expr>, <bound>)`；
   - `r-zero-divisor-guard`：規格宣告零除數回退值、原始碼 `div`/`mod` 無守衛；
   - `r-nil-guard`：規格宣告 `nil`／空值與回退字面值、原始碼對 ref object
     參數直接解參考。
   候選以 `(分數, 規則 id, 路徑, proc)` 確定性排序、去重，並受
   `maxCandidates` 預算約束。
4. **verify / rollback**：候選直接交給既有 `runRepairLoop`——spec/tests
   不可變守衛、真編譯、真測試、需連兩次通過，全失敗則 tree 逐位元還原。
5. **evidence / gate**：帳本寫入 `repair.diagnose`、每個 `repair.candidate`、
   `repair.outcome` 與每次真測試；`repairSearchGatePasses` 需同時具備
   「有診斷 ∧ 有候選 ∧ 終態 REPAIRED」，`repairSearchCanMarkRepaired` 另需
   基礎帳本閘門。

`test_p5_repair_search.nim` 7 項全綠：三類缺陷各自在真實 fixture 修好並
通過迴歸；規格推導候選無法滿足凍結測試時（`repair_repo_mismatch`）逐位元
回滾且閘門關閉；無規則可用與已滿足規格皆零候選；同輸入同排序／同 digest；
候選預算 0 時不落任何 patch。

### P5-B：多函式／多模組合成 — VERIFIED（Windows）

新增 `synth_plan.nim`，在 M6 契約與 P4-A 受控編譯之上補「規模與結構」：

- **骨架展開**：每個 `requires` 以獨立 early-return 分支輸出（合取式拆分），
  不再是一條不可讀的大式子；
- **邊界檢查自動補齊**：模組可宣告 `domain(param, lo, hi)`，產生器同時把
  兩個界線項寫進 emitted guard **與** 差分參考契約（宣告式，不是推測）；
- **多模組協作**：`imports` 做拓撲排序，產出多檔案；聚合器實際呼叫依賴模組
  的 exported guard，參考側以**契約合取展平**（依賴契約 + 自身 + domain）
  驗證，兩邊都由真差分測試比對；
- **精確中止**：環、未知 import、未綁定 unit、重複符號、型別衝突、預算、
  空計畫、未解析變數、無 int 參數——每種具名且**零檔案**，並由既有
  `validateArtifact` 複驗沒有半成品。
- `SandboxConfig.moduleMode` 新增（預設 false，不影響舊路徑）：多模組時
   harness 以 `import` 而非文字 `include` 載入每個模組。

`test_p5_synth_plan.nim` 5 項全綠：拓撲順序、依賴 import、跨模組呼叫、
domain 邊界輸出、七種中止零檔案；Nim 與 Python 兩後端皆真編譯＋差分通過，
且帳本閘門僅在真通過時開啟。

### 本批誠實缺口（新增登記）

36. **GAP-124**：修復規則家族有限（4 條），文字級診斷、無 AST／型別
    推論；規則未描述者一律 `NO_CANDIDATE`，不做近似修補。
37. **GAP-125**：排序分數是宣告式啟發（規則特異性 + 補丁行數），不是
    學習或統計策略；只保證同輸入同排序。
38. **GAP-126**：多模組組合語意是**契約合取**（共享參數名），不是通用
    連結器／型別推論；「合成」是結構化建構而非程式搜尋。邊界 domain 由
    呼叫端宣告，不自動推導。
39. 兩套新測試目前僅在 **Windows amd64** 實跑；Linux/macOS 未重跑，
    不以單一平台推論其他平台（沿用缺口 27／34）。

## 11. Phase 5 第二批：語意入口、雙引擎協同、單一端到端（v0.15）

本批一次補齊「可做介面」的兩塊核心短板，並只守一條整合閉環；沒有動
方向五（macOS／POSIX 配額）與方向六（介面檢視器）的範圍。

### P5-C（一）：真實語意入口（`lang_context.nim`）— VERIFIED

基礎 `lang.nim` 的鐵律不變：單句無法決定代名詞就拒絕。新增的是「宣告式
上下文層」：

1. **跨句指涉**：句首 `it/it its/they/their/其上限/其下限/其值` 只有在
   **前 3 句的主體集合恰為 1** 時才解析；0 或 ≥2 一律 A1、零節點。改寫後的
   節點 provenance 帶 `declared-pronoun-resolution` 與來源主體，span 覆蓋
   原句，數值／單位仍逐字對回原文件（`provenanceAudit` 為 0 問題）。
2. **複合條件**：conditional（`If …,`／`若…，`）、exception（`unless`／
   `except when`／`除非`）、fallback（`otherwise …`／`否則…`）、priority
   （`priority N`／`優先級 N`）四種子句各自具名、帶 span 與 `bound`／
   `needs-clarification`；缺回退值或優先級數字只產生 A5 gap，不補預設。
3. **IrSpec 投影**：無條件界線→`csHard`（進入 Z3／Prolog slice）；作用域
   界線→`csSoft`（記錄、顯示，不由閘門斷言）；矛盾→`hard-constraint-conflict`
   使 `hasHardConflicts` 成立並在合成前阻擋。
4. **外部語料**：`fixtures/m5_corpus/external_corpus.json`（14 例，逐例標註
   來源文獻家族與引文風格）；測試載入真實檔案，recall 1.00、FPR 0.00，
   且每例都必須產生節點或 clarification（不得靜默丟棄）。

### P5-C（二）：雙引擎協同與降級契約（`coordination.nim`）— VERIFIED（Windows）

- 同一 `IrSpec` slice 分別交給既有 Z3 介面卡與 Prolog 介面卡，**兩個都是
  真程序**；每次執行照舊走 `engine_z3`／`engine_prolog` 的帳本路徑。
- Prolog 端採**宣告式區間轉譯**：只接受 `(op <symbol> <integer>)` 的合取，
  以 `between/3` 建構見證；非整數、混合算式、非 Int 排序、超出
  ±1,000,000 宣告域者一律具名拒絕（GAP-129），不近似。
- `routing.arbitrate` 是唯一仲裁：一致 SAT 才可 advance；一致 UNSAT、
  sat/unsat 衝突、任一 unknown/error 都阻擋。
- 缺引擎／拒絕／timeout 都寫入帳本並進入 `reasoning.gaps`；
  `cpRequireBoth` 由 gate 的 `incomplete-engines` 精準阻擋；
  `cpAllowDegraded` 只允許單一真引擎前進，且 pipeline 會把 observation
  降級為 `gap`（`reasoning-degraded`），**不可能顯示 verified**。

### P5-C（三）：單一端到端入口（`pipeline.nim`）— VERIFIED（Windows）

單一 `runPipeline` 依序執行：語意解析→IrSpec→雙引擎→**單一閘門**→
（多模組合成｜自主修復搜尋）→帳本→`prometheus.observation/1`。

- **閘門前什麼都不跑**：`gdBlocked` 時目標階段維持 blocked，`synth` 的
  artifact 為空、`steps` 為 0；矛盾與未解析指涉兩種反例都有測試。
- **每階段都是合法 FSM**：language／reasoning／target／ledger 各自的
  `Machine` 只走合法轉移，事件日誌併入同一 `trajectory` 投影；
  同一邏輯執行（不同 run id／ledger 路徑）得到相同 steps/evidence digest。
- **observation 共用同一投影主體**：`observe.observationDocument` 由
  P4-D orchestrator 路徑與 P5-C pipeline 路徑共用，schema 永遠是
  `prometheus.observation/1`；降級缺口只會把 `verified` 降成 `gap`。
- **兩條工作路徑都真跑**：多模組合成走 `buildPlan`→`runSynthLoop` 真編譯＋
  差分；修復走 `runRepairSearch` 真 locate／真測試／真回滾。

### 雙平台回歸（本輪實跑）

| 平台 | 結果 | 備註 |
|---|---|---|
| Windows amd64（Nim 2.2.12） | **25/25 套件全綠** | 含 P5-A／P5-B／P5-C 三套新測試；`test_m9_chaos` 首輪隨機 kill 注入有一個 deadline 在子行程完成後才到（esCompleted），單獨重跑全綠，屬既有 timing flake，非本輪改動 |
| Linux（WSL Ubuntu，Nim 2.2.12-linux） | **23/25 套件全綠** | `test_p4a_synth_loop` 的記憶體配額案例在 POSIX 無強制配額→如實失敗（既有 UNVERIFIED 限制）；`test_p4d_e2e` 需 SWI-Prolog，Linux 無 swipl→`probe.found` 失敗（既有 BLOCKED）。其餘（含兩套 P5-C 新測試）全綠 |
| 引擎實測 | Z3 z3py 5.1.0（Windows）／5.4.1（Linux）；SWI-Prolog 11.0.1（Windows） | Linux 無 Prolog，coordination 以 `cpRequireBoth` 阻擋、`cpAllowDegraded` 降級；pipeline 測試依主機能力分支但維持誠實斷言 |

### 本批誠實缺口（新增登記）

40. **GAP-127**：代名詞詞表有限（`it/its/they/their/其上限/其下限/其值`），
    不是通用回指解析；外部語料雖每例標來源文獻家族，仍由本專案轉錄，
    分數只描述該語料。
41. **GAP-128**：作用域界線（exception／fallback／conditional）目前只作為
    `csSoft` 證據與介面顯示，**不與預設分支比較、也不由閘門斷言**；是否
    適用例外仍需上層規則或人工決定。
42. **GAP-129**：Prolog 協同只涵蓋「整數區間合取的見證建構」，域外與混合
    算式具名拒絕；Z3 端仍受 M3 子集限制。雙引擎一致 SAT 仍不是正確性證明。
43. **GAP-130**：pipeline 的階段鏈是線性四段（語言／推理／目標／帳本），
    尚未在單一入口內做 HTN 扇出、平行目標或跨階段重試；P4-D 的 orchestrator
    路徑仍是獨立的 HTN 閉環。
44. **GAP-131**：Linux 的 `p4a` 配額案例與 `p4d`（需 Prolog）維持
    BLOCKED/UNVERIFIED；macOS 完全未測；跨宿主 pipeline 軌跡因引擎可得性
    不同而語意不同，不宣稱逐位元相同。

### 下一批（未開工）

1. **方向五**：macOS 實測、POSIX `setrlimit` 配額落地（讓 Linux `p4a` 配額
   案例可誠實轉綠）、跨宿主同命名空間並寫。
2. **GAP-130**：把 HTN 扇出接進 pipeline（多目標／依賴並行），仍以同一閘門
   與同一 observation 為邊界。
3. **GAP-132**：`observation/1` 版本協商尚未實作（沿用缺口 34）——介面目前
   只做嚴格字串比對，major/minor 相容規則未定義。

## 12. Phase 5 第三批：唯讀證據觀測介面（v0.16）

方向六只做「消費既有證據」，不把排程、閘門或帳本邏輯搬進介面層。

### 12.1 資料路徑（單向）

```
runPipeline ──► prometheus.observation/1（凍結，原封不動）
                        │
      prometheus_console（快照匯出器，Nim）
                        │  prometheus.ui.snapshot/1
                        ▼            （observation + 標為「診斷」的周邊事實）
              nim/outs/ui/latest.json
                        │  HTTP GET /api/latest（127.0.0.1）
                        ▼
                 ui/index.html（唯讀呈現）
```

- 快照中的 `observation` 欄位是 `observationDocument` 的直接輸出，沒有再加
  欄位、沒有改 `overall`、沒有過濾 `reasons`。
- `diagnostics`（引擎 status／verdict、pipeline 自述 outcome、仲裁）與
  `ledger_events`（帳本鏡像）、`gap_registry`（GAP-127～131 逐字鏡像，附
  `source`）都明確標示「不參與判定」。
- 介面先驗證 `ui.schema` 與 `observation.schema`；不符即顯示 `unverified`
  並拒絕信任 `overall`。若出現 `overall=verified` 但 `ledger.verify_ok=false`
  或 `gate.decision!=allowed`，以**紅色契約矛盾**另列，不靜默改寫。

### 12.2 五個分區

1. **執行與控制**：Reload、Run Pipeline（mode／engine policy／自由文字）、
   Run P5 Suites、Run Regression、Auto Refresh（5s）、Load Sample／Clear。
   工作以單一序列執行（同一時間僅一個），輸出原文留在
   `nim/outs/ui/jobs/<id>.log`。
2. **判定橫幅**：`overall` 徽章（verified／gap／blocked／unverified）、
   `reasons` 逐條、ledger verify／head、gate decision／block_reasons、快照時間。
3. **任務**：`machineTasks` 全表＋狀態篩選（ALL／VERIFIED／BLOCKED／GAP／
   其他）、milestone、invalidated、preds。
4. **IR 與雙引擎與帳本**：`has_hard_conflicts`、gaps、conflicts；Z3／Prolog
   狀態卡（ran／unknown／error／refused／unavailable＋verdict＋evidence_seq）；
   仲裁結論；帳本事件表（可只顯示帶 gaps 者）。
5. **軌跡與缺口**：TRAJ／STEPS／EVID 三雜湊（可複製）、GAP-127～131 常駐
   看板、唯讀日誌與 `PROMETHEUS_BLUEPRINT.md` 檢視。

### 12.3 快捷啟動

| 檔案 | 用途 |
|---|---|
| `start_prometheus_ui.bat` / `.sh` | 檢查 Python／Nim、啟動 `ui/serve_ui.py --open`（預設 8765） |
| `run_regress.bat` / `run_regress.sh` | 自動偵測 Windows／Linux 工具鏈，跑全量 `nim/outs/regress.sh` 並 tee 出 `SUMMARY` |
| `nim/outs/p5_suites.sh` | 只跑 `test_p5_lang_context`＋`test_p5_pipeline` |
| `scripts/make_shortcuts.ps1` | 建立桌面／開始功能表 `.lnk`（工作列釘選仍需使用者右鍵） |
| `scripts/install_desktop_shortcut.sh` | 安裝 `~/.local/share/applications/prometheus-ui.desktop`（含桌面圖示） |

伺服器只綁 `127.0.0.1`、無外部請求、無 CDN／字型／遙測；日誌讀取有路徑
白名單（越界回 403），不提供任意檔案或任意命令。

### 本批誠實缺口（新增登記）

45. **GAP-132**：`observation/1` 尚無版本協商（沿用缺口 34）；介面只做
    嚴格字串比對，沒有 major/minor 相容規則，也沒有消費端 migration。
46. **GAP-133**：介面是**單機單一快照**模型：`/api/latest` 一次一份，無多專案、
    無歷史趨勢、無 WebSocket／串流；Auto Refresh 是輪詢，不會在看到一半時
    保證與帳本同一瞬間。
47. **GAP-134**：Run Regression／P5 由介面啟動的是既有腳本，其結果只以
    `SUMMARY` 行與日誌原文呈現；介面不解析個別 assertion，也不把它併入
    observation。macOS 與 Linux 圖形介面未實跑。
