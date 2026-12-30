// A bounded CoreText/Quartz writer for an already parsed Note print plan.
// This translation unit has no path, AppKit window, network, worker or PDF
// action interface. The same CTLines measure and paint selectable vector text.
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <float.h>
#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

typedef struct { size_t start, end; uint8_t face; } ZwPdfSpan;
enum { V_GLYPH, V_RULE, V_STROKE, V_DOTTED, V_HEAD, V_RECT, V_ROUND, V_DIAMOND, V_CIRCLE };
typedef struct { CTLineRef run; float x, y, w, h, a, b; uint8_t kind; } ZwPdfMark;
typedef struct { const ZwPdfMark *marks; size_t count; float width, height, ascent; } ZwPdfVector;
typedef struct { size_t start; const ZwPdfVector *vector; } ZwPdfInline;
typedef struct {
    const uint8_t *rgba;
    size_t rgba_len;
    const uint8_t *caption;
    size_t caption_len;
    uint32_t width, height, print_width, print_height;
} ZwPdfFigure;
typedef struct {
    const uint8_t *text;
    size_t len;
    const ZwPdfSpan *spans;
    size_t span_count;
    const ZwPdfFigure *figure;
    const ZwPdfVector *vector;
    const ZwPdfInline *inlines;
    size_t inline_count;
    uint8_t role, quote_depth, list_depth, marker_bytes;
} ZwPdfBlock;
typedef struct { size_t pages, figures, figure_fallbacks; } ZwPdfOutput;
typedef bool (*ZwPdfSink)(void *, const uint8_t *, size_t);
typedef bool (*ZwPdfCancel)(void *);
enum { OK, INVALID, PAGE_LIMIT, OUTPUT_FAILED, CANCELLED, LAYOUT_FAILED };
enum { BODY, TITLE, H1, H2, H3, CODE, LITERAL, RULE, CAPTION, ROLE_COUNT };
enum { BOLD = 1, ITALIC = 2, MONO = 4, STRIKE = 8, LINK = 16, RAW = 32 };

typedef struct {
    ZwPdfSink output;
    ZwPdfCancel cancel;
    void *owner;
    bool failed, page_open;
    size_t pages, page_limit;
    size_t lines, figures, figure_fallbacks;
    CGContextRef cg;
    CTFontRef fonts[ROLE_COUNT][8];
    CGColorRef colors[4];
    CFNumberRef underline;
    CGColorSpaceRef image_rgb;
    CGRect paper;
    double y;
} ZwPdf;

typedef struct {
    CTTypesetterRef typesetter;
    CFStringRef string;
    CFIndex len;
    double marker_width;
} ZwPrepared;

typedef struct {
    double size, before, after, leading;
} ZwRole;
static const ZwRole zw_roles[ROLE_COUNT] = {
    [BODY] = { 11.2, 4, 5, 2.5 }, [TITLE] = { 29, 0, 17, 2 },
    [H1] = { 21, 13, 5, 3 }, [H2] = { 16.5, 11, 4, 3 }, [H3] = { 13, 9, 3, 3 },
    [CODE] = { 9.8, 5, 6, 2 }, [LITERAL] = { 9.2, 4, 6, 2 },
    [RULE] = { 0, 6, 6, 0 }, [CAPTION] = { 9.2, 0, 0, 1.6 },
};
static const double margin_x = 53;
static const double margin_top = 54;
static const double margin_bottom = 55;
static const double safe_ink_pad = 1.75;

static size_t zw_pdf_data(void *info, const void *bytes, size_t length) {
    ZwPdf *w = info;
    if (w->failed || w->cancel(w->owner)) return 0;
    if (length == 0) return 0;
    if (!w->output(w->owner, bytes, length)) {
        w->failed = true;
        return 0;
    }
    return length;
}

static CTFontRef zw_font(ZwPdf *w, uint8_t role, uint8_t face) {
    const uint8_t traits_only = face & (BOLD | ITALIC | MONO);
    CTFontRef *slot = &w->fonts[role][traits_only];
    if (*slot) return *slot;
    const double size = zw_roles[role].size;
    const bool code = role == CODE || role == LITERAL || (face & MONO);
    const bool bold = (role >= TITLE && role <= H3) || (face & BOLD);
    CTFontRef base = code ? CTFontCreateWithName(CFSTR("Menlo-Regular"), size, NULL) :
        CTFontCreateUIFontForLanguage(bold ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem, size, NULL);
    if (!base) return NULL;
    const CTFontSymbolicTraits symbolic = ((code && bold) ? kCTFontBoldTrait : 0) | ((face & ITALIC) ? kCTFontItalicTrait : 0);
    if (symbolic) {
        CTFontRef variant = CTFontCreateCopyWithSymbolicTraits(base, size, NULL, symbolic, symbolic);
        if (variant) {
            CFRelease(base);
            base = variant;
        }
    }
    *slot = base;
    return base;
}

