import Foundation

/// zip の中の名前だけを変えた、新しい zip を作る。
/// 中身のデータは圧縮されたまま写すだけなので速く、画質やデータは一切変わらない（暗号付きでも壊れない）。
/// 目次の並び順・本体の並び順・コメントは元のまま。
public enum ZipRenamer {
    public enum Failure: LocalizedError, Equatable {
        case unsupportedLayout
        case tooLarge
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .unsupportedLayout:
                return tr("このzipは作りが特殊なため、名前を書きかえられませんでした。", "This ZIP has an unusual layout, so its names couldn’t be rewritten.")
            case .tooLarge:
                return tr("このzipは 4GB の境目にあり、名前を長くすると収まらなくなるため、書きかえられませんでした。",
                          "This ZIP sits right at the 4 GB limit, so longer names don’t fit and it couldn’t be rewritten.")
            case .cancelled:
                return tr("中止しました。", "Cancelled.")
            }
        }
    }

    /// - Parameters:
    ///   - newRawNames: 目次の番号 → 新しい名前（パス全体）の生バイト列。ここにない項目は元の名前のまま
    ///   - newUnicodeNames: 目次の番号 → 「Unicodeの名前」拡張に書く新しい名前。名前を変えたのにここにない項目は、古い拡張を取りのぞく
    public static func write(_ input: URL, to output: URL, newRawNames: [Int: Data], newUnicodeNames: [Int: String] = [:],
                             onProgress: (Double) -> Void = { _ in }, isCancelled: () -> Bool = { false }) throws {
        guard let inHandle = try? FileHandle(forReadingFrom: input) else { throw ZipReadError.notFound }
        defer { try? inHandle.close() }
        let fileSize = try inHandle.seekToEnd()
        let reader = ZipDirectory.Reader(handle: inHandle, fileSize: fileSize)
        let (entries, cd) = try ZipDirectory.read(reader)

        // 末尾の記録（目次の終わり）と、4GB超え用の記録の位置を調べる（ZipDirectory と同じ探し方）
        let tailLength = min(fileSize, UInt64(65_535 + 22))
        let tailStart = fileSize - tailLength
        let tail = try reader.bytes(at: tailStart, count: Int(tailLength))
        var ep = tail.count - 22
        while ep >= 0, tail.u32(ep) != 0x0605_4b50 { ep -= 1 }
        guard ep >= 0 else { throw ZipReadError.notAZip }
        let eocdAbs = tailStart + UInt64(ep)
        var cdOffset = UInt64(tail.u32(ep + 16))
        let commentLen = Int(tail.u16(ep + 20))
        let comment = tail.subdata(in: (ep + 22)..<min(tail.count, ep + 22 + commentLen))
        var z64Abs: UInt64?
        if eocdAbs >= 20 {
            let loc = try reader.bytes(at: eocdAbs - 20, count: 20)
            if loc.u32(0) == 0x0706_4b50 {
                let off = loc.u64(8)
                let z = try reader.bytes(at: off, count: 56)
                guard z.u32(0) == 0x0606_4b50 else { throw ZipReadError.notAZip }
                z64Abs = off
                cdOffset = z.u64(48)
            }
        }

        // 各ファイルのデータの範囲 = 次のファイルの開始位置（または目次の開始位置）まで
        let order = entries.indices.sorted { entries[$0].localHeaderOffset < entries[$1].localHeaderOffset }
        var ends: [Int: UInt64] = [:]
        for (k, idx) in order.enumerated() {
            ends[idx] = k + 1 < order.count ? entries[order[k + 1]].localHeaderOffset : cdOffset
        }

        guard FileManager.default.createFile(atPath: output.path, contents: nil),
              let out = try? FileHandle(forWritingTo: output) else {
            throw ExtractError.writeFailed(output.lastPathComponent)
        }
        defer { try? out.close() }
        var written: UInt64 = 0
        func write(_ d: Data) throws { try out.write(contentsOf: d); written += UInt64(d.count) }

        var newOffsets: [Int: UInt64] = [:]
        for idx in order {
            if isCancelled() { throw Failure.cancelled }
            let e = entries[idx]
            let start = e.localHeaderOffset
            var lh = try reader.bytes(at: start, count: 30)
            guard lh.u32(0) == 0x0403_4b50 else { throw Failure.unsupportedLayout }
            let lNameLen = Int(lh.u16(26)), lExtraLen = Int(lh.u16(28))
            var name = try reader.bytes(at: start + 30, count: lNameLen)
            var extra = try reader.bytes(at: start + 30 + UInt64(lNameLen), count: lExtraLen)
            let dataStart = start + 30 + UInt64(lNameLen) + UInt64(lExtraLen)
            guard let dataEnd = ends[idx], dataEnd >= dataStart else { throw Failure.unsupportedLayout }

            if let renamed = newRawNames[e.index] {
                name = renamed
                extra = updatingUnicodePath(in: extra, rawName: renamed, unicodeName: newUnicodeNames[e.index])
            }
            guard name.count <= 0xFFFF, extra.count <= 0xFFFF else { throw Failure.unsupportedLayout }
            // 4GB を超える位置は、もともと 4GB超え用の書き方をしている項目でないと書けない
            if written > 0xFFFF_FFFE, cd.u32(e.centralRecordRange.lowerBound + 42) != 0xFFFF_FFFF { throw Failure.tooLarge }
            newOffsets[idx] = written
            lh.put16(26, UInt16(name.count))
            lh.put16(28, UInt16(extra.count))
            try write(lh); try write(name); try write(extra)

            // データ本体はそのまま写す（巨大でも少しずつ）
            var pos = dataStart
            try inHandle.seek(toOffset: pos)
            while pos < dataEnd {
                if isCancelled() { throw Failure.cancelled }
                let n = Int(min(UInt64(8 << 20), dataEnd - pos))
                guard let chunk = try inHandle.read(upToCount: n), !chunk.isEmpty else { throw ZipReadError.truncated }
                try write(chunk)
                pos += UInt64(chunk.count)
                if cdOffset > 0 { onProgress(min(1, Double(pos) / Double(cdOffset))) }
            }
        }

        // 目次（元の並び順のまま）
        let newCDOffset = written
        var newCD = Data()
        for (idx, e) in entries.enumerated() {
            let rec = cd.subdata(in: e.centralRecordRange)
            guard rec.count >= 46 else { throw Failure.unsupportedLayout }
            var header = rec.subdata(in: 0..<46)
            let nameLen = Int(header.u16(28)), extraLen = Int(header.u16(30))
            guard 46 + nameLen + extraLen <= rec.count else { throw Failure.unsupportedLayout }
            var name = rec.subdata(in: 46..<(46 + nameLen))
            var extra = rec.subdata(in: (46 + nameLen)..<(46 + nameLen + extraLen))
            let fileComment = rec.subdata(in: (46 + nameLen + extraLen)..<rec.count)
            if let renamed = newRawNames[e.index] {
                name = renamed
                extra = updatingUnicodePath(in: extra, rawName: renamed, unicodeName: newUnicodeNames[e.index])
            }
            let newOffset = newOffsets[idx] ?? 0
            if header.u32(42) == 0xFFFF_FFFF {
                guard putZip64Offset(newOffset, in: &extra, header: header) else { throw Failure.unsupportedLayout }
            } else {
                header.put32(42, UInt32(newOffset))
            }
            guard name.count <= 0xFFFF, extra.count <= 0xFFFF else { throw Failure.unsupportedLayout }
            header.put16(28, UInt16(name.count))
            header.put16(30, UInt16(extra.count))
            newCD.append(header); newCD.append(name); newCD.append(extra); newCD.append(fileComment)
        }
        try write(newCD)
        let newCDSize = UInt64(newCD.count)

        if let z64Abs {
            var z = try reader.bytes(at: z64Abs, count: 56)
            // この先の追加領域は写さないので、記録の長さも決まった大きさ（56 − 12）に直す
            z.put64(4, 44)
            z.put64(40, newCDSize); z.put64(48, newCDOffset)
            let newZ64 = written
            try write(z)
            var loc = Data(); loc.put32le(0x0706_4b50); loc.put32le(0); loc.put64le(newZ64); loc.put32le(1)
            try write(loc)
        } else if newCDOffset > 0xFFFF_FFFE || newCDSize > 0xFFFF_FFFE {
            throw Failure.tooLarge
        }
        var eocd = try reader.bytes(at: eocdAbs, count: 22)
        if eocd.u32(12) != 0xFFFF_FFFF { eocd.put32(12, UInt32(min(newCDSize, 0xFFFF_FFFE))) }
        if eocd.u32(16) != 0xFFFF_FFFF { eocd.put32(16, UInt32(min(newCDOffset, 0xFFFF_FFFE))) }
        try write(eocd); try write(comment)
        onProgress(1)
    }

    /// 追加情報の中の「Unicodeの名前」（0x7075）を、新しい名前に合わせて書き直す。
    /// 新しい Unicode 名が渡されなければ、古い拡張は取りのぞく（残すと、元の名前の照合用の値と合わなくなる）
    static func updatingUnicodePath(in extra: Data, rawName: Data, unicodeName: String?) -> Data {
        var out = Data()
        var e = 0
        var found = false
        while e + 4 <= extra.count {
            let tag = extra.u16(e), len = Int(extra.u16(e + 2))
            guard e + 4 + len <= extra.count else { return extra } // 壊れた追加情報は触らない
            if tag == 0x7075 {
                found = true
                if let unicodeName {
                    let u = Data(unicodeName.utf8)
                    out.put16le(0x7075); out.put16le(UInt16(5 + u.count)); out.append(1)
                    out.put32le(CRC32.checksum(rawName)); out.append(u)
                }
            } else {
                out.append(extra.subdata(in: e..<(e + 4 + len)))
            }
            e += 4 + len
        }
        guard found else { return extra }
        // 追加情報の後ろに、決まった形でない余り（まれ）があればそのまま付ける
        if e < extra.count { out.append(extra.subdata(in: e..<extra.count)) }
        return out
    }

    /// 4GB超え用の追加情報（0x0001）の中の「本体の位置」を書き直す
    static func putZip64Offset(_ offset: UInt64, in extra: inout Data, header: Data) -> Bool {
        var e = 0
        while e + 4 <= extra.count {
            let tag = extra.u16(e), len = Int(extra.u16(e + 2))
            guard e + 4 + len <= extra.count else { return false }
            if tag == 0x0001 {
                // 0xFFFFFFFF になっている項目だけが「元のサイズ・圧縮後のサイズ・位置」の順に入っている
                var q = e + 4
                if header.u32(24) == 0xFFFF_FFFF { q += 8 }
                if header.u32(20) == 0xFFFF_FFFF { q += 8 }
                guard q + 8 <= e + 4 + len else { return false }
                extra.put64(q, offset)
                return true
            }
            e += 4 + len
        }
        return false
    }
}
