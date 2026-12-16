import Testing
import SolitudeCore

@Test func coreVersionCrossesTheBridge() {
    // Semver-shaped, without pinning a number that changes on every release.
    let parts = coreVersion().split(separator: ".")
    #expect(parts.count == 3)
    #expect(parts.allSatisfy { Int($0) != nil })
}