static bool zw_attr(ZwPdf *w, CFMutableAttributedStringRef attr, CFRange r, uint8_t role, uint8_t face) {
    CTFontRef font = zw_font(w, role, face);
    if (!font) return false;
    CFAttributedStringSetAttribute(attr, r, kCTFontAttributeName, font);
    size_t ink = (face & LINK) ? 2 : (face & RAW) || role == LITERAL || role == CAPTION ? 3 : 0;
    CFAttributedStringSetAttribute(attr, r, kCTForegroundColorAttributeName, w->colors[ink]);
    if (face & LINK) CFAttributedStringSetAttribute(attr, r, kCTUnderlineStyleAttributeName, w->underline);
    if (face & STRIKE) CFAttributedStringSetAttribute(attr, r, CFSTR("ZwNoteStrike"), kCFBooleanTrue);
    return true;
}

// The complete input string must already validate with CFString UTF-8. Count
// only exact byte boundaries, never accidentally style half a surrogate pair.
static bool zw_count_utf16(const uint8_t *s, size_t start, size_t end, size_t len, CFIndex *units) {
    if (end < start || end > len || (end < len && (s[end] & 0xc0u) == 0x80u)) return false;
    for (size_t i = start; i < end; i++) {
        const uint8_t lead = s[i];
        if ((lead & 0xc0u) != 0x80u) *units += lead >= 0xf0u ? 2 : 1;
    }
    return true;
}

static bool zw_valid_vector(const ZwPdfVector *v) {
    if (!v || !v->marks || !v->count || v->count > 4096 || !isfinite(v->width) ||
        !isfinite(v->height) || !isfinite(v->ascent) || v->width <= 0 || v->width > 632 ||
        v->height <= 0 || v->height > 384 || v->ascent < 0 || v->ascent > v->height) return false;
    return true;
}

static CGFloat zw_attachment_width(void *p) { return ((const ZwPdfVector *)p)->width + 2; }
static CGFloat zw_attachment_ascent(void *p) { return ((const ZwPdfVector *)p)->ascent; }
static CGFloat zw_attachment_descent(void *p) {
    const ZwPdfVector *v = p; return v->height - v->ascent;
}

static void zw_vector_draw(ZwPdf *w, const ZwPdfVector *v, double left, double top) {
    CGContextRef c = w->cg;
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, left, top); // vector coordinates are y-down; CoreText remains y-up
    CGContextSetLineJoin(c, kCGLineJoinRound);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetTextMatrix(c, CGAffineTransformIdentity);
    for (size_t i = 0; i < v->count; ++i) {
        if ((i & 63u) == 0 && w->cancel(w->owner)) break; // writer discards the entire partial PDF
        const ZwPdfMark *m = &v->marks[i];
        CGContextSetFillColorWithColor(c, w->colors[0]);
        CGContextSetStrokeColorWithColor(c, w->colors[0]);
        switch (m->kind) {
        case V_GLYPH:
            CGContextSetTextPosition(c, m->x, -m->y);
            CTLineDraw(m->run, c);
            break;
        case V_RULE:
            CGContextFillRect(c, CGRectMake(m->x, -m->y - m->h, m->w, m->h));
            break;
        case V_STROKE: case V_DOTTED: {
            const CGFloat dash[] = {2, 3};
            CGContextSetLineDash(c, 0, m->kind == V_DOTTED ? dash : NULL, m->kind == V_DOTTED ? 2 : 0);
            CGContextSetLineWidth(c, m->a);
            CGContextBeginPath(c);
            CGContextMoveToPoint(c, m->x, -m->y);
            CGContextAddLineToPoint(c, m->w, -m->h);
            CGContextStrokePath(c);
            CGContextSetLineDash(c, 0, NULL, 0);
            break;
        }
        case V_HEAD:
            CGContextBeginPath(c);
            CGContextMoveToPoint(c, m->x, -m->y);
            CGContextAddLineToPoint(c, m->w, -m->h);
            CGContextAddLineToPoint(c, m->a, -m->b);
            CGContextClosePath(c);
            CGContextFillPath(c);
            break;
        default: {
            CGRect r = CGRectMake(m->x, -m->y - m->h, m->w, m->h);
            CGContextBeginPath(c);
            if (m->kind == V_RECT) CGContextAddRect(c, r);
            else if (m->kind == V_CIRCLE) CGContextAddEllipseInRect(c, r);
            else if (m->kind == V_ROUND) {
                CGPathRef outline = CGPathCreateWithRoundedRect(r, 7, 7, NULL);
                if (outline) { CGContextAddPath(c, outline); CGPathRelease(outline); }
            } else {
                const CGFloat mx = CGRectGetMidX(r), my = CGRectGetMidY(r);
                CGContextMoveToPoint(c, mx, CGRectGetMaxY(r));
                CGContextAddLineToPoint(c, CGRectGetMaxX(r), my);
                CGContextAddLineToPoint(c, mx, CGRectGetMinY(r));
                CGContextAddLineToPoint(c, CGRectGetMinX(r), my);
                CGContextClosePath(c);
            }
            CGContextSetRGBFillColor(c, .945, .963, .979, 1);
            CGContextSetRGBStrokeColor(c, .31, .41, .53, 1);
            CGContextSetLineWidth(c, 1.2);
            CGContextDrawPath(c, kCGPathFillStroke);
            break;
        }
        }
    }
    CGContextRestoreGState(c);
}

