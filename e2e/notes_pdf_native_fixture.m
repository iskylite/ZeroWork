// Test-only in-memory reopen through PDFKit and Quartz. No GUI or files.
#import <Foundation/Foundation.h>
#import <PDFKit/PDFKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct {
    size_t pages, occurrences, pages_with_text, rendered_ink_pixels;
    double width, height, selected_left, selected_right, selected_bottom, selected_top;
    size_t annotations, render_left, render_right, render_min_row, render_max_row, selection_ink_pixels;
    uint8_t markers[125];
    size_t red_pixels, blue_pixels, red_first_row, blue_first_row, blue_last_row;
    size_t image_objects, max_image_edge;
} ZwPdfProbe;

static void zw_pdf_fixture_image(const char *key, CGPDFObjectRef xobject, void *raw) {
    (void)key;
    ZwPdfProbe *out = raw;
    CGPDFStreamRef stream = NULL;
    if (!CGPDFObjectGetValue(xobject, kCGPDFObjectTypeStream, &stream) || !stream) return;
    CGPDFDictionaryRef dict = CGPDFStreamGetDictionary(stream);
    const char *subtype = NULL;
    CGPDFInteger width = 0, height = 0;
    if (!CGPDFDictionaryGetName(dict, "Subtype", &subtype) || strcmp(subtype, "Image") != 0 ||
        !CGPDFDictionaryGetInteger(dict, "Width", &width) || !CGPDFDictionaryGetInteger(dict, "Height", &height)) return;
    out->image_objects++;
    size_t edge = width > height ? (size_t)width : (size_t)height;
    if (edge > out->max_image_edge) out->max_image_edge = edge;
}

size_t zw_notes_pdf_fixture_encode(bool jpeg, size_t width, size_t height, const uint8_t *input,
                                   size_t len, uint8_t *output, size_t capacity) {
    if (width == 0 || height == 0 || width > 2048 || height > 2048 || len != width * height * 4)
        return 0;
    @autoreleasepool {
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CFDataRef bytes = CFDataCreateWithBytesNoCopy(NULL, input, (CFIndex)len, kCFAllocatorNull);
        CGDataProviderRef source = bytes ? CGDataProviderCreateWithCFData(bytes) : NULL;
        CGImageRef image = source && rgb ? CGImageCreate(width, height, 8, 32, width * 4, rgb,
            kCGBitmapByteOrder32Big | (CGBitmapInfo)kCGImageAlphaPremultipliedLast,
            source, NULL, false, kCGRenderingIntentDefault) : NULL;
        CFMutableDataRef encoded = CFDataCreateMutable(NULL, 0);
        CGImageDestinationRef destination = encoded ? CGImageDestinationCreateWithData(encoded,
            jpeg ? CFSTR("public.jpeg") : CFSTR("public.png"), 1, NULL) : NULL;
        size_t written = 0;
        if (image && destination) {
            CGImageDestinationAddImage(destination, image, NULL);
            if (CGImageDestinationFinalize(destination) && (size_t)CFDataGetLength(encoded) <= capacity) {
                written = (size_t)CFDataGetLength(encoded);
                memcpy(output, CFDataGetBytePtr(encoded), written);
            }
        }
        if (destination) CFRelease(destination);
        if (encoded) CFRelease(encoded);
        if (image) CGImageRelease(image);
        if (source) CGDataProviderRelease(source);
        if (bytes) CFRelease(bytes);
        if (rgb) CGColorSpaceRelease(rgb);
        return written;
    }
}

