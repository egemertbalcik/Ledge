import AppKit
import Foundation
import LedgeCore
import Observation
import QuartzCore
import SwiftUI
import Testing

@testable import LedgeUI

/// Films the level readout through what the reporter's video shows and says
/// whether the row stayed whole.
///
/// The report is a row that arrives whole on macOS 15 and about 0.15 s later is
/// cut at a line a few points under the cutout while the black shape stays
/// open. Later key presses do not bring it back.
///
/// Only runs when `LEDGE_READOUT_PROBE` names a folder. Frames, tables and
/// layer dumps go there.
///
/// How a frame is judged. A second window draws the same row bare: no island,
/// no clip and no arrival. Both windows are read the same two ways and the
/// island's row has to match the bare row once it has arrived: red channel
/// against red channel, with a small allowance for edges. So nothing here
/// depends on a count taken earlier in the same run. Both are drawn into a
/// bitmap of two pixels to the point whatever the display is, so on a 1x
/// display both are the same upscaled picture. The two ways:
///
/// - draw: `cacheDisplay`, AppKit's path.
/// - ca: `CALayer.render(in:)` on the presentation layers.
///
/// Neither is the compositor. The probe also reads the layer tree on every
/// frame and holds each mask over a row layer to the bottom of the row.
///
/// Its windows cannot be seen. They are fully transparent, take no events,
/// have no shadow and no backdrop, sit far off every screen and are ordered
/// to the back. Before every frame the probe checks that neither has come to
/// be on a screen. If one has, it is ordered out at once and the run stops
/// with `onScreen`. Both ways of reading a frame work on a transparent window.
@Suite("Readout vanish probe", .serialized)
@MainActor
struct ReadoutVanishProbe {

    nonisolated static let folder: URL? = ProcessInfo.processInfo.environment["LEDGE_READOUT_PROBE"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }

    /// How the real view's row arrives. Only for a run with the experiment
    /// patch that takes the arrival away: `LEDGE_READOUT_PROBE_ARRIVAL=identity`
    /// tells the bare row not to carry what the shipped arrival leaves behind.
    /// Runs only the cases whose name is this, when set. For a first short
    /// run and for running one case again on the runner.
    nonisolated static let only: String? = ProcessInfo.processInfo.environment["LEDGE_READOUT_PROBE_ONLY"]

    nonisolated static func chosen(_ setups: [Setup]) -> [Setup] {
        setups.filter { only == nil || $0.name == only }
    }

    nonisolated static let realArrival: Arrival =
        ProcessInfo.processInfo.environment["LEDGE_READOUT_PROBE_ARRIVAL"] == "identity" ? .identity : .shipped

    nonisolated static let geometry = NotchGeometry(
        screenSize: CGSize(width: 1512, height: 982),
        notchSize: CGSize(width: 185, height: 32),
        notchCenterX: 756,
        isHardwareNotch: true
    )

    // MARK: - What is hosted

    /// How the row arrives in the copy of the island.
    enum Arrival: String, Sendable { case shipped, identity }

    /// The switches the copy of the island has and the real view does not.
    struct Switches: Sendable, Equatable {
        var arrival: Arrival = .shipped
        var innerClip = true
        var compositingGroup = false
    }

    enum Subject: Sendable, Equatable {
        /// `NotchOverlayView` itself.
        case real
        /// The clip stack rebuilt in this file, so parts of it can be switched.
        case copy(Switches)
    }

    struct Setup: Sendable, CustomStringConvertible {
        var name: String
        var subject: Subject = .real
        /// The scale asked for through the environment. What the layers got is
        /// in the tables.
        var scale: CGFloat = 2
        var reduceMotion = false
        var glow = false
        var description: String { name }
    }

    /// A fault put in on purpose, for the tests that prove the probe sees one.
    @Observable
    @MainActor
    final class Sabotage {
        /// The content's frame held to this height, as the reviewer's edit did.
        var contentHeight: CGFloat?
    }

    /// The island's clip stack as `NotchOverlayView` builds it for a readout:
    /// the fill, the content in its frame with the inner clip, the outer clip
    /// and the spring on the phase. Only what touches the row is here.
    ///
    /// It is a copy and can drift from the real view. `copyMatchesTheRealTree`
    /// says whether its layers still match on the system it runs on.
    private struct IslandCopy: View {
        let geometry: NotchGeometry
        let preferences: Preferences
        let presentation: NotchPresentation
        let switches: Switches
        let sabotage: Sabotage
        /// The row with nothing round it: no fill, no clip, no arrival and no
        /// spring, always laid out as the open readout. It goes through the
        /// same frames as the island, so it lands on the same pixels at any
        /// scale. This is what a whole row looks like on the system under test.
        var bare = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let phase: NotchPhase = bare ? .hud : presentation.phase
            let layout = presentation.layout(preferences: preferences, geometry: geometry, phase: phase)
            let shape = LedgeShape(
                bottomRadius: layout.bottomRadius,
                gutterRadius: layout.gutterRadius,
                cornerSmoothing: preferences.cornerSmoothing
            )
            let stack = ZStack(alignment: .top) {
                if !bare { shape.fill(.black) }
                clipped(
                    content(phase: phase, layout: layout)
                        .frame(
                            width: layout.boundingSize.width,
                            height: sabotage.contentHeight ?? layout.boundingSize.height,
                            alignment: .top
                        ),
                    by: shape
                )
                .zIndex(1)
            }
            .frame(width: layout.boundingSize.width, height: layout.boundingSize.height, alignment: .top)
            if bare {
                // No backdrop. A clear pixel and a black one are both nought in
                // the red channel the comparison reads, and an opaque window
                // the size of the panel is the last thing to have about.
                stack
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                stack
                    .clipShape(shape)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .animation(
                        Motion.phaseChange(
                            from: presentation.previousPhase,
                            to: phase,
                            response: preferences.springResponse,
                            damping: preferences.springDamping,
                            reduced: reduceMotion
                        ),
                        value: phase
                    )
            }
        }

        @ViewBuilder
        private func clipped(_ view: some View, by shape: LedgeShape) -> some View {
            if switches.innerClip, !bare { view.clipShape(shape) } else { view }
        }

        @ViewBuilder
        private func content(phase: NotchPhase, layout: NotchLayout) -> some View {
            if phase == .hud, let readout = presentation.hud {
                grouped(
                    HUDRowView(
                        readout: readout,
                        metrics: HUDRowMetrics(
                            geometry: geometry,
                            bodyWidth: layout.bodySize.width,
                            contentOffset: preferences.hudContentOffset
                        ),
                        glowing: preferences.hudGlowBar,
                        actions: HUDRowActions(setLevel: { _, _ in }, toggleMute: {}, setDragging: { _ in })
                    )
                    .padding(.top, geometry.notchSize.height)
                )
                .modifier(Standing(on: bare && switches.arrival == .shipped && !reduceMotion))
                .transition(arrival)
            }
        }

