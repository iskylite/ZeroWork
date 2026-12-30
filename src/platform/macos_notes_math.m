// A narrow native formula drawing boundary. Handles are exact CTLines: both
// measurements and drawing refer to the same fallback fonts and glyph runs.
// No AppKit window, network, files, plugin, or TeX evaluator participate.
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include <math.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    float advance;
    float ascent;
    float descent;
    float ink_min_x;
    float ink_max_x;
    float ink_min_y;
    float ink_max_y;
} ZwMathRunMetrics;

static bool zw_math_valid_rect(CGRect r) {
    return !CGRectIsNull(r) && !CGRectIsInfinite(r) &&
        isfinite(r.origin.x) && isfinite(r.origin.y) && isfinite(r.size.width) && isfinite(r.size.height) &&
        r.size.width > 0 && r.size.height > 0;
}

typedef struct {
    uint32_t key;
    CTFontRef font;
} ZwMathFontCacheEntry;

static pthread_mutex_t zw_math_font_mutex = PTHREAD_MUTEX_INITIALIZER;
static ZwMathFontCacheEntry zw_math_font_cache[32];
static size_t zw_math_font_cache_len = 0;

static CTFontRef zw_math_font(float px, uint8_t face) {
    // Cache system/serif CTFontRef by (quarter-pixel size, face) so formula
    // layout does not recreate CoreText fonts on every symbol run.
    uint32_t qpx = (uint32_t)llroundf(px * 4.0f);
    if (qpx < 4) qpx = 4;
    float qsize = (float)qpx * 0.25f;
    uint32_t key = (qpx << 3) | (uint32_t)(face & 0x7);
    pthread_mutex_lock(&zw_math_font_mutex);
    for (size_t i = 0; i < zw_math_font_cache_len; ++i) {
        if (zw_math_font_cache[i].key == key) {
            CTFontRef hit = zw_math_font_cache[i].font;
            CFRetain(hit);
            pthread_mutex_unlock(&zw_math_font_mutex);
            return hit;
        }
    }
    pthread_mutex_unlock(&zw_math_font_mutex);

    CTFontRef created = NULL;
    if (face == 0 || face == 1) {
        created = CTFontCreateWithName(face == 1 ? CFSTR("TimesNewRomanPS-ItalicMT") : CFSTR("TimesNewRomanPSMT"), qsize, NULL);
    }
    if (!created) {
        CTFontRef base = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, qsize, NULL);
        if (!base) return NULL;
        CTFontSymbolicTraits traits = face == 1 ? kCTFontItalicTrait : face == 3 ? kCTFontBoldTrait : 0;
        if (!traits) {
            created = base;
        } else {
            created = CTFontCreateCopyWithSymbolicTraits(base, qsize, NULL, traits, traits);
            CFRelease(base);
        }
    }
    if (!created) return NULL;

    pthread_mutex_lock(&zw_math_font_mutex);
    bool exists = false;
    for (size_t i = 0; i < zw_math_font_cache_len; ++i) {
        if (zw_math_font_cache[i].key == key) {
            exists = true;
            break;
        }
    }
    if (!exists && zw_math_font_cache_len < 32) {
        CFRetain(created);
        zw_math_font_cache[zw_math_font_cache_len++] = (ZwMathFontCacheEntry){ .key = key, .font = created };
    }
    pthread_mutex_unlock(&zw_math_font_mutex);
    return created;
}

