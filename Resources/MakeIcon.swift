import AppKit
import Foundation

let directory = URL(fileURLWithPath:CommandLine.arguments[1])
try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
for size in [16,32,128,256,512] {
    for scale in [1,2] {
        let pixels = size*scale
        let image = NSImage(size:NSSize(width:pixels,height:pixels))
        image.lockFocus()
        let p = CGFloat(pixels)
        let tile = NSBezierPath(roundedRect:NSRect(x:p*0.06,y:p*0.06,width:p*0.88,height:p*0.88),xRadius:p*0.21,yRadius:p*0.21)
        NSGradient(starting:NSColor(calibratedRed:0.25,green:0.31,blue:0.64,alpha:1),ending:NSColor(calibratedRed:0.12,green:0.15,blue:0.35,alpha:1))!.draw(in:tile,angle:45)
        let symbol = NSImage(systemSymbolName:"book.closed.fill",accessibilityDescription:nil)!.withSymbolConfiguration(.init(pointSize:p*0.5,weight:.regular))!
        let rect = NSRect(x:p*0.28,y:p*0.23,width:p*0.43,height:p*0.53)
        symbol.isTemplate = false
        NSColor(calibratedWhite:0.94,alpha:1).set()
        let template = NSImage(size:symbol.size)
        template.lockFocus()
        symbol.draw(at:.zero,from:.zero,operation:.sourceOver,fraction:1)
        NSColor(calibratedWhite:0.95,alpha:1).setFill()
        NSRect(origin:.zero,size:symbol.size).fill(using:.sourceAtop)
        template.unlockFocus()
        template.draw(in:rect)
        NSColor(calibratedRed:0.44,green:0.85,blue:0.71,alpha:1).setFill()
        NSBezierPath(ovalIn:NSRect(x:p*0.62,y:p*0.57,width:p*0.20,height:p*0.20)).fill()
        image.unlockFocus()
        let rep = NSBitmapImageRep(data:image.tiffRepresentation!)!
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try rep.representation(using:.png,properties:[:])!.write(to:directory.appendingPathComponent(name))
    }
}
