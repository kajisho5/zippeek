import AppKit
import UniformTypeIdentifiers
import ZipPeekCore

/// 続けて読む（読む窓）と、番号をそろえる（1.jpg → 001.jpg）
extension ArchiveModel {

    // MARK: 続けて読む

    /// 読む窓を使えない理由（使えるなら nil）
    var readerBlocker: String? {
        guard let listing else { return String(localized: "The archive isn’t loaded yet.") }
        if isRemote { return String(localized: "Archives opened from a link can’t be read page by page yet. Download the archive first.") }
        if listing.source != .zip { return String(localized: "Reading page by page works with ZIP and CBZ archives for now.") }
        if readerTarget() == nil { return String(localized: "There are no images to read in this archive.") }
        return nil
    }

    /// そのフォルダの直下にある、続けて読める画像（名前の数字順。パスワード付きは除く）
    func readerPages(in folder: String) -> [ArchiveItem] {
        guard let listing, listing.source == .zip, !isRemote else { return [] }
        return listing.items(in: folder).filter {
            !$0.isFolder && !$0.isEncrypted && $0.entryIndex != nil && PageNumbering.isImageName($0.name)
        }
    }

    /// 続けて読める画像が入っているフォルダ（名前の数字順）。読み終わったら次のフォルダへ進むのに使う
    func readerFolders() -> [String] {
        guard let listing, listing.source == .zip, !isRemote else { return [] }
        var seen = Set<String>()
        var folders: [String] = []
        for f in listing.allFiles where !f.isEncrypted && f.entryIndex != nil && PageNumbering.isImageName(f.name) {
            if seen.insert(f.parentPath).inserted { folders.append(f.parentPath) }
        }
        return folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// 読む対象のフォルダとページ。今見ているフォルダに画像がなければ、画像のある最初のフォルダ
    func readerTarget(preferring item: ArchiveItem? = nil) -> (folder: String, pages: [ArchiveItem])? {
        guard let listing, listing.source == .zip, !isRemote else { return nil }
        var candidates: [String] = []
        if let item, !item.isFolder { candidates.append(item.parentPath) }
        if !isSearching { candidates.append(currentFolder) }
        for folder in candidates {
            let pages = readerPages(in: folder)
            if !pages.isEmpty { return (folder, pages) }
        }
        // allFiles はパスの順。最初に見つかった画像のフォルダを使う
        if let first = listing.allFiles.first(where: { !$0.isEncrypted && PageNumbering.isImageName($0.name) }) {
            let pages = readerPages(in: first.parentPath)
            if !pages.isEmpty { return (first.parentPath, pages) }
        }
        return nil
    }

    /// 読む窓を開く。画像を1つ選んでいれば、そのページから
    func openReader(startingAt item: ArchiveItem? = nil) {
        let chosen = item ?? (selectedItems.count == 1 ? selectedItems.first : nil)
        let start = chosen.flatMap { !$0.isFolder && PageNumbering.isImageName($0.name) ? $0 : nil }
        guard let target = readerTarget(preferring: start) else {
            errorTitle = String(localized: "Couldn’t Open the Reader")
            errorMessage = readerBlocker
            return
        }
        let startPage = start.flatMap { s in target.pages.firstIndex { $0.id == s.id } }
        ReaderWindowManager.shared.open(archive: self, folder: target.folder, pages: target.pages, startPage: startPage)
    }

    // MARK: 番号をそろえる

    /// 番号をそろえられない理由（できるなら nil）
    var renumberBlocker: String? {
        guard let listing else { return String(localized: "The archive isn’t loaded yet.") }
        if isRemote { return ArchiveEdit.Failure.remoteLink.localizedDescription }
        if listing.source != .zip { return String(localized: "Page numbers can be evened out in ZIP and CBZ archives only.") }
        return nil
    }

    /// 元の zip そのものを書きかえられない理由（できるなら nil）。新しい zip を作るほうは、これに関係なくできる
    var renumberInPlaceBlocker: String? {
        if isNested { return ArchiveEdit.Failure.nested.localizedDescription }
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.isWritableFile(atPath: url.path) || !FileManager.default.isWritableFile(atPath: dir.path) {
            return ArchiveEdit.Failure.readOnly.localizedDescription
        }
        return nil
    }

    /// どの名前がどう変わるか（画面の見本と、書き出しの両方に使う）
    func renumberPlan(mode: PageNumbering.Mode) throws -> PageNumbering.Plan {
        guard let listing else { throw PageNumbering.Failure.noImages }
        return try PageNumbering.plan(entries: listing.entries, encoding: listing.encoding, mode: mode)
    }

    func requestRenumber() {
        guard editing == nil, extraction == nil else { return }
        if let blocker = renumberBlocker {
            errorTitle = String(localized: "Couldn’t Number Pages Evenly")
            errorMessage = blocker
            return
        }
        showingRenumber = true
    }

    /// 読み込みが終わってから「番号をそろえる」を出す（読む窓のボタンで、中身を見る窓を開いたばかりのとき）
    func requestRenumberWhenLoaded() {
        if state == .loaded { requestRenumber() } else { pendingRenumber = true }
    }

    /// 番号をそろえた zip を書き出す。keepOriginal なら新しい zip として保存し、そうでなければ元の zip を置きかえる
    func saveRenumbered(_ plan: PageNumbering.Plan, keepOriginal: Bool) {
        guard !plan.isEmpty, editing == nil, extraction == nil else { return }
        let source = url
        let destination: URL
        if keepOriginal {
            let panel = NSSavePanel()
            let ext = source.pathExtension.isEmpty ? "zip" : source.pathExtension
            let stem = source.deletingPathExtension().lastPathComponent
            panel.nameFieldStringValue = String(localized: "\(stem) (numbered)") + "." + ext
            panel.directoryURL = isNested
                ? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                : source.deletingLastPathComponent()
            if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
            panel.canCreateDirectories = true
            panel.message = String(localized: "The original archive is kept as it is.")
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            guard chosen.standardizedFileURL != source.standardizedFileURL else {
                errorTitle = String(localized: "Couldn’t Number Pages Evenly")
                errorMessage = String(localized: "Choose a different name from the original archive, or turn off “Keep the original and make a new ZIP”.")
                return
            }
            destination = chosen
        } else {
            if let blocker = renumberInPlaceBlocker {
                errorTitle = String(localized: "Couldn’t Number Pages Evenly")
                errorMessage = blocker
                return
            }
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = String(localized: "Rename \(plan.changes.count) images inside “\(source.lastPathComponent)”?")
            a.informativeText = String(localized: "The archive itself is changed. This can’t be undone.")
            // 取り消せない操作なので、return キーで押されるのは「キャンセル」
            a.addButton(withTitle: String(localized: "Cancel"))
            a.addButton(withTitle: String(localized: "Rename"))
            guard a.runModal() == .alertSecondButtonReturn else { return }
            destination = source
        }

        // 写すだけなので、元の zip と同じくらいの空きが要る
        let size = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? UInt64) ?? 0
        if let free = Self.freeSpace(at: destination.deletingLastPathComponent()), UInt64(max(free, 0)) < size {
            errorTitle = String(localized: "Couldn’t Number Pages Evenly")
            errorMessage = String(localized: "Not enough free space (needs \(ByteFormat.string(size)), available \(ByteFormat.string(UInt64(max(free, 0))))).")
            return
        }

        editing = String(localized: "Numbering pages…")
        let newRawNames = plan.newRawNames
        let newUnicodeNames = plan.newUnicodeNames
        Task {
            let failure: Error? = await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let temp = destination.deletingLastPathComponent()
                    .appendingPathComponent(".zippeek-\(UUID().uuidString).zip")
                do {
                    try ZipRenamer.write(source, to: temp, newRawNames: newRawNames, newUnicodeNames: newUnicodeNames)
                    // ネットから来た印（安全確認用）を、新しい zip にも引きつぐ
                    Quarantine.propagate(from: source, to: [temp])
                    if fm.fileExists(atPath: destination.path) {
                        _ = try fm.replaceItemAt(destination, withItemAt: temp)
                    } else {
                        try fm.moveItem(at: temp, to: destination)
                    }
                    return nil
                } catch {
                    try? fm.removeItem(at: temp)
                    return error
                }
            }.value
            editing = nil
            if let failure {
                errorTitle = String(localized: "Couldn’t Number Pages Evenly")
                errorMessage = failure.localizedDescription
                return
            }
            if keepOriginal {
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            } else {
                selection.removeAll()
                load()
            }
        }
    }
}
