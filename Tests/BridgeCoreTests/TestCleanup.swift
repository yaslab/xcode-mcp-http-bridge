import Foundation

/// テスト用一時ファイルの後始末。
///
/// ファイルが既に無い場合など削除に失敗してもテスト結果には影響しないため、
/// 理由をここに明記して `try?` で無視する。
func removeTemporaryFile(_ path: String) {
    try? FileManager.default.removeItem(atPath: path)
}
