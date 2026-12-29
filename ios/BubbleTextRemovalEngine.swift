import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum TextRemovalStatus: String, Codable, Sendable {
    case cleaned, review, skipped
}

public struct BubbleRemoval: Identifiable, Codable, Sendable {
    public var id: Int { bubbleID }
    public let bubbleID: Int
    public let status: TextRemovalStatus
    public let changedPixels: Int
    public let backgroundRGB: [Int]?
    public let residualInkPixels: Int
    public let recoveredComponents: Int
    public let usedLocalPaint: Bool
    public let interiorRecoveredComponents: Int
    public let note: String?
}

public struct TextRemovalPage: Sendable {
    public let image: CGImage
    public let bubbles: [BubbleRemoval]
    public let seconds: Double
    public var cleanedCount: Int { bubbles.filter { $0.status == .cleaned }.count }
    public var reviewCount: Int { bubbles.filter { $0.status != .cleaned }.count }
    public var changedPixels: Int { bubbles.reduce(0) { $0+$1.changedPixels } }
    public var recoveredComponents: Int { bubbles.reduce(0) { $0+$1.recoveredComponents } }
    public var localPaintCount: Int { bubbles.filter(\.usedLocalPaint).count }
    public var interiorRecoveredComponents: Int { bubbles.reduce(0) { $0+$1.interiorRecoveredComponents } }
}

/// User-triggered isolated regression case. The export contains only a single
/// source/cleaned bubble crop, binary mask and OCR rectangles; no full page or
/// account data. Coordinates are local to the source-resolution crop.
public struct BubbleCleanupDiagnostic: Codable {
    public let schemaVersion:Int
    public let appVersion:String
    public let bubbleID:Int
    public let kind:Int
    public let width:Int
    public let height:Int
    public let sourcePNG:Data
    public let cleanedPNG:Data?
    public let mask:Data
    public let lineBoxes:[[Double]]
    public let cleanup:BubbleRemoval?

    public static func create(page:BubblePageResult,ocr:BubbleOCR,removal:TextRemovalPage?,appVersion:String) throws -> BubbleCleanupDiagnostic {
        guard let d=page.detections.first(where:{$0.id==ocr.id}),
              let source=page.image.cropping(to:d.maskBounds),
              d.mask.count==source.width*source.height else { throw TextRemovalError.raster }
        func png(_ image:CGImage) throws -> Data {
            let data=NSMutableData()
            guard let destination=CGImageDestinationCreateWithData(data,UTType.png.identifier as CFString,1,nil) else { throw TextRemovalError.raster }
            CGImageDestinationAddImage(destination,image,nil)
            guard CGImageDestinationFinalize(destination) else { throw TextRemovalError.raster }
            return data as Data
        }
        let clean=try removal?.image.cropping(to:d.maskBounds).map{try png($0)}
        let boxes=ocr.lines.map { line in
            let r=line.box.offsetBy(dx:-d.maskBounds.minX,dy:-d.maskBounds.minY)
            return [Double(r.minX),Double(r.minY),Double(r.maxX),Double(r.maxY)]
        }
        return BubbleCleanupDiagnostic(schemaVersion:1,appVersion:appVersion,bubbleID:d.id,kind:d.kind.rawValue,
                                       width:source.width,height:source.height,sourcePNG:try png(source),
                                       cleanedPNG:clean,mask:d.mask,lineBoxes:boxes,
                                       cleanup:removal?.bubbles.first(where:{$0.id==d.id}))
    }
}

public enum TextRemovalError: LocalizedError {
    case raster
    public var errorDescription: String? { "Could not create the cleaned page raster." }
}

/// Conservative, deterministic cleanup of flat-color balloons. Never edits the original CGImage.
/// OCR defines the text neighborhoods, a distance-eroded bubble mask protects its edge,
/// and color-connected ink components select only lettering pixels plus a small antialias halo.
/// When a global color is ambiguous, a robust local background surface can repaint
/// lettering. Complex artwork and boundary-connected ink are still protected.
public final class BubbleTextRemovalEngine {
    public init() {}

    private typealias RGB = BubblePixel

    // A local affine RGB surface handles both tightly packed ink on a flat fill
    // and smooth tinted/shaded backgrounds. Coordinates are normalized to the
    // mask bounding rectangle so the fit is numerically stable across resolutions.
    private struct Surface {
        let origin: SIMD3<Double>
        let dx: SIMD3<Double>
        let dy: SIMD3<Double>
        func raw(_ x:Double,_ y:Double) -> SIMD3<Double> { origin+dx*x+dy*y }
        func color(_ x:Double,_ y:Double) -> RGB { RGB(raw(x,y)) }
        static func constant(_ rgb:RGB) -> Surface { Surface(origin:rgb.vector,dx:.zero,dy:.zero) }
    }

    private struct ColorSample {
        let x:Double
        let y:Double
        let color:SIMD3<Double>
    }

    private static func magnitude(_ v:SIMD3<Double>) -> Double { max(abs(v.x),abs(v.y),abs(v.z)) }

