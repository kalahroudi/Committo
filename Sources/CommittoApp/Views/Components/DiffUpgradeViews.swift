import SwiftUI
import AppKit
import CommittoCore

/// Unified or side-by-side; one choice for every diff in the app, remembered across launches.
enum DiffLayout: String, CaseIterable, Identifiable {
    case unified, sideBySide
    var id: String { rawValue }
    var symbol: String { self == .unified ? "rectangle.split.1x2" : "rectangle.split.2x1" }
    var help: String { self == .unified ? "Unified diff" : "Side-by-side diff" }
    static let storageKey = "diffLayout"
}

/// Icon-only switch between unified and side-by-side.
struct DiffLayoutToggle: View {
    @AppStorage(DiffLayout.storageKey) private var layout: DiffLayout = .unified
    var body: some View {
        WhitespaceToggle()
        Picker("Layout", selection: $layout) {
            ForEach(DiffLayout.allCases) { l in Image(systemName: l.symbol).help(l.help).tag(l) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .help(layout == .unified ? "Showing unified diff; click for side by side" : "Showing side by side; click for unified")
    }
}

/// A read-only file diff in the chosen layout, or the image comparison for images. `place` says what the sides are.
struct FileDiffContent: View {
    let diff: FileDiff
    let place: ImageDiff.Place?
    @AppStorage(DiffLayout.storageKey) private var layout: DiffLayout = .unified
    @AppStorage(DiffSettings.ignoreWhitespace) private var ignoreWhitespace = false

    var body: some View {
        if diff.isImage, let place { ImageDiffView(diff: diff, place: place) }
        else {
            let shown = ignoreWhitespace ? diff.ignoringWhitespace() : diff
            VStack(alignment: .leading, spacing: 4) {
                if !shown.hunks.isEmpty { HStack { Spacer(); AskAIButton(context: { DiffAssist.text(of: diff) }) } }
                if shown.hunks.isEmpty && !diff.hunks.isEmpty { Text("Only whitespace changed.").font(.caption).foregroundStyle(.secondary).padding(6) }
                else if layout == .sideBySide { SideBySideDiffBody(diff: shown) }
                else { FileDiffBody(diff: shown) }
            }
        }
    }
}

// MARK: Side by side

/// Two columns: old on the left, new on the right; the changed part of a changed line is highlighted.
struct SideBySideDiffBody: View {
    let diff: FileDiff
    static let maxLines = 3_000

    var body: some View {
        let rows = diff.hunks.map { ($0, SideBySide.rows($0)) }
        let total = rows.reduce(0) { $0 + $1.1.count }
        let decoration = DiffDecoration(diff)
        VStack(alignment: .leading, spacing: 0) {
            if diff.isBinary { Text("Binary file").font(.caption).foregroundStyle(.secondary).padding(6) }
            else if diff.hunks.isEmpty { Text("Renamed without content changes").font(.caption).foregroundStyle(.secondary).padding(6) }
            ForEach(Array(capped(rows).enumerated()), id: \.offset) { _, item in
                let (h, hunkRows) = item
                Text(h.header).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2).padding(.leading, 6).background(Color.blue.opacity(0.07))
                ForEach(hunkRows) { r in
                    HStack(spacing: 0) {
                        cell(r.left, number: r.left?.oldLine, change: r.leftChange, words: r.leftWords, removed: true, decoration: decoration)
                        Divider()
                        cell(r.right, number: r.right?.newLine, change: r.rightChange, words: r.rightWords, removed: false, decoration: decoration)
                    }.font(.system(size: 11, design: .monospaced))
                }
            }
            if total > Self.maxLines || diff.isTruncated {
                Text("This diff is long; showing the first \(Self.maxLines.formatted()) lines.").font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
    }

    /// Hunks up to `maxLines` rows in all.
    func capped(_ rows: [(DiffHunk, [SideBySideRow])]) -> [(DiffHunk, [SideBySideRow])] {
        var left = Self.maxLines, out: [(DiffHunk, [SideBySideRow])] = []
        for (h, r) in rows where left > 0 { out.append((h, Array(r.prefix(left)))); left -= r.count }
        return out
    }

    @ViewBuilder func cell(_ line: DiffLine?, number: Int?, change: Range<Int>?, words: [Range<Int>] = [], removed: Bool, decoration: DiffDecoration) -> some View {
        let changed = line.map { $0.kind == .added || $0.kind == .removed } ?? false
        let tint = removed ? Theme.removed : Theme.added
        HStack(spacing: 0) {
            Text(number.map(String.init) ?? "").frame(width: 40, alignment: .trailing).foregroundStyle(.tertiary)
            // Long lines wrap; changed words are marked on the whole line, so they stay marked across the wrap.
            Text(line.map { attributed(decoration.text($0), $0.text, change: change, words: words, tint: tint) } ?? AttributedString(" "))
                .fixedSize(horizontal: false, vertical: true).padding(.leading, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(line.map { changed ? decoration.background($0) : .clear } ?? Color.secondary.opacity(0.06))
    }

    func attributed(_ base: AttributedString, _ text: String, change: Range<Int>?, words: [Range<Int>], tint: Color) -> AttributedString {
        var a = base
        // Word spans (from a diff of the whole block) win; otherwise the single changed middle.
        let spans = words.isEmpty ? (change.map { [$0] } ?? []) : words
        for span in spans where !span.isEmpty {
            let ns = NSRange(location: span.lowerBound, length: span.count)
            if let r = Range(ns, in: text), let lo = AttributedString.Index(r.lowerBound, within: a), let hi = AttributedString.Index(r.upperBound, within: a) {
                a[lo..<hi].backgroundColor = tint.opacity(0.35)
            }
        }
        return a
    }
}

// MARK: Images

/// Before and after of an image: side by side, a swipe slider, or onion skin. Loads both sides off the main actor.
struct ImageDiffView: View {
    @Environment(AppModel.self) var model
    let diff: FileDiff
    let place: ImageDiff.Place
    @State private var pair: ImageDiff.Pair?
    @State private var failed: String?
    @AppStorage("imageDiffMode") private var mode: Mode = .sideBySide
    @State private var split: Double = 0.5

    enum Mode: String, CaseIterable, Identifiable {
        case sideBySide, swipe, onion
        var id: String { rawValue }
        var symbol: String { switch self { case .sideBySide: "square.split.2x1"; case .swipe: "slider.horizontal.below.square.and.square.filled"; case .onion: "square.on.square" } }
        var help: String { switch self { case .sideBySide: "Side by side"; case .swipe: "Swipe between old and new"; case .onion: "Onion skin: fade between old and new" } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failed {
                Label(failed, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            } else if let pair {
                let old = pair.old.flatMap(NSImage.init(data:)), new = pair.new.flatMap(NSImage.init(data:))
                HStack(spacing: 10) {
                    if old != nil && new != nil {
                        Picker("Mode", selection: $mode) {
                            ForEach(Mode.allCases) { m in Image(systemName: m.symbol).help(m.help).tag(m) }
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        if mode != .sideBySide { Slider(value: $split, in: 0...1).frame(maxWidth: 220).help(mode == .swipe ? "Drag to swipe" : "Drag to fade") }
                    }
                    Spacer()
                    if pair.tooLarge { Label("Larger than \(ImageDiff.maxBytes / 1_048_576) MB: not loaded", systemImage: "scalemass").font(.caption).foregroundStyle(.secondary) }
                }
                content(old: old, new: new, pair: pair)
            } else {
                HStack { ProgressView().controlSize(.small); Text("Loading image…").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .padding(8)
        .task(id: "\(diff.path)#\(place)#\(model.statusVersion)") { await load() }
    }

    @ViewBuilder func content(old: NSImage?, new: NSImage?, pair: ImageDiff.Pair) -> some View {
        if let old, let new, mode != .sideBySide {
            ZStack {
                checker
                Image(nsImage: old).resizable().scaledToFit()
                if mode == .onion {
                    Image(nsImage: new).resizable().scaledToFit().opacity(split)
                } else {
                    Image(nsImage: new).resizable().scaledToFit()
                        .mask(GeometryReader { g in Rectangle().frame(width: g.size.width * (1 - split)).offset(x: g.size.width * split) })
                    GeometryReader { g in Rectangle().fill(Theme.accent).frame(width: 2).offset(x: g.size.width * split - 1) }
                }
            }.frame(maxWidth: .infinity, minHeight: 160, maxHeight: 420)
            HStack { info("Old", old, pair.old); Spacer(); info("New", new, pair.new) }
        } else {
            HStack(alignment: .top, spacing: 12) {
                side("Old", old, pair.old, tint: Theme.removed)
                side("New", new, pair.new, tint: Theme.added)
            }
        }
    }

    @ViewBuilder func side(_ title: String, _ image: NSImage?, _ data: Data?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                checker
                if let image { Image(nsImage: image).resizable().scaledToFit().padding(4) }
                else { Text(data == nil ? (title == "Old" ? "Added" : "Deleted") : "Can't preview this format").font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 360)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(tint.opacity(0.6), lineWidth: 1.5))
            info(title, image, data)
        }
    }

    func info(_ title: String, _ image: NSImage?, _ data: Data?) -> some View {
        var parts = [title]
        if let rep = image?.representations.first, rep.pixelsWide > 0 { parts.append("\(rep.pixelsWide)×\(rep.pixelsHigh)") }
        if let data { parts.append(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)) }
        return Text(parts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).monospacedDigit()
    }

    /// Transparency grid behind images.
    var checker: some View {
        Canvas { ctx, size in
            let s: CGFloat = 8
            for y in stride(from: 0, to: size.height, by: s) {
                for x in stride(from: 0, to: size.width, by: s) where (Int(x / s) + Int(y / s)) % 2 == 0 {
                    ctx.fill(Path(CGRect(x: x, y: y, width: s, height: s)), with: .color(.secondary.opacity(0.12)))
                }
            }
        }.clipShape(RoundedRectangle(cornerRadius: 6))
    }

    func load() async {
        guard let repo = model.current else { return }
        do {
            let p = try await repo.imagePair(diff, in: place)
            if !Task.isCancelled { pair = p; failed = nil }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { failed = GitErrorExplainer.explain(error).title }
        }
    }
}
