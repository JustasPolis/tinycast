import Foundation
import TinycastFFF

/// Swift bridge to dmtrKovalenko's `neo_frizbee` (fff) SIMD Smith-Waterman typo-resistant matcher.
enum FFFMatcher {
    struct Match: Sendable {
        let index: Int
        let score: Int
    }

    /// Matches `query` against `haystacks` in a single SIMD FFI call.
    /// Supports multi-word queries, `'substring`, `^prefix`, `suffix$`, `!negated`, and adaptive typos.
    nonisolated static func match(
        query: String,
        haystacks: [String],
        maxTypos: UInt16 = .max,
        limit: Int = 64
    ) -> [Match] {
        guard !query.isEmpty, !haystacks.isEmpty, limit > 0 else { return [] }

        // Pack all UTF-8 strings into one contiguous buffer so we avoid per-string C allocations.
        var totalBytes = 0
        for s in haystacks { totalBytes += s.utf8.count }

        var arena = [UInt8]()
        arena.reserveCapacity(totalBytes)
        var offsets = [Int]()
        offsets.reserveCapacity(haystacks.count)
        var lengths = [Int]()
        lengths.reserveCapacity(haystacks.count)

        for s in haystacks {
            offsets.append(arena.count)
            let utf8 = s.utf8
            lengths.append(utf8.count)
            arena.append(contentsOf: utf8)
        }

        let needleBytes = Array(query.utf8)
        let cap = min(haystacks.count, limit)
        var out = [TinycastFFFMatch](repeating: TinycastFFFMatch(index: 0, score: 0), count: cap)

        let written: Int = arena.withUnsafeBufferPointer { arenaBuf in
            let base = arenaBuf.baseAddress
            var ptrs = [UnsafePointer<CChar>?](repeating: nil, count: haystacks.count)
            if let base {
                let rawBase = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
                for i in 0..<haystacks.count {
                    ptrs[i] = rawBase.advanced(by: offsets[i])
                }
            }
            return needleBytes.withUnsafeBufferPointer { needleBuf in
                let needlePtr = needleBuf.baseAddress.map {
                    UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)
                }
                return ptrs.withUnsafeBufferPointer { ptrsBuf in
                    lengths.withUnsafeBufferPointer { lensBuf in
                        out.withUnsafeMutableBufferPointer { outBuf in
                            tinycast_fff_match_list(
                                needlePtr,
                                needleBytes.count,
                                ptrsBuf.baseAddress,
                                lensBuf.baseAddress,
                                haystacks.count,
                                maxTypos,
                                outBuf.baseAddress,
                                cap
                            )
                        }
                    }
                }
            }
        }

        var results = [Match]()
        results.reserveCapacity(written)
        for i in 0..<written {
            results.append(Match(index: Int(out[i].index), score: Int(out[i].score)))
        }
        return results
    }

    /// Single-string SIMD Smith-Waterman typo-resistant match (thread-local cached Matcher).
    nonisolated static func scoreSingle(
        query: String,
        candidate: String,
        maxTypos: UInt16 = .max
    ) -> Int? {
        guard !query.isEmpty, !candidate.isEmpty else { return nil }
        let score: Int32 = query.utf8CString.withUnsafeBufferPointer { qBuf in
            candidate.utf8CString.withUnsafeBufferPointer { cBuf in
                tinycast_fff_match_single(
                    qBuf.baseAddress,
                    max(0, qBuf.count - 1),
                    cBuf.baseAddress,
                    max(0, cBuf.count - 1),
                    maxTypos
                )
            }
        }
        return score >= 0 ? Int(score) : nil
    }
}
