#import <Cocoa/Cocoa.h>
#import <CoreText/CoreText.h>

static NSString *out;
static CGMutablePathRef glyphs(NSString *text, NSString *fontName, CGFloat size) {
    CTFontRef font=CTFontCreateWithName((__bridge CFStringRef)fontName,size,NULL);
    CGMutablePathRef path=CGPathCreateMutable(); CGFloat x=0;
    for(NSUInteger i=0;i<text.length;i++) {
        UniChar c=[text characterAtIndex:i]; CGGlyph g=0;
        NSCAssert(CTFontGetGlyphsForCharacters(font,&c,&g,1)&&g,@"missing glyph");
        CGPathRef p=CTFontCreatePathForGlyph(font,g,NULL);CGSize a;
        CTFontGetAdvancesForGlyphs(font,kCTFontOrientationHorizontal,&g,&a,1);
        CGAffineTransform t=CGAffineTransformMakeTranslation(x,0);CGPathAddPath(path,&t,p);
        x+=a.width;CGPathRelease(p);
    }
    CFRelease(font);return path;
}
static CGMutablePathRef mark(void) {
    CGMutablePathRef p=CGPathCreateMutable();CGPathRef base=glyphs(@"&_",@"Menlo-Bold",16);
    CGAffineTransform t=CGAffineTransformMakeTranslation(1.4,4.5);CGPathAddPath(p,&t,base);CGPathRelease(base);
    return p;
}
static NSBitmapImageRep *bitmap(CGPathRef path, NSInteger width, NSInteger height, NSInteger scale, BOOL application) {
    NSBitmapImageRep *rep=[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width*scale pixelsHigh:height*scale bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    rep.size=NSMakeSize(width,height);NSGraphicsContext *gc=[NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext saveGraphicsState];NSGraphicsContext.currentContext=gc;CGContextRef c=gc.CGContext;
    CGContextClearRect(c,CGRectMake(0,0,width*scale,height*scale));
    CGContextSetShouldAntialias(c,true);
    if(application) {
        CGContextSetRGBFillColor(c,0.13,0.14,0.15,1);CGPathRef round=CGPathCreateWithRoundedRect(CGRectMake(width*.045,height*.045,width*.91,height*.91),width*.21,height*.21,NULL);CGContextAddPath(c,round);CGContextFillPath(c);CGPathRelease(round);
        CGFloat s=width/31.0;CGContextTranslateCTM(c,(width-24*s)/2,(height-18*s)/2);CGContextScaleCTM(c,s,s);CGContextSetRGBFillColor(c,1,1,1,1);
    } else CGContextSetRGBFillColor(c,0,0,0,1);
    CGContextAddPath(c,path);CGContextFillPath(c);[NSGraphicsContext restoreGraphicsState];return rep;
}
static void svgElement(void *info,const CGPathElement *e) {
    NSMutableString *s=(__bridge NSMutableString*)info;CGPoint *p=e->points;
    switch(e->type) {
      case kCGPathElementMoveToPoint:[s appendFormat:@"M%.4f %.4f ",p[0].x,p[0].y];break;
      case kCGPathElementAddLineToPoint:[s appendFormat:@"L%.4f %.4f ",p[0].x,p[0].y];break;
      case kCGPathElementAddQuadCurveToPoint:[s appendFormat:@"Q%.4f %.4f %.4f %.4f ",p[0].x,p[0].y,p[1].x,p[1].y];break;
      case kCGPathElementAddCurveToPoint:[s appendFormat:@"C%.4f %.4f %.4f %.4f %.4f %.4f ",p[0].x,p[0].y,p[1].x,p[1].y,p[2].x,p[2].y];break;
      case kCGPathElementCloseSubpath:[s appendString:@"Z "];break;
    }
}
static void save(CGPathRef path,NSString *name) {
    NSBitmapImageRep *one=bitmap(path,24,18,1,NO),*two=bitmap(path,24,18,2,NO);
    NSCAssert([[one representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[out stringByAppendingPathComponent:[name stringByAppendingString:@".png"]] atomically:YES],@"PNG write");
    NSCAssert([[two representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[out stringByAppendingPathComponent:[name stringByAppendingString:@"@2x.png"]] atomically:YES],@"retina write");
    NSData *tiff=[NSBitmapImageRep TIFFRepresentationOfImageRepsInArray:@[one,two]];
    NSCAssert([tiff writeToFile:[out stringByAppendingPathComponent:[name stringByAppendingString:@".tiff"]] atomically:YES],@"TIFF write");
    NSURL *url=[NSURL fileURLWithPath:[out stringByAppendingPathComponent:[name stringByAppendingString:@".pdf"]]];
    CGRect box=CGRectMake(0,0,24,18);CGContextRef c=CGPDFContextCreateWithURL((__bridge CFURLRef)url,&box,NULL);NSCAssert(c,@"PDF context");CGPDFContextBeginPage(c,NULL);CGContextSetRGBFillColor(c,0,0,0,1);CGContextAddPath(c,path);CGContextFillPath(c);CGPDFContextEndPage(c);CGPDFContextClose(c);CGContextRelease(c);
    NSMutableString *data=[NSMutableString new];CGPathApply(path,(__bridge void*)data,svgElement);
    NSString *svg=[NSString stringWithFormat:@"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"18\" viewBox=\"0 0 24 18\"><title>&amp;_ %@</title><path fill=\"#000\" transform=\"matrix(1 0 0 -1 0 18)\" d=\"%@\"/></svg>\n",name,data];
    NSCAssert([svg writeToFile:[out stringByAppendingPathComponent:[name stringByAppendingString:@".svg"]] atomically:YES encoding:NSUTF8StringEncoding error:NULL],@"SVG write");
}
static void preview(void) {
    NSBitmapImageRep *rep=[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:1280 pixelsHigh:440 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];rep.size=NSMakeSize(640,220);
    NSGraphicsContext *gc=[NSGraphicsContext graphicsContextWithBitmapImageRep:rep];[NSGraphicsContext saveGraphicsState];NSGraphicsContext.currentContext=gc;CGContextRef c=gc.CGContext;
    for(int dark=0;dark<2;dark++) {
        CGFloat x=320*dark;CGContextSetRGBFillColor(c,dark?.12:.96,dark?.13:.96,dark?.14:.97,1);CGContextFillRect(c,CGRectMake(x,0,320,220));
        NSColor *fg=dark?NSColor.whiteColor:NSColor.blackColor;
        [(dark?@"Dark appearance":@"Light appearance") drawAtPoint:NSMakePoint(x+24,181) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:17 weight:NSFontWeightSemibold],NSForegroundColorAttributeName:fg}];
        CGPathRef p=mark();
        CGContextSaveGState(c);CGContextSetRGBFillColor(c,dark?1:0,dark?1:0,dark?1:0,1);CGContextTranslateCTM(c,x+43,114);CGContextAddPath(c,p);CGContextFillPath(c);CGContextRestoreGState(c);
        [@"24 × 18 pt" drawAtPoint:NSMakePoint(x+82,117) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:12],NSForegroundColorAttributeName:fg}];
        CGContextSaveGState(c);CGContextSetRGBFillColor(c,dark?1:0,dark?1:0,dark?1:0,1);CGContextTranslateCTM(c,x+36,32);CGContextScaleCTM(c,4,4);CGContextAddPath(c,p);CGContextFillPath(c);CGContextRestoreGState(c);
        [@"4× inspection" drawAtPoint:NSMakePoint(x+157,51) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:12],NSForegroundColorAttributeName:fg}];CGPathRelease(p);
        [@"Template · 1× / 2× + vector PDF" drawAtPoint:NSMakePoint(x+24,12) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:11],NSForegroundColorAttributeName:fg}];
    }
    [NSGraphicsContext restoreGraphicsState];NSCAssert([[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[out stringByAppendingPathComponent:@"preview.png"] atomically:YES],@"preview write");
}
int main(int argc,const char **argv) {@autoreleasepool {
    NSCAssert(argc==3,@"usage output-directory iconset-directory");out=[NSString stringWithUTF8String:argv[1]];NSString *iconset=[NSString stringWithUTF8String:argv[2]];
    [[NSFileManager defaultManager] createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:NULL];[[NSFileManager defaultManager] createDirectoryAtPath:iconset withIntermediateDirectories:YES attributes:nil error:NULL];
    CGPathRef p=mark();save(p,@"QuietTypeTemplate");preview();
    for(NSNumber *n in @[@16,@32,@128,@256,@512])for(int scale=1;scale<=2;scale++){
        NSInteger size=n.integerValue;NSString *name=[NSString stringWithFormat:@"icon_%ldx%ld%@.png",(long)size,(long)size,scale==2?@"@2x":@""];
        NSData *png=[bitmap(p,size,size,scale,YES) representationUsingType:NSBitmapImageFileTypePNG properties:@{}];NSCAssert([png writeToFile:[iconset stringByAppendingPathComponent:name] atomically:YES],@"icns PNG write");
    }
    CGPathRelease(p);
}return 0;}
