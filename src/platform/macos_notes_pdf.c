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
#include <stdlib.h>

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
    const ZwPdfInline *inlines;
    size_t inline_count;
    uint8_t alignment;
} ZwPdfTableCell;
typedef struct {
    const ZwPdfTableCell *cells;
    size_t row_count, col_count;
    bool has_header;
} ZwPdfTable;
typedef struct {
    const uint8_t *text;
    size_t len;
    const ZwPdfSpan *spans;
    size_t span_count;
    const ZwPdfFigure *figure;
    const ZwPdfVector *vector;
    const ZwPdfTable *table;
    const ZwPdfInline *inlines;
    size_t inline_count;
    const uint8_t *code_lang;
    size_t code_lang_len;
    uint8_t role, quote_depth, list_depth, marker_bytes;
} ZwPdfBlock;
typedef struct { size_t pages, figures, figure_fallbacks; } ZwPdfOutput;
typedef bool (*ZwPdfSink)(void *, const uint8_t *, size_t);
typedef bool (*ZwPdfCancel)(void *);
enum { OK, INVALID, PAGE_LIMIT, OUTPUT_FAILED, CANCELLED, LAYOUT_FAILED };
enum { BODY, TITLE, H1, H2, H3, H4, H5, H6, CODE, LITERAL, RULE, CAPTION, TABLE_HEAD, TABLE_CELL, ROLE_COUNT };
enum { BOLD = 1, ITALIC = 2, MONO = 4, STRIKE = 8, LINK = 16, RAW = 32 };

#define ZW_MAX_OUTLINES 512
typedef struct {
    CFStringRef title;
    uint8_t level;
    size_t page;
    double y;
} ZwOutlineEntry;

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
    CGColorRef syn_colors[5];
    CFNumberRef underline;
    CGColorSpaceRef image_rgb;
    CGRect paper;
    double y;
    ZwOutlineEntry outlines[ZW_MAX_OUTLINES];
    size_t outline_count;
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
    [BODY] = { 10.5, 3.5, 4.5, 3.2 }, [TITLE] = { 23, 0, 12, 2.5 },
    [H1] = { 18.5, 13, 5, 3 }, [H2] = { 15, 11, 4.5, 2.5 }, [H3] = { 12.5, 9, 3.5, 2.5 },
    [H4] = { 11.2, 7.5, 3, 2.2 }, [H5] = { 10.6, 6.5, 2.5, 2.2 }, [H6] = { 10.2, 6.0, 2.5, 2.2 },
    [CODE] = { 9.0, 5, 6, 2.4 }, [LITERAL] = { 8.8, 4.5, 5.5, 2.2 },
    [RULE] = { 0, 6, 6, 0 }, [CAPTION] = { 8.8, 0, 0, 1.8 },
    [TABLE_HEAD] = { 9.0, 0, 0, 1.8 }, [TABLE_CELL] = { 9.0, 0, 0, 1.8 },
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
    if (role == CODE) {
        const uint8_t syn_slot = (face == 1) ? 1 : (face == 4) ? 2 : 0;
        CTFontRef *slot = &w->fonts[role][syn_slot];
        if (*slot) return *slot;
        const double size = zw_roles[role].size;
        CTFontRef base = CTFontCreateWithName(CFSTR("Menlo-Regular"), size, NULL);
        if (!base) return NULL;
        const CTFontSymbolicTraits symbolic = (face == 1) ? kCTFontBoldTrait : (face == 4) ? kCTFontItalicTrait : 0;
        if (symbolic) {
            CTFontRef variant = CTFontCreateCopyWithSymbolicTraits(base, size, NULL, symbolic, symbolic);
            if (variant) { CFRelease(base); base = variant; }
        }
        *slot = base;
        return base;
    }
    const uint8_t traits_only = face & (BOLD | ITALIC | MONO);
    CTFontRef *slot = &w->fonts[role][traits_only];
    if (*slot) return *slot;
    const bool code = role == LITERAL || (face & MONO);
    const bool inline_code = (face & MONO) && role != LITERAL;
    const double size = inline_code ? zw_roles[role].size * 0.88 : zw_roles[role].size;
    const bool bold = (role >= TITLE && role <= H6) || role == TABLE_HEAD || (face & BOLD);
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
    if (role == CODE) {
        CGColorRef col = (face >= 1 && face <= 5 && w->syn_colors[face - 1]) ? w->syn_colors[face - 1] : w->colors[0];
        CFAttributedStringSetAttribute(attr, r, kCTForegroundColorAttributeName, col);
        return true;
    }
    size_t ink = (face & LINK) ? 2 : (face & RAW) || role == LITERAL || role == CAPTION || role == H6 ? 3 : 0;
    CFAttributedStringSetAttribute(attr, r, kCTForegroundColorAttributeName, w->colors[ink]);
    if (face & LINK) CFAttributedStringSetAttribute(attr, r, kCTUnderlineStyleAttributeName, w->underline);
    if (face & STRIKE) CFAttributedStringSetAttribute(attr, r, CFSTR("ZwNoteStrike"), kCFBooleanTrue);
    if ((face & MONO) && role != LITERAL)
        CFAttributedStringSetAttribute(attr, r, CFSTR("ZwNoteCode"), kCFBooleanTrue);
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

