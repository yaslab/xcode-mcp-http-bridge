# AGENTS.md

## テスト

- テストは XCTest ではなく Swift Testing（`import Testing`、`@Test` / `#expect` / `#require`）で実装すること。

## コミット前

- Swiftコードを変更した場合は、コミット前に `swift format` でフォーマットすること。設定はリポジトリルートの `.swift-format`（インデント4スペース、行長256）を使う。

  ```sh
  swift format format --in-place --recursive Package.swift Sources Tests
  ```

- フォーマット後は `swift build` と `swift test` が通ることを確認してからコミットすること。
