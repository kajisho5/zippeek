import AppKit
import ImageIO
import Observation
import ZipPeekCore

/// 続けて読む窓1つ分の状態（どのページを、どの向き・どの並べ方で見せているか）。
/// 最後のページの先には「次は ○○」の案内を1枚はさみ、もう一度進むと、同じ zip の次のフォルダか、
/// 同じ場所にある次の zip（名前の数字順）を続けて開く。最初のページの手前も同じ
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

    /// 続けて読める先（次・前）
    enum Neighbor: Equatable {
        /// 同じ圧縮ファイルの中の、別のフォルダ
        case folder(String)
        /// 同じ場所にある、別の圧縮ファイル
        case archive(URL)

        var name: String {
            switch self {
            case .folder(let path): return String(path.split(separator: "/").last ?? Substring(path))
            case .archive(let url): return url.lastPathComponent
            }
        }
    }

    /// ページ以外のもの（案内など）を、ページ番号の代わりに表す値。組（spreads）の中に、ページ番号と同じ形で入れる
    enum Slot {
        /// 「前は ○○」の案内
        static let previousGuide = -1
        /// 「次は ○○」の案内
        static let nextGuide = -2
        /// 案内のさらに先。ここへ進むと、次（前）を開く
        static let openNext = -3
        static let openPrevious = -4
    }

    private(set) var archive: ArchiveModel
    /// この窓が自分で開いた圧縮ファイル（続けて開いた次の zip）。中身を見る窓のものではないので、使い終わったら自分で閉じる
    private var ownsArchive = false
    private(set) var folder: String
    private(set) var pages: [ArchiveItem]
    /// 今見ているページ（0から。見開きでは、その見開きの最初のページ）。案内を見ているときは Slot の値
    private(set) var pageIndex: Int
    /// 並べるものの組（中身はページ番号か Slot の値。読む順）
    private(set) var spreads: [[Int]] = []
    /// ページを作り直した回数（zip の中身が変わって読み直したとき・別の zip へ移ったときに増える）
    private(set) var generation = 0
    /// 読めなかった理由（zip を開けないなど）
    private(set) var openError: String?
    private(set) var loader: PageImageLoader?
    /// 続けて読める先。最後のページ（または最初のページで「戻る」）に来るまでは調べない
    private(set) var previousNeighbor: Neighbor?
    private(set) var nextNeighbor: Neighbor?
    private var neighborsResolved = false
    /// 次（前）を開いている最中
    private(set) var isOpeningNeighbor = false
    /// 画面に出すお知らせ（次の zip を開けなかったなど）
    var notice: String?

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
        resolveNeighborsIfAtEnd()
    }

    // MARK: ページの組

    private func rebuildSpreads() {
        let all = Array(pages.indices)
        var content: [[Int]]
        switch layout {
        case .single:
            content = all.map { [$0] }
        case .spread:
            content = stride(from: 0, to: all.count, by: 2).map { Array(all[$0..<min($0 + 2, all.count)]) }
        case .spreadCoverAlone:
            content = all.isEmpty ? [] : [[0]] + stride(from: 1, to: all.count, by: 2).map { Array(all[$0..<min($0 + 2, all.count)]) }
        }
        if previousNeighbor != nil { content = [[Slot.openPrevious], [Slot.previousGuide]] + content }
        if nextNeighbor != nil { content += [[Slot.nextGuide], [Slot.openNext]] }
        spreads = content
        // 今のページが入っている組の、最初のページに合わせる
        if let s = spreads.first(where: { $0.contains(pageIndex) }), let first = s.first { pageIndex = first }
    }

    /// 今見ている組の番号
    var spreadIndex: Int { spreads.firstIndex { $0.contains(pageIndex) } ?? 0 }

    var currentSpread: [Int] { spreads.indices.contains(spreadIndex) ? spreads[spreadIndex] : [] }

    /// ページが入っている組（案内などを除く）の、最初と最後の番号
    private var contentRange: ClosedRange<Int>? {
        guard let first = spreads.firstIndex(where: { ($0.first ?? -1) >= 0 }),
              let last = spreads.lastIndex(where: { ($0.first ?? -1) >= 0 }) else { return nil }
        return first...last
    }

    /// その値（ページ番号か Slot の値）で始まる組
    func spread(startingAt key: Int) -> [Int]? { spreads.first { $0.first == key } }

    /// 「12–13 / 186」のような、今の位置の表示。案内を見ているときは「次：○○」
    var indicator: String {
        let s = currentSpread
        guard let first = s.first, let last = s.last else { return "" }
        switch first {
        case Slot.nextGuide, Slot.openNext:
            return nextNeighbor.map { String(localized: "Next: \($0.name)") } ?? ""
        case Slot.previousGuide, Slot.openPrevious:
            return previousNeighbor.map { String(localized: "Previous: \($0.name)") } ?? ""
        default:
            let here = first == last ? "\(first + 1)" : "\(first + 1)–\(last + 1)"
            return "\(here) / \(pages.count)"
        }
    }

    // MARK: 移動

    func go(toSpread index: Int) {
        guard spreads.indices.contains(index), let first = spreads[index].first, !isOpeningNeighbor else { return }
        // 案内のさらに先へ進んだら、次（前）を開く
        if first == Slot.openNext { pageIndex = first; openNeighbor(forward: true); return }
        if first == Slot.openPrevious { pageIndex = first; openNeighbor(forward: false); return }
        guard first != pageIndex else { return }
        pageIndex = first
        if first >= 0 { rememberPosition() }
        resolveNeighborsIfAtEnd()
    }

    /// その値で始まる組へ（ページめくりの部品から）
    func go(toSpreadStartingAt key: Int) {
        guard let index = spreads.firstIndex(where: { $0.first == key }) else { return }
        go(toSpread: index)
    }

    func go(toPage page: Int) {
        guard page >= 0, let s = spreads.firstIndex(where: { $0.contains(page) }) else { return }
        go(toSpread: s)
    }

    func next() { go(toSpread: spreadIndex + 1) }

    func previous() {
        // 最初のページで「戻る」を押したときに、はじめて前に続くものを調べる
        if spreadIndex == 0, !neighborsResolved { resolveNeighbors() }
        go(toSpread: spreadIndex - 1)
    }

    func first() { if let r = contentRange { go(toSpread: r.lowerBound) } }
    func last() { if let r = contentRange { go(toSpread: r.upperBound) } }

    // MARK: 続けて読む先（次のフォルダ・次の zip）

    /// 最後のページに来たら、続きがあるかを調べる。
    /// （最初から調べないのは、デスクトップなどのフォルダの中を見るときに Mac が許可を聞くことがあるため。必要になってから聞く）
    private func resolveNeighborsIfAtEnd() {
        guard !neighborsResolved, let r = contentRange, spreadIndex == r.upperBound else { return }
        resolveNeighbors()
    }

    private func resolveNeighbors() {
        guard !neighborsResolved else { return }
        neighborsResolved = true
        // 1) 同じ圧縮ファイルの中の、前後のフォルダ
        let folders = archive.readerFolders()
        if let i = folders.firstIndex(of: folder) {
            if i > 0 { previousNeighbor = .folder(folders[i - 1]) }
            if i + 1 < folders.count { nextNeighbor = .folder(folders[i + 1]) }
        }
        // 2) なければ、同じ場所にある前後の zip
        let siblings = Self.siblingArchives(of: archive)
        if let i = siblings.firstIndex(of: archive.url.standardizedFileURL) {
            if previousNeighbor == nil, i > 0 { previousNeighbor = .archive(siblings[i - 1]) }
            if nextNeighbor == nil, i + 1 < siblings.count { nextNeighbor = .archive(siblings[i + 1]) }
        }
        if previousNeighbor != nil || nextNeighbor != nil { rebuildSpreads() }
    }

    /// 同じフォルダにある zip・cbz を、名前の数字順（第1巻 → 第2巻 → 第10巻）に並べたもの
    private static func siblingArchives(of archive: ArchiveModel) -> [URL] {
        // リンクのままのぞいているもの・中から開いた一時ファイルには、続きはない
        guard archive.url.isFileURL, !archive.isNested, !archive.isRemote else { return [] }
        let dir = archive.url.deletingLastPathComponent()
        guard let all = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
        return all.filter { ArchiveKind.isZip($0) }
            .map(\.standardizedFileURL)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 案内のボタンから
    func openNext() { if nextNeighbor != nil { openNeighbor(forward: true) } }
    func openPrevious() { if previousNeighbor != nil { openNeighbor(forward: false) } }

    /// 次（前）を開く。次へ進んだときは1ページ目から、前へ戻ったときは最後のページから
    private func openNeighbor(forward: Bool) {
        guard !isOpeningNeighbor, let neighbor = forward ? nextNeighbor : previousNeighbor else { return }
        switch neighbor {
        case .folder(let path):
            let found = archive.readerPages(in: path)
            guard !found.isEmpty else { failToOpen(neighbor.name); return }
            show(archive: archive, owns: ownsArchive, folder: path, pages: found, fromEnd: !forward)
        case .archive(let url):
            isOpeningNeighbor = true
            Task {
                await openArchive(startingAt: url, forward: forward)
                isOpeningNeighbor = false
            }
        }
    }

    /// url の圧縮ファイルを開く。画像がない・開けないものは飛ばして、その先を順に試す
    private func openArchive(startingAt url: URL, forward: Bool) async {
        let siblings = Self.siblingArchives(of: archive)
        guard var i = siblings.firstIndex(of: url.standardizedFileURL) else {
            failToOpen(url.lastPathComponent)
            return
        }
        var tried = 0
        while siblings.indices.contains(i), tried < 20 {
            tried += 1
            let candidate = ArchiveModel(url: siblings[i])
            candidate.load()
            while candidate.state == .loading {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            let folders = candidate.readerFolders()
            if candidate.state == .loaded, let target = forward ? folders.first : folders.last {
                let found = candidate.readerPages(in: target)
                if !found.isEmpty {
                    show(archive: candidate, owns: true, folder: target, pages: found, fromEnd: !forward)
                    return
                }
            }
            candidate.close()
            i += forward ? 1 : -1
        }
        failToOpen(url.lastPathComponent)
    }

    private func failToOpen(_ name: String) {
        notice = String(localized: "“\(name)” couldn’t be opened to read on, or it has no images.")
        // 案内のページへ戻す
        let guide = pageIndex == Slot.openNext ? Slot.nextGuide : pageIndex == Slot.openPrevious ? Slot.previousGuide : pageIndex
        pageIndex = guide
    }

    /// 表示するものを入れ替える（別のフォルダ・別の zip へ移る、または読み直す）
    private func show(archive newArchive: ArchiveModel, owns: Bool, folder newFolder: String, pages newPages: [ArchiveItem], fromEnd: Bool) {
        // 先に入れ替えてから古いほうを閉じる（閉じると、それを使っている読む窓も閉じられるため）
        let old = archive, ownedOld = ownsArchive
        archive = newArchive
        ownsArchive = owns
        if ownedOld, old !== newArchive { old.close() }
        folder = newFolder
        pages = newPages
        previousNeighbor = nil
        nextNeighbor = nil
        neighborsResolved = false
        pageIndex = fromEnd ? max(newPages.count - 1, 0) : 0
        rebuildSpreads()
        openLoader()
        generation += 1
        rememberPosition()
        resolveNeighborsIfAtEnd()
    }

    // MARK: 読みかけの位置（zip とフォルダごとに覚える）

    private static func positionKey(_ url: URL, _ folder: String) -> String { url.path + "\n" + folder }

    private static func rememberedPage(for key: String) -> Int? {
        let list = UserDefaults.standard.array(forKey: positionsKey) as? [[String: Any]] ?? []
        return list.last { $0["k"] as? String == key }?["p"] as? Int
    }

    private func rememberPosition() {
        // 中から開いた一時ファイルは、次に同じ場所にあるとは限らないので覚えない
        guard archive.url.isFileURL, !archive.isNested, pageIndex >= 0 else { return }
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

    /// zip が書きかえられた（番号をそろえた）あとに、同じフォルダのページを読み直す。
    /// 中身を見る窓が同じ zip を開いていれば、その窓のものを使う
    func reload(from source: ArchiveModel, pages newPages: [ArchiveItem]) {
        let keep = max(pageIndex, 0)
        let old = archive, ownedOld = ownsArchive
        if archive !== source { ownsArchive = false }
        archive = source
        if ownedOld, old !== source { old.close() }
        pages = newPages
        previousNeighbor = nil
        nextNeighbor = nil
        neighborsResolved = false
        pageIndex = min(keep, max(newPages.count - 1, 0))
        rebuildSpreads()
        openLoader()
        generation += 1
        resolveNeighborsIfAtEnd()
    }

    /// 窓を閉じるとき
    func close() {
        if ownsArchive { archive.close() }
        ownsArchive = false
    }

    /// 前後のページを先に読んでおく（めくったときに待たせない）
    func prefetchAround() {
        guard let loader else { return }
        let s = spreadIndex
        for i in [s + 1, s - 1, s + 2] where spreads.indices.contains(i) {
            for page in spreads[i] where page >= 0 { loader.prefetch(page: page) }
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
