import Testing
@_spi(Wire) import UnladenCore

@Suite struct FNV1aTests {
    /// The algorithm's published test vectors: ids made from it are kept in
    /// conversations and must not change.
    @Test func publishedVectors() {
        #expect(FNV1a("").hex == "cbf29ce484222325")
        #expect(FNV1a("a").hex == "af63dc4c8601ec8c")
        #expect(FNV1a("foobar").hex == "85944171f73967e8")
    }

    @Test func bytesAddUp() {
        var hash = FNV1a("foo")
        hash.add("ba".utf8)
        hash.add(UInt8(ascii: "r"))
        #expect(hash.value == FNV1a("foobar").value)
    }
}
