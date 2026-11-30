import Foundation
import ZIPFoundation

/// zip の中のファイルを、展開せずに1つずつメモリへ読む（続けて読む窓のページ用）。
/// ディスクには何も書かない。別々の作業列から同時に呼んでもよい（中で順番に処理する）
public final class ZipPageReader: @unchecked Sendable {
    public enum Failure: LocalizedError, Equatable {
        case openFailed
        case missing
        case tooLarge
        case damaged

        public var errorDescription: String? {
            switch self {
            case .openFailed: return tr("zipを開けませんでした。壊れている可能性があります。", "The archive could not be opened. It may be damaged.")
            case .missing: return tr("このページがzipの中に見つかりませんでした。", "This page was not found in the archive.")
            case .tooLarge: return tr("このページは大きすぎて表示できません。", "This page is too large to show.")
            case .damaged: return tr("このページは壊れていて読めませんでした。", "This page is damaged and couldn’t be read.")
            }
        }
    }

    /// 1ページとして読む上限（これより大きい画像は読まない）
    public static let maxPageBytes: UInt64 = 512 << 20

    private let lock = NSLock()
    private let archive: Archive
    private var entries: [Int: Entry] = [:]

    /// - Parameter entryIndexes: 読む予定のファイルの、目次の番号
    public init(zipURL: URL, entryIndexes: [Int]) throws {
        do { archive = try Archive(url: zipURL, accessMode: .read) } catch { throw Failure.openFailed }
        // 目次の番号で引けるように、必要な番号まで順に読んで覚えておく
        let wanted = Set(entryIndexes)
        let maxIndex = wanted.max() ?? -1
        var i = 0
        for entry in archive {
            if i > maxIndex { break }
            if wanted.contains(i) { entries[i] = entry }
            i += 1
        }
    }

    /// 中身を読む（壊れていないかの確認つき）
    public func data(for entryIndex: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[entryIndex] else { throw Failure.missing }
        guard entry.uncompressedSize <= Self.maxPageBytes else { throw Failure.tooLarge }
        var out = Data()
        out.reserveCapacity(Int(entry.uncompressedSize))
        do {
            _ = try archive.extract(entry, bufferSize: 1 << 20, skipCRC32: false) { out.append($0) }
        } catch {
            throw Failure.damaged
        }
        return out
    }
}
