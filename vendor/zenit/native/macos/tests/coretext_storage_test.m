#import "../coretext_bridge.m"
#import <ImageIO/ImageIO.h>
#include <assert.h>

// Measure coverage in glyph coordinates so changes to bitmap padding and bearings
// cannot masquerade as a shift in the rasterized glyph.
static CGPoint rasterizedGlyphCenter(CTFontRef font, CGGlyph glyph, float offsetX, float offsetY) {
    unsigned char *pixels = NULL;
    unsigned int width, height;
    int bearingX, bearingY, advance, isColor;
    assert(coretext_rasterize_glyph_ex((void *)font, glyph, 2.0f, offsetX, offsetY, 0,
                                      &pixels, &width, &height, &bearingX, &bearingY,
                                      &advance, &isColor) == 0);
    assert(pixels && width > 0 && height > 0 && !isColor);
    double coverage = 0, weightedX = 0, weightedY = 0;
    for (unsigned int y = 0; y < height; y++) {
        for (unsigned int x = 0; x < width; x++) {
            const double weight = pixels[y * width + x];
            coverage += weight;
            weightedX += weight * ((double)bearingX + x + 0.5);
            weightedY += weight * ((double)bearingY - y - 0.5);
        }
    }
    coretext_free_bitmap(pixels);
    assert(coverage > 0);
    return CGPointMake(weightedX / coverage, weightedY / coverage);
}

static void testSubpixelRasterization(CTFontRef font) {
    const UniChar character = 'H';
    CGGlyph glyph = 0;
    assert(CTFontGetGlyphsForCharacters(font, &character, &glyph, 1) && glyph);
    const CGPoint origin = rasterizedGlyphCenter(font, glyph, 0.0f, 0.0f);
    const CGPoint offsetX = rasterizedGlyphCenter(font, glyph, 0.5f, 0.0f);
    const CGPoint offsetY = rasterizedGlyphCenter(font, glyph, 0.0f, 0.5f);
    // Allow for CoreGraphics antialiasing while requiring a clear half-pixel shift.
    assert(fabs(offsetX.x - origin.x - 0.5) < 0.15);
    assert(fabs(offsetX.y - origin.y) < 0.15);
    assert(fabs(offsetY.x - origin.x) < 0.15);
    assert(fabs(offsetY.y - origin.y - 0.5) < 0.15);
}