    /// Fit the dominant smooth background in the narrow negative space around
    /// OCR, with deterministic robust triplets and an inlier least-squares refit.
    /// A checkerboard / illustrated background has no sufficiently large coherent
    /// consensus and must not be flattened automatically.
    private static func fitSurface(_ ring:[ColorSample],inside:[ColorSample],bounds:CGRect) -> Surface? {
        guard ring.count >= 32, inside.count >= 24 else { return nil }
        func triplet(_ a:ColorSample,_ b:ColorSample,_ c:ColorSample) -> Surface? {
            let x1=b.x-a.x,y1=b.y-a.y,x2=c.x-a.x,y2=c.y-a.y
            let det=x1*y2-x2*y1
            guard abs(det) > 0.008 else { return nil }
            let u=b.color-a.color,v=c.color-a.color
            let dx=(u*y2-v*y1)/det,dy=(v*x1-u*x2)/det
            guard magnitude(dx) <= 300, magnitude(dy) <= 300 else { return nil }
            return Surface(origin:a.color-dx*a.x-dy*a.y,dx:dx,dy:dy)
        }
        func error(_ model:Surface,_ sample:ColorSample) -> Double {
            magnitude(model.raw(sample.x,sample.y)-sample.color)
        }
        var histogram = [Int](repeating:0,count:4096)
        for p in ring {
            let c=RGB(p.color)
            histogram[c.bin] += 1
        }
        let mode=histogram.indices.max(by:{histogram[$0]<histogram[$1]})!
        let dominant=RGB(bin:mode)
        var best=Surface.constant(dominant),bestScore = -Double.infinity
        func evaluate(_ model:Surface) {
            var score=0.0
            for p in ring { score += max(0,1-error(model,p)/24) }
            // Slightly prefer a flat fill over an unnecessarily sloped surface.
            score -= 0.005*(magnitude(model.dx)+magnitude(model.dy))
            if score > bestScore { best=model; bestScore=score }
        }
        evaluate(best)
        var state:UInt64=0xa93f67d3
        func next() -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state>>32)%UInt64(ring.count))
        }
        for _ in 0..<42 {
            if let model=triplet(ring[next()],ring[next()],ring[next()]) { evaluate(model) }
            // A single exact flat sample is more accurate than a quantized bin center.
            evaluate(Surface(origin:ring[next()].color,dx:.zero,dy:.zero))
        }

        // Re-fit around inliers using centered covariance; singular cases fall
        // back to the best constant/triplet rather than extrapolating wildly.
        let inliers=ring.filter { error(best,$0) <= 18 }
        if inliers.count>=32 {
            let n=Double(inliers.count)
            let mx=inliers.reduce(0){$0+$1.x}/n,my=inliers.reduce(0){$0+$1.y}/n
            let mc=inliers.reduce(SIMD3<Double>.zero){$0+$1.color}/n
            var xx=0.0,xy=0.0,yy=0.0
            var xc=SIMD3<Double>.zero,yc=SIMD3<Double>.zero
            for p in inliers {
                let x=p.x-mx,y=p.y-my,c=p.color-mc
                xx += x*x; xy += x*y; yy += y*y
                xc += c*x; yc += c*y
            }
            let det=xx*yy-xy*xy
            if abs(det)>0.000001 {
                let dx=(xc*yy-yc*xy)/det,dy=(yc*xx-xc*xy)/det
                if magnitude(dx)<=300,magnitude(dy)<=300 {
                    evaluate(Surface(origin:mc-dx*mx-dy*my,dx:dx,dy:dy))
                }
            }
            evaluate(Surface(origin:mc,dx:.zero,dy:.zero))
        }
        let supported=ring.filter { error(best,$0)<=18 }
        let ringSupport=Double(supported.count)/Double(ring.count)
        let textSupport=Double(inside.filter { error(best,$0)<=20 }.count)/Double(inside.count)
        guard ringSupport>=0.72, textSupport >= (ringSupport>=0.88 ? 0.12 : 0.24),
              let minX=supported.map(\.x).min(),let maxX=supported.map(\.x).max(),
              let minY=supported.map(\.y).min(),let maxY=supported.map(\.y).max(),
              maxX-minX>=min(0.45,Double(bounds.width)*0.7),
              maxY-minY>=min(0.45,Double(bounds.height)*0.7) else { return nil }
        // Reject pathological extrapolation at the OCR rectangle's corners.
        for x in [Double(bounds.minX),Double(bounds.maxX)] {
            for y in [Double(bounds.minY),Double(bounds.maxY)] {
                let color=best.raw(x,y)
                guard color.x >= -18,color.x <= 273,color.y >= -18,color.y <= 273,color.z >= -18,color.z <= 273 else { return nil }
            }
        }
        return best
    }

    private struct InkShape {
        let box: CGRect
        let count: Int
        let color: RGB
    }

    private struct RemainingInk {
        let shape: InkShape
        let pixels: [Int]
        let inZone: Int
        let inCore: Int
        let minDistance: UInt16
    }

    public func remove(_ page:BubblePageResult, ocr:OCRPage) throws -> TextRemovalPage {
        let start = ProcessInfo.processInfo.systemUptime
        let w = page.image.width, h = page.image.height
        let colorSpace: CGColorSpace
        if let original = page.image.colorSpace, original.model == .rgb { colorSpace = original }
        else { colorSpace = CGColorSpace(name:CGColorSpace.sRGB)! }
        guard let context = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                                      space:colorSpace,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pointer = context.data else { throw TextRemovalError.raster }
        context.draw(page.image,in:CGRect(x:0,y:0,width:w,height:h))
        let bytes = pointer.assumingMemoryBound(to:UInt8.self)
        let reads = Dictionary(ocr.bubbles.map { ($0.id,$0) }, uniquingKeysWith: { first,_ in first })
        var records: [BubbleRemoval] = []
        for bubble in page.detections {
            autoreleasepool {
                let text = reads[bubble.id]
                let seed=BubbleRemoval(bubbleID:bubble.id,status:.skipped,changedPixels:0,backgroundRGB:nil,residualInkPixels:0,
                                       recoveredComponents:0,usedLocalPaint:false,interiorRecoveredComponents:0,note:nil)
                if bubble.isOverlayCaption {
                    records.append(BubbleRemoval(bubbleID:bubble.id,status:.skipped,changedPixels:0,
                        backgroundRGB:nil,residualInkPixels:0,recoveredComponents:0,usedLocalPaint:false,
                        interiorRecoveredComponents:0,note:"Text over artwork. Original retained."))
                    return
                }
                if let ink = bubble.paperLettering {
                    guard let text, text.error == nil, !ink.rows.isEmpty,
                        ink.rows.allSatisfy({ row in
                            text.lines.contains { line in
                                line.box.intersects(row) &&
                                    abs(line.box.midY - row.midY) <= max(row.height, line.box.height) * 0.55
                            }
                        }) else {
                        records.append(BubbleRemoval(bubbleID:bubble.id, status:.skipped, changedPixels:0,
                            backgroundRGB:nil, residualInkPixels:0, recoveredComponents:0, usedLocalPaint:false,
                            interiorRecoveredComponents:0, note:"Could not read every line. Original retained."))
                        return
                    }
                    if ink.lightOnDark {
                        records.append(Self.clearLightInk(bubble, light:ink, bytes:bytes, pageWidth:w, pageHeight:h))
                        return
                    }
                }
                if let frame = Self.repaintTintedPaper(bubble, text: text, bytes: bytes, pageWidth: w, pageHeight: h) {
                    records.append(frame)
                    return
                }
                let gradient=Self.recoverEnclosedInk(bubble,text:text,initial:seed,bytes:bytes,pageWidth:w,pageHeight:h,gradientOnly:true)
                if gradient.changedPixels>0 {
                    records.append(gradient)
                    return
                }
                let initial=Self.clean(bubble,text:text,bytes:bytes,pageWidth:w,pageHeight:h)
                let final=Self.recoverEnclosedInk(bubble,text:text,initial:initial,bytes:bytes,pageWidth:w,pageHeight:h)
                // The new rim-trimmed fit addresses completely skipped framed
                // captions. Do not replace a previous successful/partial cleanup
                // with a new method unless we can compare it against a known source.
                if final.status == .skipped, final.changedPixels == 0, bubble.kind == .narration {
                    let rimRetry=Self.recoverEnclosedInk(bubble,text:text,initial:seed,bytes:bytes,pageWidth:w,pageHeight:h,gradientOnly:true,trimFrameRim:true)
                    if rimRetry.changedPixels>0 { records.append(rimRetry); return }
                }
                records.append(final)
            }
        }
        guard let image = context.makeImage() else { throw TextRemovalError.raster }
        return TextRemovalPage(image:image,bubbles:records,seconds:ProcessInfo.processInfo.systemUptime-start)
    }

    /// A single mask can cover part of a chain of connected balloons.
    /// Only repaint its verified rows, preserving the rim, tail and artwork
    /// inside any loop formed by the connectors. Require OCR for every row
    /// before committing even the first pixel.
    private static func clearLightInk(_ d: BubbleDetection, light: PaperLettering,
        bytes: UnsafeMutablePointer<UInt8>, pageWidth: Int, pageHeight: Int) -> BubbleRemoval {
        let b = d.maskBounds, w = Int(b.width), h = Int(b.height)
        let x0 = Int(b.minX), y0 = Int(b.minY)
        let fill = light.paper
        let paper = RGB(r:Int(fill.x),g:Int(fill.y),b:Int(fill.z))
        func record(_ changed: Int, _ note: String? = nil) -> BubbleRemoval {
            BubbleRemoval(bubbleID: d.id, status: changed == 0 ? .skipped : .cleaned,
                changedPixels: changed, backgroundRGB: paper.values, residualInkPixels: 0, recoveredComponents: 0,
                usedLocalPaint: false, interiorRecoveredComponents: 0, note: note)
        }
        guard w*h == d.mask.count, x0 >= 0, y0 >= 0, x0+w <= pageWidth, y0+h <= pageHeight else {
            return record(0, "Invalid bubble boundary. Original retained.")
        }
        var changed = 0
        for row in light.rows {
            let pad = max(2, min(6, row.height*0.24))
            let area = row.insetBy(dx:-pad,dy:-pad).integral.intersection(b)
            guard !area.isEmpty else { continue }
            for y in Int(area.minY)..<Int(area.maxY) {
                for x in Int(area.minX)..<Int(area.maxX) where d.mask[(y-y0)*w + x-x0] != 0 {
                    let p = (y*pageWidth+x)*4
                    guard bytes[p+3] == 255, bytes[p] != fill.x || bytes[p+1] != fill.y || bytes[p+2] != fill.z else { continue }
                    bytes[p] = fill.x
                    bytes[p+1] = fill.y
                    bytes[p+2] = fill.z
                    changed += 1
                }
            }
        }
        return record(changed)
    }

    /// A centered highlight can be light at the middle and saturated at
    /// both edges, which neither a plane nor a vertical gradient describes.
    /// Interpolate bright paper samples on a small grid, ignoring the ink.
    /// Require a verified frame or a contour traced on repeated colored paper.
    private static func repaintTintedPaper(_ d: BubbleDetection, text: BubbleOCR?, bytes: UnsafeMutablePointer<UInt8>,
                                    pageWidth: Int, pageHeight: Int, fine: Bool = false) -> BubbleRemoval? {
        let box = d.maskBounds, w = Int(box.width), h = Int(box.height)
        let x0 = Int(box.minX), y0 = Int(box.minY)
        guard d.isFramedCaption || d.paperLettering?.lightOnDark == false, let text, text.error == nil, !text.lines.isEmpty,
            w >= 20, h >= 12, x0 >= 0, y0 >= 0, x0+w <= pageWidth, y0+h <= pageHeight,
            d.mask.count == w*h, w*h <= 500_000 else { return nil }
        func offset(_ i:Int) -> Int { ((y0+i/w)*pageWidth+x0+i%w)*4 }
        let nx = fine ? min(16,w/8) : min(10,w/10)
        let ny = min(6,h/10)
        var cells = [[RGB]](repeating:[],count:nx*ny)
        var light = 0, tint = 0, n = 0, dark = 0, supported = 0
        let lines = text.lines.map { $0.box.offsetBy(dx:-box.minX, dy:-box.minY).insetBy(dx:-2,dy:-2) }
        for i in 0..<w*h where d.mask[i] != 0 {
            let p = offset(i)
            guard bytes[p+3] == 255 else { return nil }
            let c = RGB(r:Int(bytes[p]),g:Int(bytes[p+1]),b:Int(bytes[p+2]))
            n += 1
            if c.luminance >= 218 && max(c.r,c.g,c.b) >= 235 {
                cells[(i/w)*ny/h*nx+(i%w)*nx/w].append(c)
                light += 1
                if c.saturation >= 40 { tint += 1 }
            } else if c.luminance < 140 {
                dark += 1
                let point = CGPoint(x:i%w,y:i/w)
                if lines.contains(where: { $0.contains(point) }) { supported += 1 }
            }
        }
        guard light*100 >= n*40, tint*100 >= n*18, dark >= 12, supported*100 >= dark*95 else { return nil }
        var grid = [SIMD3<Double>](), consistent = 0
        for cell in cells {
            guard cell.count >= 4 else { grid.append(SIMD3(repeating:-1));continue }
            func median(_ key: KeyPath<RGB,Int>) -> Int { cell.map { $0[keyPath:key] }.sorted()[cell.count/2] }
            let color = RGB(r:median(\.r),g:median(\.g),b:median(\.b))
            consistent += cell.filter { $0.distance(color) < 30 }.count
            grid.append(color.vector)
        }
        guard consistent*100 >= light*84 else { return nil }
        let valid = grid.indices.filter { grid[$0].x >= 0 }
        guard valid.count * 100 >= grid.count * 70 else { return nil }
        for i in grid.indices where grid[i].x < 0 {
            func cost(_ j:Int) -> Int { abs(i%nx-j%nx) + abs(i/nx-j/nx) }
            guard let near = valid.min(by:{ cost($0)<cost($1) }) else { return nil }
            grid[i] = grid[near]
        }
        for i in grid.indices {
            if i%nx > 0 && magnitude(grid[i]-grid[i-1]) > 55 {
                // A pale frame can fade almost to white in the middle. Resample
                // the falloff near the sides before rejecting the gradient.
                // No pixels have been written and all checks run again.
                guard !fine, d.isFramedCaption, d.kind == .speech, d.paperLettering != nil,
                      min(16,w/8) > nx else { return nil }
                return repaintTintedPaper(d, text:text, bytes:bytes,
                                          pageWidth:pageWidth, pageHeight:pageHeight, fine:true)
            }
            if i >= nx && magnitude(grid[i]-grid[i-nx]) > 55 {return nil}
        }
        func fill(_ x:Int,_ y:Int) -> RGB {
            let u = min(Double(nx-1),max(0,(Double(x)+0.5)*Double(nx)/Double(w)-0.5))
            let v = min(Double(ny-1),max(0,(Double(y)+0.5)*Double(ny)/Double(h)-0.5))
            let x1 = Int(u), x2 = min(x1+1,nx-1), y1 = Int(v), y2 = min(y1+1,ny-1)
            func row(_ index:Int) -> SIMD3<Double> {
                let a = grid[index*nx+x1], b = grid[index*nx+x2]
                return a+(b-a)*(u-Double(x1))
            }
            let a = row(y1)
            return RGB(a+(row(y2)-a)*(v-Double(y1)))
        }
        var changed = 0
        for i in 0..<w*h where d.mask[i] != 0 {
            let p = offset(i), c = fill(i%w,i/w)
            if bytes[p] != c.r || bytes[p+1] != c.g || bytes[p+2] != c.b {
                bytes[p] = UInt8(c.r); bytes[p+1] = UInt8(c.g); bytes[p+2] = UInt8(c.b)
                changed += 1
            }
        }
        return BubbleRemoval(bubbleID:d.id,status:.review,changedPixels:changed,backgroundRGB:fill(w/2,h/2).values,
            residualInkPixels:0,recoveredComponents:0,usedLocalPaint:true,interiorRecoveredComponents:0,
            note:"Tinted background reconstructed from the surrounding paper. Check the shading.")
    }

    /// Infer a non-linear vertical color profile from the actual negative space
    /// at each height. Unlike an affine fit this preserves a blue-to-white fade
    /// with a white plateau, even when the text consumes most of each OCR box.
    /// Require smooth variation and coherent color support across the crop width.
    private static func verticalGradient(_ colors:[RGB],mask:[UInt8],w:Int,h:Int,block:CGRect) -> [RGB]? {
        guard h>=18,w>=36,w>=h,block.height>=CGFloat(h)*0.20 else { return nil }
        var rows=[RGB?](repeating:nil,count:h)
        let step=max(1,w/500)
        for y in 0..<h {
            var bins=[Int:Int](),samples=[(Int,RGB)](),eligible=0
            for x in Swift.stride(from:1,to:w-1,by:step) where mask[y*w+x] != 0 {
                eligible+=1
                let c=colors[y*w+x]
                // Bright negative space only; do not mistake dark italic ink
                // or the caption's dark perimeter for the interior color.
                guard min(c.r,c.g,c.b)>=95,c.r+c.g+c.b>=420 else { continue }
                let key=(c.r>>4)*256+(c.g>>4)*16+(c.b>>4)
                bins[key,default:0]+=1;samples.append((x,c))
            }
            guard eligible>=12,let bin=bins.max(by:{a,b in a.value == b.value ? a.key < b.key : a.value < b.value})?.key else { continue }
            let center=RGB(bin:bin)
            let cluster=samples.filter{$0.1.distance(center)<=18}
            guard cluster.count>=max(6,Int(Double(eligible)*0.16)),
                  let lo=cluster.first?.0,let hi=cluster.last?.0,hi-lo>=Int(Double(w)*0.34) else { continue }
            func med(_ channel:(RGB)->Int)->Int {
                let values=cluster.map{channel($0.1)}.sorted();return values[values.count/2]
            }
            let rgb=RGB(r:med{$0.r},g:med{$0.g},b:med{$0.b})
            // Reject a histogram that only covers a tiny patch.
            guard cluster.filter({$0.1.distance(rgb)<=12}).count>=Int(Double(cluster.count)*0.75) else { continue }
            rows[y]=rgb
        }
        let measured=rows.indices.filter{rows[$0] != nil}
        guard measured.count>=3 else { return nil }
        // Detector crops often include the outer colored rim and narrow strips
        // of artwork above/below the frame. Isolate the longest smooth run;
        // unlike the physical interior these outer strips have abrupt jumps.
        var runs=[[Int]](),run=[measured[0]]
        for k in 1..<measured.count {
            let previous=measured[k-1],current=measured[k],gap=current-previous
            if gap>max(4,h/10) || rows[previous]!.distance(rows[current]!)>16+gap*2 {
                runs.append(run);run=[]
            }
            run.append(current)
        }
        runs.append(run)
        guard let supported=runs.max(by:{$0.count<$1.count}),
              supported.count>=Int(Double(h)*0.60),let first=supported.first,let last=supported.last,
              first<=h/5,last>=h*4/5 else { return nil }
        let upper=Int(max(0,block.minY)),lower=Int(min(CGFloat(h-1),block.maxY))
        guard upper<=lower,supported.filter({$0>=upper && $0<=lower}).count>=Int(Double(lower-upper+1)*0.70) else { return nil }
        // Reject long unsampled spans and abrupt jumps between different fills.
        // Isolated bad row estimates are filtered using a three-sample median.
        func median3(_ a:RGB,_ b:RGB,_ c:RGB)->RGB {
            func m(_ x:Int,_ y:Int,_ z:Int)->Int { x+y+z-min(x,y,z)-max(x,y,z) }
            return RGB(r:m(a.r,b.r,c.r),g:m(a.g,b.g,c.g),b:m(a.b,b.b,c.b))
        }
        var smooth=rows
        if supported.count>2 {
            for k in 1..<supported.count-1 {
                let a=supported[k-1],b=supported[k],c=supported[k+1]
                if c-a<=max(5,h/12) { smooth[b]=median3(rows[a]!,rows[b]!,rows[c]!) }
            }
        }
        let begin=smooth[first]!,end=smooth[last]!
        let span=begin.distance(end)
        guard span>=20 else { return nil }
        var result=[RGB](repeating:begin,count:h),reverse=0.0,travel=0.0
        let direction=end.vector-begin.vector,denom=max(1.0,direction.x*direction.x+direction.y*direction.y+direction.z*direction.z)
        for k in 1..<supported.count {
            let a=supported[k-1],b=supported[k],ca=smooth[a]!,cb=smooth[b]!,gap=b-a
            guard gap<=max(5,h/8),ca.distance(cb)<=max(10,min(22,span/3)+gap*2) else { return nil }
            let delta=cb.vector-ca.vector
            let progress=(delta.x*direction.x+delta.y*direction.y+delta.z*direction.z)/denom
            if progress<0 { reverse -= progress }
            travel+=Self.magnitude(delta)
            for y in a...b {
                let t=Double(y-a)/Double(gap);result[y]=RGB(ca.vector*(1-t)+cb.vector*t)
            }
        }
        // A two-dimensional illustration or repeated stripes should not pass as
        // a smooth vertical gradient. Some JPEG variation is tolerated.
        guard reverse<=0.28,travel<=Double(span)*2.2+10 else { return nil }
        for y in last..<h { result[y]=end }
        return result
    }

    /// A framed narration rectangle supplies a much stronger boundary than the
    /// detector's loose crop. Estimate the negative-space color between its
    /// horizontal rules, even if the center is brighter than both ends or the
    /// shading is too subtle for the monotonic-gradient gate.
    private static func framedCaptionProfile(_ colors:[RGB],mask:[UInt8],w:Int,h:Int,block:CGRect,trimFrameRim:Bool=false) -> [RGB]? {
        guard w>=42,h>=14,CGFloat(w)>=CGFloat(h)*1.8,
              block.width>=CGFloat(w)*0.42,block.height>=CGFloat(h)*0.28,
              mask.reduce(0,{$0+($1==0 ? 0:1)})>=Int(Double(w*h)*0.74) else { return nil }
        let xLo=max(1,w/35),xHi=min(w-2,w-1-w/35)
        guard xHi>xLo else { return nil }
        // Require physical black/gray horizontal rules, not just a rectangular
        // detector mask. Exclude a frame if it looks like a printed text row.
        func ruleScore(_ y:Int)->Double {
            var dark=0,longest=0,run=0,miss=0
            for x in xLo...xHi {
                let c=colors[y*w+x]
                if max(c.r,c.g,c.b)<=125 {
                    dark+=1;run+=miss+1;miss=0;longest=max(longest,run)
                } else {
                    miss+=1
                    if miss>max(1,w/200) { run=0;miss=0 }
                }
            }
            let count=Double(xHi-xLo+1)
            return Double(dark)/count>=0.62 && Double(longest)/count>=0.60 ? Double(dark)/count : 0
        }
        let edge=max(2,min(h/5,Int(Double(h)*0.18)))
        let upper=(0...edge).filter{ruleScore($0)>0}
        let lower=((h-edge-1)..<h).filter{ruleScore($0)>0}
        guard let top=upper.max(),let bottom=lower.min(),bottom-top>=Int(Double(h)*0.60) else { return nil }
        // Frame antialias is not background. Use only the interior between rules.
        // The detected dark rule is followed by an antialiased transition
        // pixel (or a JPEG-darkened rim), not the actual interior fill.
        // Exclude one extra row on each side: otherwise those outer samples
        // look like an abrupt change and reject the entire valid profile.
        let inset=trimFrameRim ? 2:1
        let yStart=top+inset,yEnd=bottom-inset
        let interiorHeight=yEnd-yStart+1
        guard interiorHeight>=10 else { return nil }
        var rows=[RGB?](repeating:nil,count:h)
        let step=max(1,w/600)
        for y in yStart...yEnd {
            var bins=[Int:Int](),samples=[(Int,RGB)](),eligible=0
            for x in Swift.stride(from:xLo,through:xHi,by:step) where mask[y*w+x] != 0 {
                eligible+=1
                let c=colors[y*w+x]
                guard min(c.r,c.g,c.b)>=120,c.r+c.g+c.b>=480 else { continue }
                let key=(c.r>>4)*256+(c.g>>4)*16+(c.b>>4)
                bins[key,default:0]+=1;samples.append((x,c))
            }
            guard eligible>=12,let bin=bins.max(by:{a,b in a.value==b.value ? a.key<b.key : a.value<b.value})?.key else { continue }
            let center=RGB(bin:bin)
            let cluster=samples.filter{$0.1.distance(center)<=18}
            // Dense serif printing can occupy most of the line. Enough matching
            // samples dispersed across the frame are stronger than a global mode.
            guard cluster.count>=max(5,Int(Double(eligible)*0.08)),
                  let lo=cluster.first?.0,let hi=cluster.last?.0,hi-lo>=Int(Double(w)*0.50) else { continue }
            func med(_ channel:(RGB)->Int)->Int {
                let v=cluster.map{channel($0.1)}.sorted();return v[v.count/2]
            }
            let rgb=RGB(r:med{$0.r},g:med{$0.g},b:med{$0.b})
            guard cluster.filter({$0.1.distance(rgb)<=12}).count>=Int(Double(cluster.count)*0.82),
                  cluster.count>=Int(Double(samples.count)*0.45) else { continue }
            rows[y]=rgb
        }
        let measured=(yStart...yEnd).filter{rows[$0] != nil}
        guard measured.count>=Int(Double(interiorHeight)*0.64),
              let first=measured.first,let last=measured.last,
              first<=yStart+max(3,interiorHeight/8),last>=yEnd-max(3,interiorHeight/8) else { return nil }
        // Robust three-row median suppresses isolated JPEG/ink outliers.
        func med3(_ a:RGB,_ b:RGB,_ c:RGB)->RGB {
            func m(_ x:Int,_ y:Int,_ z:Int)->Int { x+y+z-min(x,y,z)-max(x,y,z) }
            return RGB(r:m(a.r,b.r,c.r),g:m(a.g,b.g,c.g),b:m(a.b,b.b,c.b))
        }
        var smooth=rows
        if measured.count>2 {
            for k in 1..<measured.count-1 where measured[k+1]-measured[k-1]<=max(4,h/10) {
                smooth[measured[k]]=med3(rows[measured[k-1]]!,rows[measured[k]]!,rows[measured[k+1]]!)
            }
        }
        let values=measured.map{smooth[$0]!}
        let range=max(values.map(\.r).max()!-values.map(\.r).min()!,
                      values.map(\.g).max()!-values.map(\.g).min()!,
                      values.map(\.b).max()!-values.map(\.b).min()!)
        var result=[RGB](repeating:values[0],count:h),travel=0
        for k in 1..<measured.count {
            let a=measured[k-1],b=measured[k],ca=values[k-1],cb=values[k],gap=b-a
            guard gap<=max(4,interiorHeight/7),
                  ca.distance(cb)<=max(11,min(24,range/3)+gap*2) else { return nil }
            travel += ca.distance(cb)
            for y in a...b {
                let t=Double(y-a)/Double(gap);result[y]=RGB(ca.vector*(1-t)+cb.vector*t)
            }
        }
        // Permit one broad center highlight (or shadow) but not high-frequency
        // stripes or textured background. A genuinely flat framed fill is valid.
        guard travel<=max(20,range*3+12) else { return nil }
        for y in last..<h { result[y]=values.last! }
        return result
    }

    // A classic flat balloon has a physically connected background surrounding
    // dark or light lettering. A letter missed by OCR is a hole in that region.
    // Recover the holes, rather than trusting the segmentation contour or a
    // printed line's exact rectangle. Limit edits to the original detector mask.
    private static func recoverEnclosedInk(_ bubble:BubbleDetection,text:BubbleOCR?,initial:BubbleRemoval,
                                           bytes:UnsafeMutablePointer<UInt8>,pageWidth:Int,pageHeight:Int,gradientOnly:Bool=false,trimFrameRim:Bool=false) -> BubbleRemoval {
        guard initial.status != .cleaned, let text, text.error==nil, !text.lines.isEmpty else { return initial }
        // An earlier per-line repaint can fail on a flat but crowded bubble.
        // Re-establish flatness independently; never assume the previous fit is correct.
        let bounds=bubble.maskBounds
        let x0=Int(bounds.minX),y0=Int(bounds.minY),w=Int(bounds.width),h=Int(bounds.height),n=w*h
        guard w>=8,h>=8,n<=500_000,x0>=0,y0>=0,x0+w<=pageWidth,y0+h<=pageHeight,bubble.mask.count==n else { return initial }
        let mask=[UInt8](bubble.mask)
        let maskCount=mask.reduce(0){$0+($1==0 ? 0:1)}
        guard maskCount>=64 else { return initial }
        let lines=text.lines.map(\.box).filter { $0.width>0 && $0.height>0 && $0.width.isFinite && $0.height.isFinite }
        guard !lines.isEmpty else { return initial }
        let heights=lines.map(\.height).sorted()
        // Multiple OCR systems occasionally return a single block in place of a
        // line. Bound letter scale relative to the actual balloon height.
        let letterHeight=max(3,min(CGFloat(h)*0.55,heights[heights.count/2]))
        let block=lines.reduce(CGRect.null){$0.union($1)}.intersection(bounds)
        guard !block.isNull,!block.isEmpty else { return initial }
        func offset(_ i:Int)->Int { ((y0+i/w)*pageWidth+x0+i%w)*4 }
        var colors=[RGB]();colors.reserveCapacity(n)
        for i in 0..<n {
            let p=offset(i)
            colors.append(RGB(r:Int(bytes[p]),g:Int(bytes[p+1]),b:Int(bytes[p+2])))
        }
        let localBlock=block.offsetBy(dx:-CGFloat(x0),dy:-CGFloat(y0))
        var framed=false
        var profile=gradientOnly && !trimFrameRim ? verticalGradient(colors,mask:mask,w:w,h:h,block:localBlock) : nil
        if gradientOnly && profile==nil {
            profile=framedCaptionProfile(colors,mask:mask,w:w,h:h,block:localBlock,trimFrameRim:trimFrameRim)
            framed=profile != nil
        }
        if gradientOnly && profile==nil { return initial }
        var histogram=[Int](repeating:0,count:4096)
        if !gradientOnly {
            for i in 0..<n where mask[i] != 0 && bytes[offset(i)+3]>=250 {
                let c=colors[i]
                histogram[c.bin] += 1
            }
        }
        // Only a handful of the 4096 bins usually have enough support.
        let bins = gradientOnly ? [] : Array(histogram.indices
            .filter { histogram[$0] >= max(5,maskCount/35) }
            .sorted { histogram[$0] > histogram[$1] }.prefix(5))
        // Find the largest connected color plateau overlapping the model's mask.
        // The plateau is measured on original image pixels across the whole crop,
        // so a black outline is a real barrier rather than a guessed mask edge.
        func plateau(_ color:RGB,tolerance:Int) -> ([UInt8],Int,Int) {
            var target=[UInt8](repeating:0,count:n)
            for i in 0..<n where colors[i].distance(profile?[i/w] ?? color)<=tolerance && bytes[offset(i)+3]>=250 { target[i]=1 }
            var queue=[Int](),best=[Int](),bestInside=0
            for seed in 0..<n where target[seed] == 1 {
                queue.removeAll(keepingCapacity:true);queue.append(seed);target[seed]=2
                var k=0,inside=0
                while k<queue.count {
                    let i=queue[k];k+=1
                    if mask[i] != 0 { inside+=1 }
                    let x=i%w,y=i/w
                    if x>0,target[i-1]==1 { target[i-1]=2;queue.append(i-1) }
                    if x<w-1,target[i+1]==1 { target[i+1]=2;queue.append(i+1) }
                    if y>0,target[i-w]==1 { target[i-w]=2;queue.append(i-w) }
                    if y<h-1,target[i+w]==1 { target[i+w]=2;queue.append(i+w) }
                }
                if inside>bestInside { bestInside=inside;best=queue }
            }
            var region=[UInt8](repeating:0,count:n)
            for i in best { region[i]=1 }
            return (region,bestInside,best.count)
        }
        var bestColor=RGB(r:255,g:255,b:255)
        var background=[UInt8](),inside=0,total=0
        if let profile {
            bestColor=profile[h/2]
            (background,inside,total)=plateau(bestColor,tolerance:24)
            // Background must be physically connected through the whole print
            // block, not merely a light area near the bottom.
            guard inside>=max(32,Int(Double(maskCount)*(framed ? 0.24:0.32))),Double(inside)/Double(max(1,total))>=0.72 else { return initial }
            let yLo=max(0,Int(block.minY)-y0),yHi=min(h-1,Int(block.maxY)-y0)
            guard yLo<=yHi else { return initial }
            let supportedRows=(yLo...yHi).filter{ y in
                var count=0
                for x in 0..<w where background[y*w+x] != 0 && mask[y*w+x] != 0 { count+=1 }
                return count>=max(4,w/12)
            }.count
            guard supportedRows>=Int(Double(yHi-yLo+1)*0.83) else { return initial }
        } else {
            var bestRegion=[UInt8](),bestInside=0,bestTotal=0
            for bin in bins {
                let color=RGB(bin:bin)
                let (region,inside,total)=plateau(color,tolerance:30)
                // Ignore a large color field from outside the actual detected bubble.
                guard total>0,Double(inside)/Double(total)>=0.56 else { continue }
                if inside>bestInside { bestInside=inside;bestTotal=total;bestRegion=region;bestColor=color }
            }
            guard bestInside>=max(32,Int(Double(maskCount)*0.29)),bestTotal>0 else { return initial }
            // Refine the sampled plateau color by medians and require a genuinely flat
            // background. A smooth gradient is handled by the existing local-fit path.
            var rs=[Int](),gs=[Int](),bs=[Int]()
            let stride=max(1,n/5000)
            for i in Swift.stride(from:0,to:n,by:stride) where bestRegion[i] != 0 && mask[i] != 0 {
                rs.append(colors[i].r);gs.append(colors[i].g);bs.append(colors[i].b)
            }
            guard rs.count>=20 else { return initial }
            rs.sort();gs.sort();bs.sort()
            bestColor=RGB(r:rs[rs.count/2],g:gs[gs.count/2],b:bs[bs.count/2])
            var tight=0
            for i in 0..<n where bestRegion[i] != 0 && mask[i] != 0 {
                if colors[i].distance(bestColor)<=15 { tight+=1 }
            }
            guard Double(tight)/Double(bestInside)>=0.72 else { return initial }
            (background,inside,total)=plateau(bestColor,tolerance:30)
            guard inside>=max(32,Int(Double(maskCount)*0.29)),Double(inside)/Double(max(1,total))>=0.56 else { return initial }
        }
        func expected(_ i:Int)->RGB { profile?[i/w] ?? bestColor }

        // Flood the complement from the rectangle's outside. The enclosed holes
        // cannot include an outline or art connected to the outside, including
        // diagonal connections. White counters ("O", "A") belong to the hole too.
        var seen=background
        var queue=[Int]()
        func push(_ i:Int) {
            if seen[i]==0 { seen[i]=1;queue.append(i) }
        }
        for x in 0..<w { push(x);push((h-1)*w+x) }
        for y in 0..<h { push(y*w);push(y*w+w-1) }
        func expand() {
            var k=0
            while k<queue.count {
                let i=queue[k];k+=1
                let x=i%w,y=i/w
                for yy in max(0,y-1)...min(h-1,y+1) {
                    for xx in max(0,x-1)...min(w-1,x+1) { push(yy*w+xx) }
                }
            }
        }
        expand()
        struct Hole {
            let pixels:[Int]
            let rect:CGRect
            let contrast:Int
            let inMask:Int
            let inLine:Bool
            let nearBlock:Bool
        }
        var holes=[Hole]()
        let expandedBlock=block.insetBy(dx:-max(3,letterHeight*0.70),dy:-max(3,letterHeight*1.5)).intersection(bounds)
        for seed in 0..<n where seen[seed]==0 {
            queue.removeAll(keepingCapacity:true);push(seed);expand()
            var minX=w,minY=h,maxX=0,maxY=0,contrast=0,inMask=0
            for i in queue {
                let x=i%w,y=i/w
                minX=min(minX,x);maxX=max(maxX,x);minY=min(minY,y);maxY=max(maxY,y)
                contrast=max(contrast,colors[i].distance(expected(i)))
                if mask[i] != 0 { inMask+=1 }
            }
            let rect=CGRect(x:x0+minX,y:y0+minY,width:maxX-minX+1,height:maxY-minY+1)
            // Exclude anything the segmentation did not cover; even a physically
            // enclosed region might belong to a neighboring balloon.
            guard queue.count>=2,inMask==queue.count,contrast>=35 else { continue }
            let center=CGPoint(x:rect.midX,y:rect.midY)
            let inLine=lines.contains { line in
                line.insetBy(dx:-max(3,line.height*0.65),dy:-max(2,line.height*0.35)).contains(center)
                || (!line.intersection(rect).isNull && line.intersection(rect).width*line.intersection(rect).height >= rect.width*rect.height*0.35)
            }
            holes.append(Hole(pixels:queue,rect:rect,contrast:contrast,inMask:inMask,inLine:inLine,nearBlock:expandedBlock.contains(center)))
        }
        guard holes.count>0,holes.count<=1200 else { return initial }
        func sameRow(_ a:CGRect,_ b:CGRect)->Bool {
            abs(a.midY-b.midY)<=max(3,letterHeight*0.50)
                && max(0,max(a.minX-b.maxX,b.minX-a.maxX))<=max(4,letterHeight*1.55)
        }
        func omittedRow(_ hole:Hole)->Bool {
            // An OCR engine can omit one complete, short top/bottom row.
            // Require several recognized rows, central alignment and a nearby
            // word-sized enclosed component, not an arbitrary interior drawing.
            let r=hole.rect
            let gap=max(0,max(block.minY-r.maxY,r.minY-block.maxY))
            let beyondRows=r.midY < block.minY || r.midY > block.maxY
            return lines.count>=2 && beyondRows && gap<=letterHeight*1.4
                && abs(r.midX-block.midX)<=max(letterHeight,block.width*0.28)
                && r.height>=letterHeight*0.38 && r.height<=letterHeight*1.4
                && r.width>=letterHeight*1.25 && r.width<=block.width
                && Double(hole.pixels.count)<=Double(maskCount)*0.15
        }
        func plausible(_ hole:Hole)->Bool {
            // May be several joined letters or a densely printed word. A whole
            // large filled illustration must not qualify just by being enclosed.
            let r=hole.rect
            let glyphLike = r.height<=max(4,letterHeight*1.65)
                && r.width<=max(5,letterHeight*5.0)
                && r.width<=block.width+letterHeight*1.4
                && CGFloat(hole.pixels.count)<=max(12,letterHeight*letterHeight*3.2)
            // Blurry scans often fuse a whole word or multiple rows into one
            // connected component. It is safe to repaint a larger enclosed
            // cluster when most of its footprint is supported by the OCR block.
            let overlap=r.intersection(expandedBlock)
            let coverage=overlap.isNull ? 0 : overlap.width*overlap.height/max(1,r.width*r.height)
            let mergedText=hole.inLine && coverage>=0.85
                && r.width<=block.width+letterHeight*2.2
                && r.height<=block.height+letterHeight*2.5
                && Double(hole.pixels.count)<=Double(maskCount)*0.50
            return glyphLike || mergedText || omittedRow(hole)
        }
        let candidates=holes.filter(plausible)
        var erase=[UInt8](repeating:0,count:n)
        var recovered=0
        for (j,hole) in candidates.enumerated() {
            let r=hole.rect
            let aligned=candidates.enumerated().contains { k,other in
                k != j && sameRow(r,other.rect)
                    && min(r.height,other.rect.height)>=max(2,max(r.height,other.rect.height)*0.35)
            }
            // A lone missed punctuation/letter within a known OCR row is enough;
            // a completely missed row must have multiple letter-like neighbors in
            // the expanded printed block. Avoid detached unrelated interior marks.
            let punctuation = r.height<=letterHeight*0.45 && r.width<=letterHeight*0.6
                && candidates.contains { other in
                    other.inLine && other.rect.insetBy(dx:-letterHeight*0.6,dy:-letterHeight*0.6).contains(CGPoint(x:r.midX,y:r.midY))
                }
            guard hole.inLine || omittedRow(hole) || (hole.nearBlock && (aligned || punctuation)) else { continue }
            recovered+=1
            let halo=max(1,min(2,Int((letterHeight*0.10).rounded())))
            for i in hole.pixels {
                erase[i]=1
                let x=i%w,y=i/w
                for yy in max(0,y-halo)...min(h-1,y+halo) {
                    for xx in max(0,x-halo)...min(w-1,x+halo) {
                        let k=yy*w+xx
                        // Paint only this enclosed ink and adjacent confirmed
                        // background, never another dark component or mask edge.
                        if mask[k] != 0 && background[k] != 0 && colors[k].distance(expected(k))<=30 { erase[k]=1 }
                    }
                }
            }
        }
        guard recovered>0 else { return initial }
        var changed=0
        for i in 0..<n where erase[i] != 0 {
            let p=offset(i),a=Int(bytes[p+3])
            guard a>=250 else { continue }
            let paint=expected(i)
            let r=UInt8(min(a,paint.r)),g=UInt8(min(a,paint.g)),b=UInt8(min(a,paint.b))
            if bytes[p] != r || bytes[p+1] != g || bytes[p+2] != b {
                bytes[p]=r;bytes[p+1]=g;bytes[p+2]=b;changed+=1
            }
        }
        guard changed>0 else { return initial }
        return BubbleRemoval(bubbleID:bubble.id,status:.review,changedPixels:initial.changedPixels+changed,
                             backgroundRGB:bestColor.values,residualInkPixels:initial.residualInkPixels,
                             recoveredComponents:initial.recoveredComponents,usedLocalPaint:initial.usedLocalPaint || gradientOnly,
                             interiorRecoveredComponents:initial.interiorRecoveredComponents+recovered,
                             note:framed ? "Framed caption background reconstructed from surrounding colors; inspect." : (gradientOnly ? "Gradient background reconstructed from surrounding colors; inspect." : "Additional enclosed ink repainted inside the bubble; inspect."))
    }

    private static func clean(_ bubble:BubbleDetection,text:BubbleOCR?,
                              bytes:UnsafeMutablePointer<UInt8>,pageWidth:Int,pageHeight:Int,allowLineRetry:Bool = true) -> BubbleRemoval {
        func skipped(_ note:String) -> BubbleRemoval {
            BubbleRemoval(bubbleID:bubble.id,status:.skipped,changedPixels:0,backgroundRGB:nil,residualInkPixels:0,recoveredComponents:0,usedLocalPaint:false,interiorRecoveredComponents:0,note:note)
        }
        guard let text, text.error == nil, !text.lines.isEmpty else { return skipped("No OCR text region.") }
        let x0 = Int(bubble.maskBounds.minX), y0 = Int(bubble.maskBounds.minY)
        let w = Int(bubble.maskBounds.width), h = Int(bubble.maskBounds.height)
        guard w > 0, h > 0, x0 >= 0, y0 >= 0, x0+w <= pageWidth, y0+h <= pageHeight,
              w*h <= 1_500_000, bubble.mask.count == w*h else { return skipped("Invalid or unusually large bubble mask.") }
        let n = w*h
        let mask = [UInt8](bubble.mask)
        let zoneBounds = CGRect(x:x0,y:y0,width:w,height:h)
        var zone = [UInt8](repeating:0,count:n)
        var core = [UInt8](repeating:0,count:n)
        var vicinity = [UInt8](repeating:0,count:n)
        var heights: [CGFloat] = []
        var lines: [CGRect] = []
        for line in text.lines {
            guard line.box.width > 0, line.box.height > 0, line.box.width.isFinite, line.box.height.isFinite else { continue }
            heights.append(line.box.height)
            lines.append(line.box)
            let inner = line.box.integral.intersection(zoneBounds)
            if !inner.isNull, !inner.isEmpty {
                for y in Int(inner.minY)-y0..<Int(inner.maxY)-y0 {
                    for x in Int(inner.minX)-x0..<Int(inner.maxX)-x0 { core[y*w+x] = 1 }
                }
            }
            let radius=max(5,min(60,line.box.height*0.85))
            let surround=line.box.insetBy(dx:-radius,dy:-radius).integral.intersection(zoneBounds)
            if !surround.isNull,!surround.isEmpty {
                for y in Int(surround.minY)-y0..<Int(surround.maxY)-y0 {
                    for x in Int(surround.minX)-x0..<Int(surround.maxX)-x0 { vicinity[y*w+x]=1 }
                }
            }
            let margin = max(2,min(10,line.box.height*0.23))
            let box = line.box.insetBy(dx:-margin,dy:-margin).integral.intersection(zoneBounds)
            guard !box.isNull, !box.isEmpty else { continue }
            for y in Int(box.minY)-y0..<Int(box.maxY)-y0 {
                for x in Int(box.minX)-x0..<Int(box.maxX)-x0 { zone[y*w+x] = 1 }
            }
        }
        guard !heights.isEmpty, zone.contains(1) else { return skipped("OCR boxes outside the bubble.") }
        heights.sort()
        // Keep a narrow guard band at the segmentation boundary. OCR can be near an edge.
        // A verified frame already excludes its entire printed rule and
        // every boundary-connected stroke, including neighboring corners.
        let guardRadius = bubble.isFramedCaption ? 0 : 1
        var distance = [UInt16](repeating:0,count:n)
        for y in 0..<h { for x in 0..<w {
            let i = y*w+x
            if mask[i] == 0 { continue }
            let border = x == 0 || y == 0 || x == w-1 || y == h-1
            distance[i] = border ? 1 : 4096
            if x > 0 { distance[i] = min(distance[i],distance[i-1]+1) }
            if y > 0 { distance[i] = min(distance[i],distance[i-w]+1) }
        } }
        for y in (0..<h).reversed() { for x in (0..<w).reversed() {
            let i = y*w+x
            if x < w-1 { distance[i] = min(distance[i],distance[i+1]+1) }
            if y < h-1 { distance[i] = min(distance[i],distance[i+w]+1) }
        } }
        let safe = distance.map { $0 > UInt16(guardRadius) ? UInt8(1) : 0 }
        // Neighboring balloon masks can overlap, particularly joined balloons. An
        // overlap alone is not evidence of artwork. The OCR region and connected
        // ink boundary test still limit edits to the current balloon's own mask.

        func offset(_ i:Int) -> Int { ((y0+i/w)*pageWidth+x0+i%w)*4 }
        func rgb(_ i:Int) -> RGB {
            let p = offset(i)
            return RGB(r:Int(bytes[p]),g:Int(bytes[p+1]),b:Int(bytes[p+2]))
        }
        // The text itself occupies only part of its OCR rectangle. Its surrounding
        // negative space is often the most trustworthy background evidence: detector
        // masks can include slivers of artwork near the contour. Sample text-zone
        // pixels first and use peripheral pixels as supplementary evidence.
        let stride = max(1,n/20_000)
        var samples: [RGB] = [], peripheral: [RGB] = []
        for i in Swift.stride(from:0,to:n,by:stride) where safe[i] != 0 && bytes[offset(i)+3] >= 250 {
            if zone[i] != 0 { samples.append(rgb(i)) }
            else { peripheral.append(rgb(i)) }
        }
        guard samples.count >= 24 else { return skipped("Too little background around OCR.") }
        var histogram = [Int](repeating:0,count:4096)
        for c in samples { histogram[c.bin] += 1 }
        guard let mode = histogram.indices.max(by:{histogram[$0] < histogram[$1]}) else { return skipped("No background color.") }
        let center = RGB(bin:mode)
        let cluster = samples.filter { $0.distance(center) <= 24 }
        guard cluster.count >= 24 else { return skipped("No stable background color.") }
        func median(_ v:[Int]) -> Int { let s = v.sorted(); return s[s.count/2] }
        let background = RGB(r:median(cluster.map(\.r)),g:median(cluster.map(\.g)),b:median(cluster.map(\.b)))
        let close = samples.filter { $0.distance(background) <= 18 }.count
        let support = Double(close)/Double(samples.count)
        let peripheralClose = peripheral.filter { $0.distance(background) <= 18 }.count
        // A flat text neighborhood has a dominant negative-space color. The peripheral
        // check helps reject artwork/texture even when a single text block is crowded.
        let peripheralSupport = peripheral.isEmpty ? 0 : Double(peripheralClose)/Double(peripheral.count)
        let flatReliable = support >= 0.55 || (support >= 0.40 && peripheralSupport >= 0.80)
        // A strong disagreement can mean the text ink, not the background, won
        // the in-box histogram. Try the new fit, but don't replace a previously
        // usable flat-color path unless that fit actually succeeds.
        let peripheralDisagrees=peripheral.count>=32 && peripheralSupport<0.22
        var surface = Surface.constant(background)
        var usedLocalPaint=false
        var representative=background
        if !flatReliable || peripheralDisagrees {
            let sx=Double(max(1,w-1)),sy=Double(max(1,h-1))
            // Use the local ring, not the entire detector box: a segmentation mask
            // may include artwork well outside the physical balloon.
            let fitStride=max(1,n/3_000)
            var ring:[ColorSample]=[],inside:[ColorSample]=[]
            for i in Swift.stride(from:0,to:n,by:fitStride)
                where distance[i]>=3 && bytes[offset(i)+3]>=250 && vicinity[i] != 0 {
                let point=ColorSample(x:Double(i%w)/sx,y:Double(i/w)/sy,color:rgb(i).vector)
                if zone[i] != 0 { inside.append(point) } else { ring.append(point) }
            }
            let union=lines.reduce(CGRect.null){$0.union($1)}.intersection(zoneBounds)
            let normalized=CGRect(x:(union.minX-CGFloat(x0))/CGFloat(sx),
                                  y:(union.minY-CGFloat(y0))/CGFloat(sy),
                                  width:union.width/CGFloat(sx),height:union.height/CGFloat(sy))
            if let paint=fitSurface(ring,inside:inside,bounds:normalized) {
                surface=paint
                usedLocalPaint=true
                representative=paint.color(Double(normalized.midX),Double(normalized.midY))
            } else if !flatReliable {
                // Two colored regions / multiple rows can fail a single background fit.
                // Retry each OCR line independently, without recursion or a global
                // paint color. Every line is still subject to the same safety checks.
                if allowLineRetry,text.lines.count>1,text.lines.count<=16,n*text.lines.count<=3_000_000 {
                    let pieces=text.lines.map { line in
                        clean(bubble,text:BubbleOCR(bubbleID:bubble.id,lines:[line],cropBox:text.cropBox,seconds:text.seconds,error:nil),
                              bytes:bytes,pageWidth:pageWidth,pageHeight:pageHeight,allowLineRetry:false)
                    }
                    let changed=pieces.reduce(0){$0+$1.changedPixels}
                    if changed>0 {
                        let skippedCount=pieces.filter{$0.status == .skipped}.count
                        return BubbleRemoval(bubbleID:bubble.id,status:.review,changedPixels:changed,backgroundRGB:nil,
                                             residualInkPixels:pieces.reduce(0){$0+$1.residualInkPixels},
                                             recoveredComponents:pieces.reduce(0){$0+$1.recoveredComponents},
                                             usedLocalPaint:true,interiorRecoveredComponents:0,note:skippedCount>0
                                             ? "Locally repainted some text lines; \(skippedCount) uncertain line(s) remain."
                                             : "Locally repainted separate text lines; inspect the reconstructed background.")
                    }
                }
                return BubbleRemoval(bubbleID:bubble.id,status:.skipped,changedPixels:0,backgroundRGB:background.values,
                                     residualInkPixels:0,recoveredComponents:0,usedLocalPaint:false,interiorRecoveredComponents:0,
                                     note:"Background is too complex to repaint safely; left unchanged.")
            }
        }
        let scaleX=Double(max(1,w-1)),scaleY=Double(max(1,h-1))
        func expectedColor(_ i:Int) -> RGB {
            usedLocalPaint ? surface.color(Double(i%w)/scaleX,Double(i/w)/scaleY) : background
        }
        func contrast(_ i:Int) -> Int { rgb(i).distance(expectedColor(i)) }
        // Require opaque pixels and a color difference from the sampled background.
        // Ink is contrast-based, so dark text on light bubbles and vice versa work.
        var ink = [UInt8](repeating:0,count:n)
        for i in 0..<n where mask[i] != 0 && bytes[offset(i)+3] >= 250 {
            if contrast(i) >= (usedLocalPaint ? 26 : 22) { ink[i] = 1 }
        }

        // Connected components: an OCR-overlapping ink component is eligible only if
        // its pixels are safely inside one balloon and mostly supported by OCR geometry.
        var visited = [UInt8](repeating:0,count:n)
        var selected = [UInt8](repeating:0,count:n)
        var protected = [UInt8](repeating:0,count:n)
        var component = [Int]()
        var anchors: [InkShape] = []
        var remaining: [RemainingInk] = []
        var protectedHits = 0
        var suspectedOutside = 0
        for seed in 0..<n where ink[seed] != 0 && visited[seed] == 0 {
            component.removeAll(keepingCapacity:true)
            component.append(seed); visited[seed] = 1
            var cursor = 0, inZone = 0, inCore = 0, unsafe = false, minDistance = UInt16.max
            var left = w, top = h, right = 0, bottom = 0
            var strongest = rgb(seed)
            var strongestContrast = contrast(seed)
            while cursor < component.count {
                let i = component[cursor]; cursor += 1
                if zone[i] != 0 { inZone += 1 }
                if core[i] != 0 { inCore += 1 }
                minDistance = min(minDistance, distance[i])
                if safe[i] == 0 { unsafe = true }
                let x = i%w, y = i/w
                left = min(left,x); right = max(right,x)
                top = min(top,y); bottom = max(bottom,y)
                let color = rgb(i), difference = contrast(i)
                if difference > strongestContrast { strongest = color; strongestContrast = difference }
                for yy in max(0,y-1)...min(h-1,y+1) {
                    for xx in max(0,x-1)...min(w-1,x+1) {
                        let j = yy*w+xx
                        if ink[j] != 0 && visited[j] == 0 { visited[j] = 1; component.append(j) }
                    }
                }
            }
            let shape = InkShape(box:CGRect(x:x0+left,y:y0+top,width:right-left+1,height:bottom-top+1),
                                 count:component.count,color:strongest)
            let plausibleShape = !usedLocalPaint || lines.contains { line in
                line.insetBy(dx:-max(2,line.height*0.25),dy:-max(2,line.height*0.25)).intersects(shape.box)
                    && shape.box.height <= max(4,line.height*1.6)
                    && shape.box.width <= line.width+max(4,line.height*0.7)
            }
            if inZone > 0, !unsafe, plausibleShape, Double(inZone)/Double(component.count) >= 0.70 {
                for i in component { selected[i] = 1 }
                if component.count >= 3 { anchors.append(shape) }
            } else {
                // Store rejected components independently of the growing erase mask.
                // A second pass must be supported by first-pass glyphs, not propagate
                // from a newly recovered shape to distant artwork.
                remaining.append(RemainingInk(shape:shape,pixels:component,inZone:inZone,inCore:inCore,minDistance:minDistance))
            }
        }

        func gap(_ a:CGRect,_ b:CGRect) -> CGFloat {
            max(0,max(a.minX-b.maxX,b.minX-a.maxX))
        }
        func matchesText(_ candidate: InkShape) -> Bool {
            guard candidate.count >= 2, candidate.color.distance(representative) >= 48 else { return false }
            return lines.contains { line in
                let lh = max(2,line.height), box = candidate.box
                let center = CGPoint(x:box.midX,y:box.midY)
                // The OCR line box can cut off italic letters and punctuation. Extend
                // horizontally by less than a character height, not across the balloon.
                guard line.insetBy(dx:-max(3,lh*0.8),dy:-max(2,lh*0.25)).contains(center),
                      box.width <= lh*1.45, box.height <= lh*1.45,
                      CGFloat(candidate.count) <= lh*lh*1.1 else { return false }
                return anchors.contains { anchor in
                    let a = anchor.box
                    // Genuine neighbors on the same printed row provide local
                    // evidence for letter scale, contrast/color and spacing.
                    return line.insetBy(dx:-max(2,lh*0.25),dy:-max(2,lh*0.25)).intersects(a)
                        && a.height >= lh*0.18 && a.height <= lh*1.45
                        && a.width <= lh*1.9
                        && abs(a.midY-box.midY) <= max(2,lh*0.6)
                        && gap(a,box) <= max(3,lh*0.85)
                        && anchor.color.distance(candidate.color) <= 48
                }
            }
        }
        func edgeIsBackground(_ pixels:[Int]) -> Bool {
            // The model mask may be a few pixels too tight even when the physical
            // outline is farther away. Inspect the original image across the mask
            // edge; any continuation of ink (including clipped glyphs or the outline)
            // rejects the component. Never edit a pixel outside the detection mask.
            for i in pixels where safe[i] == 0 {
                let x = i%w, y = i/w
                for yy in (y-1)...(y+1) {
                    for xx in (x-1)...(x+1) {
                        if xx >= 0, yy >= 0, xx < w, yy < h, mask[yy*w+xx] != 0 { continue }
                        let px = x0+xx, py = y0+yy
                        guard px >= 0, py >= 0, px < pageWidth, py < pageHeight else { return false }
                        let p = (py*pageWidth+px)*4
                        let color = RGB(r:Int(bytes[p]),g:Int(bytes[p+1]),b:Int(bytes[p+2]))
                        let expected = usedLocalPaint ? surface.color(Double(xx)/scaleX,Double(yy)/scaleY) : background
                        guard bytes[p+3] >= 250, color.distance(expected) <= 18 else { return false }
                    }
                }
            }
            return true
        }

        // Second pass: recover isolated letter-like components rejected by the
        // tighter OCR-overlap test or the inaccurate segmentation guard. Physical
        // edge connectivity, flat-color support, and first-pass glyph evidence must
        // all agree. Never promote a recovered component into a new anchor.
        var recovered = [UInt8](repeating:0,count:n)
        var recoveredCount = 0
        // Skip the optional pass on extremely fragmented/noisy masks rather than
        // spending unbounded time matching thousands of components.
        let canRecover = (usedLocalPaint || support >= 0.60 || peripheralSupport >= 0.82)
            && anchors.count <= 256 && remaining.count <= 1024
        for candidate in remaining {
            let resemblesText = canRecover && matchesText(candidate.shape)
            if resemblesText,
               candidate.minDistance > UInt16(guardRadius) || edgeIsBackground(candidate.pixels) {
                for i in candidate.pixels { selected[i] = 1; recovered[i] = 1 }
                recoveredCount += 1
            } else {
                for i in candidate.pixels { protected[i] = 1 }
                // Only count a contour toward the warning if it crosses actual OCR.
                protectedHits += candidate.inCore
                // A plausible glyph blocked by a physical ink continuation still
                // needs review even when the OCR rectangle misses its core.
                if resemblesText && candidate.inCore == 0 { protectedHits += candidate.shape.count }
                if !resemblesText, candidate.minDistance >= UInt16(guardRadius+4),
                   candidate.inZone == 0, candidate.shape.count >= 4 {
                    suspectedOutside += candidate.shape.count
                }
            }
        }
        // Remove a small halo around accepted ink to clear antialias/JPEG fringes, while
        // keeping the edit inside the safe OCR zones and away from protected ink.
        let halo = max(1,min(2,Int((heights[heights.count/2]*0.10).rounded())))
        var erase = [UInt8](repeating:0,count:n)
        for i in 0..<n where selected[i] != 0 {
            let x = i%w, y = i/w
            for yy in max(0,y-halo)...min(h-1,y+halo) {
                for xx in max(0,x-halo)...min(w-1,x+halo) {
                    let j = yy*w+xx
                    guard protected[j] == 0, bytes[offset(j)+3] >= 250 else { continue }
                    if recovered[i] != 0 {
                        // Recover faint fringes only inside the original mask, and
                        // never erase contrasting pixels from other components.
                        if mask[j] != 0 && (selected[j] != 0 || contrast(j) < (usedLocalPaint ? 26 : 22)) {
                            erase[j] = 1
                        }
                    } else if safe[j] != 0 && (zone[j] != 0 || selected[j] != 0) {
                        erase[j] = 1
                    }
                }
            }
        }
        var changed = 0
        for i in 0..<n where erase[i] != 0 {
            let p = offset(i), alpha = Int(bytes[p+3])
            // Retain the original alpha; opaque comic pages use the exact sampled RGB.
            let fill=expectedColor(i)
            let r = UInt8(min(alpha,fill.r)), g = UInt8(min(alpha,fill.g)), b = UInt8(min(alpha,fill.b))
            if bytes[p] != r || bytes[p+1] != g || bytes[p+2] != b {
                bytes[p] = r; bytes[p+1] = g; bytes[p+2] = b; changed += 1
            }
        }
        let residual = protectedHits+suspectedOutside
        let needsReview = residual > 6 || changed == 0 || usedLocalPaint
        let note: String? = changed == 0 ? "No safely removable ink found." :
            usedLocalPaint ? (residual > 6 ? "Background locally repainted; some ink may remain. Inspect." : "Background locally repainted from surrounding colors; inspect.") :
            needsReview ? "Some ink is near a protected edge or outside OCR; inspect the result." : nil
        return BubbleRemoval(bubbleID:bubble.id,status:needsReview ? .review : .cleaned,
                             changedPixels:changed,backgroundRGB:representative.values,residualInkPixels:residual,
                             recoveredComponents:recoveredCount,usedLocalPaint:usedLocalPaint,interiorRecoveredComponents:0,note:note)
    }
}