static void zw_release_prepared(ZwPrepared *p) {
    if (p->typesetter) CFRelease(p->typesetter);
    if (p->string) CFRelease(p->string);
    *p = (ZwPrepared){0};
}

static int zw_prepare(ZwPdf *w, const ZwPdfBlock *b, ZwPrepared *p) {
    if (b->role >= ROLE_COUNT || b->len > 192u * 1024 || b->span_count > b->len || b->marker_bytes > b->len)
        return INVALID;
    if (b->len == 0) return OK;
    p->string = CFStringCreateWithBytes(NULL, b->text, (CFIndex)b->len, kCFStringEncodingUTF8, false);
    if (!p->string) return INVALID;
    p->len = CFStringGetLength(p->string);
    CFMutableAttributedStringRef attr = CFAttributedStringCreateMutable(NULL, 0);
    if (!attr) return OUTPUT_FAILED;
    CFAttributedStringReplaceString(attr, CFRangeMake(0, 0), p->string);
    int result = OK;
    if (!zw_attr(w, attr, CFRangeMake(0, p->len), b->role, 0)) result = LAYOUT_FAILED;
    size_t pos = 0;
    CFIndex units = 0;
    for (size_t i = 0; result == OK && i < b->span_count; i++) {
        if ((i & 1023u) == 0 && w->cancel(w->owner)) { result = CANCELLED; break; }
        const ZwPdfSpan span = b->spans[i];
        if (span.face > 63 || span.start >= span.end ||
            !zw_count_utf16(b->text, pos, span.start, b->len, &units)) { result = INVALID; break; }
        const CFIndex start = units;
        if (!zw_count_utf16(b->text, span.start, span.end, b->len, &units) || units > p->len) { result = INVALID; break; }
        if (!zw_attr(w, attr, CFRangeMake(start, units - start), b->role, span.face)) { result = LAYOUT_FAILED; break; }
        pos = span.end;
    }
    // CoreText owns line breaks even around inline math. Use an inert U+FFFC
    // run delegate for width and vertical metrics. Never draw the placeholder
    // as text (it would leak a missing-glyph box or corrupt PDF selection).
    if (b->inline_count > b->len / 3 || (b->inline_count && !b->inlines)) result = INVALID;
    pos = 0; units = 0;
    for (size_t i = 0; result == OK && i < b->inline_count; ++i) {
        const ZwPdfInline *in = &b->inlines[i];
        if (!zw_valid_vector(in->vector) || in->start > b->len - 3 ||
            b->text[in->start] != 0xef || b->text[in->start+1] != 0xbf || b->text[in->start+2] != 0xbc ||
            !zw_count_utf16(b->text, pos, in->start, b->len, &units)) { result = INVALID; break; }
        const CTRunDelegateCallbacks callbacks = {
            .version = kCTRunDelegateCurrentVersion, .dealloc = NULL, .getAscent = zw_attachment_ascent,
            .getDescent = zw_attachment_descent, .getWidth = zw_attachment_width,
        };
        CTRunDelegateRef delegate = CTRunDelegateCreate(&callbacks, (void *)in->vector);
        if (!delegate) { result = LAYOUT_FAILED; break; }
        CFAttributedStringSetAttribute(attr, CFRangeMake(units, 1), kCTRunDelegateAttributeName, delegate);
        CFRelease(delegate);
        pos = in->start + 3; units++;
    }
    if (result == OK) {
        p->typesetter = CTTypesetterCreateWithAttributedString(attr);
        if (!p->typesetter) result = LAYOUT_FAILED;
    }
    CFRelease(attr);
    if (result != OK || !b->marker_bytes) return result;
    CFIndex marker_units = 0;
    if (!zw_count_utf16(b->text, 0, b->marker_bytes, b->len, &marker_units)) return INVALID;
    CTLineRef marker = CTTypesetterCreateLine(p->typesetter, CFRangeMake(0, marker_units));
    if (!marker) return LAYOUT_FAILED;
    p->marker_width = CTLineGetTypographicBounds(marker, NULL, NULL, NULL);
    CFRelease(marker);
    return isfinite(p->marker_width) && p->marker_width >= 0 && p->marker_width <= 100 ? OK : LAYOUT_FAILED;
}

