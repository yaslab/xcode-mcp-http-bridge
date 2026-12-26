# AGENTS.md

## コミット前

- Swiftコードを変更した場合は、コミット前に `swift format` でフォーマットすること。

  ```sh
  swift format format --in-place --recursive Package.swift Sources Tests
  ```

- フォーマット後は `swift build` と `swift test` が通ることを確認してからコミットすること。
