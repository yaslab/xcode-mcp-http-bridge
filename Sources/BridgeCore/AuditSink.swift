import Foundation

/// 監査ログ1行分の出力先。
///
/// `AuditLog` actor から同期的に呼ばれるため、実装は順序を保って
/// その場で書き切ること（非同期に溜めると出力順序が崩れる）。
protocol AuditSink: Sendable {
    /// 書き込みに失敗した件数（標準エラーへ代替出力した分）。
    var writeFailureCount: Int { get }
    /// ローテーションに失敗した件数。
    var rotationFailureCount: Int { get }
    /// 現在の出力先へ書いたと把握しているバイト数（テスト用）。
    var currentBytesWritten: Int { get }

    mutating func write(_ data: Data)
}

extension AuditSink {
    var writeFailureCount: Int { 0 }
    var rotationFailureCount: Int { 0 }
    var currentBytesWritten: Int { 0 }
}

/// 標準エラーへそのまま書く出力先。ファイル未指定時と、
/// ファイルを開けなかった場合の代替に使う。
struct StderrAuditSink: AuditSink {
    mutating func write(_ data: Data) {
        FileHandle.standardError.write(data)
    }
}