typedef struct {
    CTLineRef line;
    CFIndex next;
    double ascent, descent, shift_x, scale;
} ZwVisual;

static void zw_unline(ZwVisual *v) {
    if (v->line) CFRelease(v->line);
    *v = (ZwVisual){0};
}

static bool zw_ink(CGRect b) {
    return !CGRectIsNull(b) && !CGRectIsInfinite(b) && !CGRectIsEmpty(b) &&
        isfinite(CGRectGetMinX(b)) && isfinite(CGRectGetMaxX(b)) &&
        isfinite(CGRectGetMinY(b)) && isfinite(CGRectGetMaxY(b));
}

static int zw_visual(ZwPdf *w, const ZwPdfBlock *block, const ZwPrepared *p,
                     CFIndex start, bool blank, double width, ZwVisual *v) {
    v->scale = 1;
    CTFontRef font = zw_font(w, block->role, 0);
    if (!font) return LAYOUT_FAILED;
    v->ascent = CTFontGetAscent(font);
    v->descent = CTFontGetDescent(font);
    if (blank || start == p->len || CFStringGetCharacterAtIndex(p->string, start) == '\n') {
        v->next = start + (start < p->len ? 1 : 0);
        return OK;
    }
    if (width < 95 || !isfinite(width)) return LAYOUT_FAILED;
    // Keep a breathing gap on either side of ink that overhangs the text
    // advance (e.g. negative italic bearing). Huge single Unicode clusters
    // can be safely scaled as a last resort, never broken or silently clipped.
    CFIndex amount = CTTypesetterSuggestLineBreak(p->typesetter, start, width - 2 * safe_ink_pad);
    if (amount < 1)
        amount = CTTypesetterSuggestClusterBreak(p->typesetter, start, width - 2 * safe_ink_pad);
    if (amount < 1 || amount > p->len - start) return LAYOUT_FAILED;
    v->next = start + amount;
    v->line = CTTypesetterCreateLine(p->typesetter, CFRangeMake(start, amount));
    if (!v->line) return LAYOUT_FAILED;
    CGFloat ascent = 0, descent = 0;
    const double advance = CTLineGetTypographicBounds(v->line, &ascent, &descent, NULL);
    if (!isfinite(advance) || !isfinite(ascent) || !isfinite(descent) || advance < 0) return LAYOUT_FAILED;
    CGRect bounds = CTLineGetBoundsWithOptions(v->line, kCTLineBoundsUseGlyphPathBounds);
    CGRect image = CTLineGetImageBounds(v->line, NULL);
    if (zw_ink(image)) bounds = zw_ink(bounds) ? CGRectUnion(bounds, image) : image;
    double ex_left = 0;
    double ex_right = fmax(0, advance - CTLineGetTrailingWhitespaceWidth(v->line));
    v->ascent = fmax(v->ascent, ascent);
    v->descent = fmax(v->descent, descent);
    if (zw_ink(bounds)) {
        ex_left = fmin(ex_left, CGRectGetMinX(bounds));
        ex_right = fmax(ex_right, CGRectGetMaxX(bounds));
        v->ascent = fmax(v->ascent, CGRectGetMaxY(bounds));
        v->descent = fmax(v->descent, -CGRectGetMinY(bounds));
    }
    const double ink_width = ex_right - ex_left;
    const double height = v->ascent + v->descent;
    if (!isfinite(ink_width) || ink_width < 0 || !isfinite(height) || height <= 0) return LAYOUT_FAILED;
    const double max_height = CGRectGetHeight(w->paper) - margin_top - margin_bottom - 34;
    if (ink_width > width - 2 * safe_ink_pad) v->scale = (width - 2 * safe_ink_pad) / ink_width;
    if (height * v->scale > max_height) v->scale = max_height / height;
    if (v->scale < .35) return LAYOUT_FAILED; // too small to read; don't emit a deceptive page
    v->shift_x = safe_ink_pad - ex_left * v->scale;
    return OK;
}

static int zw_footer(ZwPdf *w) {
    char text[32];
    const int n = snprintf(text, sizeof(text), "%zu", w->pages);
    if (n < 1 || n >= (int)sizeof(text)) return OUTPUT_FAILED;
    const ZwPdfBlock block = { .text = (const uint8_t *)text, .len = (size_t)n, .role = LITERAL };
    ZwPrepared prepared = {0};
    int status = zw_prepare(w, &block, &prepared);
    if (status == OK) {
        CTLineRef footer = CTTypesetterCreateLine(prepared.typesetter, CFRangeMake(0, prepared.len));
        if (footer) {
            const double width = CTLineGetTypographicBounds(footer, NULL, NULL, NULL);
            CGContextSetTextMatrix(w->cg, CGAffineTransformIdentity);
            CGContextSetTextPosition(w->cg, (CGRectGetWidth(w->paper) - width) / 2, 26);
            CTLineDraw(footer, w->cg);
            CFRelease(footer);
        } else status = LAYOUT_FAILED;
    }
    zw_release_prepared(&prepared);
    return status;
}

