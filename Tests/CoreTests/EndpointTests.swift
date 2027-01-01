import Testing
@testable import Core

@Test func endpointDefaultsToPort22() {
    #expect(Endpoint(host: "example.com").port == 22)
}

@Test func endpointDescriptionBracketsIPv6() {
    #expect(Endpoint(host: "example.com", port: 2222).description == "example.com:2222")
    #expect(Endpoint(host: "fd7a:115c:a1e0::1").description == "[fd7a:115c:a1e0::1]:22")
}
