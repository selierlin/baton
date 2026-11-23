import AppKit
import CoreGraphics
import XCTest
@testable import BatonCore

/// 编辑态和落笔后的多行文字必须长得一样——字号、行高任何一边跑偏，
/// 双击进去都会看到文字突然变大/变小、变疏/变密。
@MainActor
final class AnnotateEditorMetricsTests: XCTestCase {
    private func makeImage(size: Int) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()!
    }

    func testDoubleClickEditorMatchesRenderedText() {
        // 2x 图、200pt 画布：和真实截图标注的像素/点比例一致
        let image = makeImage(size: 400)
        let canvas = AnnotateCanvasView(image: image, style: AnnotateStyle())
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = canvas
        canvas.tool = .select

        let style = canvas.style
        let string = "第一行\n第二行\n第三行"
        let wrap: CGFloat = 240 * 2
        let annotation = Annotation(kind: .text(origin: CGPoint(x: 40, y: 40), string: string),
                                    style: style, tool: .text, textWrapWidth: wrap)
        canvas.document.add(annotation)
        canvas.document.select(nil)

        let size = AnnotateRenderer.textSize(string, style: style, wrapWidth: wrap)
        let viewCenter = CGPoint(x: (40 + size.width / 2) / 2, y: (40 + size.height / 2) / 2)
        let event = NSEvent.mouseEvent(with: .leftMouseDown,
                                       location: NSPoint(x: viewCenter.x, y: 200 - viewCenter.y),
                                       modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil,
                                       eventNumber: 0, clickCount: 2, pressure: 1)!
        canvas.mouseDown(with: event)

        guard let field = canvas.subviews.compactMap({ $0 as? NSTextField }).first else {
            return XCTFail("双击没开编辑框")
        }
        XCTAssertEqual(field.font?.pointSize ?? -1, style.fontSize / 2, accuracy: 0.1,
                       "编辑框字号要和渲染后的视觉字号一致")
        XCTAssertLessThan(abs(field.frame.height - size.height / 2), 8,
                          "编辑框高度（也就是行高）要和落笔后一致")
    }
}
