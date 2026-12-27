import CoreGraphics
import CoreText
import CoreFoundation
import Foundation

public struct BubbleTypesetRecord: Identifiable, Codable, Sendable {
    public var id: Int { bubbleID }
    public let bubbleID: Int
    public let printed: Bool
    public let font: String?
    public let fontSize: Double?
    public let fontVariants: [String]?
    public let colors: [[Int]]
    public let lineSizes: [Double]
    public let lines: [String]
    public let lineBoxes: [CGRect]
    public let hyphens: Int
    public let note: String?
}

public struct BubbleTypesetPage: Sendable {
    public let image: CGImage
    public let bubbles: [BubbleTypesetRecord]
    public let seconds: Double
    public var printedCount: Int { bubbles.filter(\.printed).count }
    public var skippedCount: Int { bubbles.count-printedCount }
    public var hyphenCount: Int { bubbles.reduce(0){$0+$1.hyphens} }
}

/// Core Text shapes the translated string and the source raster supplies what the
/// lettering looked like. No external model, font download or network is needed.
/// A translation is composited only after its glyph raster fits the verified
/// physical balloon interior. Failed balloons retain the original source.
public final class BubbleTypesetEngine {
    /// App-private registration; no system font installation or network.
    public init(fontDirectory: URL? = nil) {
        if let directory = fontDirectory ?? Bundle.main.resourceURL?.appendingPathComponent("ComicFonts",isDirectory:true) {
            for file in ["GoboCaps-Regular.otf","GoboCaps-Italic.otf"] {
                let url=directory.appendingPathComponent(file)
                if FileManager.default.fileExists(atPath:url.path) {
                    CTFontManagerRegisterFontsForURL(url as CFURL,.process,nil)
                }
            }
        }
        #if os(iOS)
        let faces=["GoboCaps-Regular","GoboCaps-Italic"].filter { name in
            let font=CTFontCreateWithName(name as CFString,20,nil)
            return (CTFontCopyPostScriptName(font) as String)==name
        }
        print("BubbleLab comic fonts: \(faces.count)/2 registered (\(faces.joined(separator:", ")))")
        #endif
    }
    private typealias RGB = BubblePixel
    private struct Face: Equatable {
        let name:String
        let bold:Bool
        var label:String { name+(bold ? " + emphasis":"") }
    }
    private struct Style {
        let color:RGB
        let scale:CGFloat
        let face:Face
    }
    private struct SourceStyle {
        let face:Face
        var font:String { face.name }
        let referenceSize:CGFloat
        let widthScale:CGFloat
        let dominant:RGB
        let words:[(String,Style)]
        let uppercase:Bool
        let leading:Bool
        let sourceBlock:CGRect
        let sourceLineCount:Int
        let separateSentences:Bool
        let sourceLineScales:[CGFloat]
        let approximate:Bool
        let framed:Bool
    }
    private struct Interior {
        let w:Int,h:Int
        let safe:[UInt8]
        let left:[Int],right:[Int] // inclusive left, exclusive right of one uninterrupted row run
        let body:CGRect
        let residual:Int
        let inkPixels:Int
    }
    private struct Breakpoint {
        let end:Int
        let next:Int
        let hyphen:Bool
        let word:Int
    }
    private struct Measured {
        let line:CTLine
        let text:String
        let bounds:CGRect
    }
    private struct Placed {
        let line:Measured
        let x:CGFloat
        let baseline:CGFloat // top-left coordinates
        let box:CGRect
    }
    private struct Plan {
        let placements:[Placed]
        let size:CGFloat
        let hyphens:Int
        let score:Double
    }
    private struct Prepared {
        let bounds:CGRect
        let mask:[UInt8]
        let overlay:[UInt8]
    }

