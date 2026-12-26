# AGENTS.md

## コード

- `try?` でエラーを握りつぶすのは禁止。エラーは処理するか、記録するか、呼び出し元へ伝えること。

## テスト

- テストは XCTest ではなく Swift Testing（`import Testing`、`@Test` / `#expect` / `#require`）で実装すること。

## コミット前

- Swiftコードを変更した場合は、コミット前に `swift format` でフォーマットすること。設定はリポジトリルートの `.swift-format` を使う。デフォルトルールを全項目明記し、インデント4スペース、行長256に上書きしたもの。

  ```sh
  swift format format --in-place --recursive Package.swift Sources Tests
  ```

- フォーマット後は `swift build` と `swift test` が通ることを確認してからコミットすること。
- JSONファイルは `jq` でフォーマットすること。対象は `.swift-format` と `config.example.json` の2つのみ。`Package.resolved` は SwiftPM が生成するファイルなので対象外。キーの順序は変えない（`--sort-keys` は使わない）。

  ```sh
  jq . <file> > <file>.tmp && mv <file>.tmp <file>
  ```
