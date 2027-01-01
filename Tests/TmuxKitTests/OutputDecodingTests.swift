import Testing
@testable import TmuxKit

private func decode(_ s: String) throws -> [UInt8] {
    try ControlModeOutput.decode(Array(s.utf8))
}

@Test func plainBytesPassThrough() throws {
    #expect(try decode("hello") == Array("hello".utf8))
    #expect(try decode("") == [])
}

// Payloads below are in the form observed from tmux 3.4 (docs/ARCHITECTURE.md, spike S2).
@Test func decodesControlCharactersAndBackslash() throws {
    #expect(try decode(#"line\015\012"#) == Array("line\r\n".utf8))
    #expect(try decode(#"\033[31mRED\033[0m"#) == Array("\u{1B}[31mRED\u{1B}[0m".utf8))
    #expect(try decode(#"a\134b"#) == Array(#"a\b"#.utf8))
    #expect(try decode(#"\033]52;c;aGVsbG8=\007"#) == Array("\u{1B}]52;c;aGVsbG8=\u{07}".utf8))
}

@Test func passesNonUTF8BytesThrough() throws {
    #expect(try ControlModeOutput.decode([0xFF, 0xFE, 0x41]) == [0xFF, 0xFE, 0x41])
}

@Test func rejectsMalformedEscapes() {
    #expect(throws: ControlModeOutput.InvalidEscape(offset: 2)) { try decode(#"ab\01"#) }
    #expect(throws: ControlModeOutput.InvalidEscape(offset: 0)) { try decode(#"\9"#) }
    #expect(throws: ControlModeOutput.InvalidEscape(offset: 0)) { try decode(#"\777"#) }
    #expect(throws: ControlModeOutput.InvalidEscape(offset: 5)) { try decode(#"\015a\"#) }
}