static int zw_page(ZwPdf *w) {
    if (w->pages >= w->page_limit) return PAGE_LIMIT;
    if (w->page_open) {
        int foot = zw_footer(w);
        if (foot != OK) return foot;
        CGPDFContextEndPage(w->cg);
    }
    CGPDFContextBeginPage(w->cg, NULL);
    w->page_open = true;
    w->pages++;
    w->y = CGRectGetHeight(w->paper) - margin_top;
    CGContextSetRGBFillColor(w->cg, 1, 1, 1, 1);
    CGContextFillRect(w->cg, w->paper);
    return w->failed ? OUTPUT_FAILED : OK;
}

static void zw_draw_spans(ZwPdf *w, CTLineRef line, double height) {
    CFArrayRef runs = CTLineGetGlyphRuns(line);
    for (CFIndex i = 0; i < CFArrayGetCount(runs); i++) {
        CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, i);
        CFDictionaryRef attributes = CTRunGetAttributes(run);
        if (!CFDictionaryContainsKey(attributes, CFSTR("ZwNoteStrike"))) continue;
        const CFIndex count = CTRunGetGlyphCount(run);
        if (!count) continue;
        const CGPoint *pos_ptr = CTRunGetPositionsPtr(run);
        const CGSize *adv_ptr = CTRunGetAdvancesPtr(run);
        double left = DBL_MAX, right = -DBL_MAX;
        if (pos_ptr && adv_ptr) {
            for (CFIndex j = 0; j < count; j++) {
                left = fmin(left, fmin(pos_ptr[j].x, pos_ptr[j].x + adv_ptr[j].width));
                right = fmax(right, fmax(pos_ptr[j].x, pos_ptr[j].x + adv_ptr[j].width));
            }
        } else {
            CGPoint stack_pos[64];
            CGSize stack_adv[64];
            for (CFIndex base = 0; base < count; base += 64) {
                CFIndex batch = (count - base < 64) ? (count - base) : 64;
                CFRange r = CFRangeMake(base, batch);
                if (!pos_ptr) CTRunGetPositions(run, r, stack_pos);
                if (!adv_ptr) CTRunGetAdvances(run, r, stack_adv);
                for (CFIndex j = 0; j < batch; j++) {
                    CGPoint pt = pos_ptr ? pos_ptr[base + j] : stack_pos[j];
                    CGSize adv = adv_ptr ? adv_ptr[base + j] : stack_adv[j];
                    left = fmin(left, fmin(pt.x, pt.x + adv.width));
                    right = fmax(right, fmax(pt.x, pt.x + adv.width));
                }
            }
        }
        if (right - left > 0 && right - left < 2000) {
            CGContextSetFillColorWithColor(w->cg, w->colors[0]);
            CGContextFillRect(w->cg, CGRectMake(left, height * .27, right - left, .7));
        }
    }
}

// CTRunDraw preserves the CoreText per-run positions. Draw formulas where
// the exact delegate was placed, without drawing or serializing U+FFFC.
// For plain lines keep CTLineDraw, including its native decorations.
static void zw_contents(ZwPdf *w, CTLineRef line, bool may_have_formulas) {
    CFArrayRef runs = CTLineGetGlyphRuns(line);
    bool embedded = false;
    if (may_have_formulas) for (CFIndex i=0; i<CFArrayGetCount(runs); ++i) {
        CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs,i);
        if (CFDictionaryContainsKey(CTRunGetAttributes(run), kCTRunDelegateAttributeName)) { embedded = true; break; }
    }
    if (!embedded) { CTLineDraw(line, w->cg); return; }
    for (CFIndex i=0; i<CFArrayGetCount(runs); ++i) {
        CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, i);
        CFDictionaryRef attrs = CTRunGetAttributes(run);
        CTRunDelegateRef delegate = (CTRunDelegateRef)CFDictionaryGetValue(attrs, kCTRunDelegateAttributeName);
        if (!CTRunGetGlyphCount(run)) continue;
        CGPoint origin;
        CTRunGetPositions(run, CFRangeMake(0,1), &origin);
        if (delegate) {
            const ZwPdfVector *v = CTRunDelegateGetRefCon(delegate);
            zw_vector_draw(w, v, origin.x + 1, origin.y + v->ascent);
        } else {
            CGContextSetTextPosition(w->cg, 0, 0);
            CTRunDraw(run, w->cg, CFRangeMake(0, 0));
            if (CFDictionaryContainsKey(attrs, kCTUnderlineStyleAttributeName)) {
                const double width = CTRunGetTypographicBounds(run, CFRangeMake(0,0), NULL, NULL, NULL);
                CGContextSetFillColorWithColor(w->cg, w->colors[2]);
                CGContextFillRect(w->cg, CGRectMake(origin.x, origin.y-1.4, width, .65));
            }
        }
    }
}