bool zw_notes_pdf_fixture_probe(const uint8_t *data, size_t length, const uint8_t *needle,
                                size_t needle_length, size_t raster_page, ZwPdfProbe *out) {
    if (!data || !length || !out || !needle || !needle_length) return false;
    @autoreleasepool {
        NSData *pdf = [NSData dataWithBytes:data length:length];
        NSString *search = [[NSString alloc] initWithBytes:needle length:needle_length encoding:NSUTF8StringEncoding];
        if (!search || !pdf) return false;
        PDFDocument *document = [[PDFDocument alloc] initWithData:pdf];
        if (!document || document.pageCount == 0 || raster_page >= document.pageCount) return false;
        PDFPage *image_page = [document pageAtIndex:raster_page];
        if (!image_page) return false;
        CGRect box = [image_page boundsForBox:kPDFDisplayBoxMediaBox];
        *out = (ZwPdfProbe){ .pages = document.pageCount, .width = box.size.width, .height = box.size.height,
            .selected_left = box.size.width, .selected_bottom = box.size.height,
            .red_first_row = SIZE_MAX, .blue_first_row = SIZE_MAX };
        CGPDFPageRef page_ref = image_page.pageRef;
        CGPDFDictionaryRef resources = NULL, xobjects = NULL;
        if (page_ref && CGPDFDictionaryGetDictionary(CGPDFPageGetDictionary(page_ref), "Resources", &resources) &&
            CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects))
            CGPDFDictionaryApplyFunction(xobjects, zw_pdf_fixture_image, out);
        CGRect target_selection = CGRectNull;
        const bool inspect_numbered = [search isEqualToString:@"中文分段"];
        NSRegularExpression *markers = inspect_numbered ?
            [NSRegularExpression regularExpressionWithPattern:@"¶p([0-9]{3})·" options:0 error:NULL] : nil;
        for (NSUInteger i = 0; i < document.pageCount; i++) {
            PDFPage *page = [document pageAtIndex:i];
            if (!page) return false;
            out->annotations += page.annotations.count;
            NSString *s = page.string;
            if (!s || s.length == 0) continue;
            out->pages_with_text++;
            if (markers) {
                for (NSTextCheckingResult *match in [markers matchesInString:s options:0 range:NSMakeRange(0, s.length)]) {
                    const NSUInteger marker = (NSUInteger)[[s substringWithRange:[match rangeAtIndex:1]] integerValue];
                    if (marker < 125 && out->markers[marker] < UINT8_MAX) out->markers[marker]++;
                }
            }
            NSRange remainder = NSMakeRange(0, s.length);
            while (remainder.length > 0) {
                NSRange hit = [s rangeOfString:search options:NSLiteralSearch range:remainder];
                if (hit.location == NSNotFound) break;
                PDFSelection *selected = [page selectionForRange:hit];
                if (!selected) return false;
                const CGRect r = [selected boundsForPage:page];
                if (CGRectIsEmpty(r)) return false;
                if (i == raster_page) target_selection = CGRectUnion(target_selection, r);
                out->occurrences++;
                out->selected_left = fmin(out->selected_left, CGRectGetMinX(r));
                out->selected_right = fmax(out->selected_right, CGRectGetMaxX(r));
                out->selected_bottom = fmin(out->selected_bottom, CGRectGetMinY(r));
                out->selected_top = fmax(out->selected_top, CGRectGetMaxY(r));
                const NSUInteger end = NSMaxRange(hit);
                remainder = NSMakeRange(end, s.length - end);
            }
        }
        // Render real PDF commands into one small RGBA buffer; not a mock of
        // how the writer would paint. Keeps the complete fixture off disk.
        size_t width = (size_t)box.size.width, height = (size_t)box.size.height;
        if (width == 0 || height == 0 || width > 1000 || height > 1000) return false;
        uint8_t *rgba = calloc(width * height, 4);
        if (!rgba) return false;
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = rgb ? CGBitmapContextCreate(rgba, width, height, 8, width * 4, rgb,
            kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast) : NULL;
        if (rgb) CGColorSpaceRelease(rgb);
        if (!ctx) { free(rgba); return false; }
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, width, height));
        [image_page drawWithBox:kPDFDisplayBoxMediaBox toContext:ctx];
        CGContextRelease(ctx);
        out->render_left = width;
        out->render_min_row = height;
        for (size_t row = 0; row < height; row++) {
            for (size_t x = 0; x < width; x++) {
                const uint8_t *pixel = rgba + (row * width + x) * 4;
                if (pixel[0] > 190 && pixel[1] < 65 && pixel[2] < 65 && pixel[3] > 210) {
                    out->red_pixels++;
                    if (row < out->red_first_row) out->red_first_row = row;
                }
                if (pixel[2] > 185 && pixel[0] < 80 && pixel[1] < 75 && pixel[3] > 210) {
                    out->blue_pixels++;
                    if (row < out->blue_first_row) out->blue_first_row = row;
                    if (row > out->blue_last_row) out->blue_last_row = row;
                }
                if ((unsigned)pixel[0] + pixel[1] + pixel[2] < 630u && pixel[3] > 210) {
                    out->rendered_ink_pixels++;
                    const CGPoint in_pdf = CGPointMake(x + .5, height - row - .5);
                    if (!CGRectIsNull(target_selection) && CGRectContainsPoint(target_selection, in_pdf))
                        out->selection_ink_pixels++;
                    if (x < out->render_left) out->render_left = x;
                    if (x > out->render_right) out->render_right = x;
                    if (row < out->render_min_row) out->render_min_row = row;
                    if (row > out->render_max_row) out->render_max_row = row;
                }
            }
        }
        free(rgba);
        return true;
    }
}

// Measure horizontal printed ink between the selected numerator/denominator,
// independent of PDF text extraction. Coordinates are PDF points, y-up.
size_t zw_notes_pdf_fixture_longest_rule(const uint8_t *data, size_t length, size_t index,
                                        double x1, double y1, double x2, double y2) {
    if (!data || !length || !isfinite(x1+y1+x2+y2) || x2 <= x1 || y2 <= y1 ||
        x2-x1 > 500 || y2-y1 > 100) return 0;
    @autoreleasepool {
        PDFDocument *doc = [[PDFDocument alloc] initWithData:[NSData dataWithBytesNoCopy:(void *)data length:length freeWhenDone:NO]];
        if (!doc || index >= doc.pageCount) return 0;
        PDFPage *page = [doc pageAtIndex:index];
        const size_t width = (size_t)ceil((x2-x1)*4), height=(size_t)ceil((y2-y1)*4);
        if (!width || !height) return 0;
        uint8_t *bytes = calloc(width*height,4);
        if (!bytes) return 0;
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef cg = rgb ? CGBitmapContextCreate(bytes,width,height,8,width*4,rgb,
            kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast) : NULL;
        if (rgb) CGColorSpaceRelease(rgb);
        size_t longest=0;
        if (cg && page.pageRef) {
            CGContextSetRGBFillColor(cg,1,1,1,1); CGContextFillRect(cg,CGRectMake(0,0,width,height));
            CGContextScaleCTM(cg,4,4); CGContextTranslateCTM(cg,-x1,-y1);
            CGContextDrawPDFPage(cg,page.pageRef);
            for(size_t y=0;y<height;++y) {
                size_t current=0;
                for(size_t x=0;x<width;++x) {
                    const uint8_t *s=bytes+(y*width+x)*4;
                    current=(s[0]+s[1]+s[2]<500 && s[3]>180) ? current+1:0;
                    if(current>longest) longest=current;
                }
            }
        }
        if (cg) CGContextRelease(cg);
        free(bytes);
        return longest/4;
    }
}
