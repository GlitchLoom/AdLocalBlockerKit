import Foundation

// Internal helpers for the big-endian ("network byte order") fields used by IP, UDP and DNS.
// Callers are responsible for bounds checking: these functions trap on out-of-range offsets.

/// Reads a big-endian `UInt16` at `offset` (requires `offset + 1 < bytes.count`).
@inline(__always)
func readBE16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
    UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
}

/// Appends `value` in big-endian order (2 bytes).
@inline(__always)
func appendBE16(_ bytes: inout [UInt8], _ value: UInt16) {
    bytes.append(UInt8(value >> 8))
    bytes.append(UInt8(value & 0xFF))
}

/// Appends `value` in big-endian order (4 bytes).
@inline(__always)
func appendBE32(_ bytes: inout [UInt8], _ value: UInt32) {
    bytes.append(UInt8((value >> 24) & 0xFF))
    bytes.append(UInt8((value >> 16) & 0xFF))
    bytes.append(UInt8((value >> 8) & 0xFF))
    bytes.append(UInt8(value & 0xFF))
}

/// Internet checksum (RFC 1071): the one's complement of the one's-complement sum of all
/// 16-bit big-endian words.
///
/// Split into `accumulate` and `finish` so that several buffers (e.g. the UDP pseudo-header and
/// the UDP datagram) can be summed without concatenating them first. A received header that
/// includes its checksum field verifies correctly when `checksum` returns 0.
enum InternetChecksum {
    /// Adds the 16-bit words of `bytes` to `initial` without folding carries.
    ///
    /// A `UInt64` accumulator cannot overflow for any realistic packet size, so the carries can
    /// be folded once at the end. An odd trailing byte is padded with a zero low byte, as the
    /// RFC requires. When chaining buffers, every buffer except the last must have even length.
    static func accumulate(_ bytes: [UInt8], into initial: UInt64 = 0) -> UInt64 {
        var sum = initial
        var i = 0
        while i + 1 < bytes.count {
            sum += UInt64(bytes[i]) << 8 | UInt64(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { sum += UInt64(bytes[i]) << 8 }
        return sum
    }

    /// Folds the carries back into 16 bits (end-around carry) and returns the complement.
    static func finish(_ sum: UInt64) -> UInt16 {
        var s = sum
        while s >> 16 != 0 { s = (s & 0xFFFF) + (s >> 16) }
        return ~UInt16(s)
    }

    /// Checksum of a single buffer.
    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        finish(accumulate(bytes))
    }
}