static int zw_vector_block(ZwPdf *w, const ZwPdfBlock *b) {
    const ZwPdfVector *v = b->vector;
    if (!zw_valid_vector(v)) return INVALID;
    const double left = margin_x + fmin(b->quote_depth,12)*9.0 + fmin(b->list_depth,16)*10.0;
    const double available = CGRectGetWidth(w->paper) - margin_x - left;
    const double scale = fmin(1, available / v->width);
    const double height = v->height * scale + 16;
    if (!isfinite(scale) || scale <= 0) return LAYOUT_FAILED;
    if (w->cancel(w->owner)) return CANCELLED;
    if (w->y - height < margin_bottom) { int s = zw_page(w); if (s != OK) return s; }
    if (w->y - height < margin_bottom) return LAYOUT_FAILED;
    CGContextSaveGState(w->cg);
    CGContextTranslateCTM(w->cg, left + (available-v->width*scale)*.5, w->y-8);
    CGContextScaleCTM(w->cg, scale, scale);
    zw_vector_draw(w, v, 0, 0);
    CGContextRestoreGState(w->cg);
    w->y -= height;
    return w->failed ? OUTPUT_FAILED : OK;
}

static int zw_block(ZwPdf *w, const ZwPdfBlock *b, const ZwPdfBlock *next) {
    if (w->cancel(w->owner)) return CANCELLED;
    ZwPrepared p = {0};
    int result = zw_prepare(w, b, &p);
    if (result != OK) { zw_release_prepared(&p); return result; }
    const ZwRole style = zw_roles[b->role];
    bool first = true;
    CFIndex start = 0;
    const double indent_quote = fmin(b->quote_depth, 12) * 9.0;
    const double indent_list = fmin(b->list_depth, 16) * 10.0;
    const double inset = b->role == CODE || b->role == LITERAL ? 9.0 : 0.0;
    // A heading should retain at least an ordinary line of following content.
    // Give large and fallback-font headings a conservative extra reserve.
    const double keep = b->role >= TITLE && b->role <= H3 && next && next->role < ROLE_COUNT ?
        style.after + zw_roles[next->role].before + 1.65 * zw_roles[next->role].size + 4 : 0;
    while (first || start < p.len) {
        if (++w->lines > 24000) { result = PAGE_LIMIT; break; }
        if (w->cancel(w->owner)) { result = CANCELLED; break; }
        const double hang = first ? 0.0 : p.marker_width;
        const double left = margin_x + indent_quote + indent_list + hang;
        const double right = CGRectGetWidth(w->paper) - margin_x;
        const double before = first ? style.before : 0;
        ZwVisual v = {0};
        if (b->role != RULE)
            result = zw_visual(w, b, &p, start, p.len == 0, right - left - 2 * inset, &v);
        if (result != OK) { zw_unline(&v); break; }
        const double line_height = b->role == RULE ? 2 : (v.ascent + v.descent) * v.scale + style.leading;
        const double need = before + line_height;
        if (w->y - need - keep < margin_bottom && w->y < CGRectGetHeight(w->paper) - margin_top - .5) {
            result = zw_page(w);
            if (result != OK) { zw_unline(&v); break; }
        }
        if (w->y - need < margin_bottom) { zw_unline(&v); result = LAYOUT_FAILED; break; }
        w->y -= before;
        const double bottom = w->y - line_height;
        if (b->quote_depth) {
            CGContextSetFillColorWithColor(w->cg, w->colors[1]);
            CGContextFillRect(w->cg, CGRectMake(margin_x + indent_quote - 7, bottom - 1, 1.4, line_height + 1));
        }
        if (b->role == CODE || b->role == LITERAL) {
            CGContextSetRGBFillColor(w->cg, .949, .961, .978, 1);
            CGContextFillRect(w->cg, CGRectMake(left, bottom, right - left, line_height));
        }
        if (b->role == RULE) {
            CGContextSetFillColorWithColor(w->cg, w->colors[1]);
            CGContextFillRect(w->cg, CGRectMake(left, w->y - 1.2, right - left, .7));
        }
        if (v.line) {
            CGContextSaveGState(w->cg);
            CGContextTranslateCTM(w->cg, left + inset + v.shift_x, w->y - v.ascent * v.scale);
            CGContextScaleCTM(w->cg, v.scale, v.scale);
            CGContextSetTextMatrix(w->cg, CGAffineTransformIdentity);
            CGContextSetTextPosition(w->cg, 0, 0);
            zw_contents(w, v.line, b->inline_count != 0);
            zw_draw_spans(w, v.line, v.ascent);
            CGContextRestoreGState(w->cg);
        }
        w->y = bottom;
        const CFIndex new_pos = v.next;
        zw_unline(&v);
        if (w->failed) { result = OUTPUT_FAILED; break; }
        if (p.len > start && new_pos <= start) { result = LAYOUT_FAILED; break; }
        start = new_pos;
        first = false;
    }
    w->y -= style.after;
    zw_release_prepared(&p);
    return result;
}