void *zw_notes_math_run_create(const uint8_t *text, size_t len, float px, uint8_t face, ZwMathRunMetrics *out) {
    if (!text || !out || !len || len > 12288 || !isfinite(px) || px < 4 || px > 128 || face > 3) return NULL;
    @autoreleasepool {
        NSString *value = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!value) return NULL;
        CTFontRef font = zw_math_font(px, face);
        if (!font) return NULL;
        NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:value attributes:@{
            (__bridge NSString *)kCTFontAttributeName : (__bridge id)font,
            (__bridge NSString *)kCTForegroundColorFromContextAttributeName : @YES,
        }];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributed);
        CFRelease(font);
        if (!line) return NULL;
        CGFloat ascent = 0, descent = 0;
        double advance = CTLineGetTypographicBounds(line, &ascent, &descent, NULL);
        CGRect path = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
        CGRect image = CTLineGetImageBounds(line, NULL);
        CGRect ink = zw_math_valid_rect(path) ? path : CGRectNull;
        if (zw_math_valid_rect(image)) ink = CGRectIsNull(ink) ? image : CGRectUnion(ink, image);
        if (!isfinite(advance) || !isfinite(ascent) || !isfinite(descent) || advance <= 0 ||
            ascent < 0 || descent < 0 || (ascent + descent <= 0) || !zw_math_valid_rect(ink)) {
            CFRelease(line);
            return NULL;
        }
        // A synthetic notdef glyph is not successful mathematical coverage.
        CFArrayRef runs = CTLineGetGlyphRuns(line);
        for (CFIndex i = 0; i < CFArrayGetCount(runs); ++i) {
            CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, i);
            const CGGlyph *native = CTRunGetGlyphsPtr(run);
            const CFIndex count = CTRunGetGlyphCount(run);
            for (CFIndex j = 0; j < count; ++j) {
                CGGlyph glyph = 0;
                if (native) glyph = native[j];
                else CTRunGetGlyphs(run, CFRangeMake(j, 1), &glyph);
                if (!glyph) {
                    CFRelease(line);
                    return NULL;
                }
            }
        }
        *out = (ZwMathRunMetrics){
            .advance = (float)advance, .ascent = (float)ascent, .descent = (float)descent,
            .ink_min_x = (float)CGRectGetMinX(ink), .ink_max_x = (float)CGRectGetMaxX(ink),
            .ink_min_y = (float)CGRectGetMinY(ink), .ink_max_y = (float)CGRectGetMaxY(ink),
        };
        return (void *)line;
    }
}

void zw_notes_math_run_destroy(void *handle) {
    if (handle) CFRelease((CTLineRef)handle);
}

// Isolated inline text measurement bridge. This does not change the
// formula CTLine constructor or the App's currently compiled paint path.
typedef struct {
    float advance, ascent, descent, leading;
    float ink_min_x, ink_max_x, ink_min_y, ink_max_y;
    uint32_t has_ink;
} ZwInlineTextMetrics;

static CTFontRef zw_inline_text_font(float px, uint8_t face) {
    CTFontUIFontType role = face == 1 ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem;
    CTFontRef base = CTFontCreateUIFontForLanguage(role, px, NULL);
    if (!base || face != 2) return base;
    CTFontRef italic = CTFontCreateCopyWithSymbolicTraits(base, px, NULL, kCTFontItalicTrait, kCTFontItalicTrait);
    CFRelease(base);
    return italic;
}

bool zw_notes_inline_text_has_unsupported_direction(void *handle) {
    if (!handle) return true;
    CFArrayRef runs = CTLineGetGlyphRuns((CTLineRef)handle);
    for (CFIndex i = 0; i < CFArrayGetCount(runs); ++i) {
        CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, i);
        if (CTRunGetStatus(run) & kCTRunStatusRightToLeft) return true;
    }
    return false;
}

