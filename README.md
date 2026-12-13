# 中文字幕生成器

macOS 字幕 App，可用內置 Whisper.cpp 在本機辨識廣東話，或由用戶選擇 Qwen3-ASR 雲端 API。支援繁體、簡體、SRT 專有名詞修正、模型管理、進度及重試。

## 下載 macOS 安裝包

[下載中文字幕生成器 v1.7 安裝包（.pkg）](https://github.com/kelfy/chinese-subtitle-generator/releases/download/v1.7/chinese-subtitle-generator-v1.7.pkg) · [查看版本說明](https://github.com/kelfy/chinese-subtitle-generator/releases/tag/v1.7)

適用於 Apple Silicon Mac、macOS 13 或以上。安裝包尚未使用 Apple Developer ID 簽署或公證，其他 Mac 可能阻擋開啟。此 repository 為私人項目，下載者需要獲得存取權限。

## 使用及私隱

支援 Apple Silicon、macOS 13 或以上。首次選用未下載的 Whisper 模型時會自動下載並校驗；亦會檢查 Subtitle Edit 的相同模型。Qwen 雲端功能需要自行提供 QwenCloud 按量付費 API Key；Key 保存在 macOS 鑰匙圈。選用雲端時音訊會上載，可能產生費用，詳見 App 內設定。

為兼容舊版，Bundle ID、鑰匙圈識別及 Application Support 的 `廣東話字幕/Models` 模型位置沿用原值，因此改名後可沿用舊設定及模型。現有模型不會加入 Git。

## 編譯

在 Apple Silicon Mac 安裝 Xcode 或 Command Line Tools 後執行：

```sh
./Scripts/build.sh
```

編譯結果位於 `build/中文字幕生成器.app`。`Resources/bin/whisper-cli` 是專案內置的 Apple Silicon Whisper.cpp 1.9.5 引擎，為靜態連結構建；授權見 `Resources/Whisper.cpp-LICENSE.txt`。編譯腳本只做 ad hoc 簽名，發佈到其他電腦仍可能觸發 Gatekeeper；正式發佈需 Apple Developer ID 簽名及公證。

## 版本

版本號以 `Info.plist` 的 `CFBundleShortVersionString` 為準，畫面會自動顯示；每次更新請遞增版本號。現版 v1.7。

## 建立 macOS 安裝包

```sh
./Scripts/package.sh
```

安裝包會建立在 `build/`，安裝至 `/Applications`，並限制 Apple Silicon 及 macOS 13 或以上。預設產生的安裝包未簽署、未經 Apple 公證；在其他 Mac 開啟時可能被 Gatekeeper 阻擋。若有 Developer ID Installer 憑證，可設定 `INSTALLER_SIGNING_IDENTITY` 產生簽署版；正式分享前還需使用 Developer ID Application 為 App 簽署並公證整個安裝包。

安裝時不會下載模型。首次開啟 App 並選用未安裝的模型時，App 才會檢查並下載模型。