static void zw_borrowed_pixels(void *info, const void *data, size_t size) {
    // Zig holds the immutable image lease until after CGPDFContextClose.
    (void)info; (void)data; (void)size;
}

static CGImageRef zw_image(ZwPdf *w, const ZwPdfFigure *f) {
    const size_t width = f->width, height = f->height;
    if (!f->rgba || width == 0 || height == 0 || width > 8192 || height > 8192 ||
        width * height > 12u * 1024 * 1024 || f->rgba_len != width * height * 4 ||
        !f->print_width || !f->print_height || f->print_width > width || f->print_height > height ||
        f->print_width > 1600 || f->print_height > 1600 || f->caption_len > 3 * 768) return NULL;
    if (!w->image_rgb) w->image_rgb = CGColorSpaceCreateDeviceRGB();
    if (!w->image_rgb) return NULL;
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, f->rgba, f->rgba_len, zw_borrowed_pixels);
    if (!provider) return NULL;
    CGBitmapInfo cfg = kCGBitmapByteOrder32Big | (CGBitmapInfo)kCGImageAlphaPremultipliedLast;
    CGImageRef source = CGImageCreate(width, height, 8, 32, width * 4, w->image_rgb, cfg, provider,
                                       NULL, true, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    if (!source) return NULL;
    if (f->print_width == width && f->print_height == height) return source;
    // Raster has already been validated/decoded once by the Note asset store.
    // Bound only the PDF bitmap resource here, without reopening or decoding it.
    const size_t out_w = f->print_width, out_h = f->print_height;
    CGContextRef scratch = CGBitmapContextCreate(NULL, out_w, out_h, 8, out_w * 4, w->image_rgb, cfg);
    CGImageRef result = NULL;
    if (scratch) {
        CGContextSetInterpolationQuality(scratch, kCGInterpolationHigh);
        CGContextDrawImage(scratch, CGRectMake(0, 0, (CGFloat)out_w, (CGFloat)out_h), source);
        result = CGBitmapContextCreateImage(scratch);
        CGContextRelease(scratch);
    }
    CGImageRelease(source);
    return result;
}

static int zw_figure(ZwPdf *w, const ZwPdfFigure *f, bool *placed) {
    *placed = false;
    CGImageRef image = zw_image(w, f);
    if (!image) return OK; // caller prints literal Markdown
    const ZwPdfBlock caption = { .text = f->caption, .len = f->caption_len, .role = CAPTION };
    ZwPrepared p = {0};
    ZwVisual lines[20] = {0};
    size_t used = 0;
    double caption_height = 0;
    int result = zw_prepare(w, &caption, &p);
    const double width = CGRectGetWidth(w->paper) - 2 * margin_x;
    const double before = 9, after = 9, gap = 5;
    for (CFIndex offset = 0; result == OK && offset < p.len;) {
        if (w->cancel(w->owner)) { result = CANCELLED; break; }
        if (used >= sizeof(lines) / sizeof(lines[0])) { result = LAYOUT_FAILED; break; }
        ZwVisual *line = &lines[used++];
        result = zw_visual(w, &caption, &p, offset, false, width, line);
        if (result != OK || line->next <= offset) { result = LAYOUT_FAILED; break; }
        caption_height += (line->ascent + line->descent) * line->scale + zw_roles[CAPTION].leading;
        offset = line->next;
    }
    if (result == OK) {
        const double max_h = fmin(370, CGRectGetHeight(w->paper) - margin_top - margin_bottom -
            before - after - (used ? gap + caption_height : 0));
        const double shrink = fmin(1, fmin(width / f->width, max_h / f->height));
        const double draw_w = f->width * shrink, draw_h = f->height * shrink;
        const double height = before + draw_h + (used ? gap + caption_height : 0) + after;
        if (!isfinite(shrink) || shrink <= 0 || draw_w < 1 || draw_h < 1) result = LAYOUT_FAILED;
        else if (w->y - height < margin_bottom) result = zw_page(w);
        if (result == OK && w->cancel(w->owner)) result = CANCELLED;
        if (result == OK) {
            // Keep the complete image and its selectable caption together;
            // only the decoded raster itself becomes an Image XObject.
            w->y -= before + draw_h;
            const double left = margin_x + (width - draw_w) * .5;
            CGContextSaveGState(w->cg);
            CGContextSetInterpolationQuality(w->cg, kCGInterpolationHigh);
            CGContextDrawImage(w->cg, CGRectMake(left, w->y, draw_w, draw_h), image);
            CGContextRestoreGState(w->cg);
            if (used) w->y -= gap;
            for (size_t i = 0; i < used; i++) {
                const ZwVisual *line = &lines[i];
                if (line->line) {
                    const double advance = CTLineGetTypographicBounds(line->line, NULL, NULL, NULL) -
                        CTLineGetTrailingWhitespaceWidth(line->line);
                    const double centering = fmax(0, (width - fmax(0, advance) * line->scale - 2 * line->shift_x) * .5);
                    CGContextSaveGState(w->cg);
                    CGContextTranslateCTM(w->cg, margin_x + centering + line->shift_x, w->y - line->ascent * line->scale);
                    CGContextScaleCTM(w->cg, line->scale, line->scale);
                    CGContextSetTextMatrix(w->cg, CGAffineTransformIdentity);
                    CGContextSetTextPosition(w->cg, 0, 0);
                    CTLineDraw(line->line, w->cg);
                    CGContextRestoreGState(w->cg);
                }
                w->y -= (line->ascent + line->descent) * line->scale + zw_roles[CAPTION].leading;
            }
            w->y -= after;
            *placed = true;
            if (w->failed) result = OUTPUT_FAILED;
        }
    }
    for (size_t i = 0; i < used; i++) zw_unline(&lines[i]);
    zw_release_prepared(&p);
    CGImageRelease(image);
    return result == LAYOUT_FAILED && !*placed ? OK : result;
}

