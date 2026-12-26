import Testing

/// モックstdioサーバーを上流にした統合テストの親スイート。
/// 責務別に Initialization / SessionLifecycle / ToolExecution /
/// Streaming / UpstreamStderr / Shutdown の各ファイルへ分割し、
/// 共通の足場は Support/IntegrationTestSupport.swift に置く。
/// 上流プロセスを起動するため、全体を直列実行する。
@Suite(.serialized)
struct BridgeIntegrationTests {}