    private static func makeContext(_ w:Int,_ h:Int,_ space:CGColorSpace)->CGContext? {
        CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                  space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    public func render(_ page:BubblePageResult,ocr:OCRPage,cleaned:TextRemovalPage,translation:BubbleTranslationBatch) throws -> BubbleTypesetPage {
        try render(page,ocr:ocr,cleaned:cleaned,texts:translation.outputs.mapValues(\.translatedText),targetLanguage:translation.targetLanguage)
    }

    /// Direct text input for offline regression fixtures. In production this is
    /// fed by the accepted Apple Translation responses, indexed by bubble ID.
    public func render(_ page:BubblePageResult,ocr:OCRPage,cleaned:TextRemovalPage,texts:[Int:String],targetLanguage:String) throws -> BubbleTypesetPage {
        let started=ProcessInfo.processInfo.systemUptime,w=page.image.width,h=page.image.height
        let space=page.image.colorSpace?.model == .rgb ? page.image.colorSpace! : CGColorSpace(name:CGColorSpace.sRGB)!
        guard cleaned.image.width==w,cleaned.image.height==h,
              let output=Self.makeContext(w,h,space),let blank=Self.makeContext(w,h,space),
              let dst=output.data?.assumingMemoryBound(to:UInt8.self),
              let removed=blank.data?.assumingMemoryBound(to:UInt8.self) else { throw TextRemovalError.raster }
        // Keep the context that owns the borrowed pixel buffer alive through compositing.
        defer { withExtendedLifetime(blank) {} }
        // Read the original from the output buffer during planning. No
        // pixels are written until all layouts have passed their checks.
        blank.draw(cleaned.image,in:CGRect(x:0,y:0,width:w,height:h))
        output.draw(page.image,in:CGRect(x:0,y:0,width:w,height:h))
        var records=[BubbleTypesetRecord](),prepared=[Prepared]()
        // Avoid text-text overlaps in adjacent detections. Only the successful
        // bubbles are composited; a skipped one never becomes an empty balloon.
        var occupied=[UInt8](repeating:0,count:w*h)
        let reads=Dictionary(ocr.bubbles.map{($0.id,$0)},uniquingKeysWith:{a,_ in a})
        let removals=Dictionary(cleaned.bubbles.map{($0.id,$0)},uniquingKeysWith:{a,_ in a})
        for bubble in page.detections {
            let record:BubbleTypesetRecord = autoreleasepool {
                func skip(_ note:String)->BubbleTypesetRecord {
                    BubbleTypesetRecord(bubbleID:bubble.id,printed:false,font:nil,fontSize:nil,fontVariants:nil,colors:[],lineSizes:[],lines:[],lineBoxes:[],hyphens:0,note:note)
                }
                guard let text=texts[bubble.id]?.trimmingCharacters(in:.whitespacesAndNewlines),!text.isEmpty else {
                    return skip("No translation; original retained.")
                }
                guard let read=reads[bubble.id],!read.lines.isEmpty,read.error==nil,
                      let cleanup=removals[bubble.id],cleanup.status != .skipped,cleanup.changedPixels>0 else {
                    return skip("Original lettering could not be removed safely; original retained.")
                }
                let bounds=bubble.maskBounds, x0=Int(bounds.minX),y0=Int(bounds.minY),bw=Int(bounds.width),bh=Int(bounds.height)
                guard bw>=9,bh>=9,bw*bh<=1_500_000,x0>=0,y0>=0,x0+bw<=w,y0+bh<=h,bubble.mask.count==bw*bh else {
                    return skip("Invalid or unusually large bubble mask.")
                }
                let mask=[UInt8](bubble.mask)
                var before=[RGB](),after=[RGB](),difference=[Int]()
                before.reserveCapacity(bw*bh);after.reserveCapacity(bw*bh);difference.reserveCapacity(bw*bh)
                for y in 0..<bh { for x in 0..<bw {
                    let p=((y0+y)*w+x0+x)*4
                    let a=RGB(r:Int(dst[p]),g:Int(dst[p+1]),b:Int(dst[p+2]))
                    let b=RGB(r:Int(removed[p]),g:Int(removed[p+1]),b:Int(removed[p+2]))
                    before.append(a);after.append(b);difference.append(a.distance(b))
                }}
                let localLines=read.lines.compactMap { line -> (OCRLine,CGRect)? in
                    let r=line.box.offsetBy(dx:-CGFloat(x0),dy:-CGFloat(y0)).intersection(CGRect(x:0,y:0,width:bw,height:bh))
                    return r.isNull || r.isEmpty ? nil : (line,r)
                }
                guard !localLines.isEmpty,
                      let interior=Self.interior(w:bw,h:bh,mask:mask,after:after,diff:difference,lines:localLines.map(\.1),representative:cleanup.backgroundRGB) else {
                    return skip("No reliable physical text area; original retained.")
                }
                if interior.residual>max(10,Int(Double(interior.inkPixels)*0.055)) {
                    return skip("Original ink remains inside the text area; original retained.")
                }
                let style=Self.sourceStyle(bubble:bubble,lines:localLines,before:before,after:after,diff:difference,w:bw,h:bh,mask:mask,body:interior.body,targetLanguage:targetLanguage,translatedText:text)
                let display=style.uppercase ? text.uppercased(with:Locale(identifier:targetLanguage)) : text
                let normalized=display.split(whereSeparator:\.isWhitespace).joined(separator:" ")
                guard normalized.utf16.count<=2400, !normalized.isEmpty else { return skip("Translation too long to typeset safely.") }
                guard let layout=Self.fit(normalized,style:style,interior:interior,targetLanguage:targetLanguage,space:space) else {
                    return skip("Translation cannot fit at readable size; original retained.")
                }
                guard let layer=Self.makeContext(bw,bh,space),let bytes=layer.data?.assumingMemoryBound(to:UInt8.self) else {
                    return skip("Could not prepare lettering layer.")
                }
                defer { withExtendedLifetime(layer) {} }
                layer.clear(CGRect(x:0,y:0,width:bw,height:bh))
                layer.textMatrix = .identity
                for item in layout.placements {
                    layer.textPosition=CGPoint(x:item.x,y:CGFloat(bh)-item.baseline)
                    CTLineDraw(item.line.line,layer)
                }
                var glyphs=0
                for i in 0..<bw*bh where bytes[i*4+3]>0 {
                    glyphs+=1
                    if interior.safe[i]==0 || mask[i]==0 || occupied[(y0+i/bw)*w+x0+i%bw] != 0 {
                        return skip("Lettering touched the protected boundary or another bubble; original retained.")
                    }
                }
                guard glyphs>0 else { return skip("No visible glyphs; original retained.") }
                for i in 0..<bw*bh where bytes[i*4+3]>0 { occupied[(y0+i/bw)*w+x0+i%bw]=1 }
                let notes = style.approximate ? "Mixed emphasis positioned approximately; inspect." : (interior.residual>0 ? "Tiny residual marks may remain; inspect." : nil)
                var seenColors=[[Int]](),seenFaces=[String](),lineSizes=[Double]()
                for item in layout.placements {
                    var largest:CGFloat=0
                    for case let run as CTRun in CTLineGetGlyphRuns(item.line.line) as NSArray {
                        let attributes=CTRunGetAttributes(run) as NSDictionary
                        if let font=attributes[kCTFontAttributeName] as! CTFont? {
                            largest=max(largest,CTFontGetSize(font))
                            let name=CTFontCopyPostScriptName(font) as String
                            let stroke=(attributes[kCTStrokeWidthAttributeName] as? NSNumber)?.doubleValue ?? 0
                            let label=name+(stroke <= -3.7 ? " + emphasis" : stroke < 0 ? " + bold" : "")
                            if !seenFaces.contains(label) {seenFaces.append(label)}
                        }
                        if let color=attributes[kCTForegroundColorAttributeName] as! CGColor?,let c=color.components,c.count>=3 {
                            let rgb=c.prefix(3).map{Int(($0*255).rounded())}
                            if !seenColors.contains(rgb) { seenColors.append(rgb) }
                        }
                    }
                    lineSizes.append(Double(largest>0 ? largest:layout.size))
                }
                if seenColors.isEmpty { seenColors=[style.dominant.values] }
                let r=BubbleTypesetRecord(bubbleID:bubble.id,printed:true,font:style.font,fontSize:Double(layout.size),fontVariants:seenFaces,
                                          colors:seenColors,lineSizes:lineSizes,
                                          lines:layout.placements.map(\.line.text),lineBoxes:layout.placements.map{$0.box.offsetBy(dx:CGFloat(x0),dy:CGFloat(y0))},
                                          hyphens:layout.hyphens,note:notes)
                prepared.append(Prepared(bounds:bounds,mask:mask,
                                         overlay:Array(UnsafeBufferPointer(start:bytes,count:bw*bh*4))))
                return r
            }
            records.append(record)
        }
        // Only copy changed source pixels for balloons whose full translation
        // fitted; then composite validated premultiplied glyph rasters.
        for item in prepared {
            let b=item.bounds,x0=Int(b.minX),y0=Int(b.minY),bw=Int(b.width),bh=Int(b.height)
            for i in 0..<bw*bh where item.mask[i] != 0 {
                let p=((y0+i/bw)*w+x0+i%bw)*4
                if dst[p] != removed[p] || dst[p+1] != removed[p+1] || dst[p+2] != removed[p+2] {
                    for c in 0..<4 { dst[p+c]=removed[p+c] }
                }
            }
        }
        for item in prepared {
            let b=item.bounds,x0=Int(b.minX),y0=Int(b.minY),bw=Int(b.width),bh=Int(b.height)
            for i in 0..<bw*bh {
                let a=Int(item.overlay[i*4+3]);if a==0 { continue }
                let p=((y0+i/bw)*w+x0+i%bw)*4
                for c in 0..<3 { dst[p+c]=UInt8(min(255,Int(item.overlay[i*4+c])+(Int(dst[p+c])*(255-a)+127)/255)) }
                dst[p+3]=UInt8(min(255,a+(Int(dst[p+3])*(255-a)+127)/255))
            }
        }
        guard let image=output.makeImage() else { throw TextRemovalError.raster }
        return BubbleTypesetPage(image:image,bubbles:records,seconds:ProcessInfo.processInfo.systemUptime-started)
    }

    // Estimate the physical clean fill from the very pixels restored by removal.
    // Restrict to one connected interior and erode both the fill and model mask.
    private static func interior(w:Int,h:Int,mask:[UInt8],after:[RGB],diff:[Int],lines:[CGRect],representative:[Int]?) -> Interior? {
        let n=w*h,bounds=CGRect(x:0,y:0,width:w,height:h)
        var ocr=[UInt8](repeating:0,count:n)
        for line in lines {
            let r=line.insetBy(dx:-max(1,line.height*0.08),dy:-1).integral.intersection(bounds)
            if r.isNull || r.isEmpty { continue }
            for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX)..<Int(r.maxX) { ocr[y*w+x]=1 } }
        }
        var counts=[Int:Int](),ink=0
        for i in 0..<n where mask[i] != 0 && ocr[i] != 0 && diff[i]>=25 { counts[after[i].bin,default:0]+=1;ink+=1 }
        // Some OCR boxes are tight; use the removed ink just beyond them if needed.
        if ink<5 { for i in 0..<n where mask[i] != 0 && diff[i]>=25 { counts[after[i].bin,default:0]+=1;ink+=1 } }
        guard ink>=4 else { return nil }
        let candidates=counts.sorted{a,b in a.value==b.value ? a.key<b.key:a.value>b.value}
        var palette=candidates.filter{$0.value>=max(2,ink/100)}.prefix(24).map{RGB(bin:$0.key)}
        if let c=representative,c.count==3 { palette.append(RGB(r:c[0],g:c[1],b:c[2])) }
        guard !palette.isEmpty else { return nil }
        func match(_ c:RGB)->Bool { palette.contains{c.distance($0)<=30} }
        var state=[UInt8](repeating:0,count:n)
        for i in 0..<n where mask[i] != 0 && match(after[i]) { state[i]=1 }
        var queue=[Int](),best=[Int](),bestScore=0
        for seed in 0..<n where state[seed]==1 {
            queue.removeAll(keepingCapacity:true);queue.append(seed);state[seed]=2
            var k=0,score=0
            while k<queue.count {
                let i=queue[k];k+=1
                if ocr[i] != 0 { score+=1+(diff[i]>=25 ? 5:0) }
                let x=i%w,y=i/w
                if x>0,state[i-1]==1 {state[i-1]=2;queue.append(i-1)}
                if x<w-1,state[i+1]==1 {state[i+1]=2;queue.append(i+1)}
                if y>0,state[i-w]==1 {state[i-w]=2;queue.append(i-w)}
                if y<h-1,state[i+w]==1 {state[i+w]=2;queue.append(i+w)}
            }
            if score>bestScore {bestScore=score;best=queue}
        }
        guard best.count>=max(28,Int(Double(n)*0.17)),bestScore>0 else {return nil}
        var region=[UInt8](repeating:0,count:n)
        for i in best {region[i]=1}
        // Holes surrounded by this clean physical interior may be residual ink.
        // Exclude outline-connected exterior dark pixels by flooding the complement.
        var outside=region;queue.removeAll(keepingCapacity:true)
        func push(_ i:Int) { if outside[i]==0 {outside[i]=1;queue.append(i)} }
        for x in 0..<w {push(x);push((h-1)*w+x)}
        for y in 0..<h {push(y*w);push(y*w+w-1)}
        var q=0
        while q<queue.count {
            let i=queue[q];q+=1;let x=i%w,y=i/w
            for yy in max(0,y-1)...min(h-1,y+1) { for xx in max(0,x-1)...min(w-1,x+1) {push(yy*w+xx)} }
        }
        var residual=0
        for i in 0..<n where outside[i]==0 && mask[i] != 0 && ocr[i] != 0 && diff[i]<20 {
            if palette.allSatisfy({after[i].distance($0)>55}) {residual+=1}
        }
        // Chamfer distance to the actual fill, not just the loose detection box.
        var dist=[Int](repeating:0,count:n)
        for y in 0..<h {for x in 0..<w {
            let i=y*w+x
            if region[i]==0 {continue}
            dist[i]=(x==0 || y==0 || x==w-1 || y==h-1) ? 3:60000
            if x>0 {dist[i]=min(dist[i],dist[i-1]+3)}
            if y>0 {dist[i]=min(dist[i],dist[i-w]+3)}
            if y>0 && x>0 {dist[i]=min(dist[i],dist[i-w-1]+4)}
            if y>0 && x<w-1 {dist[i]=min(dist[i],dist[i-w+1]+4)}
        }}
        for y in (0..<h).reversed() {for x in (0..<w).reversed() {
            let i=y*w+x
            if x<w-1 {dist[i]=min(dist[i],dist[i+1]+3)}
            if y<h-1 {dist[i]=min(dist[i],dist[i+w]+3)}
            if y<h-1 && x<w-1 {dist[i]=min(dist[i],dist[i+w+1]+4)}
            if y<h-1 && x>0 {dist[i]=min(dist[i],dist[i+w-1]+4)}
        }}
        let heights=lines.map(\.height).sorted(),median=heights[heights.count/2]
        let margin=max(2,min(Int(CGFloat(min(w,h))*0.045),Int((median*0.18).rounded())))
        let safe=dist.map{$0>margin*3 ? UInt8(1):0}
        let block=lines.reduce(CGRect.null){$0.union($1)}
        let anchor=block.midX
        var left=[Int](repeating:0,count:h),right=left
        for y in 0..<h {
            var x=0,bestScore = -Double.infinity
            while x<w {
                if safe[y*w+x]==0 {x+=1;continue}
                let l=x
                while x<w && safe[y*w+x] != 0 {x+=1}
                let r=x,width=r-l
                let score=Double(width)-0.35*abs(Double(l+r)/2-Double(anchor))
                if score>bestScore {bestScore=score;left[y]=l;right[y]=r}
            }
        }
        let maxWidth=(0..<h).map{right[$0]-left[$0]}.max() ?? 0
        guard maxWidth>=10 else {return nil}
        // Ignore narrow tail rows; keep the longest body band around source text.
        let rows=(0..<h).filter{right[$0]-left[$0]>=max(8,Int(Double(maxWidth)*0.30))}
        guard let first=rows.first,let last=rows.last,last-first>=7 else {return nil}
        let minX=rows.map{left[$0]}.min()!,maxX=rows.map{right[$0]}.max()!
        return Interior(w:w,h:h,safe:safe,left:left,right:right,body:CGRect(x:minX,y:first,width:maxX-minX,height:last-first+1),
                        residual:residual,inkPixels:ink)
    }

    private static func sourceStyle(bubble:BubbleDetection,lines:[(OCRLine,CGRect)],before:[RGB],after:[RGB],diff:[Int],w:Int,h:Int,mask:[UInt8],body:CGRect,targetLanguage:String,translatedText:String)->SourceStyle {
        let crop=CGRect(x:0,y:0,width:w,height:h),block=lines.map(\.1).reduce(CGRect.null){$0.union($1)}
        func evidence(_ rect:CGRect)->(RGB?,CGRect?) {
            let r=rect.integral.intersection(crop)
            guard !r.isEmpty,!r.isNull else {return (nil,nil)}
            var indices=[Int](),strength=[Int](),l=w,t=h,rr=0,b=0
            for y in Int(r.minY)..<Int(r.maxY) {for x in Int(r.minX)..<Int(r.maxX) {
                let i=y*w+x
                if mask[i] != 0 && diff[i]>=40 {indices.append(i);strength.append(diff[i]);l=min(l,x);rr=max(rr,x+1);t=min(t,y);b=max(b,y+1)}
            }}
            guard indices.count>=3 else {return (nil,nil)}
            strength.sort()
            let cut=max(40,Int(Double(strength[min(strength.count-1,Int(Double(strength.count)*0.78))])*0.78))
            var bins=[Int:Int]()
            for i in indices where diff[i]>=cut {bins[before[i].bin,default:0]+=1}
            guard let mode=bins.max(by:{a,b in a.value==b.value ? a.key<b.key:a.value<b.value})?.key else {return (nil,nil)}
            let center=RGB(bin:mode)
            let samples=indices.filter{diff[$0]>=cut && before[$0].distance(center)<=23}.map{before[$0]}
            guard samples.count>=2 else {return (nil,nil)}
            func med(_ f:(RGB)->Int)->Int {let a=samples.map(f).sorted();return a[a.count/2]}
            let color=RGB(r:med{$0.r},g:med{$0.g},b:med{$0.b})
            return (color,CGRect(x:l,y:t,width:rr-l,height:b-t))
        }
        let all=evidence(block).0
        let bg=after[max(0,min(w*h-1,Int(block.midY)*w+Int(block.midX)))]
        let dominant=all ?? (bg.luminance>128 ? RGB(r:12,g:12,b:12):RGB(r:245,g:245,b:245))
        // OCR rectangles can include fragments from an adjacent row. Measure
        // the row containing the text center, trimming at horizontal ink gaps.
        func rowRect(_ rect:CGRect)->CGRect {
            let r=rect.integral.intersection(crop)
            guard r.height>=9,r.width>=8 else {return rect}
            let lo=Int(r.minY),hi=Int(r.maxY)
            var ink=[Int](repeating:0,count:hi-lo)
            for y in lo..<hi {
                for x in Int(r.minX)..<Int(r.maxX) where mask[y*w+x] != 0 && diff[y*w+x]>=72 {ink[y-lo]+=1}
            }
            let threshold=max(1,(ink.max() ?? 0)/14)
            let active=ink.indices.filter{ink[$0]>=threshold}
            guard let mid=active.min(by:{abs($0-ink.count/2)<abs($1-ink.count/2)}) else {return rect}
            var a=mid,b=mid
            while a>0 && ink[a-1]>=threshold {a-=1}
            while b+1<ink.count && ink[b+1]>=threshold {b+=1}
            guard b-a+1>=max(4,ink.count/3) else {return rect}
            return CGRect(x:r.minX,y:CGFloat(lo+a),width:r.width,height:CGFloat(b-a+1))
        }
        let rowRects=lines.map{rowRect($0.1)}
        let lineEvidence=rowRects.map{evidence($0)}
        let heights=lines.enumerated().map{index,value -> CGFloat in
            let inkHeight=lineEvidence[index].1?.height ?? value.1.height*0.78
            return max(3,min(value.1.height*1.15,inkHeight))
        }
        let sorted=heights.sorted(),median=sorted[sorted.count/2]
        // A real size change should be visible in multiple strokes. Normalize
        // ordinary cap-height variation, including accents and punctuation.
        let dialogue=bubble.kind == .speech
        let dense=(dialogue && lines.count>=4) || bubble.isFramedCaption
        let lineScales=heights.map { height -> CGFloat in
            let ratio=height/median
            let tolerance:CGFloat=dense ? 0.26:(dialogue ? 0.19:0.12)
            return abs(ratio-1)<tolerance ? 1:max(0.70,min(1.75,ratio))
        }
        let original=lines.map{$0.0.text}.joined(separator:" ")
        let letters=original.unicodeScalars.filter{CharacterSet.letters.contains($0)}
        let upper=letters.filter{CharacterSet.uppercaseLetters.contains($0)}
        let uppercase=letters.count>=2 && Double(upper.count)/Double(letters.count)>=0.84
        // Latin lettering has a genuine comic face rather than generic system
        // fonts. For framed captions compare the actual ink silhouette against
        // comic and serif faces; width alone often misclassifies condensed serif.
        let targetScript=Locale(identifier:targetLanguage).language.script?.identifier
        let latinLetters=translatedText.unicodeScalars.filter{CharacterSet.letters.contains($0)}
        let latinCount=latinLetters.filter{(0x41...0x024F).contains($0.value) || (0x1E00...0x1EFF).contains($0.value)}.count
        let latin=targetScript=="Latn" || (targetScript==nil && !latinLetters.isEmpty && latinCount*5>=latinLetters.count*4)
        let comicFaces=[Face(name:"GoboCaps-Regular",bold:false),Face(name:"GoboCaps-Italic",bold:false),Face(name:"GoboCaps-Regular",bold:true),Face(name:"GoboCaps-Italic",bold:true)]
        let serifFaces=["TimesNewRomanPS-BoldMT","Georgia-Bold","Baskerville-Bold","Georgia-BoldItalic"].map{Face(name:$0,bold:false)}
        let nativeFaces=(bubble.kind == .narration ? ["TimesNewRomanPS-BoldMT","Georgia-Bold","Baskerville-Bold","Georgia-BoldItalic","AvenirNextCondensed-DemiBold","HelveticaNeue-Bold"] : ["AvenirNextCondensed-DemiBold","AvenirNextCondensed-Heavy","ChalkboardSE-Bold","HelveticaNeue-Bold"]).map{Face(name:$0,bold:false)}
        func available(_ face:Face)->Bool {
            let f=CTFontCreateWithName(face.name as CFString,30,nil)
            return (CTFontCopyPostScriptName(f) as String).lowercased()==face.name.lowercased()
        }
        let comic=latin && available(comicFaces[0]) && available(comicFaces[1])
        let candidates=(comic ? (bubble.kind == .narration ? comicFaces+serifFaces : comicFaces) : nativeFaces).filter(available)
        let fallback=candidates.first ?? Face(name:"HelveticaNeue-Bold",bold:false)
        func isComic(_ face:Face)->Bool {face.name.hasPrefix("GoboCaps-")}
        func makeAttributes(_ face:Face,_ size:CGFloat)->[NSAttributedString.Key:Any] {
            let font=CTFontCreateWithName(face.name as CFString,size,nil)
            var a:[NSAttributedString.Key:Any]=[NSAttributedString.Key(kCTFontAttributeName as String):font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor(gray:0,alpha:1)]
            if face.bold {
                a[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -3.7
                a[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = CGColor(gray:0,alpha:1)
            }
            return a
        }
        // Compare normalized, blurred pixel silhouettes. This detects slant and
        // serif structure even when the detected box is wider than the ink.
        func signature(_ rect:CGRect,cols:Int,rows:Int,pixel:(Int,Int)->Double)->[Double] {
            var sum=[Double](repeating:0,count:cols*rows),counts=sum
            let x0=Int(rect.minX), y0=Int(rect.minY),ww=max(1,Int(rect.width)),hh=max(1,Int(rect.height))
            for y in 0..<hh {for x in 0..<ww {
                let i=min(rows-1,y*rows/hh)*cols+min(cols-1,x*cols/ww)
                sum[i]+=pixel(x0+x,y0+y);counts[i]+=1
            }}
            return sum.indices.map{sum[$0]/max(1,counts[$0])}
        }
        func faceScores(_ text:String,_ actual:CGRect,_ color:RGB,faces:[Face])->[(Face,Double)] {
            guard text.count>=2, text.utf16.count<=170, actual.width>=6,actual.height>=5 else {return []}
            let area=actual.integral.intersection(crop)
            guard area.width>=6,area.height>=5 else {return []}
            let cols=max(4,min(96,min(Int(area.width),text.count*5)))
            let rows=max(4,min(12,Int(area.height)))
            let originalSignature=signature(area,cols:cols,rows:rows){ x,y in
                let i=y*w+x
                if mask[i]==0 || diff[i]<24 {return 0}
                return min(1,Double(diff[i])/Double(max(45,color.distance(after[i]))))
            }
            let originalDensity=originalSignature.reduce(0,+)/Double(cols*rows)
            func blurred(_ input:[Double])->[Double] {
                input.indices.map { i in
                    let x=i%cols,y=i/cols
                    var total=input[i]*4,weight=4.0
                    if x>0 {total+=input[i-1];weight+=1}
                    if x+1<cols {total+=input[i+1];weight+=1}
                    if y>0 {total+=input[i-cols];weight+=1}
                    if y+1<rows {total+=input[i+cols];weight+=1}
                    return total/weight
                }
            }
            let originalBlurred=blurred(originalSignature)
            var scores=[(Face,Double)]()
            for face in faces {
                let line=CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:makeAttributes(face,36)))
                let glyph=CTLineGetBoundsWithOptions(line,[.useGlyphPathBounds])
                guard glyph.width>0,glyph.height>0,glyph.width<6000 else {continue}
                let extra:CGFloat=face.bold ? 1:0
                let b=glyph.insetBy(dx:-extra,dy:-extra).integral
                let ww=max(2,Int(b.width)),hh=max(2,Int(b.height))
                guard let c=Self.makeContext(ww,hh,CGColorSpace(name:CGColorSpace.sRGB)!), let bytes=c.data?.assumingMemoryBound(to:UInt8.self) else {continue}
                c.clear(CGRect(x:0,y:0,width:ww,height:hh))
                c.textMatrix = .identity;c.textPosition=CGPoint(x:-b.minX,y:-b.minY);CTLineDraw(line,c)
                let sig=signature(CGRect(x:0,y:0,width:ww,height:hh),cols:cols,rows:rows){ x,y in Double(bytes[(y*ww+x)*4+3])/255 }
                let blurredSig=blurred(sig)
                let density=sig.reduce(0,+)/Double(cols*rows)
                let shape=zip(originalBlurred,blurredSig).reduce(0.0){$0+abs($1.0-$1.1)}/Double(cols*rows)
                let aspect=abs(log(max(0.05,Double((actual.width/actual.height)/(glyph.width/glyph.height)))))
                let score=shape*1.25+abs(density-originalDensity)*0.65+min(1.2,aspect)*0.16+(face.bold ? 0.012:0)
                scores.append((face,score))
            }
            return scores.sorted{$0.1<$1.1}
        }
        let lineScores=lines.enumerated().map { i,item -> [(Face,Double)] in
            guard let box=lineEvidence[i].1 else {return []}
            return faceScores(item.0.text,box,lineEvidence[i].0 ?? dominant,faces:candidates)
        }
        // Keep speech consistently comic-lettered; allow true serif captions.
        // Tiny all-caps text has very little serif detail. Check for
        // consistently right-leaning stems in the removed source ink.
        func slantedCaption() -> Bool {
            guard bubble.isFramedCaption, comic, uppercase, median<=18, letters.count>=8 else {return false}
            var left=0, vertical=0, right=0
            for y in 1..<(h-3) {
                for x in 1..<(w-1) {
                    let i=y*w+x, below=i+3*w
                    guard mask[i] != 0 && diff[i]>=120 else {continue}
                    left+=min(diff[i],diff[below-1])
                    vertical+=min(diff[i],diff[below])
                    right+=min(diff[i],diff[below+1])
                }
            }
            return left>vertical*107/100 && left>right*119/100
        }
        let slanted=slantedCaption()
        var family=candidates
        if comic && bubble.kind == .narration {
            var a=0.0,b=0.0,n=0
            for scores in lineScores {
                if let comics=scores.first(where:{isComic($0.0)}),let serifs=scores.first(where:{!isComic($0.0)}) {
                    a+=comics.1;b+=serifs.1;n+=1
                }
            }
            // At small sizes a handful of capitals contains little serif
            // evidence. Favor comic lettering on verified tinted captions.
            let margin = bubble.paperLettering != nil && uppercase && median <= 14 ? 0.065 : 0.012
            if slanted && a<=b+Double(n)*0.095 {family=comicFaces.filter{$0.name=="GoboCaps-Italic"}}
            else if n>0 && b+Double(n)*margin<a {family=serifFaces.filter(available)}
            else {family=comicFaces}
        }
        func overallFace(_ faces:[Face])->Face {
            faces.min { a,b in
                func score(_ f:Face)->Double {
                    lineScores.compactMap{$0.first(where:{$0.0==f})?.1}.reduce(0,+)
                }
                return score(a)<score(b)
            } ?? fallback
        }
        let familyWinner=overallFace(family)
        // Regular/italic and emphasized comic faces are naturally related.
        // Serif captions and other scripts keep a single family throughout.
        let lineFaces=lines.indices.map { i in
            guard isComic(familyWinner),let best=lineScores[i].first(where:{family.contains($0.0)}) else {return familyWinner}
            if dense,let common=lineScores[i].first(where:{$0.0==familyWinner}),best.1+0.085>=common.1 {return familyWinner}
            return best.0
        }
        let winner=familyWinner
        let font=CTFontCreateWithName(winner.name as CFString,30,nil)
        // Match condensed or wide original letters, not just font point size.
        // Keep the adjustment modest and only infer it from usable ink rows.
        var widths=[CGFloat]()
        if latin {
            for (i,item) in lines.enumerated() where item.0.text.count>=4 {
                guard let actual=lineEvidence[i].1, actual.height>=6 else {continue}
                let test=CTLineCreateWithAttributedString(NSAttributedString(string:item.0.text,attributes:makeAttributes(lineFaces[i],30)))
                let b=CTLineGetBoundsWithOptions(test,[.useGlyphPathBounds])
                if b.width>0,b.height>0 {
                    widths.append((actual.width/actual.height)/(b.width/b.height))
                }
            }
        }
        widths.sort()
        let widthScale = widths.isEmpty ? CGFloat(1) : max(isComic(winner) ? 0.84:0.73,min(1.12,widths[widths.count/2]))
        let glyphHeight=uppercase ? CTFontGetCapHeight(font):max(CTFontGetXHeight(font)*1.20,CTFontGetCapHeight(font)*0.85)
        let reference=max(5,min(CGFloat(h)*0.95,median*30/max(1,glyphHeight)))
        var sourceWords=[(String,Style)]()
        for (i,item) in lines.enumerated() {
            let color=lineEvidence[i].0 ?? dominant
            let style=Style(color:color,scale:lineScales[i],face:lineFaces[i])
            if item.0.words.isEmpty {
                for word in item.0.text.split(whereSeparator:\.isWhitespace) {sourceWords.append((String(word),style))}
            } else {
                for word in item.0.words {
                    let rect=word.box.offsetBy(dx:-bubble.maskBounds.minX,dy:-bubble.maskBounds.minY)
                    let wordEvidence=evidence(rect.intersection(rowRects[i]))
                    let color=wordEvidence.0 ?? style.color
                    // Ignore antialias-only differences in black/gray lettering.
                    let wordColor=color.distance(style.color)>=48 && (color.saturation>=30 || style.color.saturation>=30) ? color:style.color
                    var wordScale=style.scale
                    // Estimate clearly enlarged individual words, while ignoring
                    // ordinary cap-height, descender and punctuation variation.
                    let letters=word.text.unicodeScalars.filter{CharacterSet.letters.contains($0)}
                    if !dense,letters.count>=3, let ink=wordEvidence.1 {
                        let relative=ink.height/max(1,heights[i])
                        if relative<0.76 && relative>0.40 && uppercase {
                            wordScale=max(0.70,style.scale*relative)
                        }
                    }
                    // Within a line, preserve pronounced italic/bold emphasis
                    // only when the source glyph evidence is clearly stronger.
                    var wordFace=style.face
                    if comic,isComic(style.face),letters.count>=3,let ink=wordEvidence.1 {
                        let matches=faceScores(word.text,ink,color,faces:comicFaces)
                        if let match=matches.first,let baseline=matches.first(where:{$0.0==style.face}),match.1+(dense ? 0.085:0.038)<baseline.1 { wordFace=match.0 }
                    }
                    sourceWords.append((word.text,Style(color:wordColor,scale:wordScale,face:wordFace)))
                }
            }
        }
        let lefts=lines.map{$0.1.minX},spread=(lefts.max() ?? 0)-(lefts.min() ?? 0)
        let leading=bubble.kind == .narration && lines.count>=2 && spread<=max(4,body.width*0.075)
        let approximate=sourceWords.contains{$0.1.color.distance(dominant)>45 || abs($0.1.scale-1)>0.18 || $0.1.face != winner}
        return SourceStyle(face:winner,referenceSize:reference,widthScale:widthScale,dominant:dominant,words:sourceWords,uppercase:uppercase,leading:leading,sourceBlock:block,sourceLineCount:lines.count,separateSentences:leading && lines.count>=2 && lines.allSatisfy{item in
            guard let end=item.0.text.trimmingCharacters(in:.whitespacesAndNewlines).last else {return false}
            return ".!?;:".contains(end)
        },sourceLineScales:lineScales,approximate:approximate,framed:bubble.isFramedCaption)
    }

    private static func fit(_ text:String,style:SourceStyle,interior:Interior,targetLanguage:String,space:CGColorSpace)->Plan? {
        let ns=text as NSString,length=ns.length
        let locale=Locale(identifier:targetLanguage)
        let code=locale.language.languageCode?.identifier ?? targetLanguage
        let rtl=["ar","he","fa","ur","yi","ps"].contains(code)
        let cjk=["zh","ja","ko"].contains(code)
        var wordRanges=[NSRange](),offset=0
        for part in text.split(separator:" ",omittingEmptySubsequences:true) {
            let count=String(part).utf16.count
            wordRanges.append(NSRange(location:offset,length:count));offset+=count+1
        }
        guard !wordRanges.isEmpty else {return nil}
        let defaultStyle=Style(color:style.dominant,scale:1,face:style.face)
        var tokenStyles=[Style]()
        func key(_ value:String)->String {value.lowercased().trimmingCharacters(in:.punctuationCharacters)}
        for (i,range) in wordRanges.enumerated() {
            let word=ns.substring(with:range)
            let exact=style.words.first{key($0.0)==key(word) && !key(word).isEmpty}
            let j=min(max(0,style.words.count-1),Int((Double(i)+0.5)*Double(style.words.count)/Double(wordRanges.count)))
            tokenStyles.append(exact?.1 ?? (style.words.isEmpty ? defaultStyle:style.words[j].1))
        }
        // Keep a clearly colored accent even when a much shorter translation
        // compresses multiple source words into one. Position is approximate.
        if style.approximate,tokenStyles.count>1 {
            for (i,word) in style.words.enumerated() where word.1.color.saturation>=35 && word.1.color.distance(style.dominant)>45 {
                if !tokenStyles.contains(where:{$0.color.distance(word.1.color)<35}) {
                    let j=min(tokenStyles.count-1,Int((Double(i)+0.5)*Double(tokenStyles.count)/Double(style.words.count)))
                    tokenStyles[j]=Style(color:word.1.color,scale:tokenStyles[j].scale,face:tokenStyles[j].face)
                }
            }
        }
        var standard=[Breakpoint(end:0,next:0,hyphen:false,word:-1)]
        for (i,r) in wordRanges.enumerated() {
            if cjk && r.length>1 {
                // Use composed character boundaries. No artificial hyphens for
                // East Asian scripts; punctuation is kept with the prior glyph.
                let word=ns.substring(with:r)
                var p=r.location
                let characters=Array(word)
                for (j,c) in characters.enumerated() {
                    p+=String(c).utf16.count
                    if j+1<characters.count && !characters[j+1].unicodeScalars.allSatisfy({CharacterSet.punctuationCharacters.contains($0)}) {
                        standard.append(Breakpoint(end:p,next:p,hyphen:false,word:i))
                    }
                }
            }
            standard.append(Breakpoint(end:r.location+r.length,next:min(length,r.location+r.length+1),hyphen:false,word:i))
        }
        let cfLocale=CFLocaleCreate(nil,CFLocaleIdentifier(rawValue:targetLanguage as CFString))!
        var optional=[Breakpoint]()
        if !rtl && !cjk && CFStringIsHyphenationAvailableForLocale(cfLocale) {
            for (i,r) in wordRanges.enumerated() where r.length>=8 {
                let word=ns.substring(with:r)
                let cf=word as CFString
                var location=r.length-2
                while location>=4 {
                    let point=CFStringGetHyphenationLocationBeforeIndex(cf,location,CFRange(location:0,length:r.length),0,cfLocale,nil)
                    if point==kCFNotFound || point<3 || point>=location {break}
                    if r.length-point>=3 {
                        optional.append(Breakpoint(end:r.location+point,next:r.location+point,hyphen:true,word:i))
                    }
                    location=point
                }
            }
        }
        // Font cascade remains enabled for scripts not covered by the chosen
        // Latin face; Core Text handles shaping and bidirectional ordering.
        let sentenceCount=wordRanges.filter{r in
            guard let end=ns.substring(with:r).last else {return false}
            return ".!?;:".contains(end)
        }.count
        let preserveSentences=style.separateSentences && sentenceCount==style.sourceLineCount
        let ratios=tokenStyles.map(\.scale),maxScale=ratios.max() ?? 1
        let uniform=tokenStyles.allSatisfy{abs($0.scale-1)<0.01}
        let denseComic=uniform && style.font.hasPrefix("GoboCaps-") && wordRanges.count>=12
        // Preserve cap height when a longer translation needs a little
        // extra room. Limit condensation to 6% of the matched width.
        let sourceLength=style.words.reduce(0){$0+$1.0.count}
        let expansion=CGFloat(wordRanges.reduce(0){$0+$1.length})/CGFloat(max(1,sourceLength))
        let widthScale=denseComic && sourceLength>0
            ? max(0.84,style.widthScale*(1-min(0.06,max(0,expansion-1)*0.35))) : style.widthScale
        // Match the source as before, then apply the default weight only to output.
        // GoboCaps has no bold file. A negative Core Text stroke fills and thickens
        // the glyphs, including fallback runs for scripts outside the Latin fonts.
        let mayNeedFallback = locale.language.script?.identifier != "Latn"
        let strokes: [CGFloat] = tokenStyles.map { token in
            if token.face.bold { return 3.7 }
            if token.face.name.hasPrefix("GoboCaps-") { return 2.6 }
            if mayNeedFallback || token.face.name.contains("DemiBold") { return 1.8 }
            return 0 // Native bold and heavy faces already have the requested weight.
        }
        let hasBold = strokes.contains { $0 > 0 }
        let target=style.referenceSize
        let maxSize=max(5,min(target*1.35,interior.body.height*0.90/maxScale))
        let minimum=max(5,min(target*0.43,max(5,interior.body.height*0.28)))
        var sizes=[CGFloat](),size=maxSize
        while size>=minimum {sizes.append(size);size *= (denseComic || style.framed) ? 0.95:0.91}
        if sizes.last != minimum {sizes.append(minimum)}
        // Compare ordinary wrapping with a language-aware, strictly penalized
        // hyphenated alternative. One split for short bubbles, two for long ones.
        let withHyphens = (standard+optional).sorted { a,b in
            a.end==b.end ? a.hyphen && !b.hyphen : a.end<b.end
        }
        let measureShapedInk = rtl || cjk || style.framed || tokenStyles.contains { $0.face.name.hasPrefix("GoboCaps-") }
        // Shaping a range in context can alter punctuation and fallback
        // glyphs in other scripts. Share only for Latin word-boundary runs.
        let shareShaping = !rtl && !cjk && text.unicodeScalars.allSatisfy {
            $0.value < 0x0250 || (0x2000...0x206F).contains($0.value)
        }
        let sourceOccupancy=min(0.85,max(0.50,Double(style.sourceBlock.height/interior.body.height)))
        let sentenceBonus:Double = preserveSentences ? 0.92 : (denseComic ? 0.47 : 0.12)
        let splitCost = 0.30, hyphenPenalty = 0.22
        let maxBonusCount = cjk ? 0 : wordRanges.dropLast().filter {
            guard let last = ns.substring(with:$0).last else { return false }
            return ".!?;:。！？".contains(last)
        }.count
        func planAt(_ size:CGFloat,allowHyphens:Bool,beating incumbent:Double)->Plan? {
            let breaks = allowHyphens ? withHyphens : standard
            let n=breaks.count
            guard n>=2,n<=400 else {return nil}
            let attr=NSMutableAttributedString(string:text)
            let fontKey=NSAttributedString.Key(kCTFontAttributeName as String),colorKey=NSAttributedString.Key(kCTForegroundColorAttributeName as String)
            var maxInkHeight:CGFloat=0
            var transform=CGAffineTransform(scaleX:widthScale,y:1)
            var fonts=[String:[CGFloat:CTFont]]()
            for (i,r) in wordRanges.enumerated() {
                let token=tokenStyles[i]
                let name=token.face.name, pointSize=size*token.scale
                let font:CTFont
                if let cached=fonts[name]?[pointSize] {
                    font=cached
                } else {
                    font=CTFontCreateWithName(name as CFString,pointSize,&transform)
                    fonts[name,default:[:]][pointSize]=font
                    maxInkHeight=max(maxInkHeight,CTFontGetCapHeight(font)+CTFontGetDescent(font)*0.70)
                }
                let expanded=NSRange(location:r.location,length:min(length-r.location,r.length+1))
                var attributes:[NSAttributedString.Key:Any]=[fontKey:font,colorKey:token.color.color(in:space)]
                if strokes[i] > 0 {
                    attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -strokes[i]
                    attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = token.color.color(in:space)
                }
                attr.addAttributes(attributes,range:expanded)
            }
            // Shape the paragraph once per size. Ordinary candidate lines
            // reference the same typesetter, without copying their attributes.
            let typesetter=CTTypesetterCreateWithAttributedString(attr)
            let shaped=CTTypesetterCreateLine(typesetter,CFRange(location:0,length:length))
            if measureShapedInk {
                let ink=CTLineGetBoundsWithOptions(shaped,[.useGlyphPathBounds])
                let stroke=hasBold ? size*0.07:0
                if ink.height.isFinite { maxInkHeight=max(maxInkHeight,ink.height+stroke) }
            }
            let lineBand=max(5,maxInkHeight+size*((denseComic || style.framed) ? 0.065:0.11))
            var cache=[Int:Measured](),invalid=Set<Int>()
            func measure(_ i:Int,_ j:Int)->Measured? {
                let k=i*n+j
                if let m=cache[k] {return m}
                if invalid.contains(k) {return nil}
                let start=breaks[i].next,end=breaks[j].end
                if end<=start || end>length {invalid.insert(k);return nil}
                let range=NSRange(location:start,length:end-start)
                let line:CTLine
                if !shareShaping || breaks[i].hyphen || breaks[j].hyphen {
                    let part=NSMutableAttributedString(attributedString:attr.attributedSubstring(from:range))
                    if breaks[j].hyphen {
                        part.append(NSAttributedString(string:"-",attributes:part.attributes(at:part.length-1,effectiveRange:nil)))
                    }
                    line=CTLineCreateWithAttributedString(part)
                } else {
                    line=CTTypesetterCreateLine(typesetter,CFRange(location:start,length:end-start))
                }
                var bounds=CTLineGetBoundsWithOptions(line,[.useGlyphPathBounds])
                if hasBold {bounds=bounds.insetBy(dx:-size*0.035,dy:-size*0.035)}
                let width=CGFloat(CTLineGetTypographicBounds(line,nil,nil,nil))
                guard bounds.width>0,bounds.height>0,bounds.width.isFinite,bounds.height.isFinite,width.isFinite else {invalid.insert(k);return nil}
                let b=CGRect(x:min(0,bounds.minX),y:bounds.minY,width:max(width,bounds.maxX)-min(0,bounds.minX),height:bounds.height)
                let result=Measured(line:line,text:ns.substring(with:range)+(breaks[j].hyphen ? "-" : ""),bounds:b)
                cache[k]=result;return result
            }
            // Skip impossible row counts early, especially on long dialogue.
            let totalWidth=CGFloat(CTLineGetTypographicBounds(shaped,nil,nil,nil))
            let maxRows=min(18,min(n-1,max(Int(interior.body.height/lineBand),style.approximate ? style.sourceLineCount:0)))
            guard maxRows>0 else {return nil}
            let minHyphenLimit=allowHyphens ? (wordRanges.count>=15 ? 2:1):0
            var best:Plan?
            let sizeScore=log(max(0.1,Double(size/target)))
            // Fit centered multi-row bands. Test small vertical shifts to
            // accommodate asymmetrical bubbles while retaining optical balance.
            for rows in 1...maxRows {
                // When recreating a multi-size caption, allow a large headline
                // its own taller line and smaller subtitles their own bands.
                // Every candidate still has to pass the actual glyph bounds.
                let bands:[CGFloat] = (rows==style.sourceLineCount && style.approximate)
                    ? style.sourceLineScales.map{ max(5,lineBand*$0/maxScale) }
                    : Array(repeating:lineBand,count:rows)
                if totalWidth>CGFloat(rows)*(interior.body.width+size)*1.06 {continue}
                let full=bands.reduce(0,+)
                guard full<=interior.body.height else {continue}
                let vertical=Double(full/interior.body.height)
                let rowPenalty=Double(abs(rows-style.sourceLineCount))*(preserveSentences ? 0.55:(!uniform ? 0.19:0.035))
                let baseScore=sizeScore*1.8-0.48*abs(vertical-sourceOccupancy)-rowPenalty
                // An optimistic score can discard a row count before shaping
                // any of its lines. Assume perfect fill, every possible sentence
                // bonus, no shift or raggedness, and the minimum split cost.
                let bonus=sentenceBonus*Double(min(rows-1,maxBonusCount))/Double(rows)
                let penalty=allowHyphens ? hyphenPenalty+splitCost/Double(rows) : 0
                if baseScore+0.421+bonus-penalty < max(incumbent,best?.score ?? -.infinity) { continue }
                var starts=[CGFloat(0)]
                for band in bands {starts.append(starts.last!+band)}
                let centerY=interior.body.midY
                var centeredWidths:[CGFloat]?
                for shift in [CGFloat(0),-min(lineBand*0.40,(interior.body.height-full)*0.5),min(lineBand*0.40,(interior.body.height-full)*0.5)] {
                    let top=centerY-full/2+shift
                    var spans=[(CGFloat,CGFloat)](),valid=true
                    for row in 0..<rows {
                        let y1=max(0,Int(floor(top+starts[row]))),y2=min(interior.h-1,Int(ceil(top+starts[row+1]))-1)
                        if y2<y1 {valid=false;break}
                        var l=0,r=interior.w
                        for y in y1...y2 {l=max(l,interior.left[y]);r=min(r,interior.right[y])}
                        if r-l<4 {valid=false;break}
                        spans.append((CGFloat(l)+0.8,CGFloat(r)-0.8))
                    }
                    guard valid,spans.count==rows else {continue}
                    if totalWidth>(spans.reduce(CGFloat(0)){$0+$1.1-$1.0}+CGFloat(rows)*size*0.6)*1.05 {continue}
                    if style.leading && !style.framed {
                        // Consistent left or right margin for framed captions.
                        if rtl {let r=spans.map(\.1).min()!;spans=spans.map{($0.0,r)}}
                        else {let l=spans.map(\.0).max()!;spans=spans.map{(l,$0.1)}}
                    }
                    // Shifts with the same widths produce the same line
                    // breaks and pay an extra shift penalty.
                    let widths=spans.map { $0.1-$0.0 }
                    if widths==centeredWidths { continue }
                    if shift==0 { centeredWidths=widths }
                    struct State {let cost:Double;let previous:Int;let previousHyphens:Int}
                    let stride=minHyphenLimit+1
                    var dp=[[State?]](repeating:[State?](repeating:nil,count:n*stride),count:rows+1)
                    dp[0][0]=State(cost:0,previous:-1,previousHyphens:0)
                    for row in 0..<rows {
                        let span=spans[row],width=span.1-span.0
                        // Prefer a new sentence at the transition between
                        // connected balloons when it still makes a balanced fit.
                        let narrows=denseComic && row+1<rows && spans[row+1].1-spans[row+1].0 < width*0.89
                        guard width>1 else {valid=false;break}
                        for i in 0..<n-1 {
                            for used in 0...minHyphenLimit {
                                guard let prior=dp[row][i*stride+used] else {continue}
                                // The last line must end at the final break.
                                // Leave a break for each remaining nonempty line.
                                let firstEnd = row == rows-1 ? n-1 : i+1
                                let lastEnd = n-(rows-row)
                                guard firstEnd<=lastEnd else {continue}
                                for j in firstEnd...lastEnd {
                                    let extra=breaks[j].hyphen ? 1:0,usedNow=used+extra
                                    if usedNow>minHyphenLimit || (breaks[i].hyphen && breaks[j].hyphen && breaks[i].word==breaks[j].word) {continue}
                                    guard let m=measure(i,j) else {continue}
                                    if m.bounds.width>width+0.001 { if m.bounds.width>width*1.15 {break};continue }
                                    if m.bounds.height>bands[row]-0.3 {continue}
                                    let fill=Double(m.bounds.width/width)
                                    let ragged=denseComic ? 2.5*pow(0.90-fill,2):pow(max(0,0.82-fill),2)
                                    // Discourage a tiny single-word final row, but
                                    // allow natural tapered lines inside an ellipse.
                                    var phrasePenalty=0.0
                                    if j<n-1 && !breaks[j].hyphen && !cjk {
                                        // Prefer a sentence boundary when a title
                                        // or caption changes emphasis; do not force
                                        // it at the cost of small or overflowing text.
                                        let end=m.text.last
                                        if let end, ".!?;:。！？".contains(end) { phrasePenalty -= preserveSentences ? 0.92:(narrows ? 0.47:0.12) }
                                        else if preserveSentences {phrasePenalty += 0.55}
                                    }
                                    let firstWord=max(0,breaks[i].word+(breaks[i].hyphen ? 0:1))
                                    let lastWord=breaks[j].word
                                    if firstWord<lastWord && lastWord<tokenStyles.count {
                                        let first=tokenStyles[firstWord],last=tokenStyles[lastWord]
                                        if abs(first.scale-last.scale)>0.25 { phrasePenalty += 0.17 }
                                    }
                                    let cost=prior.cost+ragged+(extra==1 ? splitCost:0)+(fill<0.32 && rows>1 ? 0.11:0)+phrasePenalty
                                    let index=j*stride+usedNow
                                    if dp[row+1][index]==nil || cost<dp[row+1][index]!.cost {dp[row+1][index]=State(cost:cost,previous:i,previousHyphens:used)}
                                }
                            }
                        }
                    }
                    guard valid else {continue}
                    for used in 0...minHyphenLimit {
                        guard let result=dp[rows][(n-1)*stride+used] else {continue}
                        var segments=[(Int,Int)](),j=n-1,k=used
                        for row in (1...rows).reversed() {
                            guard let state=dp[row][j*stride+k] else {break}
                            segments.append((state.previous,j));j=state.previous;k=state.previousHyphens
                        }
                        guard segments.count==rows else {continue}
                        segments.reverse()
                        var placements=[Placed](),fills=0.0
                        for (row,pair) in segments.enumerated() {
                            guard let m=measure(pair.0,pair.1) else {break}
                            let span=spans[row],width=span.1-span.0
                            let x=style.leading ? (rtl ? span.1-m.bounds.width:span.0)-m.bounds.minX
                                : (span.0+span.1-m.bounds.width)/2-m.bounds.minX
                            let y=top+starts[row]+(bands[row]-m.bounds.height)/2+m.bounds.maxY
                            let box=CGRect(x:x+m.bounds.minX,y:y-m.bounds.maxY,width:m.bounds.width,height:m.bounds.height)
                            placements.append(Placed(line:m,x:x,baseline:y,box:box));fills+=Double(m.bounds.width/width)
                        }
                        guard placements.count==rows else {continue}
                        let fill=fills/Double(rows)
                        let score=baseScore + 0.42*fill-result.cost/Double(rows)-Double(used)*hyphenPenalty-Double(abs(shift)/max(1,lineBand))*0.08
                        let plan=Plan(placements:placements,size:size,hyphens:used,score:score)
                        if best==nil || score>best!.score {best=plan}
                    }
                }
            }
            return best
        }
        var best:Plan?
        for size in sizes {
            if let p=planAt(size,allowHyphens:false,beating:best?.score ?? -.infinity),best==nil || p.score>best!.score {best=p}
            // Once a natural fit exists within a small range, substantially
            // smaller text cannot win unless it is much better balanced.
            if let current=best,size<current.size*0.81 {break}
        }
        // Hyphenation is considered only if natural wrapping shrank the text
        // substantially or cannot fit at all.
        if !optional.isEmpty && (best==nil || best!.size<target*0.87) {
            for size in sizes {
                if let p=planAt(size,allowHyphens:true,beating:best?.score ?? -.infinity),p.hyphens>0,best==nil || p.score>best!.score {best=p}
                if let current=best,size<current.size*0.81 {break}
            }
        }
        return best
    }
}