int zw_notes_pdf_write(const ZwPdfBlock *blocks, size_t count, uint8_t paper, size_t page_limit,
                       void *owner, ZwPdfSink output, ZwPdfCancel cancel, ZwPdfOutput *info) {
    if (!blocks || !count || count > 32768 || !owner || !output || !cancel || !info ||
        paper > 1 || page_limit > 200) return INVALID;
    if (!page_limit) return PAGE_LIMIT;
    if (cancel(owner)) return CANCELLED;
    ZwPdf w = { .owner = owner, .output = output, .cancel = cancel, .page_limit = page_limit,
        .paper = paper == 0 ? CGRectMake(0, 0, 595.276, 841.89) : CGRectMake(0, 0, 612, 792) };
    w.colors[0] = CGColorCreateGenericRGB(.102, .145, .224, 1);
    w.colors[1] = CGColorCreateGenericRGB(.664, .727, .806, 1);
    w.colors[2] = CGColorCreateGenericRGB(.044, .282, .549, 1);
    w.colors[3] = CGColorCreateGenericRGB(.285, .352, .44, 1);
    int style = kCTUnderlineStyleSingle;
    w.underline = CFNumberCreate(NULL, kCFNumberIntType, &style);
    CGDataConsumerCallbacks methods = { .putBytes = zw_pdf_data, .releaseConsumer = NULL };
    CGDataConsumerRef sink = CGDataConsumerCreate(&w, &methods);
    int result = OUTPUT_FAILED;
    if (sink && w.colors[0] && w.colors[1] && w.colors[2] && w.colors[3] && w.underline) {
        w.cg = CGPDFContextCreate(sink, &w.paper, NULL);
        if (w.cg) {
            result = zw_page(&w);
            for (size_t i = 0; result == OK && i < count; i++) {
                const ZwPdfBlock *block = &blocks[i];
                if (block->vector) { result = zw_vector_block(&w, block); continue; }
                if (block->figure) {
                    bool placed = false;
                    result = zw_figure(&w, block->figure, &placed);
                    if (result != OK) break;
                    if (placed) { w.figures++; continue; }
                    w.figure_fallbacks++;
                }
                result = zw_block(&w, block, i + 1 < count ? &blocks[i + 1] : NULL);
            }
            if (w.page_open) {
                if (result == OK) result = zw_footer(&w);
                CGPDFContextEndPage(w.cg);
            }
            CGPDFContextClose(w.cg);
            CGContextRelease(w.cg);
        }
    }
    if (sink) CGDataConsumerRelease(sink);
    for (size_t role = 0; role < ROLE_COUNT; role++)
        for (size_t face = 0; face < 8; face++)
            if (w.fonts[role][face]) CFRelease(w.fonts[role][face]);
    for (size_t i = 0; i < 4; i++) if (w.colors[i]) CGColorRelease(w.colors[i]);
    if (w.underline) CFRelease(w.underline);
    if (w.image_rgb) CGColorSpaceRelease(w.image_rgb);
    if (cancel(owner)) return CANCELLED;
    if (w.failed) return OUTPUT_FAILED;
    if (result == OK) *info = (ZwPdfOutput){ .pages = w.pages, .figures = w.figures, .figure_fallbacks = w.figure_fallbacks };
    return result;
}
