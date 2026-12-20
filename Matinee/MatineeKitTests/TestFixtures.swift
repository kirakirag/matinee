import Foundation
import Testing

/// Xcode copies the fixtures into the test bundle, including on iOS where the checkout isn't available.
private final class FixtureBundle {}

func testFixture(_ name: String) throws -> URL {
    #if os(Linux)
    URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/\(name)")
    #else
    try #require(Bundle(for: FixtureBundle.self).url(forResource: name, withExtension: nil))
    #endif
}
