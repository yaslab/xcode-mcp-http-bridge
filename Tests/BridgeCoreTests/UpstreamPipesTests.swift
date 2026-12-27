import Testing

@testable import BridgeCore

#if canImport(System)
    import System
#else
    import SystemPackage
#endif

struct UpstreamPipesTests {
    private struct PipeError: Error {}

    /// 実際の fd は使わず、番号だけのパイプで解放漏れを確認する。
    @Test(arguments: 1...3)
    func failureClosesCreatedPipes(failingCall: Int) {
        var calls = 0
        var created: [Int32] = []
        var closed: [Int32] = []
        #expect(throws: PipeError.self) {
            _ = try UpstreamPipes.make(
                createPipe: {
                    calls += 1
                    if calls == failingCall { throw PipeError() }
                    let base = Int32(1000 + calls * 2)
                    created += [base, base + 1]
                    return (FileDescriptor(rawValue: base), FileDescriptor(rawValue: base + 1))
                },
                close: { closed.append($0.rawValue) }
            )
        }
        #expect(created.count == (failingCall - 1) * 2)
        #expect(closed == created)
    }

    @Test func successKeepsPipesOpen() throws {
        var next: Int32 = 1000
        var closed: [Int32] = []
        let pipes = try UpstreamPipes.make(
            createPipe: {
                defer { next += 2 }
                return (FileDescriptor(rawValue: next), FileDescriptor(rawValue: next + 1))
            },
            close: { closed.append($0.rawValue) }
        )
        #expect(closed.isEmpty)
        #expect(pipes.toUpstream.readEnd.rawValue == 1000)
        #expect(pipes.fromUpstream.readEnd.rawValue == 1002)
        #expect(pipes.stderr.writeEnd.rawValue == 1005)
    }
}