void *zw_notes_inline_text_create(
    const uint8_t *text, size_t length, float px, uint8_t face, const void *window_font,
    const uint32_t *utf16, size_t count, float *x, ZwInlineTextMetrics *out, uint8_t *status
) {
    if (!status) return NULL;
    *status = 1;
    if (!text || !length || length > 32768 || !utf16 || count < 2 || count > length + 1 ||
        !x || !out || !isfinite(px) || px < 6 || px > 96 || face > 2) return NULL;
    @autoreleasepool {
        NSString *value = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
        if (!value || utf16[0] || utf16[count - 1] != value.length) return NULL;
        CTFontRef font;
        if (window_font) {
            CTFontRef borrowed = (CTFontRef)window_font;
            if (CFGetTypeID(borrowed) != CTFontGetTypeID()) return NULL;
            // Retain the actual source face and its current variation axes.
            // A fractional layout size is not native font identity.
            font = CTFontGetSize(borrowed) == px ? CFRetain(borrowed) : CTFontCreateCopyWithAttributes(borrowed, px, NULL, NULL);
        } else {
            font = zw_inline_text_font(px, face);
        }
        if (!font) return NULL;
        NSAttributedString *attributes = [[NSAttributedString alloc] initWithString:value attributes:@{
            (__bridge NSString *)kCTFontAttributeName : (__bridge id)font,
            (__bridge NSString *)kCTForegroundColorFromContextAttributeName : @YES,
        }];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributes);
        CFRelease(font);
        if (!line) return NULL;
        if (zw_notes_inline_text_has_unsupported_direction((void *)line)) {
            *status = 2;
            CFRelease(line);
            return NULL;
        }
        CFRange covered = CTLineGetStringRange(line);
        CGFloat asc = 0, desc = 0, leading = 0;
        double advance = CTLineGetTypographicBounds(line, &asc, &desc, &leading);
        if (covered.location != 0 || covered.length != (CFIndex)value.length ||
            !isfinite(advance) || advance < 0 || advance > 32768 ||
            !isfinite(asc) || !isfinite(desc) || !isfinite(leading) || asc < 0 || desc < 0 || asc + desc <= 0) {
            CFRelease(line);
            return NULL;
        }
        CGFloat previous = 0;
        for (size_t i = 0; i < count; ++i) {
            if ((i && utf16[i] <= utf16[i - 1]) || utf16[i] > value.length) {
                CFRelease(line);
                return NULL;
            }
            CGFloat other;
            CGFloat at = CTLineGetOffsetForStringIndex(line, (CFIndex)utf16[i], &other);
            if (!isfinite(at) || !isfinite(other) || fabs(at - other) > 0.02) {
                *status = 2;
                CFRelease(line);
                return NULL;
            }
            if (at < previous || at > advance + 0.02) {
                CFRelease(line);
                return NULL;
            }
            previous = at;
            x[i] = (float)at;
        }
        if (fabs(x[0]) > 0.02 || fabs(x[count - 1] - advance) > 0.02) {
            CFRelease(line);
            return NULL;
        }

        CGRect path = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
        CGRect image = CTLineGetImageBounds(line, NULL);
        CGRect ink = zw_math_valid_rect(path) ? path : CGRectNull;
        if (zw_math_valid_rect(image)) ink = CGRectIsNull(ink) ? image : CGRectUnion(ink, image);
        *out = (ZwInlineTextMetrics){.advance = (float)advance, .ascent = (float)asc, .descent = (float)desc, .leading = (float)leading};
        if (zw_math_valid_rect(ink)) {
            out->has_ink = 1;
            out->ink_min_x = (float)CGRectGetMinX(ink);
            out->ink_max_x = (float)CGRectGetMaxX(ink);
            out->ink_min_y = (float)CGRectGetMinY(ink);
            out->ink_max_y = (float)CGRectGetMaxY(ink);
        }
        *status = 0;
        return (void *)line;
    }
}

// Position the very same CoreText run as the bitmap reference. Refuse
// unsupported native text transforms and color glyphs rather than drawing a
// substituted symbol or re-shaping in the editor renderer.
typedef struct {
    uint32_t verb;
    float coordinates[6];
} ZwMathPathOp;
typedef bool (*ZwMathEmitPathOp)(void *, const ZwMathPathOp *);
typedef struct {
    void *context;
    ZwMathEmitPathOp emit;
    size_t remaining;
    bool okay;
} ZwMathPathSink;

static void zw_math_path_element(void *raw, const CGPathElement *element) {
    ZwMathPathSink *sink = raw;
    if (!sink->okay) return;
    if (!sink->remaining) {
        sink->okay = false;
        return;
    }
    sink->remaining -= 1;
    ZwMathPathOp op = {0};
    size_t points;
    switch (element->type) {
        case kCGPathElementMoveToPoint: op.verb = 0; points = 1; break;
        case kCGPathElementAddLineToPoint: op.verb = 1; points = 1; break;
        case kCGPathElementAddQuadCurveToPoint: op.verb = 2; points = 2; break;
        case kCGPathElementAddCurveToPoint: op.verb = 3; points = 3; break;
        case kCGPathElementCloseSubpath: op.verb = 4; points = 0; break;
        default: sink->okay = false; return;
    }
    for (size_t i = 0; i < points; ++i) {
        const CGPoint point = element->points[i];
        if (!isfinite(point.x) || !isfinite(point.y) || fabs(point.x) > 8192 || fabs(point.y) > 8192) {
            sink->okay = false;
            return;
        }
        op.coordinates[i * 2] = (float)point.x;
        op.coordinates[i * 2 + 1] = (float)point.y;
    }
    sink->okay = sink->emit(sink->context, &op);
}

