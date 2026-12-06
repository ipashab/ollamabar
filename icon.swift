// Генератор иконки OllamaBar: macOS-сквиркл, тёмно-синий градиент,
// стилизованный сервер и зелёный статус-дот (как индикатор в статус-баре).

import AppKit
import CoreGraphics

let size = 1024
let ctx = CGContext(data: nil, width: size, height: size,
                    bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

let W = CGFloat(size)

// Сквиркл-подложка macOS: скруглённый прямоугольник с полями ~9.5%
let inset = W * 0.048
let bodyRect = CGRect(x: inset, y: inset, width: W - 2 * inset, height: W - 2 * inset)
let radius = W * 0.225

// путь сквиркла
func squirclePath(_ rect: CGRect, r: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
}

// Фон: вертикальный градиент индиго→тёмно-синий
let bodyPath = squirclePath(bodyRect, r: radius)
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()

let bgGradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
    colors: [
        CGColor(red: 0.30, green: 0.32, blue: 0.58, alpha: 1),   // индиго сверху
        CGColor(red: 0.13, green: 0.15, blue: 0.33, alpha: 1),   // глубокий синий снизу
    ] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bgGradient,
    start: CGPoint(x: W / 2, y: W),
    end: CGPoint(x: W / 2, y: 0), options: [])

// мягкий блик сверху: старт выше холста, чтобы не было жёсткой полосы
let gloss = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
    colors: [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.13),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.0),
    ] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gloss,
    start: CGPoint(x: W / 2, y: W * 1.12),
    end: CGPoint(x: W / 2, y: W * 0.52), options: [])
ctx.restoreGState()

// --- Сервер: три стойки-полосы со щелями и «огоньками» ---
func drawRack(_ rect: CGRect) {
    let r = rect.height * 0.22
    ctx.saveGState()
    let p = squirclePath(rect, r: r)
    ctx.addPath(p)
    ctx.clip()
    // корпус: светлое алюминиевое поле
    let metal = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [
            CGColor(red: 0.95, green: 0.96, blue: 0.99, alpha: 1),
            CGColor(red: 0.78, green: 0.81, blue: 0.87, alpha: 1),
        ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(metal, start: CGPoint(x: 0, y: rect.maxY),
                           end: CGPoint(x: 0, y: rect.minY), options: [])
    // горизонтальная щель-вентеляция
    let slot = CGRect(x: rect.minX + rect.width * 0.10,
                      y: rect.midY - rect.height * 0.045,
                      width: rect.width * 0.46,
                      height: rect.height * 0.09)
    ctx.setFillColor(CGColor(red: 0.20, green: 0.23, blue: 0.31, alpha: 0.85))
    ctx.addPath(squirclePath(slot, r: slot.height / 2))
    ctx.fillPath()
    // диод стойки — нейтральный, чтобы не спорил с главным статус-дотом
    let dotR = rect.height * 0.13
    let dotC = CGPoint(x: rect.maxX - rect.width * 0.115,
                       y: rect.midY)
    ctx.setFillColor(CGColor(red: 0.42, green: 0.47, blue: 0.58, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: dotC.x - dotR, y: dotC.y - dotR,
                               width: dotR * 2, height: dotR * 2))
    ctx.restoreGState()
    // обводка корпуса
    ctx.setLineWidth(rect.height * 0.035)
    ctx.setStrokeColor(CGColor(red: 0.10, green: 0.12, blue: 0.20, alpha: 0.55))
    ctx.addPath(squirclePath(rect, r: r))
    ctx.strokePath()
}

let rackW = W * 0.34
let rackH = W * 0.115
let gap = W * 0.055
let totalH = rackH * 3 + gap * 2
let y0 = W / 2 - totalH / 2
for i in 0...2 {
    drawRack(CGRect(x: W / 2 - rackW / 2,
                     y: y0 + CGFloat(i) * (rackH + gap),
                     width: rackW, height: rackH))
}

// --- Контур сквиркла (как у иконок macOS) — до дота, чтобы не резал кант ---
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.25))
ctx.setLineWidth(4)
ctx.strokePath()
ctx.restoreGState()

// --- Статус-дот: зелёная точка с белым кантом в правом нижнем углу ---
let dotR = W * 0.082
let dc = CGPoint(x: bodyRect.maxX - W * 0.115, y: bodyRect.minY + W * 0.115)
// мягкая тень под дотом
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 10,
              color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35))
ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
ctx.fillEllipse(in: CGRect(x: dc.x - dotR, y: dc.y - dotR, width: dotR * 2, height: dotR * 2))
ctx.restoreGState()
// сама точка
let dotGrad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
    colors: [
        CGColor(red: 0.35, green: 0.95, blue: 0.50, alpha: 1),
        CGColor(red: 0.10, green: 0.65, blue: 0.28, alpha: 1),
    ] as CFArray, locations: [0, 1])!
ctx.saveGState()
ctx.addEllipse(in: CGRect(x: dc.x - dotR * 0.8, y: dc.y - dotR * 0.8, width: dotR * 1.6, height: dotR * 1.6))
ctx.clip()
ctx.drawLinearGradient(dotGrad, start: CGPoint(x: dc.x, y: dc.y + dotR),
                       end: CGPoint(x: dc.x, y: dc.y - dotR), options: [])
ctx.restoreGState()

let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
