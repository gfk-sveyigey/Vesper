import UIKit
import os
internal import AetherEngine

extension VesperSubtitleStyle {
    // Compare the picture scale in this viewport with that in the matching orientation.
    func fitted(to source: CGSize, viewport: CGSize, mode: VideoAspectMode) -> Self {
        let video = mode.fixedSize ?? source
        guard [video.width, video.height, viewport.width, viewport.height].allSatisfy({ $0.isFinite && $0 > 0 }),
              (video.height > video.width) != (viewport.height > viewport.width) else { return self }
        func scale(_ width: CGFloat, _ height: CGFloat) -> CGFloat {
            let x = width / video.width, y = height / video.height
            if mode == .stretch { return y } // Font height follows the stretched picture height.
            return mode == .fill ? max(x, y) : min(x, y)
        }
        var result = self
        result.size *= scale(viewport.width, viewport.height) / scale(viewport.height, viewport.width)
        return result
    }

    static func rgb(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    var subtitleFont: UIFont {
        let design: UIFontDescriptor.SystemDesign = switch face {
        case .system: .default
        case .rounded: .rounded
        case .mono: .monospaced
        case .serif: .serif
        }
        let base = UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        return UIFont(descriptor: base.fontDescriptor.withDesign(design) ?? base.fontDescriptor, size: size)
    }

    func draw(_ text: String, in bounds: CGRect, portraitLayout: Bool) {
        guard !text.isEmpty, bounds.width > 24, bounds.height > 12 else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = lineSpacing
        let attributes: [NSAttributedString.Key: Any] = [
            .font: subtitleFont, .foregroundColor: Self.rgb(color), .paragraphStyle: paragraph
        ]
        var underlay = attributes
        if shadow {
            let shade = NSShadow()
            shade.shadowColor = UIColor.black.withAlphaComponent(0.9)
            shade.shadowOffset = CGSize(width: 0, height: 1)
            shade.shadowBlurRadius = 3
            underlay[.shadow] = shade
        }
        let string = NSAttributedString(string: text, attributes: outline > 0 ? attributes : underlay)
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let limit = CGSize(width: bounds.width - 24, height: bounds.height - 12)
        let measured = string.boundingRect(with: limit, options: options, context: nil).integral.size
        let width = min(measured.width + 2, limit.width)
        let height = min(measured.height, limit.height)
        let inset = max(6, bounds.height * (portraitLayout ? portrait : landscape) / 100)
        let rect = CGRect(x: bounds.midX - width / 2, y: max(bounds.minY + 6, bounds.maxY - inset - height),
                          width: width, height: height)
        if opacity > 0 {
            Self.rgb(background).withAlphaComponent(opacity).setFill()
            UIBezierPath(roundedRect: rect.insetBy(dx: -7, dy: -4), cornerRadius: 5).fill()
        }
        if outline > 0 {
            // Paint all contours first. The clean fill below covers internal stroke seams in CJK glyphs.
            underlay[.foregroundColor] = UIColor.black
            underlay[.strokeWidth] = -outline
            underlay[.strokeColor] = UIColor.black
            NSAttributedString(string: text, attributes: underlay).draw(with: rect, options: options, context: nil)
        }
        string.draw(with: rect, options: options, context: nil)
    }
}

struct SubtitleTimeline: Sendable {
    private let cues: [SubtitleCue]
    private let latestEnds: [Double]

    init(_ input: [SubtitleCue] = []) {
        cues = input.filter { $0.startTime < $0.endTime }.sorted { $0.startTime < $1.startTime }
        var end = -Double.infinity
        latestEnds = cues.map { end = max(end, $0.endTime); return end }
    }

    func frame(at time: Double) -> SubtitleFrame {
        var result = SubtitleFrame()
        guard time.isFinite else { return result }
        // Prefix maxima keep earlier overlapping lines visible, including after a backwards seek.
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if latestEnds[mid] <= time { low = mid + 1 } else { high = mid }
        }
        for cue in cues[low...] {
            if cue.startTime > time { break }
            if time < cue.endTime { result.append(cue) }
        }
        return result
    }
}

struct SubtitleFrame: Equatable, Sendable {
    var text = ""
    var images: [SubtitleImage] = []

