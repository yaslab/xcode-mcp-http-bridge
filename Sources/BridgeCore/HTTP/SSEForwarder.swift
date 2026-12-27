import Foundation

/// SSEチャンクを上限付きバッファで転送する。
///
/// SDKの `HTTPResponse.Body.stream` は `AsyncThrowingStream` 固定で、
/// 下流の読み取りに合わせた真のバックプレッシャーは組めない。
/// 代わりにバッファに上限を設け、超過したらメッセージを黙って
/// 落とさずエラーで明示的に終了する（クライアントは切断を検知できる）。
enum SSEForwarder {
    /// SSE転送バッファの上限（チャンク数）。超過したらメッセージを
    /// 黙って落とさず、ストリームをエラーで明示的に終了する。
    static let bufferLimit = 1024

    static func forward(_ events: AsyncThrowingStream<Data, Swift.Error>, limit: Int, onFinish: @escaping @Sendable () async -> Void) -> AsyncThrowingStream<Data, Swift.Error> {
        let (forwarded, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream(
            bufferingPolicy: .bufferingOldest(limit)
        )
        let forwarding = Task {
            do {
                for try await chunk in events {
                    if case .dropped = continuation.yield(chunk) {
                        continuation.finish(throwing: BridgeStreamError.bufferOverflow(limit: limit))
                        break
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await onFinish()
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        return forwarded
    }
}

/// SSE転送バッファが上限を超えた。ストリームはエラーで終了する。
enum BridgeStreamError: Error, CustomStringConvertible {
    case bufferOverflow(limit: Int)

    var description: String {
        switch self {
        case .bufferOverflow(let limit):
            return "SSE転送バッファが上限（\(limit)チャンク）を超えたためストリームを終了しました"
        }
    }
}
