import Foundation
import Testing
@testable import Core

@Test func terminalSizeRejectsNonPositiveDimensions() {
    #expect(TerminalSize(columns: 80, rows: 24) != nil)
    #expect(TerminalSize(columns: 0, rows: 24) == nil)
    #expect(TerminalSize(columns: 80, rows: 0) == nil)
    #expect(TerminalSize(columns: -1, rows: 24) == nil)
}

@Test func terminalSizeRoundTripsThroughJSON() throws {
    let size = try #require(TerminalSize(columns: 132, rows: 43))
    let data = try JSONEncoder().encode(size)
    #expect(try JSONDecoder().decode(TerminalSize.self, from: data) == size)
}

@Test func terminalSizeDecodingRejectsNonPositiveDimensions() {
    for json in [#"{"columns":0,"rows":24}"#, #"{"columns":80,"rows":-3}"#] {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(TerminalSize.self, from: Data(json.utf8))
        }
    }
}
