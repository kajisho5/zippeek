import SwiftUI
import ZipPeekCore

/// 「番号をそろえる」の画面。どの名前がどう変わるかを先に見せてから、保存する
struct RenumberSheet: View {
    let model: ArchiveModel
    @Environment(\.dismiss) private var dismiss
    @State private var mode: PageNumbering.Mode = .pad
    @State private var keepOriginal = true

    private enum Outcome {
        case plan(PageNumbering.Plan)
        case failed(String)
    }

    private var outcome: Outcome {
        do { return .plan(try model.renumberPlan(mode: mode)) } catch { return .failed(error.localizedDescription) }
    }

    var body: some View {
        let outcome = self.outcome
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Number Pages Evenly")).font(.headline)
                Text(String(localized: "Makes the numbers in image names the same length, so other apps show the pages in the right order too."))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Picker(String(localized: "How to number"), selection: $mode) {
                    Text(String(localized: "Add leading zeros (1 → 001)")).tag(PageNumbering.Mode.pad)
                    Text(String(localized: "Renumber from 1")).tag(PageNumbering.Mode.renumber)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                Text(mode == .pad
                     ? String(localized: "1.jpg becomes 001.jpg. The numbers themselves stay the same.")
                     : String(localized: "Pages are numbered 001, 002, … in their current order, even if numbers were skipped."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            switch outcome {
            case .plan(let plan):
                PlanPreview(plan: plan)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 3) {
                Toggle(String(localized: "Keep the original and make a new ZIP"), isOn: $keepOriginal)
                    .disabled(model.renumberInPlaceBlocker != nil)
                if let blocker = model.renumberInPlaceBlocker {
                    Text(blocker).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !keepOriginal {
                    Text(String(localized: "The archive itself will be changed. This can’t be undone."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(keepOriginal ? String(localized: "Save New ZIP…") : String(localized: "Rename in This ZIP…")) {
                    guard case .plan(let plan) = outcome else { return }
                    let keep = keepOriginal
                    dismiss()
                    // 画面が閉じてから、保存先を聞く
                    DispatchQueue.main.async { model.saveRenumbered(plan, keepOriginal: keep) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave(outcome))
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func canSave(_ outcome: Outcome) -> Bool {
        if case .plan(let plan) = outcome { return !plan.isEmpty }
        return false
    }
}

/// 変わる名前の見本（先頭・末尾・けた数が変わる所から数件）と、件数
private struct PlanPreview: View {
    let plan: PageNumbering.Plan

    /// 見本に出す行。番号のけた数が違うものを1つずつ選ぶ（1.jpg・10.jpg・100.jpg のように）
    private var samples: [PageNumbering.Change] {
        var seen = Set<Int>()
        var picked: [PageNumbering.Change] = []
        for c in plan.changes where seen.insert(c.oldName.count).inserted {
            picked.append(c)
            if picked.count == 4 { break }
        }
        // 種類が少ないときは、先頭から足して最大4行にする
        for c in plan.changes where picked.count < min(4, plan.changes.count) && !picked.contains(c) {
            picked.append(c)
        }
        // 見本も、ページの順（1, 2 … 10）に並べる
        let position = Dictionary(uniqueKeysWithValues: plan.changes.enumerated().map { ($1.entryIndex, $0) })
        return picked.sorted { (position[$0.entryIndex] ?? 0) < (position[$1.entryIndex] ?? 0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if plan.isEmpty {
                Text(String(localized: "All \(plan.imageCount) images already have evenly numbered names. There’s nothing to change."))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
            } else {
                ForEach(samples) { change in
                    HStack(spacing: 10) {
                        Text(change.oldName).foregroundStyle(.secondary)
                            .frame(width: 170, alignment: .leading)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(change.newName).fontWeight(.semibold)
                        Spacer(minLength: 0)
                    }
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(String(localized: "\(change.oldName) becomes \(change.newName)"))
                    Divider()
                }
                Text(String(localized: "\(plan.changes.count) of \(plan.imageCount) images will be renamed"))
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 7)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
    }
}
