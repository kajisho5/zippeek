import AppKit
import SwiftUI
import ZipPeekCore

/// 続けて読む窓をまとめて管理する（開く・閉じる・キーボードでのページ送り）
@MainActor
final class ReaderWindowManager: NSObject, NSWindowDelegate {
    static let shared = ReaderWindowManager()

    private var readers: [(window: NSWindow, model: ReaderModel)] = []
    private var keyMonitor: Any?

    /// 圧縮ファイルの中の画像を、続けて読む窓で開く。同じ zip・同じフォルダの窓がもうあれば、それを手前に出す
    func open(archive: ArchiveModel, folder: String, pages: [ArchiveItem], startPage: Int?) {
        if let existing = readers.first(where: { $0.model.archive === archive && $0.model.folder == folder }) {
            if let startPage { existing.model.go(toPage: startPage) }
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        let model = ReaderModel(archive: archive, folder: folder, pages: pages, startPage: startPage)
        let host = NSHostingController(rootView: ReaderView(model: model))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = host
        window.setContentSize(NSSize(width: 1000, height: 700))
        window.contentMinSize = NSSize(width: 640, height: 480)
        window.title = archive.url.lastPathComponent
        // 読む窓は、Mac の設定がライトでも黒い見た目にする（ページに集中できるように）
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.toolbarStyle = .unified
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        if !window.setFrameUsingName("ZipPeekReaderWindow") { window.center() }
        window.setFrameAutosaveName("ZipPeekReaderWindow")
        readers.append((window, model))
        installKeyMonitor()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// その圧縮ファイルの読む窓をすべて閉じる（中身を見る窓を閉じたとき）
    func closeAll(for archive: ArchiveModel) {
        for entry in readers where entry.model.archive === archive { entry.window.close() }
    }

    /// zip の中身が読み直されたら、開いている読む窓も同じフォルダで読み直す（画像がなくなっていたら閉じる）
    func archiveDidReload(_ archive: ArchiveModel) {
        for entry in readers where entry.model.archive === archive {
            let pages = archive.readerPages(in: entry.model.folder)
            if pages.isEmpty {
                entry.window.close()
            } else {
                entry.model.reload(folder: entry.model.folder, pages: pages)
            }
        }
    }

    func toggleFullScreen(for model: ReaderModel) {
        readers.first { $0.model === model }?.window.toggleFullScreen(nil)
    }

    // MARK: キーボード

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handleKey(event) ?? event }
        }
    }

    /// 読む窓が手前のときの、矢印キーなどでのページ送り。処理したら nil（ほかへは渡さない）
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, window.attachedSheet == nil,
              let model = readers.first(where: { $0.window === window })?.model else { return event }
        // 文字を入力中（検索欄など）なら、そちらを優先する
        if window.firstResponder is NSTextView { return event }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard modifiers.isEmpty else { return event }
        let shift = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 123: model.rightToLeft ? model.next() : model.previous()      // ←
        case 124: model.rightToLeft ? model.previous() : model.next()      // →
        case 125, 121: model.next()                                         // ↓・page down
        case 126, 116: model.previous()                                     // ↑・page up
        case 49: shift ? model.previous() : model.next()                    // スペース（shift で戻る）
        case 115: model.first()                                             // home
        case 119: model.last()                                              // end
        default: return event
        }
        return nil
    }

    // MARK: 後片付け

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        readers.removeAll { $0.window === window }
        if readers.isEmpty, let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}
