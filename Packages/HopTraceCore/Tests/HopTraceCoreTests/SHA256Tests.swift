import Testing
#if canImport(CryptoKit)
import CryptoKit
import Foundation
#endif
@testable import HopTraceEngine

@Suite struct SHA256Tests {
    @Test func standardVectors() {
        #expect(PortableSHA256.hash([UInt8]()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(PortableSHA256.hash(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let long = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
        #expect(long.utf8.count == 56)
        #expect(PortableSHA256.hash(Array(long.utf8)) == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    @Test func millionAs() {
        var h = PortableSHA256()
        let chunk = [UInt8](repeating: 0x61, count: 1000)
        for _ in 0..<1000 { h.update(chunk) }
        #expect(PortableSHA256.hex(h.finalize()) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    @Test func chunkedInputGivesSameDigest() {
        let data = (0..<300).map { UInt8($0 & 0xff) }
        var h = PortableSHA256()
        h.update(data[0..<63]); h.update(data[63..<64]); h.update(data[64...])
        #expect(PortableSHA256.hex(h.finalize()) == PortableSHA256.hash(data))
    }

    /// Data in pieces of every size gives the same hash as one call (incomplete blocks between calls).
    @Test func chunkedUpdatesMatchOneCall() {
        var gen = SystemRandomNumberGenerator()
        let data = (0..<5000).map { _ in UInt8.random(in: 0...255, using: &gen) }
        let expected = PortableSHA256.hash(data)
        for _ in 0..<20 {
            var h = PortableSHA256()
            var i = 0
            while i < data.count {
                let n = min(Int.random(in: 0...130, using: &gen), data.count - i)
                h.update(data[i..<(i + n)])
                i += n
            }
            #expect(PortableSHA256.hex(h.finalize()) == expected)
        }
        // Lengths around the padding limits (55, 56, 63, 64, 65 bytes).
        for n in [55, 56, 63, 64, 65, 119, 120] {
            var h = PortableSHA256()
            for b in data.prefix(n) { h.update([b]) }
            #expect(PortableSHA256.hex(h.finalize()) == PortableSHA256.hash(Array(data.prefix(n))))
        }
    }

    #if canImport(CryptoKit)
    @Test func matchesCryptoKitForAllShortLengths() {
        let data = (0..<200).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
        for n in 0...200 {
            let ref = CryptoKit.SHA256.hash(data: Data(data.prefix(n))).map { String(format: "%02x", $0) }.joined()
            #expect(PortableSHA256.hash(Array(data.prefix(n))) == ref, "length \(n)")
        }
    }
    #endif
}