    mutating func append(_ cue: SubtitleCue) {
        if case .image(let image) = cue.body { images.append(image) }
        else if let line = cue.text, !line.isEmpty { text += (text.isEmpty ? "" : "\n") + line }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.images.elementsEqual(rhs.images) {
            $0.cgImage === $1.cgImage && $0.position == $1.position && $0.canvasSize == $1.canvasSize
        }
    }

    func drawImages(in video: CGRect, coded: CGSize) {
        for image in images {
            var canvas = video
            if coded.width > 0, coded.height > 0, image.canvasSize.width > 0, image.canvasSize.height > 0 {
                canvas.size.height *= (image.canvasSize.height / image.canvasSize.width) * (coded.width / coded.height)
                canvas.origin.y = video.midY - canvas.height / 2
            }
            let p = image.position
            UIImage(cgImage: image.cgImage).draw(in: CGRect(x: canvas.minX + p.minX * canvas.width,
                y: canvas.minY + p.minY * canvas.height, width: p.width * canvas.width, height: p.height * canvas.height))
        }
    }
}

final class SubtitleCanvas: UIView {
    private var content = SubtitleFrame()
    private var style = VesperSubtitleStyle()
    private var coded = CGSize.zero
    private var display = CGSize.zero
    private var mode: VideoAspectMode = .automatic

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
        layer.zPosition = 1
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { nil }

    func update(_ frame: SubtitleFrame, style: VesperSubtitleStyle, coded: CGSize, display: CGSize, mode: VideoAspectMode) {
        isHidden = frame.text.isEmpty && frame.images.isEmpty
        guard content != frame || self.style != style || self.coded != coded || self.display != display || self.mode != mode else { return }
        content = frame
        self.style = style
        self.coded = coded
        self.display = display
        self.mode = mode
        setNeedsDisplay()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        var video = bounds
        if !mode.stretches, display.width > 0, display.height > 0 {
            let x = bounds.width / display.width, y = bounds.height / display.height
            let scale = mode == .fill ? max(x, y) : min(x, y)
            let w = display.width * scale, h = display.height * scale
            video = CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
        }
        content.drawImages(in: video, coded: coded)
        // The canvas is already letterboxed; use the containing player viewport.
        let viewport = superview?.superview?.bounds.size ?? bounds.size
        let portrait = viewport.height > viewport.width
        style.fitted(to: display, viewport: viewport, mode: mode)
            .draw(content.text, in: bounds.inset(by: safeAreaInsets), portraitLayout: portrait)
    }
}

// The software compositor runs off the main actor. Never read a view or the engine from its callback.
final class SubtitlePiPFrames: Sendable {
    struct Input: Sendable {
        var timeline = SubtitleTimeline()
        var style = VesperSubtitleStyle()
        var timeShift = 0.0
    }
    private let input = OSAllocatedUnfairLock(initialState: Input())
    private struct CacheKey: Equatable, Sendable {
        let frame: SubtitleFrame
        let size: CGSize
        let style: VesperSubtitleStyle
    }
    private let last = OSAllocatedUnfairLock<CacheKey?>(initialState: nil)

    func update(_ value: Input) { input.withLock { $0 = value } }

    func render(pts: Double, size: CGSize, cached: Bool) -> SubtitleFrameOverlayResult {
        let value = input.withLock { $0 }
        let frame = value.timeline.frame(at: pts + value.timeShift)
        guard !frame.text.isEmpty || !frame.images.isEmpty, size.width > 0, size.height > 0 else {
            last.withLock { $0 = nil }
            return .none
        }
        let key = CacheKey(frame: frame, size: size, style: value.style)
        if cached, last.withLock({ $0 == key }) { return .unchanged }
        let scale = min(1, 1280 / max(size.width, size.height))
        let target = CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            let bounds = CGRect(origin: .zero, size: target)
            frame.drawImages(in: bounds, coded: size)
            var style = value.style
            let factor = min(target.width, target.height) / 360
            // Convert the matching-orientation size to overlay pixels, independent of device rotation.
            style.size *= factor
            style.lineSpacing *= factor
            style.draw(frame.text, in: bounds, portraitLayout: target.height > target.width)
        }
        guard let cgImage = image.cgImage else { return .none }
        last.withLock { $0 = key }
        return .image(cgImage)
    }
}
