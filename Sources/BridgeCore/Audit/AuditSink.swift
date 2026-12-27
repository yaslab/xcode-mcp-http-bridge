import Foundation

/// 監査ログ1行分の出力先。
///
/// `AuditWriter` の専用スレッドから順に呼ばれるため、実装はその場で
/// 書き切ること。書き込みが止まっても、待つのはそのスレッドだけになる。
protocol AuditSink: Sendable {
    mutating func write(_ data: Data)
}

/// 標準エラーへそのまま書く出力先。ファイル未指定時に使う。
struct StderrAuditSink: AuditSink {
    mutating func write(_ data: Data) {
        FileHandle.standardError.write(data)
    }
}