extension BubbleTextRemovalEngine {
    /// Vision can read a word even if the segmentation clips a few pixels off
    /// its first or last letter. Correct the mask before cleanup so diagnostics,
    /// compositing and the cleaner agree about which pixels belong to the text.
    func fitMaskToInk(_ page: BubblePageResult, ocr: OCRPage) throws -> BubblePageResult {
        guard ocr.mode != .off else { return page }
        let start = ProcessInfo.processInfo.systemUptime
        var detections = page.detections
        for index in detections.indices {
            let d = detections[index]
            guard d.kind == .speech, d.paperLettering == nil, let read = ocr.bubbles.first(where: { $0.id == d.id }),
                read.error == nil, !read.lines.isEmpty
            else { continue }
            let b = d.maskBounds
            let w = Int(b.width)
            let h = Int(b.height)
            guard w >= 10, h >= 10, w * h <= 500_000, d.mask.count == w * h else { continue }
            let lines = read.lines.map { $0.box.offsetBy(dx: -b.minX, dy: -b.minY) }
                .filter { $0.height >= 5 && $0.height <= CGFloat(h) * 0.65 && $0.width > 0 }
            var mask = [UInt8](d.mask)
            var seeds = [Int]()
            for line in lines {
                let rect = line.insetBy(dx: -2, dy: -2).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
                guard !rect.isEmpty else { continue }
                for y in Int(rect.minY)..<Int(rect.maxY) {
                    for x in Int(rect.minX)..<Int(rect.maxX) where mask[y * w + x] == 0 { seeds.append(y * w + x) }
                }
            }
            guard !seeds.isEmpty, let crop = page.image.cropping(to: b),
                let c = CGContext(
                    data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                let bytes = c.data?.assumingMemoryBound(to: UInt8.self)
            else { continue }
            c.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
            // Require an opaque near-white ring on every side, including
            // diagonals. Ink touching a border or a crop edge stays protected.
            func paper(_ i: Int) -> Bool {
                let p = i * 4
                return bytes[p + 3] >= 250 && min(bytes[p], bytes[p + 1], bytes[p + 2]) >= 231
            }
            var seen = [Bool](repeating: false, count: w * h)
            var claimed = [Bool](repeating: false, count: w * h)
            for other in detections where other.id != d.id && b.intersects(other.maskBounds) {
                let a = other.maskBounds
                let r = b.intersection(a)
                guard !r.isEmpty else { continue }
                for y in Int(r.minY)..<Int(r.maxY) {
                    for x in Int(r.minX)..<Int(r.maxX) {
                        let k = (y - Int(a.minY)) * Int(a.width) + x - Int(a.minX)
                        if other.mask[k] != 0 { claimed[(y - Int(b.minY)) * w + x - Int(b.minX)] = true }
                    }
                }
            }
            var changed = false
            for seed in seeds where !seen[seed] && !paper(seed) {
                var queue = [seed]
                var head = 0
                var missing = 0
                var touchesEdge = false
                var dark = false
                seen[seed] = true
                var l = w
                var t = h
                var r = 0
                var bottom = 0
                while head < queue.count {
                    let i = queue[head]
                    let x = i % w
                    let y = i / w
                    head += 1
                    if mask[i] == 0 { missing += 1 }
                    if claimed[i] || x < 2 || y < 2 || x >= w - 2 || y >= h - 2 { touchesEdge = true }
                    if max(bytes[i * 4], bytes[i * 4 + 1], bytes[i * 4 + 2]) < 140 { dark = true }
                    l = min(l, x)
                    r = max(r, x + 1)
                    t = min(t, y)
                    bottom = max(bottom, y + 1)
                    for yy in max(0, y - 1)...min(h - 1, y + 1) {
                        for xx in max(0, x - 1)...min(w - 1, x + 1) {
                            let k = yy * w + xx
                            if !seen[k] && !paper(k) {
                                seen[k] = true
                                queue.append(k)
                            }
                        }
                    }
                }
                guard !touchesEdge, dark, missing * 4 <= queue.count else { continue }
                let rect = CGRect(x: l, y: t, width: r - l, height: bottom - t)
                guard
                    let line = lines.first(where: { line in
                        let overlap = line.intersection(rect)
                        return !overlap.isEmpty && overlap.width * overlap.height >= rect.width * rect.height * 0.75
                            && rect.height <= line.height * 1.35 && rect.width <= line.height * 5
                    })
                else { continue }
                // Only admit a shallow overhang, never jump across a gap to
                // a disconnected mark. Measure against the incoming mask.
                let limit = max(2, min(5, Int(line.height * 0.22)))
                guard
                    queue.allSatisfy({ i in
                        if d.mask[i] != 0 { return true }
                        let x = i % w
                        let y = i / w
                        for step in 1...limit {
                            if (x >= step && d.mask[i - step] != 0) || (x + step < w && d.mask[i + step] != 0)
                                || (y >= step && d.mask[i - step * w] != 0)
                                || (y + step < h && d.mask[i + step * w] != 0)
                            {
                                return true
                            }
                        }
                        return false
                    })
                else { continue }
                for i in queue {
                    mask[i] = 255
                    for y in (i / w - 1)...(i / w + 1) {
                        for x in (i % w - 1)...(i % w + 1) where !claimed[y * w + x] && paper(y * w + x) {
                            mask[y * w + x] = 255
                        }
                    }
                }
                changed = true
            }
            if changed {
                let overlay = try BubbleDetectorEngine.makeOverlay(mask, width: w, height: h, kind: d.kind)
                detections[index] = BubbleDetection(
                    id: d.id, kind: d.kind, confidence: d.confidence, box: d.box,
                    maskBounds: b, mask: Data(mask), overlay: overlay)
            }
        }
        let t = page.timing
        return BubblePageResult(
            image: page.image, detections: detections,
            timing: DetectionTiming(
                preprocessing: t.preprocessing, inference: t.inference,
                postprocessing: t.postprocessing + (ProcessInfo.processInfo.systemUptime - start)))
    }
}
