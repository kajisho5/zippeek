import AppKit
import ImageIO
import Observation
import ZipPeekCore

/// 続けて読む窓1つ分の状態（どのページを、どの向き・どの並べ方で見せているか）
@MainActor
@Observable
final class ReaderModel {
    /// ページの並べ方
    enum Layout: String, CaseIterable, Identifiable {
        /// 1ページずつ
        case single
        /// 2ページずつ（最初のページから組にする）
        case spread
        /// 2ページずつ（表紙だけ1枚で、その次から組にする）
        case spreadCoverAlone

        var id: String { rawValue }
    }

    let archive: ArchiveModel
    private(set) var folder: String
    private(set) var pages: [ArchiveItem]
    /// 今見ているページ（0から。見開きでは、その見開きの最初のページ）
    private(set) var pageIndex: Int
    /// 見開きの組（中身はページ番号。読む順）
    private(set) var spreads: [[Int]] = []
    /// ページを作り直した回数（zip の中身が変わって読み直したときに増える）
    private(set) var generation = 0
    /// 読めなかった理由（zip を開けないなど）
    private(set) var openError: String?
    private(set) var loader: PageImageLoader?

    var rightToLeft: Bool {
        didSet { UserDefaults.standard.set(rightToLeft, forKey: Self.rightToLeftKey) }
    }

    var layout: Layout {
        didSet {
            UserDefaults.standard.set(layout.rawValue, forKey: Self.layoutKey)
            rebuildSpreads()
        }
    }

    static let rightToLeftKey = "readerRightToLeft"
    static let layoutKey = "readerLayout"
    private static let positionsKey = "readerPositions"

    init(archive: ArchiveModel, folder: String, pages: [ArchiveItem], startPage: Int?) {
        self.archive = archive
        self.folder = folder
        self.pages = pages
        let d = UserDefaults.standard
        // 日本語の漫画は右から左に読むので、日本語で使っている人は右から左を標準にする
        rightToLeft = d.object(forKey: Self.rightToLeftKey) as? Bool ?? L10n.isJapanese
        layout = Layout(rawValue: d.string(forKey: Self.layoutKey) ?? "") ?? .spreadCoverAlone
        let remembered = Self.rememberedPage(for: Self.positionKey(archive.url, folder))
        pageIndex = min(max(startPage ?? remembered ?? 0, 0), max(pages.count - 1, 0))
        rebuildSpreads()
        openLoader()
    }

    // MARK: ページの組

    private func rebuildSpreads() {
        let all = Array(pages.indices)
        switch layout {
        case .single:
            spreads = all.map { [$0] }
        case .spread:
            spreads = stride(from: 0, to: all.count, by: 2).map { Array(all[$0..<min($0 + 2, all.count)]) }
        case .spreadCoverAlone:
            spreads = all.isEmpty ? [] : [[0]] + stride(from: 1, to: all.count, by: 2).map { Array(all[$0..<min($0 + 2, all.count)]) }
        }
        // 今のページが入っている組の、最初のページに合わせる
        if let s = spreads.first(where: { $0.contains(pageIndex) }), let first = s.first { pageIndex = first }
    }

    /// 今見ている組の番号
    var spreadIndex: Int { spreads.firstIndex { $0.contains(pageIndex) } ?? 0 }

    var currentSpread: [Int] { spreads.indices.contains(spreadIndex) ? spreads[spreadIndex] : [] }

    /// 「12–13 / 186」のような、今の位置の表示
    var indicator: String {
        let s = currentSpread
        guard let first = s.first, let last = s.last else { return "" }
        let here = first == last ? "\(first + 1)" : "\(first + 1)–\(last + 1)"
        return "\(here) / \(pages.count)"
    }

    // MARK: 移動

    func go(toSpread index: Int) {
        guard spreads.indices.contains(index), let first = spreads[index].first, first != pageIndex else { return }
        pageIndex = first
        rememberPosition()
    }

    func go(toPage page: Int) {
        guard let s = spreads.firstIndex(where: { $0.contains(page) }) else { return }
        go(toSpread: s)
    }

    func next() { go(toSpread: spreadIndex + 1) }
    func previous() { go(toSpread: spreadIndex - 1) }
    func first() { go(toSpread: 0) }
    func last() { go(toSpread: spreads.count - 1) }

    var canGoNext: Bool { spreadIndex + 1 < spreads.count }
    var canGoPrevious: Bool { spreadIndex > 0 }

    // MARK: 読みかけの位置（zip とフォルダごとに覚える）

    private static func positionKey(_ url: URL, _ folder: String) -> String { url.path + "\n" + folder }

    private static func rememberedPage(for key: String) -> Int? {
        let list = UserDefaults.standard.array(forKey: positionsKey) as? [[String: Any]] ?? []
        return list.last { $0["k"] as? String == key }?["p"] as? Int
    }

