import Foundation

/// Immutable, compact set of normalized domain names, designed for the tight memory limit of
/// the network extension.
///
/// Instead of a `Set<String>` (one heap allocation and hash bucket per domain), the whole set
/// lives in a single contiguous buffer: a table of offsets plus a blob of sorted domain bytes.
/// Lookups are binary searches with `memcmp`, so they allocate nothing.
///
/// Binary format `DSET` v1 (all integers are `UInt32` little endian):
/// ```
/// [0..4)    magic "DSET" (0x5445_5344 read as little endian)
/// [4..8)    version (1)
/// [8..12)   number of domains N
/// [12..16)  reserved (0)
/// [16..)    N+1 offsets into the blob; domain i spans [offset[i], offset[i+1]),
///           offset[0] == 0 and offset[N] == blob size
/// [16+4(N+1)..)  blob: the domains' UTF-8 bytes, sorted bytewise, concatenated
///                without separators
/// ```
/// Invariants: domains are normalized (`DomainName.normalize`), unique and sorted in the same
/// bytewise order `memcmp` uses, which is what makes the binary search correct.
///
/// The file is compiled by the app and opened by the extension with memory mapping: the mapped
/// pages are "clean" and file-backed, so the system can evict and reload them, and they weigh
/// much less on the extension's memory footprint than heap memory would.
///
/// - Note: The format is shared between app and extension. Any change requires bumping
///   `version`.
public struct CompactDomainSet: Sendable {
    /// Reasons why serialized data is rejected by `init(data:)`.
    public enum FormatError: Error, Equatable {
        /// Shorter than the header plus the single offset of an empty set.
        case tooSmall
        /// The first four bytes are not "DSET".
        case badMagic
        /// Written by a different (newer or older) version of the format.
        case unsupportedVersion
        /// The offset table or the blob is truncated or inconsistent.
        case corrupted
    }

    static let magic: UInt32 = 0x5445_5344 // "DSET"
    static let version: UInt32 = 1
    static let headerSize = 16

    /// The full serialized representation (heap-backed or memory-mapped).
    private let data: Data
    /// Number of unique domains in the set.
    public let count: Int

    /// A set with no domains; matches nothing.
    public static let empty = CompactDomainSet(domains: [String]())

    /// Builds the set from arbitrary domain strings, normalizing and deduplicating them.
    ///
    /// Strings that `DomainName.normalize` rejects (IP addresses, dot-less names, invalid
    /// characters) are silently dropped, so `count` may be lower than the input size.
    public init<S: Sequence>(domains: S) where S.Element == String {
        var unique = Set<String>()
        for domain in domains {
            if let normalized = DomainName.normalize(domain) { unique.insert(normalized) }
        }
        // Sort by raw UTF-8 bytes (not by `String` comparison) so the order matches `memcmp`.
        let sorted = unique.map { Array($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) }

        var out = Data()
        let blobSize = sorted.reduce(0) { $0 + $1.count }
        out.reserveCapacity(Self.headerSize + (sorted.count + 1) * 4 + blobSize)
        Self.append(&out, Self.magic)
        Self.append(&out, Self.version)
        Self.append(&out, UInt32(sorted.count))
        Self.append(&out, 0)
        var offset: UInt32 = 0
        for domain in sorted {
            Self.append(&out, offset)
            offset += UInt32(domain.count)
        }
        // Trailing sentinel offset: lets every domain's length be computed as next - current.
        Self.append(&out, offset)
        for domain in sorted { out.append(contentsOf: domain) }

        self.data = out
        self.count = sorted.count
    }

