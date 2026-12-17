# CLAUDE.md

blinksh/blink（Blink Shell for iOS。SSH / Mosh 対応のターミナルアプリ）の GPL-3.0 フォーク。公開リポジトリ。上流（blinksh/blink 等）へは push・PR しない。

## ブランチ
- 作業ブランチは `moshterm`。PR のベースも `moshterm`（デフォルトブランチ `raw` ではない）。

## 技術
- Swift / Objective-C の iOS アプリ。Xcode プロジェクトは `Blink.xcodeproj`。
- 依存ライブラリ（libssh2・Mosh など）は `Frameworks/` に置く。

## ビルド・テスト
- ビルド手順は `BUILD.md`、依存の取得は `get_frameworks.sh` / `get_resources.sh` を参照。
- 署名設定は `template_setup.xcconfig` を元に用意する。
- テストターゲットは `BlinkTests` など（Xcode のテストから実行）。

## 設計書
- 設計資料は非公開の別管理。作業者には指示書で場所が渡される。
- このファイルに個人名・メールアドレス・ローカルの絶対パス・秘密情報を書かない。