static int zw_prepare_ex(ZwPdf *w, const ZwPdfBlock *b, ZwPrepared *p, bool quote_tint) {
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
    if (result == OK && quote_tint)
        CFAttributedStringSetAttribute(attr, CFRangeMake(0, p->len), kCTForegroundColorAttributeName, w->colors[3]);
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
        if (quote_tint && !(span.face & (LINK | RAW)))
            CFAttributedStringSetAttribute(attr, CFRangeMake(start, units - start), kCTForegroundColorAttributeName, w->colors[3]);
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

static int zw_prepare(ZwPdf *w, const ZwPdfBlock *b, ZwPrepared *p) {
    return zw_prepare_ex(w, b, p, b->quote_depth > 0 && b->role == BODY);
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

static int zw_visual_min_w(ZwPdf *w, uint8_t role, const ZwPrepared *p,
                           CFIndex start, bool blank, double width, double min_width, ZwVisual *v) {
    v->scale = 1;
    CTFontRef font = zw_font(w, role, 0);
    if (!font) return LAYOUT_FAILED;
    v->ascent = CTFontGetAscent(font);
    v->descent = CTFontGetDescent(font);
    if (blank || start == p->len || CFStringGetCharacterAtIndex(p->string, start) == '\n') {
        v->next = start + (start < p->len ? 1 : 0);
        return OK;
    }
    if (width < min_width || !isfinite(width)) return LAYOUT_FAILED;
    const double pad = min_width < 50 ? 0.5 : safe_ink_pad;
    const double wrap_w = width - 2 * pad;
    if (wrap_w <= 1) return LAYOUT_FAILED;
    // Keep a breathing gap on either side of ink that overhangs the text
    // advance (e.g. negative italic bearing). Huge single Unicode clusters
    // can be safely scaled as a last resort, never broken or silently clipped.
    CFIndex amount = CTTypesetterSuggestLineBreak(p->typesetter, start, wrap_w);
    if (amount < 1)
        amount = CTTypesetterSuggestClusterBreak(p->typesetter, start, wrap_w);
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
    if (ink_width > wrap_w) v->scale = wrap_w / ink_width;
    if (height * v->scale > max_height) v->scale = max_height / height;
    if (v->scale < .35) return LAYOUT_FAILED; // too small to read; don't emit a deceptive page
    v->shift_x = pad - ex_left * v->scale;
    return OK;
}

static int zw_visual(ZwPdf *w, const ZwPdfBlock *block, const ZwPrepared *p,
                     CFIndex start, bool blank, double width, ZwVisual *v) {
    return zw_visual_min_w(w, block->role, p, start, blank, width, 95.0, v);
}

static int zw_footer(ZwPdf *w) {
    char text[32];
    const int n = snprintf(text, sizeof(text), "%zu", w->pages);
    if (n < 1 || n >= (int)sizeof(text)) return OUTPUT_FAILED;
    const ZwPdfBlock block = { .text = (const uint8_t *)text, .len = (size_t)n, .role = CAPTION };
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

static bool zw_run_span_x(CTRunRef run, double *out_left, double *out_right) {
    const CFIndex count = CTRunGetGlyphCount(run);
    if (!count) return false;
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
    if (right - left <= 0 || right - left >= 2000) return false;
    *out_left = left;
    *out_right = right;
    return true;
}

static void zw_draw_code_pills(ZwPdf *w, CTLineRef line, double ascent, double descent) {
    CFArrayRef runs = CTLineGetGlyphRuns(line);
    const CFIndex n = CFArrayGetCount(runs);
    bool has_pill = false;
    double pill_left = 0, pill_right = 0;
    const double y_bot = -fmin(descent, 2.2) - 0.8;
    const double y_h = fmin(ascent, 9.2) + fmin(descent, 2.2) + 1.6;
    CGContextSetRGBFillColor(w->cg, .937, .953, .973, 1);
    for (CFIndex i = 0; i <= n; i++) {
        bool is_code = false;
        double l = 0, r = 0;
        if (i < n) {
            CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, i);
            CFDictionaryRef attrs = CTRunGetAttributes(run);
            is_code = CFDictionaryContainsKey(attrs, CFSTR("ZwNoteCode")) && zw_run_span_x(run, &l, &r);
        }
        if (is_code && has_pill && l <= pill_right + 1.0) {
            pill_right = fmax(pill_right, r);
        } else {
            if (has_pill) {
                CGRect rect = CGRectMake(pill_left - 1.5, y_bot, (pill_right - pill_left) + 3.0, y_h);
                CGPathRef path = CGPathCreateWithRoundedRect(rect, 2.2, 2.2, NULL);
                if (path) {
                    CGContextBeginPath(w->cg);
                    CGContextAddPath(w->cg, path);
                    CGContextFillPath(w->cg);
                    CGPathRelease(path);
                }
            }
            if (is_code) {
                has_pill = true;
                pill_left = l;
                pill_right = r;
            } else {
                has_pill = false;
            }
        }
    }
}

static void zw_draw_spans(ZwPdf *w, CTLineRef line, double height) {
    CFArrayRef runs = CTLineGetGlyphRuns(line);
    for (CFIndex i = 0; i < CFArrayGetCount(runs); i++) {
        CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, i);
        CFDictionaryRef attributes = CTRunGetAttributes(run);
        if (!CFDictionaryContainsKey(attributes, CFSTR("ZwNoteStrike"))) continue;
        double left = 0, right = 0;
        if (zw_run_span_x(run, &left, &right)) {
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
    ZwRole style = zw_roles[b->role];
    if (b->list_depth > 0 && b->role == BODY) {
        style.before = 1.5;
        style.after = 2.5;
    }
    const bool is_code_box = (b->role == CODE || b->role == LITERAL);
    const bool is_quote = (b->quote_depth > 0 && !is_code_box && b->role != RULE);
    bool first = true;
    bool open_code_top = is_code_box;
    CFIndex start = 0;
    const double indent_quote = fmin(b->quote_depth, 12) * 9.0;
    const double indent_list = fmin(b->list_depth, 16) * 10.0;
    const double inset = is_code_box ? 10.0 : (is_quote ? 10.0 : 0.0);
    const double code_pad_y = is_code_box ? 6.0 : 0.0;
    // A heading should retain at least an ordinary line of following content.
    // Give large and fallback-font headings a conservative extra reserve.
    double keep = 0;
    if (b->role >= TITLE && b->role <= H6 && next) {
        if (next->table) {
            keep = style.after + 68.0;
        } else if (next->role < ROLE_COUNT) {
            keep = style.after + zw_roles[next->role].before + 1.65 * zw_roles[next->role].size + 4;
        }
    }
    bool recorded_outline = false;
    while (first || start < p.len) {
        if (++w->lines > 24000) { result = PAGE_LIMIT; break; }
        if (w->cancel(w->owner)) { result = CANCELLED; break; }
        const double hang = first ? 0.0 : p.marker_width;
        const double box_left = margin_x + indent_quote + indent_list;
        const double left = box_left + hang;
        const double right = CGRectGetWidth(w->paper) - margin_x;
        const double before = first ? style.before : 0;
        ZwVisual v = {0};
        if (b->role != RULE)
            result = zw_visual(w, b, &p, start, p.len == 0, right - left - 2 * inset, &v);
        if (result != OK) { zw_unline(&v); break; }
        const bool last_line = (b->role == RULE) || (v.next >= p.len);
        const double line_height = b->role == RULE ? 2 : (v.ascent + v.descent) * v.scale + style.leading;
        const double pad_top = open_code_top ? code_pad_y : 0.0;
        const double pad_bot = (is_code_box && last_line) ? code_pad_y : 0.0;
        const double need = before + pad_top + line_height + pad_bot;
        if (w->y - need - keep < margin_bottom && w->y < CGRectGetHeight(w->paper) - margin_top - .5) {
            result = zw_page(w);
            if (result != OK) { zw_unline(&v); break; }
            if (is_code_box) open_code_top = true;
        }
        if (w->y - need < margin_bottom) { zw_unline(&v); result = LAYOUT_FAILED; break; }
        const double eff_pad_top = open_code_top ? code_pad_y : 0.0;
        const double eff_pad_bot = (is_code_box && last_line) ? code_pad_y : 0.0;
        // Peek ahead: if next line of this code block won't fit, close bottom padding here.
        bool close_code_bot = is_code_box && last_line;
        if (is_code_box && !last_line) {
            if (w->y - (before + eff_pad_top + line_height + line_height + code_pad_y) < margin_bottom)
                close_code_bot = true;
        }
        const double draw_pad_bot = close_code_bot ? code_pad_y : eff_pad_bot;
        w->y -= before;
        const double bg_top = w->y;
        const double text_top = bg_top - eff_pad_top;
        const double bottom = text_top - line_height;
        const double bg_bot = bottom - draw_pad_bot;
        if (!recorded_outline && first && p.string && w->outline_count < ZW_MAX_OUTLINES &&
            (b->role == H1 || b->role == H2 || b->role == H3)) {
            w->outlines[w->outline_count++] = (ZwOutlineEntry){
                .title = (CFStringRef)CFRetain(p.string),
                .level = (uint8_t)(b->role - H1 + 1),
                .page = w->pages,
                .y = bg_top,
            };
            recorded_outline = true;
        }
        if (is_quote) {
            CGContextSetRGBFillColor(w->cg, .969, .976, .984, 1);
            CGContextFillRect(w->cg, CGRectMake(box_left, bg_bot - 1.5, right - box_left, (bg_top - bg_bot) + 3.0));
            CGContextSetRGBFillColor(w->cg, .58, .65, .74, 1);
            CGContextFillRect(w->cg, CGRectMake(box_left, bg_bot - 1.5, 2.5, (bg_top - bg_bot) + 3.0));
        } else if (b->quote_depth) {
            CGContextSetRGBFillColor(w->cg, .58, .65, .74, 1);
            CGContextFillRect(w->cg, CGRectMake(margin_x + indent_quote - 7, bg_bot - 1, 2.0, (bg_top - bg_bot) + 1));
        }
        if (is_code_box) {
            const double bw = right - box_left;
            const double bh = bg_top - bg_bot;
            CGContextSetRGBFillColor(w->cg, .949, .961, .978, 1);
            CGContextFillRect(w->cg, CGRectMake(box_left, bg_bot, bw, bh));
            CGContextSetRGBStrokeColor(w->cg, .84, .88, .92, 1);
            CGContextSetLineWidth(w->cg, 0.5);
            CGContextBeginPath(w->cg);
            CGContextMoveToPoint(w->cg, box_left, bg_bot);
            CGContextAddLineToPoint(w->cg, box_left, bg_top);
            CGContextMoveToPoint(w->cg, right, bg_bot);
            CGContextAddLineToPoint(w->cg, right, bg_top);
            if (open_code_top) {
                CGContextMoveToPoint(w->cg, box_left, bg_top);
                CGContextAddLineToPoint(w->cg, right, bg_top);
            }
            if (close_code_bot) {
                CGContextMoveToPoint(w->cg, box_left, bg_bot);
                CGContextAddLineToPoint(w->cg, right, bg_bot);
            }
            CGContextStrokePath(w->cg);
            if (b->role == CODE && first && b->code_lang && b->code_lang_len > 0 && b->code_lang_len <= 24) {
                CFStringRef badge_str = CFStringCreateWithBytes(NULL, b->code_lang, (CFIndex)b->code_lang_len, kCFStringEncodingUTF8, false);
                CTFontRef badge_font = zw_font(w, CAPTION, 0);
                if (badge_str && badge_font) {
                    CGColorRef badge_color = CGColorCreateGenericRGB(.392, .455, .545, 1);
                    CFMutableAttributedStringRef ba = CFAttributedStringCreateMutable(NULL, 0);
                    if (ba && badge_color) {
                        CFAttributedStringReplaceString(ba, CFRangeMake(0, 0), badge_str);
                        CFRange br = CFRangeMake(0, CFStringGetLength(badge_str));
                        CFAttributedStringSetAttribute(ba, br, kCTFontAttributeName, badge_font);
                        CFAttributedStringSetAttribute(ba, br, kCTForegroundColorAttributeName, badge_color);
                        CTLineRef bline = CTLineCreateWithAttributedString(ba);
                        if (bline) {
                            double bw_txt = CTLineGetTypographicBounds(bline, NULL, NULL, NULL);
                            CGContextSaveGState(w->cg);
                            CGContextSetTextMatrix(w->cg, CGAffineTransformIdentity);
                            CGContextSetTextPosition(w->cg, right - 8.0 - bw_txt, bg_top - 11.0);
                            CTLineDraw(bline, w->cg);
                            CGContextRestoreGState(w->cg);
                            CFRelease(bline);
                        }
                    }
                    if (ba) CFRelease(ba);
                    if (badge_color) CGColorRelease(badge_color);
                }
                if (badge_str) CFRelease(badge_str);
            }
        }
        if (b->role == RULE) {
            CGContextSetFillColorWithColor(w->cg, w->colors[1]);
            CGContextFillRect(w->cg, CGRectMake(left, w->y - 1.2, right - left, .7));
        }
        if (v.line) {
            CGContextSaveGState(w->cg);
            CGContextTranslateCTM(w->cg, left + inset + v.shift_x, text_top - v.ascent * v.scale);
            CGContextScaleCTM(w->cg, v.scale, v.scale);
            CGContextSetTextMatrix(w->cg, CGAffineTransformIdentity);
            CGContextSetTextPosition(w->cg, 0, 0);
            if (!is_code_box) zw_draw_code_pills(w, v.line, v.ascent, v.descent);
            zw_contents(w, v.line, b->inline_count != 0);
            zw_draw_spans(w, v.line, v.ascent);
            CGContextRestoreGState(w->cg);
        }
        w->y = bg_bot;
        open_code_top = close_code_bot && !last_line;
        const CFIndex new_pos = v.next;
        zw_unline(&v);
        if (w->failed) { result = OUTPUT_FAILED; break; }
        if (p.len > start && new_pos <= start) { result = LAYOUT_FAILED; break; }
        start = new_pos;
        first = false;
    }
    if (b->role == TITLE) {
        const double left = margin_x + indent_quote + indent_list;
        const double right = CGRectGetWidth(w->paper) - margin_x;
        CGContextSetRGBFillColor(w->cg, .796, .835, .882, 1);
        CGContextFillRect(w->cg, CGRectMake(left, w->y - 4.0, right - left, 0.75));
    } else if (b->role == H2) {
        const double left = margin_x + indent_quote + indent_list;
        const double right = CGRectGetWidth(w->paper) - margin_x;
        CGContextSetRGBFillColor(w->cg, .886, .910, .941, 1);
        CGContextFillRect(w->cg, CGRectMake(left, w->y - 2.0, right - left, 0.5));
    }
    w->y -= style.after;
    zw_release_prepared(&p);
    return result;
}

typedef struct {
    ZwVisual *lines;
    size_t count;
    size_t cap;
    double height;
} ZwCellWrap;

static void zw_cell_wrap_free(ZwCellWrap *cw) {
    if (cw->lines) {
        for (size_t i = 0; i < cw->count; i++) zw_unline(&cw->lines[i]);
        free(cw->lines);
    }
    *cw = (ZwCellWrap){0};
}

static int zw_cell_wrap(ZwPdf *w, uint8_t role, const ZwPrepared *p, double inner_w, ZwCellWrap *cw) {
    *cw = (ZwCellWrap){0};
    CTFontRef font = zw_font(w, role, 0);
    if (!font) return LAYOUT_FAILED;
    const double leading = zw_roles[role].leading;
    const double empty_h = CTFontGetAscent(font) + CTFontGetDescent(font) + leading;
    if (p->len == 0) {
        cw->height = empty_h;
        return OK;
    }
    CFIndex start = 0;
    while (start < p->len) {
        if (w->cancel(w->owner)) { zw_cell_wrap_free(cw); return CANCELLED; }
        if (cw->count >= 200) { zw_cell_wrap_free(cw); return LAYOUT_FAILED; }
        if (cw->count == cw->cap) {
            size_t new_cap = cw->cap ? cw->cap * 2 : 4;
            ZwVisual *nl = realloc(cw->lines, new_cap * sizeof(ZwVisual));
            if (!nl) { zw_cell_wrap_free(cw); return OUTPUT_FAILED; }
            cw->lines = nl;
            cw->cap = new_cap;
        }
        ZwVisual *v = &cw->lines[cw->count];
        *v = (ZwVisual){0};
        int st = zw_visual_min_w(w, role, p, start, false, inner_w, 16.0, v);
        if (st != OK || v->next <= start) { zw_unline(v); zw_cell_wrap_free(cw); return st == OK ? LAYOUT_FAILED : st; }
        cw->height += (v->ascent + v->descent) * v->scale + leading;
        cw->count++;
        start = v->next;
    }
    return OK;
}

static bool zw_is_cjk_break(UniChar u) {
    return (u >= 0x2E80 && u <= 0x9FFF) || (u >= 0xF900 && u <= 0xFAFF) ||
        (u >= 0x3000 && u <= 0x303F) || (u >= 0xFF00 && u <= 0xFFEF);
}

static double zw_measure_range_width(const ZwPrepared *p, CFIndex start, CFIndex len) {
    if (len <= 0) return 0;
    CTLineRef line = CTTypesetterCreateLine(p->typesetter, CFRangeMake(start, len));
    if (!line) return 0;
    double adv = CTLineGetTypographicBounds(line, NULL, NULL, NULL) -
        CTLineGetTrailingWhitespaceWidth(line);
    CFRelease(line);
    return isfinite(adv) && adv > 0 ? adv : 0;
}

static double zw_cell_min_content_width(const ZwPrepared *p, bool is_header) {
    if (!p->typesetter || p->len == 0) return 0;
    double best = 0;
    CFIndex i = 0;
    while (i < p->len) {
        while (i < p->len) {
            UniChar u = CFStringGetCharacterAtIndex(p->string, i);
            if (u != ' ' && u != '\t' && u != '\n' && u != '\r') break;
            i++;
        }
        CFIndex run_start = i;
        while (i < p->len) {
            UniChar u = CFStringGetCharacterAtIndex(p->string, i);
            if (u == ' ' || u == '\t' || u == '\n' || u == '\r') break;
            i++;
        }
        CFIndex run_end = i;
        if (run_end <= run_start) continue;
        if (is_header && (run_end - run_start) <= 4) {
            double w = zw_measure_range_width(p, run_start, run_end - run_start);
            if (w > best) best = w;
            continue;
        }
        CFIndex tok_start = run_start;
        for (CFIndex j = run_start; j < run_end; j++) {
            UniChar u = CFStringGetCharacterAtIndex(p->string, j);
            if (zw_is_cjk_break(u)) {
                if (j > tok_start) {
                    double w = zw_measure_range_width(p, tok_start, j - tok_start);
                    if (w > best) best = w;
                }
                double cw = zw_measure_range_width(p, j, 1);
                if (cw > best) best = cw;
                tok_start = j + 1;
            }
        }
        if (run_end > tok_start) {
            double w = zw_measure_range_width(p, tok_start, run_end - tok_start);
            if (w > best) best = w;
        }
    }
    return best;
}

static double zw_cell_natural_width(const ZwPrepared *p) {
    if (!p->typesetter || p->len == 0) return 0;
    double best = 0;
    CFIndex start = 0;
    while (start < p->len) {
        CFIndex end = start;
        while (end < p->len && CFStringGetCharacterAtIndex(p->string, end) != '\n') end++;
        if (end > start) {
            CTLineRef line = CTTypesetterCreateLine(p->typesetter, CFRangeMake(start, end - start));
            if (line) {
                double adv = CTLineGetTypographicBounds(line, NULL, NULL, NULL) -
                    CTLineGetTrailingWhitespaceWidth(line);
                if (isfinite(adv) && adv > best) best = adv;
                CFRelease(line);
            }
        }
        start = end + 1;
    }
    return best;
}

static void zw_table_draw_row_slice(ZwPdf *w, const ZwPdfTable *t, size_t r, double left,
                                    const double *col_w, const ZwCellWrap *wraps,
                                    const size_t *offsets, const size_t *counts,
                                    double row_h, double pad_x, double pad_y, bool is_header) {
    const size_t cols = t->col_count;
    double sum_w = 0;
    for (size_t c = 0; c < cols; c++) sum_w += col_w[c];
    const double top = w->y;
    const double bot = top - row_h;

    if (is_header) {
        CGContextSetRGBFillColor(w->cg, .941, .957, .976, 1); // #F0F4F9
        CGContextFillRect(w->cg, CGRectMake(left, bot, sum_w, row_h));
    } else if (((t->has_header ? r - 1 : r) & 1u) == 1u) {
        CGContextSetRGBFillColor(w->cg, .980, .984, .992, 1); // #FAFBFD
        CGContextFillRect(w->cg, CGRectMake(left, bot, sum_w, row_h));
    }

    double cx = left;
    const uint8_t role = is_header ? TABLE_HEAD : TABLE_CELL;
    const double leading = zw_roles[role].leading;
    for (size_t c = 0; c < cols; c++) {
        const ZwPdfTableCell *cell = &t->cells[r * cols + c];
        const ZwCellWrap *cw = &wraps[c];
        const size_t off = offsets ? offsets[c] : 0;
        const size_t cnt = counts ? counts[c] : cw->count;
        const double inner_w = fmax(1.0, col_w[c] - 2 * pad_x);
        const size_t end = (off + cnt < cw->count) ? (off + cnt) : cw->count;
        double cell_h = 0.0;
        for (size_t i = off; i < end; i++) {
            const ZwVisual *v = &cw->lines[i];
            cell_h += (v->ascent + v->descent) * v->scale;
            if (i + 1 < end) cell_h += leading;
        }
        const double inner_h = fmax(0.0, row_h - 2.0 * pad_y);
        const double vy = (end > off && inner_h > cell_h) ? (inner_h - cell_h) * 0.5 : 0.0;
        double ly = top - pad_y - vy;
        for (size_t i = off; i < end; i++) {
            const ZwVisual *v = &cw->lines[i];
            if (v->line) {
                double lw = (CTLineGetTypographicBounds(v->line, NULL, NULL, NULL) -
                    CTLineGetTrailingWhitespaceWidth(v->line)) * v->scale;
                double ax = 0;
                if (cell->alignment == 1) ax = fmax(0.0, (inner_w - lw - 2 * v->shift_x) * 0.5);
                else if (cell->alignment == 2) ax = fmax(0.0, inner_w - lw - 2 * v->shift_x);
                CGContextSaveGState(w->cg);
                CGContextTranslateCTM(w->cg, cx + pad_x + ax + v->shift_x, ly - v->ascent * v->scale);
                CGContextScaleCTM(w->cg, v->scale, v->scale);
                CGContextSetTextMatrix(w->cg, CGAffineTransformIdentity);
                CGContextSetTextPosition(w->cg, 0, 0);
                zw_draw_code_pills(w, v->line, v->ascent, v->descent);
                zw_contents(w, v->line, cell->inline_count != 0);
                zw_draw_spans(w, v->line, v->ascent);
                CGContextRestoreGState(w->cg);
            }
            ly -= (v->ascent + v->descent) * v->scale + leading;
        }
        cx += col_w[c];
    }

    // Crisp table grid borders
    CGContextSetRGBStrokeColor(w->cg, .820, .859, .902, 1); // #D1DBE6
    CGContextSetLineWidth(w->cg, 0.5);
    CGContextBeginPath(w->cg);
    CGContextMoveToPoint(w->cg, left, top);
    CGContextAddLineToPoint(w->cg, left + sum_w, top);
    cx = left;
    for (size_t c = 0; c <= cols; c++) {
        CGContextMoveToPoint(w->cg, cx, bot);
        CGContextAddLineToPoint(w->cg, cx, top);
        if (c < cols) cx += col_w[c];
    }
    if (!is_header) {
        CGContextMoveToPoint(w->cg, left, bot);
        CGContextAddLineToPoint(w->cg, left + sum_w, bot);
    }
    CGContextStrokePath(w->cg);
    if (is_header) {
        CGContextSetRGBStrokeColor(w->cg, .722, .773, .839, 1); // #B8C5D6
        CGContextSetLineWidth(w->cg, 1.0);
        CGContextBeginPath(w->cg);
        CGContextMoveToPoint(w->cg, left, bot);
        CGContextAddLineToPoint(w->cg, left + sum_w, bot);
        CGContextStrokePath(w->cg);
    }
    w->y = bot;
}

static void zw_table_draw_row(ZwPdf *w, const ZwPdfTable *t, size_t r, double left,
                              const double *col_w, const ZwCellWrap *wraps,
                              double row_h, double pad_x, double pad_y, bool is_header) {
    zw_table_draw_row_slice(w, t, r, left, col_w, wraps, NULL, NULL, row_h, pad_x, pad_y, is_header);
}

static int zw_table(ZwPdf *w, const ZwPdfBlock *b) {
    const ZwPdfTable *t = b->table;
    if (!t || !t->cells || t->row_count == 0 || t->row_count > 8192 ||
        t->col_count == 0 || t->col_count > 16 || t->row_count * t->col_count > 8192)
        return INVALID;
    if (w->cancel(w->owner)) return CANCELLED;

    const size_t rows = t->row_count;
    const size_t cols = t->col_count;
    const size_t total = rows * cols;
    const double indent_quote = fmin(b->quote_depth, 12) * 9.0;
    const double indent_list = fmin(b->list_depth, 16) * 10.0;
    const double left = margin_x + indent_quote + indent_list;
    const double right = CGRectGetWidth(w->paper) - margin_x;
    const double table_width = right - left;
    if (table_width < 60) return LAYOUT_FAILED;

    const double pad_x = (cols >= 9) ? 3.0 : (cols >= 6 ? 3.5 : 7.0);
    const double pad_y_head = 5.0;
    const double pad_y_body = 4.2;

    ZwPrepared *preps = calloc(total, sizeof(ZwPrepared));
    double *nat_w = calloc(cols, sizeof(double));
    double *col_w = calloc(cols, sizeof(double));
    bool *locked = calloc(cols, sizeof(bool));
    double *min_w = calloc(cols, sizeof(double));
    ZwCellWrap *head_wraps = calloc(cols, sizeof(ZwCellWrap));
    ZwCellWrap *row_wraps = calloc(cols, sizeof(ZwCellWrap));
    int result = (preps && nat_w && col_w && locked && min_w && head_wraps && row_wraps) ? OK : OUTPUT_FAILED;

    for (size_t i = 0; result == OK && i < total; i++) {
        if ((i & 63u) == 0 && w->cancel(w->owner)) { result = CANCELLED; break; }
        const size_t r = i / cols;
        const uint8_t role = (t->has_header && r == 0) ? TABLE_HEAD : TABLE_CELL;
        const ZwPdfTableCell *cell = &t->cells[i];
        const ZwPdfBlock cb = {
            .text = cell->text, .len = cell->len,
            .spans = cell->spans, .span_count = cell->span_count,
            .inlines = cell->inlines, .inline_count = cell->inline_count,
            .role = role,
        };
        result = zw_prepare_ex(w, &cb, &preps[i], false);
    }

    if (result == OK) {
        double sum_nat = 0;
        for (size_t c = 0; c < cols; c++) {
            double best = 0;
            for (size_t r = 0; r < rows; r++) {
                double nw = zw_cell_natural_width(&preps[r * cols + c]);
                if (nw > best) best = nw;
            }
            nat_w[c] = fmax(22.0, best + 2 * pad_x + 1.5);
            sum_nat += nat_w[c];
        }
        if (sum_nat <= table_width) {
            if (sum_nat > 0) {
                double used = 0;
                for (size_t c = 0; c < cols; c++) {
                    if (c + 1 == cols) {
                        col_w[c] = fmax(nat_w[c], table_width - used);
                    } else {
                        col_w[c] = table_width * (nat_w[c] / sum_nat);
                        used += col_w[c];
                    }
                }
            } else {
                const double eq = table_width / (double)cols;
                for (size_t c = 0; c < cols; c++) col_w[c] = eq;
            }
        } else {
            double sum_min = 0;
            const double max_min_cap = fmax(42.0, table_width * 0.28);
            for (size_t c = 0; c < cols; c++) {
                double min_c_best = 0;
                for (size_t r = 0; r < rows; r++) {
                    double mw = zw_cell_min_content_width(&preps[r * cols + c], t->has_header && r == 0);
                    if (mw > min_c_best) min_c_best = mw;
                }
                double floor_w = fmax(24.0, min_c_best + 2 * pad_x + 1.5);
                min_w[c] = fmin(nat_w[c], fmin(floor_w, max_min_cap));
                sum_min += min_w[c];
            }
            if (sum_min >= table_width) {
                const double s = table_width / sum_min;
                for (size_t c = 0; c < cols; c++) col_w[c] = min_w[c] * s;
            } else {
                for (size_t c = 0; c < cols; c++) {
                    col_w[c] = min_w[c];
                    locked[c] = (col_w[c] >= nat_w[c] - 0.01);
                }
                double rem_w = table_width - sum_min;
                for (size_t iter = 0; iter < cols && rem_w > 0.01; iter++) {
                    double sum_wt = 0;
                    for (size_t c = 0; c < cols; c++) {
                        if (locked[c]) continue;
                        double need = nat_w[c] - col_w[c];
                        if (need > 0.01) sum_wt += pow(need, 0.72);
                    }
                    if (sum_wt <= 0) break;
                    bool clamped = false;
                    double used = 0;
                    for (size_t c = 0; c < cols; c++) {
                        if (locked[c]) continue;
                        double need = nat_w[c] - col_w[c];
                        if (need <= 0.01) { locked[c] = true; continue; }
                        double share = rem_w * (pow(need, 0.72) / sum_wt);
                        if (share >= need - 0.01) {
                            col_w[c] = nat_w[c];
                            locked[c] = true;
                            used += need;
                            clamped = true;
                        }
                    }
                    if (clamped) {
                        rem_w = fmax(0.0, rem_w - used);
                        continue;
                    }
                    for (size_t c = 0; c < cols; c++) {
                        if (locked[c]) continue;
                        double need = nat_w[c] - col_w[c];
                        if (need > 0.01) col_w[c] += rem_w * (pow(need, 0.72) / sum_wt);
                    }
                    break;
                }
            }
        }
    }

    double head_h = 0;
    if (result == OK && t->has_header) {
        for (size_t c = 0; result == OK && c < cols; c++) {
            const double inner_w = fmax(16.0, col_w[c] - 2 * pad_x);
            result = zw_cell_wrap(w, TABLE_HEAD, &preps[c], inner_w, &head_wraps[c]);
            if (result == OK && head_wraps[c].height > head_h) head_h = head_wraps[c].height;
        }
        head_h += 2 * pad_y_head;
    }

    if (result == OK) {
        const double before_gap = 5.0;
        const size_t first_body = t->has_header ? 1 : 0;
        double first_body_h = 0;
        if (first_body < rows) {
            for (size_t c = 0; result == OK && c < cols; c++) {
                const double inner_w = fmax(16.0, col_w[c] - 2 * pad_x);
                result = zw_cell_wrap(w, TABLE_CELL, &preps[first_body * cols + c], inner_w, &row_wraps[c]);
                if (result == OK && row_wraps[c].height > first_body_h) first_body_h = row_wraps[c].height;
            }
            first_body_h += 2 * pad_y_body;
        }
        if (result == OK) {
            const double initial_need = before_gap + (t->has_header ? head_h : 0) + first_body_h;
            const double page_top = CGRectGetHeight(w->paper) - margin_top - 0.5;
            if (w->y - initial_need < margin_bottom && w->y < page_top)
                result = zw_page(w);
            else
                w->y -= before_gap;
        }
        if (result == OK && t->has_header) {
            zw_table_draw_row(w, t, 0, left, col_w, head_wraps, head_h, pad_x, pad_y_head, true);
        }
        for (size_t r = first_body; result == OK && r < rows; r++) {
            double row_h = 0;
            if (r == first_body) {
                row_h = first_body_h;
            } else {
                for (size_t c = 0; result == OK && c < cols; c++) {
                    zw_cell_wrap_free(&row_wraps[c]);
                    const double inner_w = fmax(16.0, col_w[c] - 2 * pad_x);
                    result = zw_cell_wrap(w, TABLE_CELL, &preps[r * cols + c], inner_w, &row_wraps[c]);
                    if (result == OK && row_wraps[c].height > row_h) row_h = row_wraps[c].height;
                }
                row_h += 2 * pad_y_body;
            }
            if (result != OK) break;
            const double max_body_h = CGRectGetHeight(w->paper) - margin_top - margin_bottom - (t->has_header ? head_h : 0);
            if (row_h <= max_body_h) {
                if (w->y - row_h < margin_bottom) {
                    result = zw_page(w);
                    if (result != OK) break;
                    if (t->has_header)
                        zw_table_draw_row(w, t, 0, left, col_w, head_wraps, head_h, pad_x, pad_y_head, true);
                }
                if (w->y - row_h < margin_bottom) { result = LAYOUT_FAILED; break; }
                zw_table_draw_row(w, t, r, left, col_w, row_wraps, row_h, pad_x, pad_y_body, false);
                if (w->failed) { result = OUTPUT_FAILED; break; }
            } else {
                // Split an oversized row cleanly across pages by line slices.
                size_t offsets[16] = {0};
                size_t counts[16] = {0};
                const double leading = zw_roles[TABLE_CELL].leading;
                for (;;) {
                    bool any_left = false;
                    for (size_t c = 0; c < cols; c++) if (offsets[c] < row_wraps[c].count) any_left = true;
                    if (!any_left) break;
                    double avail = w->y - margin_bottom - 2 * pad_y_body;
                    if (avail < 20.0) {
                        result = zw_page(w);
                        if (result != OK) break;
                        if (t->has_header)
                            zw_table_draw_row(w, t, 0, left, col_w, head_wraps, head_h, pad_x, pad_y_head, true);
                        avail = w->y - margin_bottom - 2 * pad_y_body;
                    }
                    double slice_h = 0;
                    for (size_t c = 0; c < cols; c++) {
                        double ch = 0;
                        size_t cnt = 0;
                        for (size_t i = offsets[c]; i < row_wraps[c].count; i++) {
                            double lh = (row_wraps[c].lines[i].ascent + row_wraps[c].lines[i].descent) * row_wraps[c].lines[i].scale + leading;
                            if (cnt > 0 && ch + lh > avail) break;
                            ch += lh;
                            cnt++;
                        }
                        counts[c] = cnt;
                        if (ch > slice_h) slice_h = ch;
                    }
                    const double draw_h = slice_h + 2 * pad_y_body;
                    zw_table_draw_row_slice(w, t, r, left, col_w, row_wraps, offsets, counts, draw_h, pad_x, pad_y_body, false);
                    for (size_t c = 0; c < cols; c++) offsets[c] += counts[c];
                    if (w->failed) { result = OUTPUT_FAILED; break; }
                    any_left = false;
                    for (size_t c = 0; c < cols; c++) if (offsets[c] < row_wraps[c].count) any_left = true;
                    if (any_left) {
                        result = zw_page(w);
                        if (result != OK) break;
                        if (t->has_header)
                            zw_table_draw_row(w, t, 0, left, col_w, head_wraps, head_h, pad_x, pad_y_head, true);
                    }
                }
            }
        }
        if (result == OK) w->y -= 7.0;
    }

    if (head_wraps) { for (size_t c = 0; c < cols; c++) zw_cell_wrap_free(&head_wraps[c]); free(head_wraps); }
    if (row_wraps) { for (size_t c = 0; c < cols; c++) zw_cell_wrap_free(&row_wraps[c]); free(row_wraps); }
    if (preps) { for (size_t i = 0; i < total; i++) zw_release_prepared(&preps[i]); free(preps); }
    free(nat_w);
    free(col_w);
    free(locked);
    free(min_w);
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

static CFDictionaryRef zw_build_outline_node(const ZwOutlineEntry *entries, size_t count, size_t *idx, uint8_t parent_level) {
    CFMutableArrayRef children = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    if (!children) return NULL;
    while (*idx < count && entries[*idx].level > parent_level) {
        const ZwOutlineEntry *e = &entries[*idx];
        (*idx)++;
        CFMutableDictionaryRef dict = CFDictionaryCreateMutable(NULL, 4, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (!dict) break;
        CFDictionarySetValue(dict, kCGPDFOutlineTitle, e->title);
        int page_num = (int)e->page;
        CFNumberRef pnum = CFNumberCreate(NULL, kCFNumberIntType, &page_num);
        if (pnum) {
            CFDictionarySetValue(dict, kCGPDFOutlineDestination, pnum);
            CFRelease(pnum);
        }
        CFDictionaryRef rect = CGRectCreateDictionaryRepresentation(CGRectMake(margin_x, e->y, 0, 0));
        if (rect) {
            CFDictionarySetValue(dict, kCGPDFOutlineDestinationRect, rect);
            CFRelease(rect);
        }
        if (*idx < count && entries[*idx].level > e->level) {
            CFDictionaryRef sub = zw_build_outline_node(entries, count, idx, e->level);
            if (sub) {
                CFArrayRef sub_children = CFDictionaryGetValue(sub, kCGPDFOutlineChildren);
                if (sub_children && CFArrayGetCount(sub_children) > 0)
                    CFDictionarySetValue(dict, kCGPDFOutlineChildren, sub_children);
                CFRelease(sub);
            }
        }
        CFArrayAppendValue(children, dict);
        CFRelease(dict);
    }
    CFMutableDictionaryRef node = CFDictionaryCreateMutable(NULL, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (node) CFDictionarySetValue(node, kCGPDFOutlineChildren, children);
    CFRelease(children);
    return node;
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
    w.syn_colors[0] = CGColorCreateGenericRGB(.427, .157, .851, 1); // keyword #6D28D9
    w.syn_colors[1] = CGColorCreateGenericRGB(.059, .463, .431, 1); // string  #0F766E
    w.syn_colors[2] = CGColorCreateGenericRGB(.706, .325, .035, 1); // number  #B45309
    w.syn_colors[3] = CGColorCreateGenericRGB(.392, .455, .545, 1); // comment #64748B
    w.syn_colors[4] = CGColorCreateGenericRGB(.012, .412, .631, 1); // literal #0369A1
    int style = kCTUnderlineStyleSingle;
    w.underline = CFNumberCreate(NULL, kCFNumberIntType, &style);
    CGDataConsumerCallbacks methods = { .putBytes = zw_pdf_data, .releaseConsumer = NULL };
    CGDataConsumerRef sink = CGDataConsumerCreate(&w, &methods);
    int result = OUTPUT_FAILED;
    if (sink && w.colors[0] && w.colors[1] && w.colors[2] && w.colors[3] && w.underline) {
        CFMutableDictionaryRef aux = CFDictionaryCreateMutable(NULL, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (aux) {
            CFDictionarySetValue(aux, kCGPDFContextCreator, CFSTR("ZeroWork"));
            if (blocks[0].role == TITLE && blocks[0].len > 0) {
                CFStringRef title_ref = CFStringCreateWithBytes(NULL, blocks[0].text, (CFIndex)blocks[0].len, kCFStringEncodingUTF8, false);
                if (title_ref) {
                    CFDictionarySetValue(aux, kCGPDFContextTitle, title_ref);
                    CFRelease(title_ref);
                }
            }
        }
        w.cg = CGPDFContextCreate(sink, &w.paper, aux);
        if (aux) CFRelease(aux);
        if (w.cg) {
            result = zw_page(&w);
            for (size_t i = 0; result == OK && i < count; i++) {
                const ZwPdfBlock *block = &blocks[i];
                if (block->vector) { result = zw_vector_block(&w, block); continue; }
                if (block->table) { result = zw_table(&w, block); continue; }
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
            if (result == OK && w.outline_count > 0) {
                size_t root_idx = 0;
                CFDictionaryRef outline_root = zw_build_outline_node(w.outlines, w.outline_count, &root_idx, 0);
                if (outline_root) {
                    CGPDFContextSetOutline(w.cg, outline_root);
                    CFRelease(outline_root);
                }
            }
            CGPDFContextClose(w.cg);
            CGContextRelease(w.cg);
        }
    }
    if (sink) CGDataConsumerRelease(sink);
    for (size_t i = 0; i < w.outline_count; i++) if (w.outlines[i].title) CFRelease(w.outlines[i].title);
    for (size_t role = 0; role < ROLE_COUNT; role++)
        for (size_t face = 0; face < 8; face++)
            if (w.fonts[role][face]) CFRelease(w.fonts[role][face]);
    for (size_t i = 0; i < 4; i++) if (w.colors[i]) CGColorRelease(w.colors[i]);
    for (size_t i = 0; i < 5; i++) if (w.syn_colors[i]) CGColorRelease(w.syn_colors[i]);
    if (w.underline) CFRelease(w.underline);
    if (w.image_rgb) CGColorSpaceRelease(w.image_rgb);
    if (cancel(owner)) return CANCELLED;
    if (w.failed) return OUTPUT_FAILED;
    if (result == OK) *info = (ZwPdfOutput){ .pages = w.pages, .figures = w.figures, .figure_fallbacks = w.figure_fallbacks };
    return result;
}
