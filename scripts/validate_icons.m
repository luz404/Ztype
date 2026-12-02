#import <Cocoa/Cocoa.h>

// Isolated bundle/format verification. Never registers or launches an input source.
static void check(BOOL ok, NSString *message) {
    if (!ok) { fprintf(stderr, "FAIL %s\n", message.UTF8String); exit(1); }
}
int main(int argc, const char **argv) { @autoreleasepool {
    check(argc == 2, @"usage validate_icons isolated-app-bundle");
    NSString *path = [NSString stringWithUTF8String:argv[1]];
    NSBundle *bundle = [NSBundle bundleWithPath:path];
    check(bundle != nil, @"bundle load");
    NSDictionary *info = bundle.infoDictionary;
    check([info[@"CFBundleShortVersionString"] isEqual:@"0.8.0"] && [info[@"CFBundleVersion"] isEqual:@"8"], @"preserve 0.8/build 8");
    check([info[@"TISIconIsTemplate"] boolValue], @"template metadata");
    NSDictionary *modes = info[@"ComponentInputModeDict"][@"tsInputModeListKey"];
    check(modes.count == 1, @"no extra user-visible input modes");
    NSDictionary *mode = modes[@"org.quiettype.inputmethod.QuietType.pinyin"];
    for (NSString *key in @[@"tsInputModeMenuIconFileKey", @"tsInputModeAlternateMenuIconFileKey", @"tsInputModePaletteIconFileKey"]) {
        check([mode[key] isEqual:@"QuietTypeTemplate.tiff"], @"static source has no misleading state badge");
    }
    for (NSString *name in @[@"QuietTypeTemplate"]) {
        NSImage *image = [bundle imageForResource:[name stringByAppendingString:@".tiff"]];
        check(image != nil && NSEqualSizes(image.size, NSMakeSize(24, 18)), @"NSBundle resolves 24x18 pt TIFF");
        NSArray<NSImageRep *> *reps = [NSBitmapImageRep imageRepsWithContentsOfFile:[bundle pathForResource:name ofType:@"tiff"]];
        check(reps.count == 2, @"TIFF contains 1x and 2x reps");
        for (NSUInteger i = 0; i < 2; i++) {
            NSBitmapImageRep *rep = (NSBitmapImageRep *)reps[i];
            check(rep.pixelsWide == 24 * (NSInteger)(i+1) && rep.pixelsHigh == 18 * (NSInteger)(i+1), @"TIFF pixel sizes");
            check(rep.hasAlpha && NSEqualSizes(rep.size, NSMakeSize(24, 18)), @"alpha and logical size");
            NSUInteger ink=0, transparent=0, edgeInk=0;
            for (NSInteger y=0; y<rep.pixelsHigh; y++) for (NSInteger x=0; x<rep.pixelsWide; x++) {
                NSColor *c = [[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                if (c.alphaComponent > .01) {
                    ink++;
                    check(c.redComponent < .01 && c.greenComponent < .01 && c.blueComponent < .01, @"template ink is black");
                    if (x==0 || y==0 || x==rep.pixelsWide-1 || y==rep.pixelsHigh-1) edgeInk++;
                } else transparent++;
            }
            check(ink > 25 && transparent > 25 && edgeInk == 0, [NSString stringWithFormat:@"%@ %lux: nonempty transparent icon with no edge clipping (ink=%lu clear=%lu edge=%lu)", name, (unsigned long)i+1, (unsigned long)ink, (unsigned long)transparent, (unsigned long)edgeInk]);
        }
        NSURL *url = [bundle URLForResource:name withExtension:@"pdf"];
        CGPDFDocumentRef pdf = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
        check(pdf != NULL && CGPDFDocumentGetNumberOfPages(pdf)==1, @"vector PDF readable");
        CGRect bounds = CGPDFPageGetBoxRect(CGPDFDocumentGetPage(pdf, 1), kCGPDFMediaBox);
        check(CGRectEqualToRect(bounds, CGRectMake(0, 0, 24, 18)), @"PDF has matching vector canvas");
        CGPDFDocumentRelease(pdf);
        printf("PASS %s: NSBundle load, 24x18pt TIFF 1x+2x, transparent black ink, no clipping, vector PDF\n", name.UTF8String);
    }
    NSImage *appIcon=[bundle imageForResource:info[@"CFBundleIconFile"]];
    check(appIcon != nil && appIcon.representations.count > 0, @"application ICNS load");
    printf("PASS application ICNS: %lu image reps\n", (unsigned long)appIcon.representations.count);
    printf("PASS plist: 0.8.0/build8, one input mode, plain &_ fallback, template metadata\n");
    printf("NOT TESTED: real SystemUIServer appearance. Single static &_ icon; mode status belongs to the click menu.\n");
} return 0; }
