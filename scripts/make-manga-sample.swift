// 「続けて読む」「番号をそろえる」の動作確認用に、架空の漫画の zip を作る（GitHub の Mac で使う。アプリには含めない）。
// 中身は、コマ割りの枠とページ番号だけを描いた画像（絵や文章は入れない）。
// 名前は 1.jpg, 2.jpg … 12.jpg（番号のけた数がそろっていない、よくある形）。
//   swift scripts/make-manga-sample.swift <作る zip のパス>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let fm = FileManager.default
let work = fm.temporaryDirectory.appendingPathComponent("zp-manga-\(UUID().uuidString)")
let folder = work.appendingPathComponent("サンプル漫画_第1巻/本編")
try fm.createDirectory(at: folder, withIntermediateDirectories: true)

func page(_ n: Int) -> Data {
    let w = 900, h = 1280
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: w, height: h).fill()
    // コマ割り（ページごとに少し変える）
    let m: CGFloat = 40, g: CGFloat = 16
    let split = CGFloat(380 + (n % 4) * 60)
    let frames = [
        NSRect(x: m, y: 820, width: CGFloat(w) - m * 2, height: 420),
        NSRect(x: m, y: 470, width: split - m - g / 2, height: 334),
        NSRect(x: split + g / 2, y: 470, width: CGFloat(w) - m - split - g / 2, height: 334),
        NSRect(x: m, y: m, width: CGFloat(w) - m * 2, height: 414)
    ]
    let grays: [CGFloat] = [0.85, 0.92, 0.74, 0.92]
    for (r, gray) in zip(frames, grays) {
        NSColor(white: gray, alpha: 1).setFill(); r.fill()
        NSColor.black.setStroke()
        let path = NSBezierPath(rect: r); path.lineWidth = 6; path.stroke()
    }
    let text = NSAttributedString(string: "\(n)", attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 220, weight: .bold), .foregroundColor: NSColor.black
    ])
    let size = text.size()
    text.draw(at: NSPoint(x: CGFloat(w) - m - 30 - size.width, y: m + 20))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])!
}

for n in 1...12 {
    try page(n).write(to: folder.appendingPathComponent("\(n).jpg"))
}
try "これは架空のあとがきです。\n".write(to: work.appendingPathComponent("サンプル漫画_第1巻/あとがき.txt"), atomically: true, encoding: .utf8)

try? fm.removeItem(at: out)
// （変数の名前を zip にすると、上で使っている並べる関数 zip(_:_:) と重なるので、別の名前にする）
let archiver = Process()
archiver.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
archiver.currentDirectoryURL = work
archiver.arguments = ["-q", "-r", "-X", out.path, "サンプル漫画_第1巻"]
try archiver.run()
archiver.waitUntilExit()
try? fm.removeItem(at: work)
print(archiver.terminationStatus == 0 ? "作成: \(out.path)" : "zip の作成に失敗")
exit(archiver.terminationStatus)
