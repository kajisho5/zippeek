import Foundation

/// 画像ファイルの番号のけた数をそろえる（1.jpg → 001.jpg）ための計算。
/// 番号をそろえておくと、名前を文字として並べるアプリでも 1 の次が 10 にならない。
/// ここでは「どの名前をどう変えるか」を決めるだけで、zip には触らない（書き出しは ZipRenamer）。
public enum PageNumbering {
    public enum Mode: String, Sendable, CaseIterable {
        /// 0 を付けてけた数をそろえる（番号そのものは変えない）
        case pad
        /// 並び順のまま 1 から番号をふり直す
        case renumber
    }

    /// 名前が変わる1件
    public struct Change: Sendable, Equatable, Identifiable {
        public var id: Int { entryIndex }
        public let entryIndex: Int
        /// 入っているフォルダ（表示用。一番上なら ""）
        public let folder: String
        public let oldName: String
        public let newName: String
    }

    public struct Plan: Sendable {
        /// 名前が変わるものだけ（フォルダごと、番号順）
        public let changes: [Change]
        /// 見つかった画像の数（変わらないものも含む）
        public let imageCount: Int
        /// 目次の番号 → 新しい名前（パス全体）の生バイト列
        public let newRawNames: [Int: Data]
        /// 目次の番号 → 「Unicodeの名前」拡張に書く新しい名前（もともと拡張があるものだけ）
        public let newUnicodeNames: [Int: String]

        public var isEmpty: Bool { changes.isEmpty }
    }

    public enum Failure: LocalizedError, Equatable {
        case noImages
        case duplicate(first: String, second: String, folder: String)
        case unsupportedName(String)

        public var errorDescription: String? {
            switch self {
            case .noImages:
                return tr("画像（jpg・png など）が見つかりませんでした。", "No images (JPEG, PNG and so on) were found.")
            case .duplicate(let first, let second, let folder):
                let place = folder.isEmpty ? tr("一番上", "the top level") : folder
                return tr("同じ番号の画像が2つあります：「\(first)」と「\(second)」（場所：\(place)）。どちらが正しいか分からないので、変更しませんでした。",
                          "Two images have the same number: “\(first)” and “\(second)” (in \(place)). Nothing was changed, because it isn’t clear which one is right.")
            case .unsupportedName(let name):
                return tr("「\(name)」の名前を安全に書きかえられませんでした。ファイル名の文字コードを確かめてください。",
                          "“\(name)” couldn’t be renamed safely. Check the file name encoding.")
            }
        }
    }