bool zw_notes_math_run_outline(void *raw, void *context, ZwMathEmitPathOp emit, size_t limit) {
    if (!raw || !emit || !limit || limit > 16384) return false;
    CTLineRef line = (CTLineRef)raw;
    CFArrayRef runs = CTLineGetGlyphRuns(line);
    ZwMathPathSink sink = { .context = context, .emit = emit, .remaining = limit, .okay = true };
    for (CFIndex i = 0; i < CFArrayGetCount(runs); ++i) {
        CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, i);
        CTFontRef font = (CTFontRef)CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
        if (!font || (CTFontGetSymbolicTraits(font) & kCTFontColorGlyphsTrait) ||
                !CGAffineTransformIsIdentity(CTRunGetTextMatrix(run))) return false;
        const CGGlyph *glyphs = CTRunGetGlyphsPtr(run);
        const CGPoint *positions = CTRunGetPositionsPtr(run);
        const CFIndex count = CTRunGetGlyphCount(run);
        for (CFIndex j = 0; j < count; ++j) {
            CGGlyph glyph;
            CGPoint at;
            if (glyphs) glyph = glyphs[j];
            else CTRunGetGlyphs(run, CFRangeMake(j, 1), &glyph);
            if (positions) at = positions[j];
            else CTRunGetPositions(run, CFRangeMake(j, 1), &at);
            if (!glyph || !isfinite(at.x) || !isfinite(at.y)) return false;
            CGAffineTransform translation = CGAffineTransformMakeTranslation(at.x, at.y);
            CGPathRef path = CTFontCreatePathForGlyph(font, glyph, &translation);
            if (!path || CGPathIsEmpty(path)) {
                if (path) CGPathRelease(path);
                CGRect bounds = CTFontGetBoundingRectsForGlyphs(font, kCTFontOrientationHorizontal, &glyph, NULL, 1);
                // Ordinary spaces have no visible outline. Ink without a
                // supported vector, e.g. a color glyph, invalidates the formula.
                if (zw_math_valid_rect(bounds)) return false;
                continue;
            }
            CGPathApply(path, &sink, zw_math_path_element);
            CGPathRelease(path);
            if (!sink.okay) return false;
        }
    }
    return sink.remaining < limit;
}

/// Isolated **memory-only** paint harness for the same measured line handles.
/// The future editor should use a native attachment, not attach this raster.
void *zw_notes_math_fixture_canvas(uint8_t *data, size_t width, size_t height, size_t stride, float scale) {
    if (!data || !width || !height || width > 4096 || height > 4096 || stride != width * 4 ||
        !isfinite(scale) || scale < 1 || scale > 3) return NULL;
    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!sRGB) return NULL;
    CGContextRef ctx = CGBitmapContextCreate(data, width, height, 8, stride, sRGB,
        kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(sRGB);
    if (!ctx) return NULL;
    CGContextScaleCTM(ctx, scale, scale);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsFontSmoothing(ctx, false);
    CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
    CGContextSetTextDrawingMode(ctx, kCGTextFill);
    return (void *)ctx;
}

void zw_notes_math_fixture_canvas_destroy(void *raw) {
    if (raw) CGContextRelease((CGContextRef)raw);
}

void zw_notes_math_fixture_ink(void *raw, float r, float g, float b, float a) {
    CGContextRef ctx = (CGContextRef)raw;
    CGContextSetRGBFillColor(ctx, r, g, b, a);
    CGContextSetRGBStrokeColor(ctx, r, g, b, a);
}

void zw_notes_math_fixture_glyph(void *raw, void *run, float x, float y) {
    CGContextRef ctx = (CGContextRef)raw;
    CGContextSetTextPosition(ctx, x, y);
    CTLineDraw((CTLineRef)run, ctx);
}

void zw_notes_math_fixture_rule(void *raw, float x, float y, float w, float h) {
    CGContextFillRect((CGContextRef)raw, CGRectMake(x, y, w, h));
}

void zw_notes_math_fixture_stroke(void *raw, float x0, float y0, float x1, float y1, float width) {
    CGContextRef ctx = (CGContextRef)raw;
    CGContextSetLineWidth(ctx, width);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, x0, y0);
    CGContextAddLineToPoint(ctx, x1, y1);
    CGContextStrokePath(ctx);
}
