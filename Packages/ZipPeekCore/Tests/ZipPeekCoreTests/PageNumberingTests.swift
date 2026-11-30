import XCTest
import ZIPFoundation
@testable import ZipPeekCore

/// 番号をそろえる計算（PageNumbering）、名前だけ変えた zip の書き出し（ZipRenamer）、
/// 展開せずに1ページずつ読む部品（ZipPageReader）のテスト。名前はすべて架空
final class PageNumberingTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        L10n.override = true
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ZipPeek-pages-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func entries(_ names: [String], utf8Flag: Bool = true) throws -> [ZipEntry] {
        var b = ZipBuilder()
        b.items = names.map { .init(rawName: Data($0.utf8), content: Data($0.utf8), utf8Flag: utf8Flag) }
        let url = dir.appendingPathComponent("\(UUID().uuidString).zip")
        try b.write(to: url)
        return try ZipDirectory.read(url: url)
    }

    private func names(_ plan: PageNumbering.Plan) -> [String: String] {
        Dictionary(uniqueKeysWithValues: plan.changes.map { ($0.folder.isEmpty ? $0.oldName : $0.folder + "/" + $0.oldName, $0.newName) })
    }

    // MARK: 計算

    // 1.jpg → 001.jpg。番号のない画像・画像以外・Mac の管理用データはそのまま。フォルダごとに考える
    func testPadsNumbersPerFolder() throws {
        let e = try entries([
            "サンプル漫画/本編/1.jpg", "サンプル漫画/本編/2.jpg", "サンプル漫画/本編/10.jpg",
            "サンプル漫画/本編/cover.jpg", "サンプル漫画/本編/メモ2.txt",
            "サンプル漫画/おまけ/page1.PNG", "サンプル漫画/おまけ/page10.PNG",
            "__MACOSX/サンプル漫画/本編/._1.jpg", "サンプル漫画/本編/.hidden3.jpg"
        ])
        let plan = try PageNumbering.plan(entries: e, encoding: .utf8, mode: .pad)
        XCTAssertEqual(plan.imageCount, 6)
        XCTAssertEqual(names(plan), [
            "サンプル漫画/本編/1.jpg": "001.jpg", "サンプル漫画/本編/2.jpg": "002.jpg", "サンプル漫画/本編/10.jpg": "010.jpg",
            "サンプル漫画/おまけ/page1.PNG": "page001.PNG", "サンプル漫画/おまけ/page10.PNG": "page010.PNG"
        ])
        // 書きかえるのはファイル名の部分だけで、フォルダの部分はそのまま
        XCTAssertEqual(plan.newRawNames[0], Data("サンプル漫画/本編/001.jpg".utf8))
        XCTAssertNil(plan.newRawNames[3])
        // 変更は、フォルダの中では番号順に並ぶ
        XCTAssertEqual(plan.changes.filter { $0.folder.hasSuffix("本編") }.map(\.newName), ["001.jpg", "002.jpg", "010.jpg"])
    }

    // 1000枚を超えるときは4けた。文字の後ろの番号だけをそろえる
    func testUsesFourDigitsWhenNeeded() throws {
        let e = try entries(["vol2_5.jpeg", "vol2_99.jpeg", "vol2_1234.jpeg", "vol2_5a.webp"])
        let plan = try PageNumbering.plan(entries: e, encoding: .utf8, mode: .pad)
        XCTAssertEqual(names(plan), ["vol2_5.jpeg": "vol2_0005.jpeg", "vol2_99.jpeg": "vol2_0099.jpeg", "vol2_5a.webp": "vol2_0005a.webp"])
    }

    // すでにそろっていれば、変えるものはない
    func testNothingToChangeWhenAlreadyPadded() throws {
        let plan = try PageNumbering.plan(entries: try entries(["001.jpg", "002.jpg", "cover.png"]), encoding: .utf8, mode: .pad)
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.imageCount, 3)
        XCTAssertTrue(plan.newRawNames.isEmpty)
    }

    // 1.jpg と 01.jpg は同じ 001.jpg になってしまうので、止めて知らせる（大文字小文字だけの違いも同じ）
    func testStopsOnDuplicateNumbers() throws {
        XCTAssertThrowsError(try PageNumbering.plan(entries: try entries(["本編/1.jpg", "本編/01.jpg", "本編/2.jpg"]), encoding: .utf8, mode: .pad)) { error in
            guard case PageNumbering.Failure.duplicate(let a, let b, let folder) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(Set([a, b]), ["1.jpg", "01.jpg"])
            XCTAssertEqual(folder, "本編")
            XCTAssertTrue(error.localizedDescription.contains("同じ番号"))
        }
        XCTAssertThrowsError(try PageNumbering.plan(entries: try entries(["p1.jpg", "P001.JPG"]), encoding: .utf8, mode: .pad))
        // 別のフォルダなら、同じ番号でもぶつからない
        XCTAssertNoThrow(try PageNumbering.plan(entries: try entries(["a/1.jpg", "b/1.jpg"]), encoding: .utf8, mode: .pad))
    }

    func testNoImages() throws {
        XCTAssertThrowsError(try PageNumbering.plan(entries: try entries(["メモ.txt", "folder/clip_1.mov"]), encoding: .utf8, mode: .pad)) {
            XCTAssertEqual($0 as? PageNumbering.Failure, .noImages)
        }
    }

    // ふり直し：並び順のまま 001 から。番号が飛んでいても詰める。番号のない画像はそのまま
    func testRenumbersInNaturalOrder() throws {
        let e = try entries(["scan_20.jpg", "scan_3.jpg", "scan_7.jpg", "cover.jpg", "scan_100.jpg"])
        let plan = try PageNumbering.plan(entries: e, encoding: .utf8, mode: .renumber)
        XCTAssertEqual(names(plan), [
            "scan_3.jpg": "scan_001.jpg", "scan_7.jpg": "scan_002.jpg", "scan_20.jpg": "scan_003.jpg", "scan_100.jpg": "scan_004.jpg"
        ])
    }

    func testImageNames() {
        XCTAssertTrue(PageNumbering.isImageName("1.JPG"))
        XCTAssertTrue(PageNumbering.isImageName("表紙.webp"))
        XCTAssertFalse(PageNumbering.isImageName(".1.jpg"))
        XCTAssertFalse(PageNumbering.isImageName("jpg"))
        XCTAssertFalse(PageNumbering.isImageName("メモ.txt"))
        XCTAssertFalse(PageNumbering.isImageName("1.jpg.zip"))
    }

    // 日本語Windowsで作った zip（Shift_JIS の名前）でも、番号の部分だけを安全に書きかえる
    func testShiftJISNamesKeepTheirBytes() throws {
        #if canImport(Darwin)
        var b = ZipBuilder()
        b.items = [
            .init(rawName: Sample.sjisFolder + Data("1.jpg".utf8), content: Data("a".utf8)),
            .init(rawName: Sample.sjisFolder + Data("12.jpg".utf8), content: Data("b".utf8))
        ]
        let url = dir.appendingPathComponent("win.zip")
        try b.write(to: url)
        let e = try ZipDirectory.read(url: url)
        let plan = try PageNumbering.plan(entries: e, encoding: NameEncoding.detect(e), mode: .pad)
        XCTAssertEqual(plan.changes.map(\.folder), ["素材", "素材"])
        XCTAssertEqual(plan.changes.map(\.newName), ["001.jpg", "012.jpg"])
        XCTAssertEqual(plan.newRawNames[0], Sample.sjisFolder + Data("001.jpg".utf8))
        #else
        throw XCTSkip("Shift_JIS の読み取りは Mac で確かめる")
        #endif
    }

    // MARK: 書き出し

    /// 圧縮ありの zip を作る（中身は「ページ番号の文字」を並べたもの）
    private func makeArchive(_ names: [String], at url: URL) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for name in names {
            let body = Data(String(repeating: name + "\n", count: 400).utf8)
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(body.count), compressionMethod: .deflate) { pos, size in
                body.subdata(in: Int(pos)..<Int(pos) + size)
            }
        }
    }

    private func read(_ name: String, in url: URL) throws -> Data {
        let e = try ZipDirectory.read(url: url)
        let listing = ArchiveListing.build(entries: e)
        let item = try XCTUnwrap(listing.allFiles.first { $0.path == name }, "\(name) がない")
        return try ZipPageReader(zipURL: url, entryIndexes: [try XCTUnwrap(item.entryIndex)]).data(for: try XCTUnwrap(item.entryIndex))
    }

    // 名前だけ変わり、中身は1バイトも変わらない。ほかの道具（unzip・7-Zip）でも正しい zip として読める
    func testRenamedArchiveIsValidAndKeepsContent() throws {
        let src = dir.appendingPathComponent("サンプル漫画_第1巻.zip")
        let pages = (1...12).map { "本編/\($0).jpg" }
        try makeArchive(pages + ["本編/cover.jpg", "あとがき.txt"], at: src)
        let before = try Data(contentsOf: src)

        let plan = try PageNumbering.plan(entries: try ZipDirectory.read(url: src), encoding: .utf8, mode: .pad)
        XCTAssertEqual(plan.changes.count, 12)
        let out = dir.appendingPathComponent("out.zip")
        var lastProgress = 0.0
        try ZipRenamer.write(src, to: out, newRawNames: plan.newRawNames, newUnicodeNames: plan.newUnicodeNames,
                             onProgress: { lastProgress = $0 })
        XCTAssertEqual(lastProgress, 1)
        // 元の zip は変わっていない
        XCTAssertEqual(try Data(contentsOf: src), before)

        let listing = try ArchiveListing.load(url: out)
        XCTAssertEqual(listing.items(in: "本編").map(\.name),
                       (1...12).map { String(format: "%03d.jpg", $0) } + ["cover.jpg"])
        XCTAssertEqual(listing.items(in: "").map(\.name), ["本編", "あとがき.txt"])
        // 中身が入れ替わっていない（010.jpg は、元の 10.jpg）
        XCTAssertEqual(try read("本編/010.jpg", in: out), try read("本編/10.jpg", in: src))
        XCTAssertEqual(try read("本編/002.jpg", in: out), try read("本編/2.jpg", in: src))
        XCTAssertEqual(try read("あとがき.txt", in: out), try read("あとがき.txt", in: src))
        // 名前が 2 文字ずつ（1けたは 2 文字、2けたは 1 文字）長くなった分だけ大きくなる：ローカルヘッダと目次の2か所
        let grown = (9 * 2 + 3 * 1) * 2
        XCTAssertEqual(try Data(contentsOf: out).count, before.count + grown)

        // Mac に入っている unzip でも確かめる
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/unzip") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            p.arguments = ["-tqq", out.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "unzip -t が失敗")
        }
        // 同梱の 7-Zip でも確かめる（CI では本物の 7-Zip がある）
        if let sevenZip = SevenZip.bundled() {
            _ = try sevenZip.run(["t", out.path], password: nil)
        }
    }

    // 4GB超え用の書き方（ZIP64）の zip でも、位置を正しく書き直す。コメントも残す
    func testRenamesZip64Archive() throws {
        var b = ZipBuilder()
        b.forceZIP64 = true
        b.comment = Data("kakuu comment".utf8)
        b.items = [
            .init(rawName: Data("2.png".utf8), content: Data(repeating: 2, count: 300), utf8Flag: true),
            .init(rawName: Data("10.png".utf8), content: Data(repeating: 10, count: 500), utf8Flag: true),
            .init(rawName: Data("メモ.txt".utf8), content: Data("memo".utf8), utf8Flag: true)
        ]
        let src = dir.appendingPathComponent("z64.zip")
        try b.write(to: src)
        let plan = try PageNumbering.plan(entries: try ZipDirectory.read(url: src), encoding: .utf8, mode: .pad)
        let out = dir.appendingPathComponent("z64-out.zip")
        try ZipRenamer.write(src, to: out, newRawNames: plan.newRawNames)
        let e = try ZipDirectory.read(url: out)
        XCTAssertEqual(e.map { $0.name(using: .utf8) }, ["002.png", "010.png", "メモ.txt"])
        XCTAssertEqual(e.map(\.size), [300, 500, 4])
        // 書き直した位置に、本当にそのファイルの本体がある
        let blob = try Data(contentsOf: out)
        for entry in e {
            let at = Int(entry.localHeaderOffset)
            XCTAssertEqual(blob.u32(at), 0x0403_4b50)
            let nameLen = Int(blob.u16(at + 26))
            XCTAssertEqual(blob.subdata(in: (at + 30)..<(at + 30 + nameLen)), entry.rawName)
        }
        XCTAssertTrue(blob.suffix(13) == Data("kakuu comment".utf8))
    }

    // 「Unicodeの名前」拡張が付いている zip では、拡張の中の名前と照合用の値も一緒に直す
    func testUpdatesUnicodeNameExtra() throws {
        var b = ZipBuilder()
        b.items = [
            .init(rawName: Sample.sjisFolder + Data("3.jpg".utf8), content: Data("c".utf8), unicodeName: "素材/3.jpg"),
            .init(rawName: Sample.sjisFolder + Data("11.jpg".utf8), content: Data("d".utf8), unicodeName: "素材/11.jpg")
        ]
        let src = dir.appendingPathComponent("uni.zip")
        try b.write(to: src)
        let plan = try PageNumbering.plan(entries: try ZipDirectory.read(url: src), encoding: .shiftJIS, mode: .pad)
        XCTAssertEqual(plan.newUnicodeNames[0], "素材/003.jpg")
        let out = dir.appendingPathComponent("uni-out.zip")
        try ZipRenamer.write(src, to: out, newRawNames: plan.newRawNames, newUnicodeNames: plan.newUnicodeNames)
        let e = try ZipDirectory.read(url: out)
        // unicodeName は、照合用の値（生の名前の CRC）が合っているときだけ読み取られる
        XCTAssertEqual(e.map(\.unicodeName), ["素材/003.jpg", "素材/011.jpg"])
        XCTAssertEqual(e[0].rawName, Sample.sjisFolder + Data("003.jpg".utf8))
    }

    // 止めたら「中止」で終わる
    func testCancel() throws {
        let src = dir.appendingPathComponent("c.zip")
        try makeArchive(["1.jpg", "2.jpg"], at: src)
        let plan = try PageNumbering.plan(entries: try ZipDirectory.read(url: src), encoding: .utf8, mode: .pad)
        XCTAssertThrowsError(try ZipRenamer.write(src, to: dir.appendingPathComponent("c-out.zip"),
                                                  newRawNames: plan.newRawNames, isCancelled: { true })) {
            XCTAssertEqual($0 as? ZipRenamer.Failure, .cancelled)
        }
    }

    // MARK: 1ページずつ読む

    func testPageReaderReadsWithoutExtracting() throws {
        let src = dir.appendingPathComponent("read.zip")
        try makeArchive(["1.jpg", "2.jpg", "3.jpg"], at: src)
        let reader = try ZipPageReader(zipURL: src, entryIndexes: [0, 2])
        XCTAssertEqual(try reader.data(for: 2), Data(String(repeating: "3.jpg\n", count: 400).utf8))
        XCTAssertEqual(try reader.data(for: 0), Data(String(repeating: "1.jpg\n", count: 400).utf8))
        // 頼んでいない番号は「見つからない」
        XCTAssertThrowsError(try reader.data(for: 1)) { XCTAssertEqual($0 as? ZipPageReader.Failure, .missing) }
        XCTAssertThrowsError(try ZipPageReader(zipURL: dir.appendingPathComponent("nai.zip"), entryIndexes: [0])) {
            XCTAssertEqual($0 as? ZipPageReader.Failure, .openFailed)
        }
        // 一時ファイルを作っていない
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["read.zip"])
    }
}