static void testProgrammingLigatures(const char *fontPath) {
    CTFontRef font = (CTFontRef)coretext_create_font_from_path(fontPath, 18);
    assert(font);
    const char *sample = "A🙂x==>y";
    const unsigned int length = (unsigned int)strlen(sample);
    const unsigned int boundaries[] = {0, 1, 5, 6, 7, 8, 9, 10};
    CoreTextShapedGlyph *on = NULL, *off = NULL;
    unsigned int onCount = 0, offCount = 0;
    assert(coretext_shape_text((void *)font, sample, length, &on, &onCount, 0, 1) == 0);
    assert(coretext_shape_text((void *)font, sample, length, &off, &offCount, 0, 0) == 0);
    assert(onCount == 7 && onCount == offCount);

    const char *ascii = "A x==>y";
    unsigned int substitutions = 0;
    float onAdvance = 0, offAdvance = 0;
    for (unsigned int i = 0; i < onCount; i++) {
        assert(on[i].cluster == boundaries[i] && off[i].cluster == boundaries[i]);
        if (i != 1) {
            assert(!on[i].is_fallback_font && !off[i].is_fallback_font);
            assert(off[i].glyph_index == coretext_font_get_glyph_index((void *)font, (unsigned char)ascii[i]));
            if (on[i].glyph_index != off[i].glyph_index) substitutions++;
        }
        onAdvance += on[i].x_advance;
        offAdvance += off[i].x_advance;
        if (on[i].fallback_font_ref) CFRelease(on[i].fallback_font_ref);
        if (off[i].fallback_font_ref) CFRelease(off[i].fallback_font_ref);
    }
    assert(substitutions >= 2 && fabsf(onAdvance - offAdvance) < 0.01f);
    coretext_free_shaped_glyphs(on);
    coretext_free_shaped_glyphs(off);

    CoreTextCaretStop stops[8];
    CoreTextLineMetrics metrics;
    for (int enabled = 0; enabled <= 1; enabled++) {
        assert(coretext_line_caret_stops((void *)font, sample, length, boundaries, 8, stops, &metrics, enabled) == 0);
        assert(fabsf(metrics.width - offAdvance) < 0.01f);
        assert(fabsf(coretext_measure_text_width_with_font((void *)font, sample, length, enabled) - offAdvance) < 0.01f);
        for (unsigned int i = 0; i < 8; i++) {
            assert(stops[i].byte_offset == boundaries[i] && isfinite(stops[i].primary_x));
            if (i > 0) assert(stops[i].primary_x > stops[i - 1].primary_x);
        }
    }
    CFRelease(font);
    puts("PASS: Fira Code programming ligatures toggle glyph substitution and preserve advance and UTF-8 caret offsets");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        CTFontRef font = CTFontCreateWithName(CFSTR("Menlo"), 22, NULL);
        assert(font);
        testSubpixelRasterization(font);
        // Every isolated surrogate projects to exactly one visible replacement unit.
        for (uint32_t unit = 0xd800; unit <= 0xdfff; unit++) {
            char raw[3] = { (char)(0xe0 | (unit >> 12)), (char)(0x80 | ((unit >> 6) & 63)), (char)(0x80 | (unit & 63)) };
            NSString *s = zenitCTStringFromUTF8(raw, 3);
            assert(s && s.length == 1 && [s characterAtIndex:0] == 0xfffd);
        }
        const char *cases[] = { "A\xed\xa0\x80Z", "A\xed\xb0\x80Z", "A\xed\xa0\xbd\xed\xb8\x80Z", "A\xf0\x9f\x98\x80Z", "\xef\xbb\xbf" "A\xed\xa0\x80Z", "\xef\xbb\xbf\xef\xbb\xbf" "A\xed\xa0\x80Z" };
        unsigned int boundaries[][6] = { {0,1,4,5}, {0,1,4,5}, {0,1,7,8}, {0,1,5,6}, {0,3,4,7,8}, {0,3,6,7,10,11} };
        unsigned int counts[] = {4,4,4,4,5,6};
        for (unsigned int c = 0; c < 6; c++) {
            const unsigned int len = (unsigned int)strlen(cases[c]);
            CoreTextShapedGlyph *glyphs = NULL;
            unsigned int count = 0;
            assert(coretext_shape_text((void *)font, cases[c], len, &glyphs, &count, 0, -1) == 0);
            assert(glyphs && count > 0);
            bool sawLast = false;
            for (unsigned int i = 0; i < count; i++) {
                assert(glyphs[i].cluster < len);
                if (glyphs[i].cluster == len - 1) sawLast = true;
            }
            assert(sawLast);
            if (c < 2) assert([zenitCTStringFromUTF8(cases[c], len) isEqualToString:@"A�Z"]);
            coretext_free_shaped_glyphs(glyphs);
            CoreTextCaretStop stops[6];
            CoreTextLineMetrics metrics;
            assert(coretext_line_caret_stops((void *)font, cases[c], len, boundaries[c], counts[c], stops, &metrics, -1) == 0);
            assert(isfinite(metrics.width) && metrics.width > 0);
            for (unsigned int i = 0; i < counts[c]; i++) {
                assert(stops[i].byte_offset == boundaries[c][i]);
                assert(isfinite(stops[i].primary_x));
            }
            assert(fabs(coretext_measure_text_width_with_font((void *)font, cases[c], len, -1) - metrics.width) < 0.01);
            assert(coretext_measure_text_width_utf8(cases[c], len, 22) > 0);
            assert(coretext_measure_text_width_weighted(cases[c], len, 22, 700) > 0);
        }
        const char *invalid[] = { "\xff", "\xed\xa0", "\xc0\x80", "\xf4\x90\x80\x80" };
        for (unsigned int i = 0; i < 4; i++) assert(zenitCTStringFromUTF8(invalid[i], strlen(invalid[i])) == nil);
        if (argc == 3 && strcmp(argv[1], "--ligature-font") == 0) {
            testProgrammingLigatures(argv[2]);
        } else if (argc > 1) {
            CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(NULL, 480, 180, 8, 480 * 4, color, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            assert(ctx);
            CGContextSetRGBFillColor(ctx, 1, 1, 1, 1); CGContextFillRect(ctx, CGRectMake(0,0,480,180));
            for (unsigned int i = 0; i < 5; i++) {
                NSString *text = zenitCTStringFromUTF8(cases[i], strlen(cases[i]));
                CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)createAttributedStringWithPreferredSymbolFallback(text, font, -1));
                CGContextSetTextPosition(ctx, 20, 145 - i * 30); CTLineDraw(line, ctx); CFRelease(line);
            }
            CGImageRef img = CGBitmapContextCreateImage(ctx);
            NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
            assert(dst); CGImageDestinationAddImage(dst, img, NULL); assert(CGImageDestinationFinalize(dst));
            CFRelease(dst); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(color);
        }
        CFRelease(font);
        puts("PASS: 2048 surrogate units; shaping, caret storage offsets, width, BOM, invalid-byte rejection, and X/Y subpixel coverage shifts");
    }
}