    /// Opens a serialized set, validating its structure.
    ///
    /// Validation checks the header, that the offset table fits, that offsets never decrease
    /// and that the last offset stays inside the data, so lookups can never read out of
    /// bounds. It is O(N) over the offset table but does not touch the blob, and it does not
    /// re-verify sorting or normalization (the writer guarantees those).
    ///
    /// - Throws: `FormatError` when the data is not a valid `DSET` v1 set.
    public init(data: Data) throws {
        let count = try data.withUnsafeBytes { raw -> Int in
            guard raw.count >= Self.headerSize + 4 else { throw FormatError.tooSmall }
            guard Self.read32(raw, 0) == Self.magic else { throw FormatError.badMagic }
            guard Self.read32(raw, 4) == Self.version else { throw FormatError.unsupportedVersion }
            let n = Int(Self.read32(raw, 8))
            let blobStart = Self.headerSize + (n + 1) * 4
            guard raw.count >= blobStart else { throw FormatError.corrupted }
            var previous: UInt32 = 0
            for i in 0...n {
                let offset = Self.read32(raw, Self.headerSize + i * 4)
                guard offset >= previous else { throw FormatError.corrupted }
                previous = offset
            }
            // `previous` is now the last (largest) offset, i.e. the blob size.
            guard blobStart + Int(previous) <= raw.count else { throw FormatError.corrupted }
            return n
        }
        self.data = data
        self.count = count
    }

    /// Opens a compiled file using memory mapping (see the type documentation for why).
    ///
    /// - Throws: File system errors, or `FormatError` if the contents are invalid.
    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .alwaysMapped))
    }

    /// The `DSET` bytes, suitable for `init(data:)` or for writing to disk.
    public var serializedData: Data { data }

    /// Writes the `DSET` file atomically, so a reader never sees a half-written file.
    public func write(to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    /// Returns `true` if `normalizedDomain` or one of its parent domains is in the set.
    ///
    /// Example: if the set contains `doubleclick.net`, `ad.doubleclick.net` matches too, but
    /// `notdoubleclick.net` and `net` do not. Each suffix starting at a label boundary is looked
    /// up with a binary search, so the cost is O(labels × log N) with no allocations.
    ///
    /// - Parameter normalizedDomain: Must already be normalized (see `DomainName.normalize`);
    ///   no normalization happens here because this runs on the hot path.
    public func matchesDomainOrParent(_ normalizedDomain: String) -> Bool {
        guard count > 0, !normalizedDomain.isEmpty else { return false }
        var name = normalizedDomain
        return name.withUTF8 { query in
            data.withUnsafeBytes { raw in
                let queryRaw = UnsafeRawBufferPointer(query)
                var start = 0
                while start < query.count {
                    let suffix = UnsafeRawBufferPointer(rebasing: queryRaw[start...])
                    if containsExact(suffix, in: raw) { return true }
                    // Move past the next "." (0x2E) to the parent domain.
                    guard let dot = query[start...].firstIndex(of: 0x2E) else { return false }
                    start = dot + 1
                }
                return false
            }
        }
    }

    /// Exact match only: parent domains are not considered.
    ///
    /// - Parameter normalizedDomain: Must already be normalized (see `DomainName.normalize`).
    public func containsExactly(_ normalizedDomain: String) -> Bool {
        guard count > 0, !normalizedDomain.isEmpty else { return false }
        var name = normalizedDomain
        return name.withUTF8 { query in
            data.withUnsafeBytes { raw in containsExact(UnsafeRawBufferPointer(query), in: raw) }
        }
    }

    /// Binary search for `query` among the sorted domains of `raw` (the serialized set).
    private func containsExact(_ query: UnsafeRawBufferPointer, in raw: UnsafeRawBufferPointer) -> Bool {
        let blobStart = Self.headerSize + (count + 1) * 4
        var low = 0
        var high = count - 1
        while low <= high {
            let mid = (low + high) >> 1
            let start = Int(Self.read32(raw, Self.headerSize + mid * 4))
            let end = Int(Self.read32(raw, Self.headerSize + (mid + 1) * 4))
            let length = end - start
            // Compare the common prefix; if equal, the shorter string sorts first. This is the
            // same ordering used by `lexicographicallyPrecedes` when the set was built.
            let common = min(query.count, length)
            var cmp: Int32 = 0
            if common > 0 {
                cmp = memcmp(query.baseAddress!, raw.baseAddress! + blobStart + start, common)
            }
            let order = cmp != 0 ? Int(cmp) : query.count - length
            if order == 0 { return true }
            if order < 0 { high = mid - 1 } else { low = mid + 1 }
        }
        return false
    }

    /// Reads a little-endian `UInt32`; unaligned because mapped data has no alignment guarantee.
    private static func read32(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    private static func append(_ data: inout Data, _ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}
