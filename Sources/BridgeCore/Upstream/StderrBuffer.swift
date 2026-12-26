import Foundation
import Synchronization

/// stderr の行バッファ。readabilityHandler は任意のキューから呼ばれるため Mutex で守る。
///
/// 1行の保持量に上限を設ける。改行のない出力が続いてもメモリが
/// 増え続けず、超過分は破棄してバイト数を数える（読み取りは継続する）。
final class StderrBuffer: Sendable {
    /// 1行として保持する最大バイト数。
    static let maxLineBytes = 64 << 10

    struct AppendResult {
        var lines: [String] = []
        /// 上限超過で破棄したバイト数。
        var droppedBytes = 0
    }

    private struct State {
        /// 現在の行として保持している先頭部分（上限まで）。
        var data = Data()
        /// 現在の行で破棄したバイト数（切り詰め印用）。
        var droppedInLine = 0
    }

    private let maxLineBytes: Int
    private let state = Mutex(State())

    init(maxLineBytes: Int = StderrBuffer.maxLineBytes) {
        self.maxLineBytes = maxLineBytes
    }

    func append(_ chunk: Data) -> AppendResult {
        state.withLock { state in
            var result = AppendResult()
            var rest = chunk[...]
            while !rest.isEmpty {
                let segment: Data.SubSequence
                let hasNewline: Bool
                if let index = rest.firstIndex(of: 0x0A) {
                    segment = rest[..<index]
                    hasNewline = true
                    rest = rest[rest.index(after: index)...]
                } else {
                    segment = rest
                    hasNewline = false
                    rest = rest[rest.endIndex...]
                }
                let room = max(0, maxLineBytes - state.data.count)
                if segment.count <= room {
                    state.data.append(segment)
                } else {
                    state.data.append(segment.prefix(room))
                    let dropped = segment.count - room
                    state.droppedInLine += dropped
                    result.droppedBytes += dropped
                }
                if hasNewline {
                    if let line = Self.takeLine(&state) {
                        result.lines.append(line)
                    }
                }
            }
            return result
        }
    }

    func flush() -> String? {
        state.withLock { state in
            Self.takeLine(&state)
        }
    }

    private static func takeLine(_ state: inout State) -> String? {
        guard !state.data.isEmpty || state.droppedInLine > 0 else { return nil }
        defer {
            state.data.removeAll()
            state.droppedInLine = 0
        }
        var line = String(decoding: state.data, as: UTF8.self)
        if state.droppedInLine > 0 {
            line += "…(truncated \(state.droppedInLine) bytes)"
        }
        return line
    }
}
