# SYP-223 ChatGPT Web generated Copilot prompt

Web conversation: https://chatgpt.com/c/6aaa6201-e384-83ee-aca9-b85f69b73c9e

Recommended model: `Claude Haiku 4.5`

Copilot CLI identifier: `claude-haiku-4.5`

Reason: 此任務是小範圍 PowerShell fail-closed guard、單一 Pester regression 與測試計數更新；官方將此模型列為 Copilot CLI 支援且適合快速、輕量操作。官方支援不代表使用者帳號或 client 一定可選，須以實際 model picker 為準。

## Prompt

請在 repository `SyuanTsai/SyuanTsai-AI-Instructions` 中實作以下最小變更。

固定 repository revision：
`a403abdf038a3346d775431a6908a71cc3d35a5b`

### 目標

在 `Expand-ValidatedSkillsSourceArchives` 增加 fail-closed regression，避免 schema/source layout v1 的 legacy mapping 在同一個已完成 archive SHA-256 驗證與安全解壓的 source archive 中，同時存在 canonical Skill path 時被靜默接受。

### 具體行為

1. 對 source layout v1：
   - `sourceLayoutVersion` 未指定或為 `1`。
   - selected Skill 的 legacy source path 為 `.agents/skills/<skill-id>`。
   - 若同一個已驗證 archive 的 repository root 同時存在：
     - `.agents/skills/<skill-id>`
     - `skills/<skill-id>`
   - 必須拒絕此 selected Skill，並以明確且穩定的錯誤訊息 fail closed，例如包含 `ambiguous legacy mapping`。
   - 不得靜默選擇 legacy path，也不得繼續回傳成功的 resolved Skill。

2. 必須保留既有正常路徑：
   - legacy-only v1：只有 `.agents/skills/<skill-id>` 時仍成功。
   - canonical-only v2：`sourceLayoutVersion = 2` 且只有 `skills/<skill-id>`，target 為 `.agents/skills/<skill-id>` 時仍成功。
   - 不要把此 guard 擴大成所有 v2 archive 或不同 source archive 之間的全域檢查。

3. 此變更只處理 acquisition validation：
   - 不修改 production Catalog。
   - 不修改 `catalog/skills-catalog.json`。
   - 不修改 `catalog/skills-catalog.sources.json`。
   - 不修改 `catalog/skills-catalog-lock.json`。
   - 不修改任何 source pin、archive SHA-256 pin、Skill content lock 或 Lock schema。
   - 不修改 `Resolve-SkillsSourcePlan` 的 routing contract。
   - 不新增 migration、fallback、自動修正或靜默選擇邏輯。

### Repository 證據與相關 symbols

- Production target：
  - `scripts/skills-source-acquisition.psm1`
  - `Expand-ValidatedSkillsSourceArchives`，約第 590–742 行
  - 直接相關 helper：
    - `Get-SafeSourceStagingPath`
    - `Expand-SafeZipRepository`
    - `Test-SafeSourceRelativePath`
    - `Assert-SkillDefinition`
    - `Get-SkillInventorySha256`
- Upstream routing context：
  - `scripts/skills-source-routing.psm1`
  - `Resolve-SkillsSourcePlan`
  - v1 使用 Catalog source `path`，預設 target `.agents/skills/<id>`
  - v2 使用 `sourcePath = skills/<id>` 與 `targetPath = .agents/skills/<id>`
- Existing acquisition tests：
  - `tests/skills-source-acquisition.Tests.ps1`
  - `Assert-ThrowsMessage`
  - `Compress-TestDirectory`
  - `New-TestSkillSourceArchive`
  - `New-TestAcquisitionPlan`
  - `UnitT10_stages_two_independent_selected_sources_and_validates_skill_content_locks`
  - `UnitT11_stages_canonical_source_with_an_explicit_runtime_target`
- Workflow：
  - `.github/workflows/pr8-powershell-validation.yml`
  - Windows PowerShell 5.1 full suite count
  - PowerShell 7 full suite count
  - Linux PowerShell 7 acquisition/composition per-file counts