    /// 続けて読む・番号をそろえる対象にする画像の拡張子（小文字）
    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "avif", "bmp", "heic", "heif", "tif", "tiff"
    ]

    /// 名前（パスなし）が画像かどうか。「.」で始まる隠しファイルは対象にしない
    public static func isImageName(_ name: String) -> Bool {
        isImage(Array(name.utf8)[...])
    }

    /// 番号のけた数をそろえる計画を立てる。フォルダごとに、その中の画像だけを見る
    public static func plan(entries: [ZipEntry], encoding: NameEncoding, mode: Mode) throws -> Plan {
        struct File {
            let entry: ZipEntry
            let raw: [UInt8]
            /// raw の中で、ファイル名（最後の / より後ろ）が始まる位置
            let nameStart: Int
            let displayFolder: String
            let displayName: String
        }

        var groups: [[UInt8]: [File]] = [:]
        var total = 0
        for e in entries where !e.looksLikeDirectory {
            let raw = [UInt8](e.rawName)
            // Mac の管理用データ（__MACOSX）は触らない
            if raw.starts(with: Array("__MACOSX/".utf8)) { continue }
            let start = (raw.lastIndex(of: 0x2F).map { $0 + 1 }) ?? 0
            let name = raw[start...]
            guard isImage(name) else { continue }
            let path = ArchiveListing.normalize(e.name(using: encoding))
            let parts = path.split(separator: "/")
            guard let last = parts.last else { continue }
            groups[Array(raw[..<start]), default: []].append(
                File(entry: e, raw: raw, nameStart: start,
                     displayFolder: parts.dropLast().joined(separator: "/"), displayName: String(last)))
            total += 1
        }
        guard total > 0 else { throw Failure.noImages }

        var changes: [Change] = []
        var newRaw: [Int: Data] = [:]
        var newUnicode: [Int: String] = [:]

        let folders = groups.values.sorted {
            let a = $0[0].displayFolder, b = $1[0].displayFolder
            return a == b ? $0[0].entry.index < $1[0].entry.index : ArchiveListing.nameOrder(a, b)
        }
        for files in folders {
            let ordered = files.sorted {
                $0.displayName == $1.displayName ? $0.entry.index < $1.entry.index
                    : ArchiveListing.nameOrder($0.displayName, $1.displayName)
            }
            // 番号のあるものだけが対象（cover.jpg のような番号なしはそのまま）
            let numbered = ordered.filter { split($0.raw[$0.nameStart...]) != nil }
            let longest = numbered.compactMap { split($0.raw[$0.nameStart...])?.digits.count }.max() ?? 0
            let width: Int
            switch mode {
            case .pad: width = max(3, longest)
            case .renumber: width = max(3, String(numbered.count).count)
            }

            var sequence: [Int: Int] = [:]
            for (n, f) in numbered.enumerated() { sequence[f.entry.index] = n + 1 }

            var seen: [String: String] = [:]
            for f in ordered {
                let rule: Rule
                switch mode {
                case .pad: rule = .pad(width: width)
                case .renumber: rule = .number(sequence[f.entry.index] ?? 0, width: width)
                }
                let oldNameBytes = f.raw[f.nameStart...]
                let newNameBytes = apply(rule, to: oldNameBytes) ?? Array(oldNameBytes)
                let newDisplay = String(decoding: apply(rule, to: Array(f.displayName.utf8)[...]) ?? Array(f.displayName.utf8),
                                        as: UTF8.self)
                // 大文字小文字を区別しない Mac・Windows で同じ名前になるものは、ぶつかる扱いにする
                let key = newDisplay.lowercased()
                if let other = seen[key] {
                    throw Failure.duplicate(first: other, second: f.displayName, folder: f.displayFolder)
                }
                seen[key] = f.displayName
                guard newNameBytes != Array(oldNameBytes) else { continue }

                let full = Array(f.raw[..<f.nameStart]) + newNameBytes
                // 念のため：書きかえた名前を読み直して、画面に出す名前と同じになるか確かめる
                // （番号以外の文字を壊していないことの確認。Shift_JIS などの名前で意味がある）
                if !f.entry.isUTF8Flagged, !f.entry.rawName.isASCII, f.entry.unicodeName == nil {
                    let decoded = encoding.decode(Data(full)).map(ArchiveListing.normalize)
                    guard let decoded, decoded.split(separator: "/").last.map(String.init) == newDisplay else {
                        throw Failure.unsupportedName(f.displayName)
                    }
                }
                newRaw[f.entry.index] = Data(full)
                if let u = f.entry.unicodeName {
                    // Unicode の名前（UTF-8）にも同じ変更をする
                    let bytes = Array(u.utf8)
                    let start = (bytes.lastIndex(of: 0x2F).map { $0 + 1 }) ?? 0
                    if let renamed = apply(rule, to: bytes[start...]) {
                        newUnicode[f.entry.index] = String(decoding: Array(bytes[..<start]) + renamed, as: UTF8.self)
                    }
                }
                changes.append(Change(entryIndex: f.entry.index, folder: f.displayFolder,
                                      oldName: f.displayName, newName: newDisplay))
            }
        }
        return Plan(changes: changes, imageCount: total, newRawNames: newRaw, newUnicodeNames: newUnicode)
    }

    // MARK: - 名前の分解（バイト列のまま扱う）
    //
    // 番号（0〜9）・「.」・「/」は、UTF-8 でも Shift_JIS・GBK・Big5・CP949 でも、
    // 2バイト文字の一部として現れないバイトなので、文字コードを決めなくても安全に探せる。

    enum Rule {
        case pad(width: Int)
        case number(Int, width: Int)
    }

    static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

    /// 拡張子（最後の「.」より後ろ）を小文字で返す。なければ nil
    static func fileExtension(_ name: ArraySlice<UInt8>) -> String? {
        guard let dot = name.lastIndex(of: 0x2E), dot != name.startIndex, dot + 1 < name.endIndex else { return nil }
        let ext = name[(dot + 1)...]
        guard ext.allSatisfy({ $0 < 0x80 }) else { return nil }
        return String(decoding: ext, as: UTF8.self).lowercased()
    }

    static func isImage(_ name: ArraySlice<UInt8>) -> Bool {
        guard let first = name.first, first != 0x2E, let ext = fileExtension(name) else { return false }
        return imageExtensions.contains(ext)
    }

    /// ファイル名（パスなし）を「前の文字・最後の番号・後ろの文字（拡張子を含む）」に分ける。番号がなければ nil
    static func split(_ name: ArraySlice<UInt8>) -> (head: [UInt8], digits: [UInt8], tail: [UInt8])? {
        var stemEnd = name.endIndex
        if let dot = name.lastIndex(of: 0x2E), dot != name.startIndex { stemEnd = dot }
        let stem = name[name.startIndex..<stemEnd]
        guard let last = stem.lastIndex(where: isDigit) else { return nil }
        var first = last
        while first > stem.startIndex, isDigit(stem[first - 1]) { first -= 1 }
        return (Array(name[name.startIndex..<first]), Array(name[first...last]), Array(name[(last + 1)...]))
    }

    /// 決まりに従って名前を作り直す。番号のない名前は nil
    static func apply(_ rule: Rule, to name: ArraySlice<UInt8>) -> [UInt8]? {
        guard let parts = split(name) else { return nil }
        var digits: [UInt8]
        let width: Int
        switch rule {
        case .pad(let w):
            digits = parts.digits
            width = w
        case .number(let n, let w):
            digits = Array(String(n).utf8)
            width = w
        }
        if digits.count < width { digits = [UInt8](repeating: 0x30, count: width - digits.count) + digits }
        return parts.head + digits + parts.tail
    }
}