        /// What the shipped arrival leaves on the row once it is over: full
        /// opacity and a scale of one from the top. The bare row carries the
        /// same, because a scale effect changes how SwiftUI rounds what is
        /// inside it and at one pixel to the point the glyph then lands a
        /// point to the side. Written out here and not taken from
        /// `HUDRowArrival`, so an arrival that ends in the wrong place does
        /// not move the reference with it.
        private struct Standing: ViewModifier {
            let on: Bool
            func body(content: Content) -> some View {
                if on { content.opacity(1).scaleEffect(1, anchor: .top) } else { content }
            }
        }

        @ViewBuilder
        private func grouped(_ view: some View) -> some View {
            if switches.compositingGroup, !bare { view.compositingGroup() } else { view }
        }

        private var arrival: AnyTransition {
            switch bare ? .identity : switches.arrival {
            case .shipped: Motion.hudRow(reduced: reduceMotion)
            case .identity: .identity
            }
        }
    }

    /// The shipping panel's hosting view refuses the safe area. So does this.
    private final class NotchLikeHost<Content: View>: NSHostingView<Content> {
        required init(rootView: Content) {
            super.init(rootView: rootView)
            safeAreaRegions = []
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }
    }

    // MARK: - Reading a frame

    /// One picture of the row and a margin round it, two pixels to the point
    /// whatever the display is.
    struct Shot {
        static let scale: CGFloat = 2
        let rep: NSBitmapImageRep

        var width: Int { rep.pixelsWide }
        var height: Int { rep.pixelsHigh }

        /// Pixels in a rect given in points whose red is inside a range. Row 0
        /// is the top.
        func count(in rect: CGRect, _ range: ClosedRange<Int>) -> Int {
            let x0 = max(0, Int(rect.minX * Self.scale)), x1 = min(width, Int(rect.maxX * Self.scale))
            let y0 = max(0, Int(rect.minY * Self.scale)), y1 = min(height, Int(rect.maxY * Self.scale))
            guard x0 < x1, y0 < y1, let data = rep.bitmapData else { return 0 }
            // Plain loops over the bytes: a test build is not optimised and
            // anything cleverer costs a frame.
            let low = UInt8(range.lowerBound), high = UInt8(range.upperBound)
            var n = 0
            var y = y0
            while y < y1 {
                var pixel = UnsafePointer(data) + (y * rep.bytesPerRow + x0 * 4)
                let end = pixel + (x1 - x0) * 4
                while pixel < end {
                    if pixel.pointee >= low, pixel.pointee <= high { n += 1 }
                    pixel += 4
                }
                y += 1
            }
            return n
        }

        /// Pixels from a line down that differ from another shot by more than
        /// a faint edge would.
        func differing(from other: Shot, below top: CGFloat) -> Int {
            guard width == other.width, height == other.height, rep.bytesPerRow == other.rep.bytesPerRow,
                  let a = rep.bitmapData, let b = other.rep.bitmapData
            else { return .max }
            var n = 0
            var y = max(0, Int(top * Self.scale))
            while y < height {
                var mine = UnsafePointer(a) + y * rep.bytesPerRow
                var theirs = UnsafePointer(b) + y * rep.bytesPerRow
                let end = mine + width * 4
                while mine < end {
                    let d = Int32(mine.pointee) - Int32(theirs.pointee)
                    if d > 40 || d < -40 { n += 1 }
                    mine += 4
                    theirs += 4
                }
                y += 1
            }
            return n
        }

        /// Whether two shots are the same picture to the byte.
        func isIdentical(to other: Shot) -> Bool {
            guard width == other.width, height == other.height, rep.bytesPerRow == other.rep.bytesPerRow,
                  let a = rep.bitmapData, let b = other.rep.bitmapData
            else { return false }
            return memcmp(a, b, rep.bytesPerRow * height) == 0
        }

        /// How far down the opaque shape reaches on a column, in points.
        func opaqueDepth(atX x: CGFloat) -> CGFloat {
            guard width > 0, let data = rep.bitmapData else { return 0 }
            let column = min(max(0, Int(x * Self.scale)), width - 1)
            for y in stride(from: height - 1, through: 0, by: -1)
            where data[y * rep.bytesPerRow + column * 4 + 3] > 128 {
                return CGFloat(y + 1) / Self.scale
            }
            return 0
        }

        func save(_ url: URL) {
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    /// One mask shape over a row layer, placed in the hosting view.
    struct MaskCopy {
        let shape: CALayer
        /// Where the shape lands in the view, from the model layers.
        let box: CGRect
        /// The same from the presentation layers.
        let shown: CGRect
        let filter: String
    }

    /// One layer that draws part of the row, with everything that clips it.
    struct Leaf {
        let kind: String
        let box: CGRect
        let opacity: Float
        let transformed: Bool
        let contentsScale: CGFloat
        let masks: [MaskCopy]
        /// Ancestors that clip to their bounds, in the view.
        let boundsClips: [CGRect]

        /// Where this layer is cut short, if it is. A mask shape is the
        /// island's own outline and has to reach the row's bottom. An ancestor
        /// that clips to its bounds only has to contain this layer.
        func cutShort(rowBottom: CGFloat) -> CGFloat? {
            let mask = masks.flatMap { [$0.box.maxY, $0.shown.maxY] }.min()
            if let mask, mask < rowBottom - 1 { return mask }
            return boundsClips.map(\.maxY).filter { $0 < box.maxY - 0.5 }.min()
        }

        var summary: String {
            let bottoms = masks.map { String(format: "%.1f", $0.box.maxY) }.joined(separator: "/")
            return String(
                format: "%@[y=%.1f..%.1f op=%.2f%@ cs=%.0f masks=%@]",
                kind, box.minY, box.maxY, opacity, transformed ? " moved" : "", contentsScale,
                bottoms.isEmpty ? "none" : bottoms
            )
        }

        /// Shape and mask count only, for comparing two trees.
        var signature: String {
            String(format: "%@ %.1f %.1f %.1f %.1f masks=%d clips=%d", kind,
                   box.minX, box.minY, box.width, box.height, masks.count, boundsClips.count)
        }
    }

    /// One hosted view in a window nobody can see: transparent, deaf to the
    /// pointer, without a shadow, far off every screen and behind everything.
    @MainActor
    final class Screen {
        let window: NSWindow
        let host: NSView
        /// Where the window was when it was found on a screen, if it ever was.
        private(set) var strayedTo: NSRect?

        init(root: AnyView, size: CGSize) {
            _ = NSApplication.shared
            NSApplication.shared.setActivationPolicy(.prohibited)
            let frame = NSRect(origin: CGPoint(x: -20000, y: -20000), size: size)
            window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.backgroundColor = .clear
            window.isOpaque = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.hasShadow = false
            window.level = .normal
            let view = NotchLikeHost(rootView: root)
            view.sizingOptions = []
            host = view
            window.contentView = view
            window.setFrame(frame, display: false)
            window.orderBack(nil)
            _ = hasStrayed()
        }

        /// Whether any part of the window is on a screen. If it is, the window
        /// is ordered out before this returns.
        func hasStrayed() -> Bool {
            if strayedTo != nil { return true }
            guard NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else { return false }
            strayedTo = window.frame
            window.orderOut(nil)
            return true
        }

        func close() {
            window.orderOut(nil)
            window.close()
        }

        private func blank(_ crop: CGRect) -> NSBitmapImageRep {
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(crop.width * Shot.scale), pixelsHigh: Int(crop.height * Shot.scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32
            )!
            rep.size = crop.size
            return rep
        }

        /// AppKit's draw path. The crop is in points from the top left.
        func drawn(_ crop: CGRect) -> Shot {
            let rep = blank(crop)
            let rect = host.isFlipped
                ? crop
                : CGRect(x: crop.minX, y: host.bounds.height - crop.maxY, width: crop.width, height: crop.height)
            host.cacheDisplay(in: rect, to: rep)
            return Shot(rep: rep)
        }

        /// Core Animation's own render of the layers as they are presented.
        func layered(_ crop: CGRect) -> Shot {
            let rep = blank(crop)
            guard let layer = host.layer,
                  let context = NSGraphicsContext(bitmapImageRep: rep)?.cgContext
            else { return Shot(rep: rep) }
            // The context counts in points from the bottom left. The crop
            // counts from the top of the view.
            if host.isFlipped {
                context.translateBy(x: 0, y: crop.height)
                context.scaleBy(x: 1, y: -1)
                context.translateBy(x: -crop.minX, y: -crop.minY)
            } else {
                context.translateBy(x: -crop.minX, y: -(host.bounds.height - crop.maxY))
            }
            (layer.presentation() ?? layer).render(in: context)
            return Shot(rep: rep)
        }

        // MARK: Layers

        /// A rect in a layer's own space, in its parent's. Follows position,
        /// anchor, bounds origin and the layer's flat transform.
        private static func inParent(_ rect: CGRect, of layer: CALayer) -> CGRect {
            let bounds = layer.bounds
            let anchor = CGPoint(
                x: bounds.minX + layer.anchorPoint.x * bounds.width,
                y: bounds.minY + layer.anchorPoint.y * bounds.height
            )
            let transform = CGAffineTransform(translationX: -anchor.x, y: -anchor.y)
                .concatenating(layer.affineTransform())
                .concatenating(CGAffineTransform(translationX: layer.position.x, y: layer.position.y))
            return rect.applying(transform)
        }

        private static func draws(_ layer: CALayer) -> Bool {
            layer.contents != nil || (layer as? CAShapeLayer)?.path != nil || layer.backgroundColor != nil
        }

        private static func drawnBox(_ layer: CALayer) -> CGRect {
            (layer as? CAShapeLayer)?.path?.boundingBoxOfPath ?? layer.bounds
        }

        /// Every drawing layer inside a mask, as a box in the masked layer's
        /// space. A mask sits in its owner's space the way a sublayer does.
        private static func maskShapes(of mask: CALayer, presented: Bool) -> [(CALayer, CGRect)] {
            var found: [(CALayer, CGRect)] = []
            func visit(_ layer: CALayer, _ lift: @escaping (CGRect) -> CGRect) {
                let read = presented ? (layer.presentation() ?? layer) : layer
                let up: (CGRect) -> CGRect = { lift(inParent($0, of: read)) }
                if draws(read) { found.append((layer, up(drawnBox(read)))) }
                for sub in layer.sublayers ?? [] { visit(sub, up) }
                if let inner = layer.mask { visit(inner, up) }
            }
            visit(mask) { $0 }
            return found
        }

        /// The layers that draw the glyph and the bar, each with its clips.
        ///
        /// Found by where they are and not by what SwiftUI calls them, because
        /// the tree on macOS 15 is not known: anything that draws inside the
        /// glyph's or the bar's rect, is narrower than the island's body and
        /// does not hang from the top of the panel. The fill does both.
        func rowLeaves(glyph: CGRect, bar: CGRect, bodyWidth: CGFloat) -> [Leaf] {
            guard let root = host.layer else { return [] }
            var leaves: [Leaf] = []
            func visit(_ layer: CALayer, _ chain: [CALayer]) {
                let chain = chain + [layer]
                if layer !== root, Self.draws(layer) {
                    let box = layer.convert(Self.drawnBox(layer), to: root)
                    let inGlyph = box.intersects(glyph), inBar = box.intersects(bar)
                    if (inGlyph || inBar), box.width < bodyWidth - 1, box.minY > 0.5 {
                        var opacity: Float = 1
                        var transformed = false
                        var masks: [MaskCopy] = []
                        var clips: [CGRect] = []
                        for owner in chain.dropFirst() {
                            let shown = owner.presentation() ?? owner
                            opacity *= shown.opacity
                            if !CATransform3DIsIdentity(shown.transform) { transformed = true }
                            if owner.masksToBounds { clips.append(owner.convert(owner.bounds, to: root)) }
                            guard let mask = owner.mask else { continue }
                            let model = Self.maskShapes(of: mask, presented: false)
                            let presented = Self.maskShapes(of: mask, presented: true)
                            if model.isEmpty {
                                // A mask that draws nothing hides everything.
                                masks.append(MaskCopy(shape: mask, box: .zero, shown: .zero, filter: "empty"))
                            }
                            for (index, entry) in model.enumerated() {
                                masks.append(MaskCopy(
                                    shape: entry.0,
                                    box: owner.convert(entry.1, to: root),
                                    // A presentation tree with fewer shapes
                                    // than the model is read as the model.
                                    shown: owner.convert(
                                        presented.indices.contains(index) ? presented[index].1 : entry.1, to: root),
                                    filter: entry.0.compositingFilter.map { "\($0)" } ?? "none"
                                ))
                            }
                        }
                        leaves.append(Leaf(
                            kind: "\(inGlyph ? "glyph" : "bar"):\(type(of: layer))",
                            box: box, opacity: opacity, transformed: transformed,
                            contentsScale: layer.contentsScale, masks: masks, boundsClips: clips
                        ))
                    }
                }
                for sub in layer.sublayers ?? [] { visit(sub, chain) }
            }
            visit(root, [])
            return leaves
        }

        /// The whole tree as text, masks and their sublayers included.
        func layerTree() -> String {
            var lines: [String] = []
            func r(_ rect: CGRect) -> String {
                String(format: "(%.1f %.1f %.1f %.1f)", rect.minX, rect.minY, rect.width, rect.height)
            }
            func walk(_ layer: CALayer, _ depth: Int, _ tag: String) {
                let shown = layer.presentation() ?? layer
                let pad = String(repeating: "  ", count: depth)
                var line = "\(pad)\(tag)\(type(of: layer)) frame=\(r(layer.frame))"
                if shown.frame != layer.frame { line += " shown=\(r(shown.frame))" }
                line += " opacity=\(shown.opacity) hidden=\(shown.isHidden) clips=\(layer.masksToBounds)"
                    + " contents=\(layer.contents != nil) scale=\(layer.contentsScale)"
                if !CATransform3DIsIdentity(shown.transform) { line += " transformed" }
                if let filter = layer.compositingFilter { line += " filter=\(filter)" }
                if let keys = layer.animationKeys(), !keys.isEmpty { line += " anims=\(keys)" }
                if let path = (layer as? CAShapeLayer)?.path {
                    line += " path=\(r(path.boundingBoxOfPath))"
                    if let other = (shown as? CAShapeLayer)?.path, other.boundingBoxOfPath != path.boundingBoxOfPath {
                        line += " shownPath=\(r(other.boundingBoxOfPath))"
                    }
                }
                lines.append(line)
                if let mask = layer.mask { walk(mask, depth + 1, "MASK ") }
                for sub in layer.sublayers ?? [] { walk(sub, depth + 1, "") }
            }
            if let layer = host.layer { walk(layer, 0, "") }
            return lines.joined(separator: "\n")
        }
    }

    // MARK: - The rig

    /// What a step expects the island to be once it has settled.
    enum Expect: Sendable { case whole, closed }

    /// Something done part-way through a step.
    struct Timed {
        /// Counted from the start of the step, or from the first frame the
        /// row was whole on both paths when `onceWhole` is set.
        var after: TimeInterval
        var onceWhole = false
        /// A new reading starts the wait for a whole row again. A sabotage
        /// does not, because the detector must not be told about it.
        var isNewReading: Bool
        var act: @MainActor (Rig) -> Void
    }

    struct Step {
        var name: String
        var expect: Expect
        var watch: TimeInterval
        var act: @MainActor (Rig) -> Void
        var timed: [Timed] = []
    }

    struct Finding: CustomStringConvertible, Sendable {
        enum Kind: String, Sendable {
            /// The row did not match the bare row at any frame of the step.
            case neverWhole
            /// The row matched the bare row and then stopped matching it.
            case cut
            /// Something clipping a row layer ends above the row's bottom.
            case clipShort
            /// A row layer has no mask shape over it, so the mask check did not run.
            case unclipped
            /// No layer was found drawing the row at all.
            case noRowLayers
            /// The island was not closed and empty after the readout retired.
            case notClosed
            /// The bare row did not draw a bar and a glyph, so it proves nothing.
            case badReference
            /// One of the probe's own windows was found on a screen. It was
            /// ordered out and the run stopped there.
            case onScreen
        }
        var kind: Kind
        var step: String
        var path: String
        var at: TimeInterval
        var detail: String
        var description: String {
            "\(kind.rawValue) in \(step) on \(path) at \(String(format: "%.3f", at)) s: \(detail)"
        }
    }

    struct Report {
        var findings: [Finding] = []
        var notes: [String] = []
        func has(_ kind: Finding.Kind, path: String? = nil, step: String? = nil) -> Bool {
            findings.contains {
                $0.kind == kind && (path == nil || $0.path == path) && (step == nil || $0.step == step)
            }
        }
    }

    @MainActor
    final class Rig {
        let setup: Setup
        let folder: URL
        let presentation = NotchPresentation()
        let preferences = Preferences(store: MemoryPreferenceStore())
        let sabotage = Sabotage()
        let size = NotchLayout.panelSize(for: ReadoutVanishProbe.geometry)
        let subject: Screen
        let bare: Screen
        private var index = 0
        private let began = Date()
        private var table = "frame\tt\tstep\ttStep\tlevel\tsymbol"
            + "\tdraw.diff\tdraw.state\tdraw.depth\tdraw.bar\tdraw.lit\tdraw.glyphTop\tdraw.glyphBottom"
            + "\tca.diff\tca.state\tca.depth\tca.bar\tca.lit\tca.glyphTop\tca.glyphBottom"
            + "\tref.bar\tref.glyph\tref.steady\tleaves\n"

        init(setup: Setup, folder: URL) throws {
            self.setup = setup
            self.folder = folder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            preferences.hudGlowBar = setup.glow
            let geometry = ReadoutVanishProbe.geometry
            let reduce = setup.reduceMotion
            let scale = setup.scale
            let panel = size
            func hosted(_ view: some View) -> AnyView {
                AnyView(
                    view
                        .frame(width: panel.width, height: panel.height)
                        .environment(\.displayScale, scale)
                        .environment(\.layoutDirection, .leftToRight)
                        .transformEnvironment(\.self) { $0._accessibilityReduceMotion = reduce }
                )
            }
            switch setup.subject {
            case .real:
                subject = Screen(root: hosted(NotchOverlayView(
                    geometry: geometry, preferences: preferences, presentation: presentation
                )), size: size)
            case .copy(let switches):
                subject = Screen(root: hosted(IslandCopy(
                    geometry: geometry, preferences: preferences, presentation: presentation,
                    switches: switches, sabotage: sabotage
                )), size: size)
            }
            var like = Switches(arrival: ReadoutVanishProbe.realArrival)
            if case .copy(let switches) = setup.subject { like.arrival = switches.arrival }
            bare = Screen(root: hosted(IslandCopy(
                geometry: geometry, preferences: preferences, presentation: presentation,
                switches: like, sabotage: Sabotage(), bare: true
            )), size: size)
            settle(0.3)
        }

        func close() {
            subject.close()
            bare.close()
        }

        func settle(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }

        var metrics: HUDRowMetrics {
            let body = presentation.layout(
                preferences: preferences, geometry: ReadoutVanishProbe.geometry, phase: .hud
            ).bodySize.width
            return HUDRowMetrics(
                geometry: ReadoutVanishProbe.geometry, bodyWidth: body,
                contentOffset: preferences.hudContentOffset
            )
        }

        private var notch: CGFloat { ReadoutVanishProbe.geometry.notchSize.height }
        private var bodyLeft: CGFloat { (size.width - metrics.bodyWidth) / 2 }
        /// The bottom of the open readout, from the top of the panel.
        var rowBottom: CGFloat { notch + metrics.height }

        /// The row and a margin round it, in points from the panel's top left.
        var crop: CGRect {
            CGRect(x: bodyLeft - 20, y: 0, width: metrics.bodyWidth + 40, height: rowBottom + 12).integral
        }

        /// The bar and the glyph's slot, in the panel.
        var barRect: CGRect {
            let m = metrics
            return CGRect(x: bodyLeft + m.barLeading, y: notch + m.barTop, width: m.barWidth, height: m.barHeight)
        }

        var glyphRect: CGRect {
            let m = metrics
            return CGRect(
                x: bodyLeft + m.iconLeading - 4, y: notch + m.centreY - 15, width: m.iconSlotWidth, height: 30)
        }

        private func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -crop.minX, dy: -crop.minY) }

        func leaves() -> [Leaf] {
            subject.rowLeaves(glyph: glyphRect, bar: barRect, bodyWidth: metrics.bodyWidth)
        }

        /// The pixels a whole bar has to cover at least: its segments' area.
        private var barFloor: Int {
            let m = metrics
            let area = HUDSegments.rects(in: CGSize(width: m.barWidth, height: m.barHeight), gap: m.segmentGap)
                .reduce(CGFloat(0)) { $0 + $1.width * $1.height }
            return Int(area * Shot.scale * Shot.scale * 0.8)
        }

        private struct Read {
            var diff = 0, depth: CGFloat = 0, bar = 0, lit = 0, glyphTop = 0, glyphBottom = 0, bright = 0
        }

        private func read(_ shot: Shot, against reference: Shot) -> Read {
            let glyph = local(glyphRect)
            var out = Read()
            out.diff = shot.differing(from: reference, below: notch - 4)
            out.depth = shot.opaqueDepth(atX: crop.width / 2)
            out.bar = shot.count(in: local(barRect), 51...255)
            out.lit = shot.count(in: local(barRect), 201...255)
            let top = CGRect(x: glyph.minX, y: glyph.minY, width: glyph.width, height: 15)
            out.glyphTop = shot.count(in: top, 111...255)
            out.glyphBottom = shot.count(in: top.offsetBy(dx: 0, dy: 15), 111...255)
            out.bright = shot.count(in: CGRect(x: 0, y: notch - 4, width: crop.width, height: crop.height), 61...255)
            return out
        }

        /// Plays the steps and judges every frame.
        func run(_ steps: [Step]) -> Report {
            var report = Report()
            let paths = ["draw", "ca"]
            var previousBare: [Shot] = []
            report.notes.append("windows at \(subject.window.frame) and \(bare.window.frame), alpha"
                + " \(subject.window.alphaValue), screens \(NSScreen.screens.map(\.frame))")

            for step in steps {
                step.act(self)
                let stepBegan = Date()
                var readingBegan = stepBegan
                var pending = step.timed.sorted { $0.after < $1.after }
                var wholeAt: [TimeInterval?] = [nil, nil]
                var cutAt: [TimeInterval?] = [nil, nil]
                var closest: [Int] = [.max, .max]
                var closedAt: TimeInterval?
                var closedLast = false
                var steady = 0
                var clipsChecked = false
                var clipFound = false
                var last: [Read] = [Read(), Read()]
                var lastBare = Read()
                var savedWhole = false
                var lowestBefore: CGFloat?
                var shortAndStill = 0
                var frames = 0

                while Date().timeIntervalSince(stepBegan) < step.watch {
                    settle(1.0 / 60)
                    let tStep = Date().timeIntervalSince(stepBegan)
                    while let next = pending.first, Self.isDue(next, tStep: tStep, since: readingBegan, wholeAt: wholeAt) {
                        next.act(self)
                        pending.removeFirst()
                        if next.isNewReading {
                            readingBegan = Date()
                            wholeAt = [nil, nil]
                            steady = 0
                        }
                        settle(1.0 / 60)
                    }
                    let t = Date().timeIntervalSince(readingBegan)
                    if let stray = strayed() {
                        report.findings.append(stray)
                        writeSummary(report)
                        return report
                    }
                    let crop = crop
                    let shots = [subject.drawn(crop), subject.layered(crop)]
                    let references = [bare.drawn(crop), bare.layered(crop)]

                    // The bare row is only a reference once it has stopped
                    // moving: a level spring or a glyph cross-fade is the same
                    // in both windows but not on the same frame.
                    if previousBare.count == 2,
                       references[0].isIdentical(to: previousBare[0]),
                       references[1].isIdentical(to: previousBare[1]) {
                        steady += 1
                    } else {
                        steady = 0
                    }
                    previousBare = references
                    let reads = [read(shots[0], against: references[0]), read(shots[1], against: references[1])]
                    last = reads
                    lastBare = read(references[0], against: references[0])
                    let leaves = leaves()
                    frames += 1
                    var states = ["", ""]
                    var save = step.expect == .whole && tStep < 0.45 && step.name.hasPrefix("arrive")

                    switch step.expect {
                    case .whole:
                        let tolerance = max(8, lastBare.bright / 100)
                        for p in 0..<2 {
                            // The fill is black on black to the comparison, so
                            // its depth is held to the row's bottom on its own.
                            let whole = reads[p].diff <= tolerance && abs(reads[p].depth - rowBottom) <= 1
                            closest[p] = min(closest[p], reads[p].diff)
                            if wholeAt[p] == nil {
                                if whole, steady >= 3 {
                                    wholeAt[p] = t
                                    states[p] = "whole"
                                    if !savedWhole { save = true; savedWhole = true }
                                } else {
                                    states[p] = "settling"
                                }
                            } else if whole {
                                states[p] = "whole"
                            } else {
                                states[p] = "CUT"
                                if cutAt[p] == nil {
                                    cutAt[p] = t
                                    save = true
                                    report.findings.append(Finding(
                                        kind: .cut, step: step.name, path: paths[p], at: t,
                                        detail: "\(reads[p].diff) pixels differ from the bare row (allowed \(tolerance)),"
                                            + " shape \(reads[p].depth) pt deep of \(rowBottom),"
                                            + " whole since \(String(format: "%.3f", wholeAt[p] ?? 0)) s"
                                    ))
                                    try? subject.layerTree().write(
                                        to: folder.appending(path: "layers-\(step.name)-cut-\(paths[p]).txt"),
                                        atomically: true, encoding: .utf8)
                                }
                            }
                        }
                        // A clip that is short and has stopped moving. While
                        // the shape is still opening every clip is short and
                        // none of them is at rest.
                        let lowest = leaves.compactMap { $0.cutShort(rowBottom: rowBottom) }.min()
                        if let lowest, let before = lowestBefore, abs(lowest - before) < 0.05 {
                            shortAndStill += 1
                        } else {
                            shortAndStill = 0
                        }
                        lowestBefore = lowest
                        if !clipsChecked, t >= 0.3 {
                            if leaves.isEmpty {
                                clipsChecked = true
                                report.findings.append(Finding(
                                    kind: .noRowLayers, step: step.name, path: "layers", at: t,
                                    detail: "nothing draws inside the glyph's or the bar's rect"))
                            }
                            for leaf in leaves {
                                if leaf.masks.isEmpty {
                                    clipsChecked = true
                                    report.findings.append(Finding(
                                        kind: .unclipped, step: step.name, path: "layers", at: t,
                                        detail: "\(leaf.summary) has no mask shape over it,"
                                            + " \(leaf.boundsClips.count) ancestors clip to their bounds"))
                                } else {
                                    clipFound = true
                                }
                                if let bottom = leaf.cutShort(rowBottom: rowBottom), shortAndStill >= 3 {
                                    clipsChecked = true
                                    save = true
                                    report.findings.append(Finding(
                                        kind: .clipShort, step: step.name, path: "layers", at: t,
                                        detail: "\(leaf.summary) is clipped at \(String(format: "%.1f", bottom)) pt"
                                            + " and the row ends at \(rowBottom)"
                                    ))
                                }
                            }
                            if clipsChecked {
                                try? subject.layerTree().write(
                                    to: folder.appending(path: "layers-\(step.name)-clip.txt"),
                                    atomically: true, encoding: .utf8)
                            }
                        }
                    case .closed:
                        let closed = reads.allSatisfy { $0.bright == 0 && $0.depth <= notch + 2 }
                        if closed, closedAt == nil { closedAt = tStep }
                        closedLast = closed
                        states = closed ? ["closed", "closed"] : ["closing", "closing"]
                    }

                    let readout = presentation.hud
                    table += "\(index)\t\(String(format: "%.3f", Date().timeIntervalSince(began)))\t\(step.name)"
                        + "\t\(String(format: "%.3f", tStep))\t\(readout?.level ?? -1)\t\(readout?.symbolName ?? "-")"
                    for p in 0..<2 {
                        table += "\t\(reads[p].diff)\t\(states[p])\t\(reads[p].depth)\t\(reads[p].bar)\t\(reads[p].lit)"
                            + "\t\(reads[p].glyphTop)\t\(reads[p].glyphBottom)"
                    }
                    table += "\t\(lastBare.bar)\t\(lastBare.glyphTop + lastBare.glyphBottom)\t\(steady)"
                        + "\t\(leaves.map(\.summary).joined(separator: " "))\n"
                    if save {
                        let name = String(format: "%04d-%@", index, step.name)
                        shots[0].save(folder.appending(path: "\(name)-draw.png"))
                        shots[1].save(folder.appending(path: "\(name)-ca.png"))
                        references[0].save(folder.appending(path: "\(name)-bare.png"))
                    }
                    index += 1
                }

                // The step is over. What never happened is a finding too.
                let end = Date().timeIntervalSince(stepBegan)
                if let stray = strayed() {
                    report.findings.append(stray)
                    writeSummary(report)
                    return report
                }
                let name = String(format: "%04d-%@-end", index, step.name)
                subject.drawn(crop).save(folder.appending(path: "\(name)-draw.png"))
                subject.layered(crop).save(folder.appending(path: "\(name)-ca.png"))
                try? subject.layerTree().write(
                    to: folder.appending(path: "layers-\(step.name)-end.txt"), atomically: true, encoding: .utf8)
                switch step.expect {
                case .whole:
                    for p in 0..<2 where wholeAt[p] == nil {
                        report.findings.append(Finding(
                            kind: .neverWhole, step: step.name, path: paths[p], at: end,
                            detail: "closest was \(closest[p]) pixels from the bare row, last frame \(last[p].diff),"
                                + " shape \(last[p].depth) pt deep of \(rowBottom), reference steady for \(steady) frames"
                        ))
                    }
                    if lastBare.bar < barFloor || lastBare.glyphBottom == 0 || lastBare.glyphTop == 0 {
                        report.findings.append(Finding(
                            kind: .badReference, step: step.name, path: "draw", at: end,
                            detail: "the bare row drew \(lastBare.bar) bar pixels (floor \(barFloor)),"
                                + " glyph \(lastBare.glyphTop)+\(lastBare.glyphBottom)"
                        ))
                    }
                    if !clipFound, !report.has(.unclipped, step: step.name),
                       !report.has(.noRowLayers, step: step.name) {
                        report.findings.append(Finding(
                            kind: .unclipped, step: step.name, path: "layers", at: end,
                            detail: "the clip check never ran in this step"))
                    }
                    report.notes.append(
                        "\(step.name): \(frames) frames in \(String(format: "%.2f", end)) s,"
                            + " whole on draw at \(Self.time(wholeAt[0])), on ca at \(Self.time(wholeAt[1])),"
                            + " cut on draw at \(Self.time(cutAt[0])), on ca at \(Self.time(cutAt[1]))")
                case .closed:
                    // Closed at some point is not enough. It has to be closed
                    // when the step ends.
                    if closedAt == nil || !closedLast {
                        report.findings.append(Finding(
                            kind: .notClosed, step: step.name, path: "draw", at: end,
                            detail: "draw \(last[0].bright) bright pixels and \(last[0].depth) pt deep,"
                                + " ca \(last[1].bright) and \(last[1].depth)"
                        ))
                    }
                    report.notes.append("\(step.name): closed at \(Self.time(closedAt))")
                }
            }

            writeSummary(report)
            return report
        }

        /// The finding for a window that has come to be on a screen. Both
        /// windows are ordered out and closed before it is returned.
        func strayed() -> Finding? {
            let subjectOut = subject.hasStrayed(), bareOut = bare.hasStrayed()
            guard subjectOut || bareOut else { return nil }
            let frame = subject.strayedTo ?? bare.strayedTo ?? .zero
            close()
            return Finding(
                kind: .onScreen, step: "window", path: "window", at: Date().timeIntervalSince(began),
                detail: "a probe window was at \(frame) with screens at \(NSScreen.screens.map(\.frame)). Ordered out.")
        }

        private func writeSummary(_ report: Report) {
            try? table.write(to: folder.appending(path: "table.tsv"), atomically: true, encoding: .utf8)
            let summary = ["setup: \(setup.name)", "system: \(ProcessInfo.processInfo.operatingSystemVersionString)",
                           "backing scale: \(subject.window.backingScaleFactor), asked \(setup.scale)"]
                + report.notes
                + (report.findings.isEmpty ? ["findings: none"] : ["findings:"] + report.findings.map { "  \($0)" })
            try? summary.joined(separator: "\n").write(
                to: folder.appending(path: "summary.txt"), atomically: true, encoding: .utf8)
        }

        private static func isDue(
            _ timed: Timed, tStep: TimeInterval, since readingBegan: Date, wholeAt: [TimeInterval?]
        ) -> Bool {
            guard timed.onceWhole else { return timed.after <= tStep }
            guard let draw = wholeAt[0], let ca = wholeAt[1] else { return false }
            return Date().timeIntervalSince(readingBegan) - max(draw, ca) >= timed.after
        }

        private static func time(_ value: TimeInterval?) -> String {
            value.map { String(format: "%.3f s", $0) } ?? "never"
        }

        // MARK: Scripts

        func show(_ readout: HUDReadout) {
            presentation.hud = readout
            presentation.latestLevel = readout
            presentation.isHovering = false
            presentation.phase = .hud
        }

        func retire() { presentation.phase = .idle }
    }

    nonisolated static func sixteenth(_ kind: HUDReadout.Kind, _ step: Int, muted: Bool = false) -> HUDReadout {
        HUDReadout(kind: kind, level: Double(step) / 16, isMuted: muted)
    }

    /// A key held: one reading every 83 ms after the first.
    private static func held(_ kind: HUDReadout.Kind, _ steps: [Int]) -> Step {
        Step(
            name: "held-\(kind.rawValue)-\(steps.first ?? 0)-to-\(steps.last ?? 0)", expect: .whole, watch: 1.5,
            act: { $0.show(sixteenth(kind, steps[0])) },
            timed: steps.dropFirst().enumerated().map { offset, level in
                Timed(after: 0.083 * Double(offset + 1), isNewReading: true) { $0.show(sixteenth(kind, level)) }
            }
        )
    }

    /// What the video shows: brightness arrives and rests, later presses, the
    /// readout retires and a volume key brings it back.
    private static let video: [Step] = [
        Step(name: "before", expect: .closed, watch: 0.3, act: { _ in }),
        Step(name: "arrive-brightness", expect: .whole, watch: 1.6, act: { $0.show(sixteenth(.brightness, 9)) }),
        Step(name: "press-brightness", expect: .whole, watch: 1.2, act: { $0.show(sixteenth(.brightness, 8)) }),
        held(.brightness, [7, 6, 5, 4]),
        Step(name: "press-brightness-up", expect: .whole, watch: 1.2, act: { $0.show(sixteenth(.brightness, 12)) }),
        Step(name: "retire", expect: .closed, watch: 0.8, act: { $0.retire() }),
        Step(name: "arrive-volume", expect: .whole, watch: 1.6, act: { $0.show(sixteenth(.volume, 7)) }),
        held(.volume, [6, 5, 4, 3]),
        Step(name: "mute", expect: .whole, watch: 1.2, act: { $0.show(sixteenth(.volume, 3, muted: true)) }),
        Step(name: "retire-again", expect: .closed, watch: 0.8, act: { $0.retire() }),
    ]

    private func play(_ setup: Setup, _ steps: [Step], in name: String? = nil) throws -> Report {
        let folder = try #require(Self.folder).appending(path: name ?? setup.name, directoryHint: .isDirectory)
        let rig = try Rig(setup: setup, folder: folder)
        defer { rig.close() }
        return rig.run(steps)
    }

    private func expectClean(_ report: Report) {
        for finding in report.findings {
            Issue.record(Comment(rawValue: finding.description))
        }
    }

    // MARK: - The real view

    nonisolated static let realSetups: [Setup] = chosen([
        Setup(name: "real-2x"),
        Setup(name: "real-2x-reduced", reduceMotion: true),
        Setup(name: "real-1x", scale: 1),
        Setup(name: "real-1x-reduced", scale: 1, reduceMotion: true),
        Setup(name: "real-2x-glow", glow: true),
    ])

    /// Once the row has arrived whole it stays whole until the readout
    /// retires, through later presses and through a second arrival.
    @Test("The shipped readout stays whole", .enabled(if: ReadoutVanishProbe.folder != nil), arguments: realSetups)
    func shippedReadoutStaysWhole(setup: Setup) throws {
        expectClean(try play(setup, Self.video))
    }

    /// A key that catches the readout part-way through closing brings back a
    /// whole row.
    @Test("A key that catches the readout closing", .enabled(if: ReadoutVanishProbe.folder != nil),
          arguments: [0.0, 0.03, 0.06, 0.1, 0.2])
    func interruptedClose(gap: Double) throws {
        let steps = [
            Step(name: "arrive-brightness", expect: .whole, watch: 0.9, act: { $0.show(Self.sixteenth(.brightness, 10)) }),
            Step(name: "arrive-again", expect: .whole, watch: 1.5, act: { rig in
                rig.retire()
                if gap > 0 { rig.settle(gap) }
                rig.show(Self.sixteenth(.brightness, 9))
            }),
        ]
        expectClean(try play(Setup(name: "interrupted-\(Int(gap * 1000))ms"), steps))
    }

    // MARK: - Where a test window ends up

    /// A window made the way the first version of this probe made its windows
    /// stays off every screen. Transparent this time, and ordered out the
    /// moment it is not.
    ///
    /// That version put a black window on the owner's screen. This plays its
    /// window code again in each combination of how it was ordered in and
    /// what it showed, and writes where the window was over two seconds. Only
    /// runs when `LEDGE_READOUT_PROBE_WINDOWS` is set as well.
    @Test("A test window stays off every screen",
          .enabled(if: ReadoutVanishProbe.folder != nil
                   && ProcessInfo.processInfo.environment["LEDGE_READOUT_PROBE_WINDOWS"] != nil),
          arguments: [true, false], [true, false])
    func whereAWindowEndsUp(orderedFront: Bool, opaqueContent: Bool) throws {
        let folder = try #require(Self.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.prohibited)
        let size = NotchLayout.panelSize(for: Self.geometry)
        let origin = CGPoint(x: -20000, y: -20000)
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        defer {
            window.orderOut(nil)
            window.close()
        }
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.hasShadow = false
        let content = opaqueContent ? AnyView(Color.black) : AnyView(Color.clear)
        let view = NotchLikeHost(rootView: content.frame(width: size.width, height: size.height))
        view.sizingOptions = []
        window.contentView = view
        // As the first version did it: size, then origin, then order.
        window.setContentSize(size)
        window.setFrameOrigin(origin)
        if orderedFront { window.orderFrontRegardless() } else { window.orderBack(nil) }

        var lines = ["ordered \(orderedFront ? "front" : "back"), \(opaqueContent ? "opaque" : "clear") content",
                     "screens \(NSScreen.screens.map(\.frame))", "asked for \(NSRect(origin: origin, size: size))"]
        let began = Date()
        var strayed = false
        var told = false
        while Date().timeIntervalSince(began) < 2, !strayed {
            // Half-way through, what AppKit hears when a display is plugged
            // in or taken away. It moves windows that are off every screen
            // then, if it moves them at all.
            if !told, Date().timeIntervalSince(began) >= 1 {
                told = true
                NotificationCenter.default.post(
                    name: NSApplication.didChangeScreenParametersNotification, object: NSApplication.shared)
                lines.append("told that the screens changed")
            }
            let frame = window.frame
            if NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) {
                window.orderOut(nil)
                strayed = true
            }
            lines.append(String(format: "%.2f s: ", Date().timeIntervalSince(began)) + "\(frame)"
                + " visible \(window.isVisible) key \(window.isKeyWindow) active \(NSApplication.shared.isActive)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        }
        let name = "window-\(orderedFront ? "front" : "back")-\(opaqueContent ? "opaque" : "clear").txt"
        try lines.joined(separator: "\n").write(to: folder.appending(path: name), atomically: true, encoding: .utf8)
        #expect(!strayed, "the window came to be on a screen: \(lines.last ?? "")")
    }

    // MARK: - The copy and its switches

    nonisolated static let copySetups: [Setup] = {
        var list: [Setup] = []
        let switches: [(String, Switches)] = [
            ("as-shipped", Switches()),
            ("identity-arrival", Switches(arrival: .identity)),
            ("no-inner-clip", Switches(innerClip: false)),
            ("compositing-group", Switches(compositingGroup: true)),
        ]
        for (name, value) in switches {
            for scale in [CGFloat(2), 1] {
                for reduce in [false, true] {
                    list.append(Setup(
                        name: "copy-\(name)-\(Int(scale))x\(reduce ? "-reduced" : "")",
                        subject: .copy(value), scale: scale, reduceMotion: reduce
                    ))
                }
            }
        }
        return chosen(list)
    }()

    /// The same property for the copy of the clip stack with one part switched.
    /// On a system where the shipped stack fails, the switches that pass say
    /// which part is the cause.
    @Test("The copy of the island stays whole", .enabled(if: ReadoutVanishProbe.folder != nil), arguments: copySetups)
    func copyStaysWhole(setup: Setup) throws {
        expectClean(try play(setup, Self.video))
    }

    /// The copy is only worth reading if it builds the layers the real view
    /// builds: the same row layers in the same places under the same number of
    /// clips.
    @Test("The copy builds the real view's row layers", .enabled(if: ReadoutVanishProbe.folder != nil),
          arguments: [CGFloat(2), 1], [false, true])
    func copyMatchesTheRealTree(scale: CGFloat, reduceMotion: Bool) throws {
        let folder = try #require(Self.folder)
        var signatures: [[String]] = []
        for subject in [Subject.real, .copy(Switches())] {
            let name = "tree-\(subject == .real ? "real" : "copy")-\(Int(scale))x\(reduceMotion ? "-reduced" : "")"
            let rig = try Rig(
                setup: Setup(name: name, subject: subject, scale: scale, reduceMotion: reduceMotion),
                folder: folder.appending(path: name, directoryHint: .isDirectory)
            )
            defer { rig.close() }
            rig.show(Self.sixteenth(.brightness, 9))
            rig.settle(1.0)
            if let stray = rig.strayed() {
                Issue.record(Comment(rawValue: stray.description))
                return
            }
            let leaves = rig.leaves()
            signatures.append(leaves.map(\.signature).sorted())
            try (leaves.map(\.signature).sorted().joined(separator: "\n") + "\n\n" + rig.subject.layerTree())
                .write(to: rig.folder.appending(path: "tree.txt"), atomically: true, encoding: .utf8)
        }
        #expect(!signatures[0].isEmpty, "no row layers found in the real view")
        #expect(signatures[0] == signatures[1],
                "the copy's row layers differ from the real view's, so its switches say nothing here")
    }

    // MARK: - Proof that the probe sees the fault

    /// The reported timeline, put in on purpose: the row arrives whole and a
    /// moment later its content is clipped a few points under the cutout while
    /// the shape stays open. Every part of the detector has to say so.
    @Test("A row cut after it arrived is seen", .enabled(if: ReadoutVanishProbe.folder != nil),
          arguments: [CGFloat(2), 1], [false, true])
    func lateCutIsSeen(scale: CGFloat, reduceMotion: Bool) throws {
        let cutHeight = Self.geometry.notchSize.height + 4.5
        let steps = [
            Step(name: "before", expect: .closed, watch: 0.3, act: { _ in }),
            // Half a second after the row was first seen whole, however slow
            // the machine. The detector is not told.
            Step(name: "arrive-brightness", expect: .whole, watch: 2.4,
                 act: { $0.show(Self.sixteenth(.brightness, 9)) },
                 timed: [Timed(after: 0.5, onceWhole: true, isNewReading: false) {
                     $0.sabotage.contentHeight = cutHeight
                 }]),
            Step(name: "press-brightness", expect: .whole, watch: 1.2, act: { $0.show(Self.sixteenth(.brightness, 8)) }),
        ]
        let name = "selftest-late-cut-\(Int(scale))x\(reduceMotion ? "-reduced" : "")"
        let report = try play(
            Setup(name: name, subject: .copy(Switches()), scale: scale, reduceMotion: reduceMotion), steps)
        #expect(!report.has(.neverWhole, step: "arrive-brightness"),
                "the row was never whole, so the cut was never made: this proves nothing")
        #expect(report.has(.cut, path: "draw", step: "arrive-brightness"), "the draw path missed the cut")
        #expect(report.has(.cut, path: "ca", step: "arrive-brightness"), "the layer path missed the cut")
        #expect(report.has(.neverWhole, path: "draw", step: "press-brightness"), "a later press passed on the draw path")
        #expect(report.has(.neverWhole, path: "ca", step: "press-brightness"), "a later press passed on the layer path")
        #expect(report.has(.clipShort, step: "press-brightness"), "the short clip was not read from the layers")
        #expect(!report.has(.badReference), "the bare row was not a usable reference")
    }

    /// Candidate 1 put in by hand: the masks over the row's layers are left
    /// short while the layout stays right. The layout edit cannot imitate this.
    /// The mask check has to see it. So do both pixel paths, because a path
    /// that does not show a short mask cannot clear one either.
    @Test("A mask left short is seen", .enabled(if: ReadoutVanishProbe.folder != nil), arguments: [false, true])
    func shortMaskIsSeen(everyCopy: Bool) throws {
        let cutBottom = Self.geometry.notchSize.height + 4.5
        var tampered = 0
        let steps = [
            Step(name: "arrive-brightness", expect: .whole, watch: 2.4,
                 act: { $0.show(Self.sixteenth(.brightness, 9)) },
                 timed: [Timed(after: 0.5, onceWhole: true, isNewReading: false) { rig in
                     CATransaction.begin()
                     CATransaction.setDisableActions(true)
                     for leaf in rig.leaves() {
                         for copy in everyCopy ? leaf.masks : Array(leaf.masks.prefix(1)) {
                             guard let shape = copy.shape as? CAShapeLayer, let path = shape.path else { continue }
                             // The same box stopped short. Its top stays where
                             // it is in the view.
                             let box = path.boundingBoxOfPath
                             let keep = max(0, cutBottom - copy.box.minY)
                             shape.path = CGPath(
                                 rect: CGRect(x: box.minX, y: box.minY, width: box.width, height: keep), transform: nil)
                             tampered += 1
                         }
                     }
                     CATransaction.commit()
                 }]),
            // Whether a later press puts the masks right is SwiftUI's business
            // and is only written down.
            Step(name: "press-brightness", expect: .whole, watch: 1.2, act: { $0.show(Self.sixteenth(.brightness, 8)) }),
        ]
        let name = "selftest-short-mask-\(everyCopy ? "every-copy" : "one-copy")"
        let report = try play(Setup(name: name), steps)
        let repaired = !report.has(.clipShort, step: "press-brightness")
        try ("mask shapes tampered with: \(tampered)\n"
            + "seen by the mask check: \(report.has(.clipShort, step: "arrive-brightness"))\n"
            + "seen on draw: \(report.has(.cut, path: "draw", step: "arrive-brightness"))\n"
            + "seen on ca: \(report.has(.cut, path: "ca", step: "arrive-brightness"))\n"
            + "put right by the next press: \(repaired)\n")
            .write(to: try #require(Self.folder).appending(path: "\(name)/what-saw-it.txt"),
                   atomically: true, encoding: .utf8)
        #expect(tampered > 0, "no mask shapes were found to tamper with, so this proves nothing")
        #expect(report.has(.clipShort, step: "arrive-brightness"), "the mask check missed a mask left short")
        #expect(report.has(.cut, path: "ca", step: "arrive-brightness"),
                "the layer path does not show a short mask on this system, so a clean layer path says nothing about masks")
        #expect(report.has(.cut, path: "draw", step: "arrive-brightness"),
                "the draw path does not show a short mask on this system, so a clean draw path says nothing about masks")
    }
}
