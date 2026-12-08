import DiskwiseCore
import SwiftUI

/// Squarified treemap (Bruls, Huizing, van Wijk) of the current folder, two levels deep.
struct TreemapView: View {
    @Environment(AppModel.self) private var model
    let folder: FileNode

    @State private var hovered: FileNode?

    struct Tile {
        let node: FileNode
        let rect: CGRect
        let depth: Int
    }

    var body: some View {
        GeometryReader { geo in
            let tiles = Self.layout(folder: folder, in: CGRect(origin: .zero, size: geo.size))
            Canvas { ctx, _ in
                for t in tiles { draw(t, in: &ctx) }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case let .active(p) = phase { hovered = Self.hit(tiles, at: p)?.node } else { hovered = nil }
            }
            .gesture(SpatialTapGesture(count: 2).onEnded { v in
                if let t = Self.hit(tiles, at: v.location) {
                    // Double-click drills into the outer tile's folder.
                    let target = t.depth == 0 ? t.node : (t.node.isDirectory ? t.node : t.node.parent ?? t.node)
                    model.drill(into: target)
                }
            })
            .simultaneousGesture(SpatialTapGesture(count: 1).onEnded { v in
                guard let t = Self.hit(tiles, at: v.location) else { return }
                if NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift) {
                    model.toggle(t.node)
                } else {
                    model.focused = t.node
                }
            })
            .overlay(alignment: .bottomLeading) {
                if let h = hovered {
                    HStack(spacing: 6) {
                        Text(h.displayName).bold()
                        Text(h.size.byteString)
                        if let c = h.effectiveClassification { Text("· \(c.kind.rawValue) · \(c.cost.title)") }
                    }
                    .font(.caption)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Treemap of \(folder.displayName)")
    }

    private func draw(_ t: Tile, in ctx: inout GraphicsContext) {
        let r = t.rect.insetBy(dx: t.depth == 0 ? 1 : 0.5, dy: t.depth == 0 ? 1 : 0.5)
        guard r.width > 1, r.height > 1 else { return }
        let selected = model.selection.contains(t.node.id)
        let focused = model.focused?.id == t.node.id
        let base = t.node.tint
        let shape = Path(roundedRect: r, cornerRadius: t.depth == 0 ? 4 : 2)
        ctx.fill(shape, with: .color(base.opacity(t.depth == 0 ? 0.35 : (hovered?.id == t.node.id ? 0.95 : 0.75))))
        if selected {
            ctx.stroke(shape, with: .color(.accentColor), lineWidth: 3)
        } else if focused {
            ctx.stroke(shape, with: .color(.primary), lineWidth: 2)
        } else {
            ctx.stroke(shape, with: .color(.black.opacity(0.25)), lineWidth: 0.5)
        }
        // Labels: outer tiles get a header strip, inner tiles a centred name when there's room.
        if t.depth == 0, r.width > 50, r.height > 18 {
            let label = Text("\(t.node.name)  \(t.node.size.byteString)").font(.caption.bold()).foregroundStyle(.primary)
            ctx.draw(label, in: CGRect(x: r.minX + 5, y: r.minY + 2, width: r.width - 10, height: 14))
        } else if t.depth == 1, r.width > 60, r.height > 30 {
            let label = Text(t.node.name).font(.caption2).foregroundStyle(.white)
            ctx.draw(label, in: CGRect(x: r.minX + 4, y: r.minY + 3, width: r.width - 8, height: 13))
            ctx.draw(Text(t.node.size.byteString).font(.caption2).foregroundStyle(.white.opacity(0.85)),
                     in: CGRect(x: r.minX + 4, y: r.minY + 16, width: r.width - 8, height: 13))
        }
    }

    // MARK: Layout

    static func layout(folder: FileNode, in bounds: CGRect) -> [Tile] {
        var tiles: [Tile] = []
        let kids = folder.children.filter { $0.size > 0 }
        for (node, rect) in zip(kids, squarify(kids.map { Double($0.size) }, in: bounds)) {
            tiles.append(Tile(node: node, rect: rect, depth: 0))
            // Second level inside each outer tile, below a 18 pt header.
            guard node.isDirectory, rect.width > 30, rect.height > 40 else { continue }
            let inner = CGRect(x: rect.minX + 3, y: rect.minY + 18, width: rect.width - 6, height: rect.height - 21)
            let grand = node.children.filter { $0.size > 0 }
            let total = Double(node.size)
            // Leave room for the folder's own loose files so proportions stay honest.
            var sizes = grand.map { Double($0.size) }
            let loose = max(0, total - sizes.reduce(0, +))
            sizes.append(loose)
            let rects = squarify(sizes, in: inner)
            for (g, r) in zip(grand, rects) { tiles.append(Tile(node: g, rect: r, depth: 1)) }
        }
        return tiles
    }

    static func hit(_ tiles: [Tile], at p: CGPoint) -> Tile? {
        tiles.last { $0.rect.contains(p) }
    }

    /// Returns one rect per value, in input order. Values should be sorted descending for best aspect ratios.
    static func squarify(_ values: [Double], in rect: CGRect) -> [CGRect] {
        let total = values.reduce(0, +)
        guard total > 0, rect.width > 0, rect.height > 0 else { return values.map { _ in .zero } }
        let scale = Double(rect.width * rect.height) / total
        let areas = values.map { $0 * scale }
        var out = [CGRect](repeating: .zero, count: values.count)
        var free = rect
        var i = 0
        while i < areas.count {
            let side = Double(min(free.width, free.height))
            var row: [Int] = [i]
            var rowSum = areas[i]
            var best = worst(rowSum: rowSum, rowMax: areas[i], rowMin: areas[i], side: side)
            var j = i + 1
            while j < areas.count {
                let s = rowSum + areas[j]
                let w = worst(rowSum: s, rowMax: areas[row[0]], rowMin: areas[j], side: side)
                if w > best { break }
                best = w; rowSum = s; row.append(j); j += 1
            }
            // Lay the row along the shorter side.
            let thickness = side > 0 ? rowSum / side : 0
            var offset = 0.0
            if free.width >= free.height {
                for k in row {
                    let h = thickness > 0 ? areas[k] / thickness : 0
                    out[k] = CGRect(x: free.minX, y: free.minY + offset, width: thickness, height: h)
                    offset += h
                }
                free = CGRect(x: free.minX + thickness, y: free.minY, width: max(0, free.width - thickness), height: free.height)
            } else {
                for k in row {
                    let w = thickness > 0 ? areas[k] / thickness : 0
                    out[k] = CGRect(x: free.minX + offset, y: free.minY, width: w, height: thickness)
                    offset += w
                }
                free = CGRect(x: free.minX, y: free.minY + thickness, width: free.width, height: max(0, free.height - thickness))
            }
            i = j
        }
        return out
    }

    private static func worst(rowSum: Double, rowMax: Double, rowMin: Double, side: Double) -> Double {
        guard rowSum > 0, rowMin > 0, side > 0 else { return .infinity }
        let s2 = side * side, r2 = rowSum * rowSum
        return max(s2 * rowMax / r2, r2 / (s2 * rowMin))
    }
}

