import Testing
@testable import BridgeKit

@Test func callsIntoGo() {
    #expect(Bridge.add(40, 2) == 42)
}

@Test func reportsVersion() {
    #expect(!Bridge.version.isEmpty)
}

@Test func abiMatchesHeader() throws {
    try Bridge.checkABI()
}
