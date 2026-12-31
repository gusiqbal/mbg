import SwiftUI

/// What a file is for, told from its extension. Each kind has one colour everywhere.
enum Kind: String, CaseIterable, Identifiable {
    case program = "Programs and code", archive = "Archives and disk images", data = "Data, media and documents", other = "Other"
    var id: Self { self }

    // Three hues that stay apart for colour-blind eyes, in light and in dark, plus grey. Black text reads on all of them.
    var color: Color {
        switch self {
        case .program: return adaptive(light: 0x257DE0, dark: 0x338CED)
        case .archive: return adaptive(light: 0xF47230, dark: 0xE76624)
        case .data: return adaptive(light: 0x00B894, dark: 0x00A888)
        case .other: return adaptive(light: 0xB8B8B8, dark: 0x8A8A8A)
        }
    }

    private static let extensions: [String: Kind] = {
        let all: [Kind: String] = [
            .program: "a app bnnsir c cc class cpp cs css dart dex dll dylib exe go h html jar java js jsx kt lib lua m map metallib mjs mlmodelc node o pak pcm php pl py pyc rb rlib rmeta rs scss sh so sql swift swiftmodule ts tsx vue wasm",
            .archive: "7z aab apk asar br bundle bz2 deb dmg gz img ipa iso lz4 pack pkg qcow2 rar raw rpm sparsebundle sparseimage tar tbz tgz vdi vhd vhdx vmdk whl xip xz zip zst",
            .data: "aac arrow avi bin bmp bson csv dat db doc docx epub flac gguf gif heic icns jpeg jpg json jsonl key log m4a m4v md mkv mov mp3 mp4 numbers ogg onnx otf pages parquet pb pdf png ppt pptx psd pt safetensors sqlite sqlite3 sst svg tif tiff trace tracev3 ttf txt wal wav webm webp weights xls xlsx xml yaml yml",
        ]
        return Dictionary(uniqueKeysWithValues: all.flatMap { kind, list in list.split(separator: " ").map { (String($0), kind) } })
    }()

    init(ext: String) { self = Self.extensions[ext.lowercased()] ?? .other }
}

/// For graphs and tinted cells: the accent, lighter in dark mode so that it stands out there too.
let chart = adaptive(light: 0x2563EB, dark: 0x5A9CF8)

private func adaptive(light: Int, dark: Int) -> Color {
    func color(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? color(dark) : color(light) })
}

/// Cuts a rectangle into one piece per size, each with that share of the area, as close to square as it can.
/// Sizes come biggest first.
func squarify(_ sizes: [Double], in rect: CGRect) -> [CGRect] {
    var left = rect, rest = sizes.reduce(0, +), out: [CGRect] = [], i = 0
    while i < sizes.count, rest > 0, left.width > 0, left.height > 0 {
        let side = min(left.width, left.height), scale = left.width * left.height / rest
        // add pieces to this strip for as long as that makes its worst piece squarer
        var sum = 0.0, worst = Double.infinity, end = i
        while end < sizes.count {
            let next = sum + sizes[end], thickness = next * scale / side
            let ratio = max(thickness / (sizes[end] * scale / thickness), sizes[i] * scale / thickness / thickness)
            if end > i && ratio > worst { break }
            (sum, worst, end) = (next, ratio, end + 1)
        }
        let thickness = sum * scale / side
        var at = 0.0
        for size in sizes[i..<end] {
            let length = sum > 0 ? size / sum * side : 0
            out.append(left.width >= left.height
                ? CGRect(x: left.minX, y: left.minY + at, width: thickness, height: length)
                : CGRect(x: left.minX + at, y: left.minY, width: length, height: thickness))
            at += length
        }
        if left.width >= left.height { left.origin.x += thickness; left.size.width -= thickness } else { left.origin.y += thickness; left.size.height -= thickness }
        rest -= sum
        i = end
    }
    return out + Array(repeating: .null, count: sizes.count - out.count)
}

