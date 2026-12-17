import AppKit

func drawGlyph(_ s: CGFloat) {
    let u = s / 1024
    func tile(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        let rect = NSRect(x:x*u, y:y*u, width:width*u, height:height*u)
        NSBezierPath(roundedRect:rect, xRadius:36*u, yRadius:36*u).fill()
    }
    tile(210, 265, 290, 495)
    tile(458, 265, 356, 421)
    NSColor.black.setFill()
    tile(266, 325, 142, 288)
    tile(443, 325, 312, 120)
    tile(443, 480, 312, 133)
}
