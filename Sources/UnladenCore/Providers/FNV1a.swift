/// The 64-bit FNV-1a hash: stable across runs and versions, for ids and
/// fingerprints that must come out the same each time. Not for security.
@_spi(Wire) public struct FNV1a: Sendable {
    public private(set) var value: UInt64

    public init(seed: UInt64 = 0xcbf2_9ce4_8422_2325) {
        value = seed
    }

    /// The hash of `text`.
    public init(_ text: String) {
        self.init()
        add(text.utf8)
    }

    public mutating func add(_ byte: UInt8) {
        value ^= UInt64(byte)
        value &*= 0x0000_0100_0000_01b3
    }

    public mutating func add(_ bytes: some Sequence<UInt8>) {
        for byte in bytes { add(byte) }
    }

    /// 16 hex digits.
    public var hex: String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }
}