/// Where everything in the home folder is on the map.
struct Layout {
    struct Block { let node: Node, rect: CGRect, kind: Kind, ext: String }
    var blocks: [Block] = []             // files, and folders too small to draw what is in them
    var folders: [String: CGRect] = [:]  // the area of each folder that is cut up further

    init(_ tree: Tree, size: CGSize) { cut(tree, tree.homeNode, CGRect(origin: .zero, size: size), depth: 0) }

    private mutating func cut(_ tree: Tree, _ dir: Node, _ rect: CGRect, depth: Int) {
        folders[dir.path] = rect
        let inside = tree.contents(of: dir).filter { $0.kb > 0 }.sorted { $0.kb > $1.kb }
        for (node, r) in zip(inside, squarify(inside.map { Double($0.kb) }, in: rect)) where r.width > 0.5 && r.height > 0.5 {
            if node.isDir, r.width > 5, r.height > 5, tree.folders[node.path] != nil {
                cut(tree, node, depth < 2 ? r.insetBy(dx: 1, dy: 1) : r, depth: depth + 1)
            } else {
                var biggest = node   // a folder drawn as one block has the colour of the biggest file in it
                while let next = tree.folders[biggest.path]?.first { biggest = next }
                let ext = biggest.isDir || biggest.isRest ? "" : (biggest.name as NSString).pathExtension.lowercased()
                blocks.append(Block(node: node, rect: r, kind: Kind(ext: ext), ext: ext))
            }
        }
    }

    func block(at p: CGPoint) -> Block? { blocks.first { $0.rect.contains(p) } }
    func area(of path: String) -> CGRect? { folders[path] ?? blocks.first { $0.node.path == path }?.rect }
}

/// The home folder drawn to scale: the bigger a file, the bigger its block.
struct Treemap: View {
    @EnvironmentObject var m: Model
    let picked: String?, ext: String?   // files of this type stand out
    @Binding var hovered: Node?
    let pick: (Node) -> Void
    @State private var layout: Layout?

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                Blocks(layout: layout, ext: ext)
                if let r = picked.flatMap({ layout?.area(of: $0) }) { frame(r, 3) }
                if let r = hovered.flatMap({ layout?.area(of: $0.path) }) { frame(r, 1.5) }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                var node: Node?
                if case .active(let p) = phase { node = layout?.block(at: p)?.node }
                if node?.path != hovered?.path { hovered = node }
            }
            .gesture(SpatialTapGesture().onEnded { if let node = layout?.block(at: $0.location)?.node { pick(node) } })
            .task(id: "\(g.size) \(m.tree.version)") {
                // not for every step of a window that is being resized
                guard (try? await Task.sleep(nanoseconds: 50_000_000)) != nil else { return }
                let tree = m.tree, size = g.size
                let new = await Task.detached { Layout(tree, size: size) }.value
                if !Task.isCancelled { layout = new }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Map of the home folder by size. The list above shows the same files and folders.")
    }

    private func frame(_ r: CGRect, _ width: CGFloat) -> some View {
        Rectangle().strokeBorder(Color.primary, lineWidth: width)
            .frame(width: max(6, r.width), height: max(6, r.height)).offset(x: r.minX, y: r.minY).allowsHitTesting(false)
    }

    /// Drawn on its own, so that moving the pointer does not draw thousands of blocks again.
    private struct Blocks: View {
        let layout: Layout?, ext: String?

        var body: some View {
            Canvas { ctx, _ in
                for b in layout?.blocks ?? [] {
                    let r = b.rect.width > 3 && b.rect.height > 3 ? b.rect.insetBy(dx: 0.5, dy: 0.5) : b.rect
                    let dimmed = ext != nil && ext != b.ext
                    ctx.fill(Path(r), with: .color(b.kind.color.opacity(dimmed ? 0.18 : 1)))
                    if r.width > 64, r.height > 20, !dimmed {
                        let name = b.node.isRest ? ((b.node.folder as NSString).lastPathComponent) : b.node.name
                        ctx.draw(Text(name).font(.system(size: 11)).foregroundColor(.black), in: CGRect(x: r.minX + 6, y: r.minY + 4, width: r.width - 10, height: 15))
                    }
                }
            }
        }
    }
}
