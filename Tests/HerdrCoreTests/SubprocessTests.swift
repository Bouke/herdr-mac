import Foundation
import Testing
@testable import HerdrCore

@Test func aProgramsOutputAndCodeComeBack() async throws {
    let ok = try await Subprocess.run("/bin/sh", ["-c", "echo hi; echo oops >&2; exit 3"])
    #expect(ok.code == 3)
    #expect(ok.text == "hi\n")
    #expect(String(decoding: ok.stderr, as: UTF8.self) == "oops\n")
    let big = try await Subprocess.run("/bin/sh", ["-c", "head -c 3000000 /dev/zero"])
    #expect(big.stdout.count == 3_000_000, "more than a pipe holds")
}

@Test func aSlowProgramTimesOut() async {
    let began = Date()
    await #expect(throws: Subprocess.Failure.self) { try await Subprocess.run("/bin/sleep", ["5"], timeout: 0.3) }
    // A program it started keeps the output open: ended anyway, a second after the timeout.
    await #expect(throws: Subprocess.Failure.self) { try await Subprocess.run("/bin/sh", ["-c", "sleep 8 & echo started"], timeout: 0.3) }
    #expect(Date().timeIntervalSince(began) < 4)
}

@Test func manyAtOnceDontRunOutOfThreads() async throws {
    let codes = try await withThrowingTaskGroup(of: Int32.self) { group in
        for _ in 0..<100 { group.addTask { try await Subprocess.run("/usr/bin/true", []).code } }
        return try await group.reduce(into: []) { $0.append($1) }
    }
    #expect(codes.count == 100 && codes.allSatisfy { $0 == 0 })
}

@Test func aMissingProgramFails() async {
    await #expect(throws: Subprocess.Failure.self) { try await Subprocess.run("/nonexistent/tool", []) }
}