固定 revision 證據：

- [Expand-ValidatedSkillsSourceArchives](https://github.com/SyuanTsai/SyuanTsai-AI-Instructions/blob/a403abdf038a3346d775431a6908a71cc3d35a5b/scripts/skills-source-acquisition.psm1#L590-L744)
- [Acquisition test helpers and v1/v2 tests](https://github.com/SyuanTsai/SyuanTsai-AI-Instructions/blob/a403abdf038a3346d775431a6908a71cc3d35a5b/tests/skills-source-acquisition.Tests.ps1#L77-L315)
- [Source routing layout mapping](https://github.com/SyuanTsai/SyuanTsai-AI-Instructions/blob/a403abdf038a3346d775431a6908a71cc3d35a5b/scripts/skills-source-routing.psm1#L150-L199)
- [Workflow test counts](https://github.com/SyuanTsai/SyuanTsai-AI-Instructions/blob/a403abdf038a3346d775431a6908a71cc3d35a5b/.github/workflows/pr8-powershell-validation.yml#L61-L80)
- [PowerShell 7 full-suite counts](https://github.com/SyuanTsai/SyuanTsai-AI-Instructions/blob/a403abdf038a3346d775431a6908a71cc3d35a5b/.github/workflows/pr8-powershell-validation.yml#L125-L148)
- [Acquisition/composition per-file counts](https://github.com/SyuanTsai/SyuanTsai-AI-Instructions/blob/a403abdf038a3346d775431a6908a71cc3d35a5b/.github/workflows/pr8-powershell-validation.yml#L220-L247)

### 適用規則

- 根 `AGENTS.md`：採最小安全修改、依 symbol 搜尋、同步測試與驗證，不修改無關檔案。
- `.codex/AGENTS.md`：此任務涉及 production code 與 test strategy，必須遵守 Testing rule。
- `.codex/AI-Rules/Testing.md`：
  - 使用 TDD Red-Green-Refactor。
  - 優先使用 unit test。
  - 測試採 Given-When-Then。
  - 新增測試名稱使用固定兩位數 `UnitT00_` 編號。
  - 新增測試緊鄰宣告提供 `Scenario` 與 `Purpose`。
  - 測試必須獨立執行，不使用 order 或共享狀態。

### TDD 實作順序

1. Red：
   - 先在 `tests/skills-source-acquisition.Tests.ps1` 新增最小 regression。
   - 建議使用 `UnitT15_rejects_ambiguous_legacy_mapping_when_canonical_skill_also_exists`。
   - 建立一個合法 ZIP，只有一個 repository root，但同時包含：
     - `.agents/skills/skill-a/SKILL.md`
     - `skills/skill-a/SKILL.md`
   - 建立 layout v1 acquisition plan，讓 legacy source path 指向 `.agents/skills/skill-a`，archive hash 與 legacy content hash 正確。
   - 呼叫 `Expand-ValidatedSkillsSourceArchives`，確認以包含 `ambiguous legacy mapping` 的錯誤訊息拒絕。
   - 測試必須包含鄰近的 `Scenario` 與 `Purpose` 說明。
   - 先確認新測試在 production code 尚未修改時失敗。
2. Green：
   - 在 `Expand-ValidatedSkillsSourceArchives` 加入最小 guard。
   - 僅針對 layout v1 的 selected legacy mapping 檢查同一 staged source root 是否同時存在對應 canonical directory。
   - 保留既有 archive hash、safe ZIP、path confinement、SKILL.md 與 content hash 驗證順序及錯誤行為。
   - 使新增 regression 與既有 v1/v2 測試通過。
3. Refactor：
   - 只在必要時抽出私有 helper。
   - 不新增不必要的 exported function。
   - 不重排或重編無關測試。
   - 保持 Windows PowerShell 5.1 與 PowerShell 7 相容。

### Workflow test counts

目前 revision 的 `.github/workflows/pr8-powershell-validation.yml` 設定為：

- Windows PowerShell 5.1 full suite：512
- PowerShell 7 full suite：512
- `skills-source-composition.Tests.ps1`：8
- `skills-source-acquisition.Tests.ps1`：46

新增一個 acquisition test 後，精確更新為：

- Windows PowerShell 5.1 full suite：513
- PowerShell 7 full suite：513
- `skills-source-composition.Tests.ps1`：維持 8
- `skills-source-acquisition.Tests.ps1`：47
- Windows PowerShell 5.1 skipped count：維持 6
- PowerShell 7 skipped count：維持 5

請同步更新 workflow 中所有受影響的 count 與錯誤訊息文字，避免只更新其中一個 full-suite count。

### 驗收標準

- 新 regression 在未修改 production code 時可重現失敗。
- 修改後，新 regression 通過。
- v1 legacy-only 既有測試仍通過。
- v2 canonical-only 既有 `UnitT11` 測試仍通過。
- ambiguous archive 不會回傳成功的 resolved Skill。
- 不同 source archive 之間的 legacy/canonical path 不會被誤判為同一 archive ambiguity。
- 不修改 Catalog、source pins、archive pins、content locks 或 Lock。
- 不修改無關 production code、schema、README 或其他測試檔案。
- 所有新增測試符合 `UnitT00_` 命名、Given-When-Then、Scenario/Purpose 與獨立執行規則。
- workflow count 與實際 Pester discovery count 完全一致。

### 驗證命令

依現有 workflow 使用相同的 Pester 版本與命令，不要自行發明替代 count：

1. PowerShell 7 / Pester 4.10.1：

   `Invoke-Pester -Script ./tests/skills-source-acquisition.Tests.ps1 -PassThru`

2. 完整測試套件：

   `Invoke-Pester -Script ./tests -PassThru`

   分別依 workflow 在 Windows PowerShell 5.1 使用 Pester 3.4.0，以及 PowerShell 7 使用 Pester 4.10.1。

3. 執行 repository workflow 已有的 PowerShell parse validation，確認所有 `*.ps1` 與 `*.psm1` 可解析。

4. 執行 `git diff --check`。

5. 確認實際結果：
   - acquisition test total = 47
   - full suite total = 513
   - composition test total = 8
   - failed/pending/inconclusive = 0
   - skipped count 維持 workflow 原值

### Rollout

- 這是 acquisition validation 的 fail-closed 行為變更，不涉及 Catalog/Lock migration、資料庫、runtime pin 或 source repository migration。
- 透過既有 Pester workflow 與正常 PR CI rollout。
- 合併後，含有 legacy/canonical 同名雙重 mapping 的 archive 會被拒絕；legacy-only v1 與 canonical-only v2 不受影響。
- 不建立或修改額外 workflow、branch protection、release 或 deployment 設定。

### Rollback

- 若發現相容性問題，只回退本次新增的 acquisition guard、regression test 與 workflow count 變更。
- 回退後 workflow count 應恢復 full suite 512、acquisition 46。
- 不要刪除或重建 Catalog、source pins 或 Lock。
- 不要使用 destructive Git 指令。

### 限制

- 只修改必要的 production module、acquisition Pester test 與受影響的 workflow count。
- 不建立 branch、commit 或 PR。
- 不執行任何發佈、部署、Catalog/Lock 更新或外部 repository 修改。
- 不修改使用者未要求的檔案。
- 不要假設存在未讀取的本機 IDE、workspace 或其他 repository context。

### 完成報告必須包含

- 實際修改的檔案。
- 新增或修改的 symbols 與測試名稱。
- TDD Red-Green-Refactor 結果。
- 實際執行的驗證命令與結果。
- 最終 Pester counts、skipped counts、failed/pending/inconclusive counts。
- 明確確認 Catalog、source pins、archive pins 與 Lock 未修改。
- rollout/rollback 注意事項。
- 若任何命令未執行或環境不支援，明確標示，不得猜測結果。
