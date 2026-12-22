import Foundation
import XCTest
@testable import RpmsgReader

/// Measures how fast .rpmsg data is decompressed. Set RPMSG_BENCHMARK=1 to run it, and build in release:
/// RPMSG_BENCHMARK=1 swift test -c release --filter BenchmarkTests
final class BenchmarkTests: XCTestCase {
    func testDecompressionSpeed() throws {
        guard ProcessInfo.processInfo.environment["RPMSG_BENCHMARK"] != nil else {
            throw XCTSkip("Set RPMSG_BENCHMARK=1 to run the benchmark.")
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Resources", withExtension: nil)).appendingPathComponent("protected.rpmsg")
        let file = try Data(contentsOf: url)

        // Each block is compressed on its own, so repeating the blocks makes a larger file.
        var data = Data(RpmsgFile.prefix)
        for _ in 0..<1000 {
            data.append(file.dropFirst(8))
        }
        var best = Double.infinity
        var count = 0
        for _ in 0..<7 {
            let start = Date()
            count = try RpmsgFile.decompress(data).count
            best = min(best, Date().timeIntervalSince(start))
        }
        print(String(format: "%.1f MB of blocks decompressed to %.1f MB in %.0f ms: %.0f MB/s of output.",
                     Double(data.count) / 1e6, Double(count) / 1e6, best * 1000, Double(count) / 1e6 / best))
    }
}
