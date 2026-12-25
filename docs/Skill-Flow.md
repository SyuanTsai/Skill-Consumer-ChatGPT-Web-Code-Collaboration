# Skill-Consumer-ChatGPT-Web-Code-Collaboration 流程圖

依 [main 的 d55d0987](https://github.com/SyuanTsai/Skill-Consumer-ChatGPT-Web-Code-Collaboration/tree/d55d09870989b16d45ff02286b1a86163ff03c18) 靜態整理主要操作與分支，未實際執行外部操作。圖中省略部分例外處理，完整條件請見各節來源。

## 重構觀察

清單限定 `write-copilot-implementation-prompt`。來源 main 目前使用 `write-implementation-prompt`。舊版固定來源仍可能有效，遷移前應分別測試兩種來源模式。

## Web 套件建置與驗證

[catalog/group-selection.json](../catalog/group-selection.json) · [建置說明](../README.md)

```mermaid
flowchart TD
  A["讀取群組允許清單"]
  B{"選擇來源依據"}
  D["讀取固定版本的 Lock"]
  E["讀取不可變的 JSON 記錄"]
  C{"核對套件身分與來源"}
  X["停止封裝並回報差異"]
  F["建置 Web 套件"]
  G{"讀回並比對輸出"}
  H["產出本機驗證結果"]
  A --> B
  B -->|中央模式| D
  B -->|交付模式| E
  D --> C
  E --> C
  C -->|不符| X
  C -->|符合| F
  F --> G
  G -->|失敗| X
  G -->|通過| H
```

<details>
<summary>階段速查｜讀取、執行、產出</summary>

|階段|讀取|執行|產出|
|---|---|---|---|
|選取|group-selection.json|解析允許清單|套件識別碼|
|驗證|來源與版本記錄|解析Lock或交付JSON|通過或阻擋|
|建置|已驗證來源|封裝並讀回|Web套件與驗證結果|

</details>
