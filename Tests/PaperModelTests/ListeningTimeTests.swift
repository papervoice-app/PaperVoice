import Testing
@testable import PaperModel

@Test(arguments: [
    (0.0, "Under 1 min"), (59, "Under 1 min"), (60, "1 min"), (95, "2 min"),
    (3580, "1h"), (3600, "1h"), (3900, "1h 5m"), (7200, "2h")
])
func listeningTimeReadsInWholeMinutes(seconds: Double, expected: String) {
    #expect(ListeningTime.text(seconds: seconds) == expected)
}

@Test func headingsLoseOnlyASingleFinalStop() {
    #expect(HeadingTitle.display("Abstract.") == "Abstract")
    #expect(HeadingTitle.display("And so on...") == "And so on...")
    #expect(HeadingTitle.display("2.1 Data") == "2.1 Data")
}