    private func rememberPosition() {
        // 中から開いた一時ファイルは、次に同じ場所にあるとは限らないので覚えない
        guard archive.url.isFileURL, !archive.isNested else { return }
        let key = Self.positionKey(archive.url, folder)
        var list = UserDefaults.standard.array(forKey: Self.positionsKey) as? [[String: Any]] ?? []
        list.removeAll { $0["k"] as? String == key }
        list.append(["k": key, "p": pageIndex])
        // 覚えるのは新しい順に 200 件まで
        if list.count > 200 { list.removeFirst(list.count - 200) }
        UserDefaults.standard.set(list, forKey: Self.positionsKey)
    }

    // MARK: 読み込み

    private func openLoader() {
        let indexes = pages.compactMap(\.entryIndex)
        do {
            loader = PageImageLoader(reader: try ZipPageReader(zipURL: archive.url, entryIndexes: indexes), entryIndexes: indexes)
            openError = nil
        } catch {
            loader = nil
            openError = error.localizedDescription
        }
    }

    /// zip が書きかえられた（番号をそろえた）あとに、同じフォルダのページを読み直す
    func reload(folder: String, pages: [ArchiveItem]) {
        self.folder = folder
        self.pages = pages
        pageIndex = min(pageIndex, max(pages.count - 1, 0))
        rebuildSpreads()
        openLoader()
        generation += 1
    }

    /// 前後のページを先に読んでおく（めくったときに待たせない）
    func prefetchAround() {
        guard let loader else { return }
        let s = spreadIndex
        for i in [s + 1, s - 1, s + 2] where spreads.indices.contains(i) {
            for page in spreads[i] { loader.prefetch(page: page) }
        }
    }
}

/// zip の中の画像を、表示用の大きさに縮めて読む。読んだものは少しだけ覚えておく
final class PageImageLoader: @unchecked Sendable {
    enum Failure: LocalizedError {
        case notAnImage

        var errorDescription: String? {
            String(localized: "This file couldn’t be shown as an image.")
        }
    }

    private let reader: ZipPageReader
    private let entryIndexes: [Int]
    private let fullCache = NSCache<NSNumber, CGImage>()
    private let thumbCache = NSCache<NSNumber, CGImage>()
    private let lock = NSLock()
    private var running: [String: Task<CGImage, Error>] = [:]

    /// 表示用に読む大きさ（長い辺のピクセル数）。拡大しても文字が読める程度
    static let fullPixels = 3200
    static let thumbnailPixels = 240

    init(reader: ZipPageReader, entryIndexes: [Int]) {
        self.reader = reader
        self.entryIndexes = entryIndexes
        fullCache.countLimit = 8
        thumbCache.countLimit = 600
    }

    func cached(page: Int, thumbnail: Bool = false) -> CGImage? {
        (thumbnail ? thumbCache : fullCache).object(forKey: NSNumber(value: page))
    }

    func prefetch(page: Int) {
        guard cached(page: page) == nil else { return }
        _ = task(page: page, thumbnail: false)
    }

    func image(page: Int, thumbnail: Bool = false) async throws -> CGImage {
        if let hit = cached(page: page, thumbnail: thumbnail) { return hit }
        return try await task(page: page, thumbnail: thumbnail).value
    }

    /// 同じページを同時に何度も読まないよう、読んでいる最中の作業を使い回す
    private func task(page: Int, thumbnail: Bool) -> Task<CGImage, Error> {
        let key = "\(page)-\(thumbnail)"
        lock.lock()
        defer { lock.unlock() }
        if let t = running[key] { return t }
        let reader = self.reader
        let entryIndexes = self.entryIndexes
        let cache = thumbnail ? thumbCache : fullCache
        let t = Task.detached(priority: thumbnail ? .utility : .userInitiated) { [weak self] () throws -> CGImage in
            defer { self?.finished(key) }
            guard entryIndexes.indices.contains(page) else { throw ZipPageReader.Failure.missing }
            let data = try reader.data(for: entryIndexes[page])
            let image = try Self.decode(data, maxPixels: thumbnail ? Self.thumbnailPixels : Self.fullPixels)
            cache.setObject(image, forKey: NSNumber(value: page))
            return image
        }
        running[key] = t
        return t
    }

    private func finished(_ key: String) {
        lock.lock()
        running[key] = nil
        lock.unlock()
    }

    /// 画像を、長い辺が maxPixels 以下になるように読む（元がそれより小さければそのまま）。写真の向きの情報も反映する
    static func decode(_ data: Data, maxPixels: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw Failure.notAnImage }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw Failure.notAnImage }
        return image
    }
}
