import Testing
import SolitudeCore

@Test func coreVersionCrossesTheBridge() {
    #expect(coreVersion() == "0.1.0")
}

@Test func stringsSurviveTheRoundTrip() {
    #expect(wordCount(text: "") == 0)
    #expect(wordCount(text: "  one\ttwo\nthree  ") == 3)
    #expect(wordCount(text: "café naïve 日本語 👩‍👩‍👧") == 4)
}
