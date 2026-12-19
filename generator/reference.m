/**
 * reference.m: CoreText's own renders, for the renderer to reproduce.
 *
 * Build: clang -O2 -fobjc-arc -framework Foundation -framework CoreText
 *        -framework CoreGraphics -o reference reference.m
 * Run:   ./reference ../reference
 *
 * The output directory gets manifest.jsonl, masks/<case>.mask (8-bit
 * coverage) and sheets/<case>.rgba (8-bit sRGB with alpha); the three are
 * removed first when they are already there. A manifest record says what
 * CoreText was asked to draw and which file holds the result. Outlines and
 * positions come from CoreText as well, so the renderer replays CoreText's own
 * input: a record of kind "outline" holds one glyph's outline at one size.
 *
 * Fonts are read from ~/Library/Fonts. Coordinates are device pixels, y up;
 * pixel files are tightly packed, rows top-down.
 */

#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/utsname.h>

#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

/** Pixels kept free around the glyphs of a case. */
static const int kMargin = 2;

static NSString *const kSansFile = @"GoogleSans-VariableFont_GRAD,opsz,wght.ttf";
static NSString *const kCodeFile = @"GoogleSansCode-VariableFont_MONO,wght.ttf";

/** The glyphs of the main matrix: every band of the hinter and every kind of curve. */
static NSString *const kGlyphs = @"HogxhyR8q";

/**
 * Sizes of the main matrix: whole sizes 7 to 18 for the hinter, fractional
 * ones for every number of subpixel steps, and two large ones.
 */
static const double kSizes[] = {6.5, 7,  8,  8.25, 9,    10,   11, 12,   13, 14,
                                15,  16, 17, 18,   12.5, 14.5, 20, 24.5, 32, 48};

/** Sizes either side of every threshold where the number of pen steps changes. */
static const double kThresholds[] = {8.332, 8.333, 100.0 / 9.0, 100.0 / 6.0, 100.0 / 3.0};

/** The inks of the masks: black, and one per bucket of the dilation. */
static const double kBlack[3] = {0, 0, 0};
static const double kWhite[3] = {1, 1, 1};
static const double kGrey[3] = {0.7, 0.7, 0.7};
static const double kGreen[3] = {0, 1, 0};
static const double kBlue[3] = {0, 0, 1};

static NSString *gOut = nil;
static NSMutableArray<NSString *> *gLines = nil;
static NSMutableSet<NSString *> *gFonts = nil;
static NSMutableSet<NSString *> *gMetrics = nil;
static NSMutableDictionary<NSString *, NSArray *> *gOutlines = nil;
static NSMutableDictionary<NSString *, NSValue *> *gBoxes = nil;

/** Stops the generator with a message on stderr. */
static void die(const char *msg) {
  fprintf(stderr, "reference: %s\n", msg);
  exit(1);
}

/** The four-character tag of an OpenType axis, as a number. */
static uint32_t tag4(const char *s) {
  return ((uint32_t)(unsigned char)s[0] << 24) | ((uint32_t)(unsigned char)s[1] << 16) |
         ((uint32_t)(unsigned char)s[2] << 8) | (uint32_t)(unsigned char)s[3];
}

/** The path of one of the font files the reference is drawn with. */
static NSString *fontFile(NSString *name) {
  return [NSHomeDirectory()
      stringByAppendingPathComponent:[@"Library/Fonts/" stringByAppendingString:name]];
}

/** A font file at one variation location (axis tag -> user coordinate). */
static NSDictionary *fontSpec(NSString *id, NSString *file, NSDictionary *variation) {
  return @{@"id" : id, @"file" : file, @"variation" : variation};
}

/** A CTFont of `file` at `size` points, at `variation` (axis tag -> number). */
static CTFontRef makeFont(NSString *file, CGFloat size,
                          NSDictionary<NSNumber *, NSNumber *> *variation) {
  NSURL *url = [NSURL fileURLWithPath:fontFile(file)];
  NSArray *descs =
      CFBridgingRelease(CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url));
  if (descs.count == 0) die("no font descriptors for the file");
  CTFontDescriptorRef base = (__bridge CTFontDescriptorRef)descs[0];
  CTFontRef font = CTFontCreateWithFontDescriptor(base, size, NULL);
  if (variation) {
    NSDictionary *attrs = @{(__bridge NSString *)kCTFontVariationAttribute : variation};
    CTFontDescriptorRef vd = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
    CTFontRef copy = CTFontCreateCopyWithAttributes(font, size, NULL, vd);
    CFRelease(vd);
    CFRelease(font);
    font = copy;
  }
  return font;
}

/** The glyph of a character; stops the generator when the font has none. */
static CGGlyph glyphFor(CTFontRef font, unichar ch) {
  CGGlyph g = 0;
  if (!CTFontGetGlyphsForCharacters(font, &ch, &g, 1)) die("character not in the font");
  return g;
}

/** A big-endian unsigned 16-bit value at `at`. */
static uint16_t be16(const uint8_t *bytes, size_t at) {
  return (uint16_t)((bytes[at] << 8) | bytes[at + 1]);
}

/** The `head` table of a font file; stops the generator when the file has none. */
static NSData *headTable(NSString *file) {
  NSData *data = [NSData dataWithContentsOfFile:fontFile(file)];
  if (!data) die("font file not readable");
  const uint8_t *bytes = data.bytes;
  size_t count = be16(bytes, 4);
  for (size_t i = 0; i < count; i++) {
    const uint8_t *record = bytes + 12 + i * 16;
    if (memcmp(record, "head", 4) != 0) continue;
    size_t offset = ((size_t)record[8] << 24) | ((size_t)record[9] << 16) |
                    ((size_t)record[10] << 8) | record[11];
    size_t length = ((size_t)record[12] << 24) | ((size_t)record[13] << 16) |
                    ((size_t)record[14] << 8) | record[15];
    return [data subdataWithRange:NSMakeRange(offset, length)];
  }
  die("no head table");
  return nil;
}

/** `head.unitsPerEm`. */
static double headUnitsPerEm(NSData *head) { return be16(head.bytes, 18); }

/** `head.yMax`, the top of the font bounding box. */
static double headYMax(NSData *head) { return (int16_t)be16(head.bytes, 42); }

typedef NS_ENUM(NSInteger, CanvasKind) {
  CanvasAlpha8,
  CanvasSRGB8,
};

typedef struct {
  CGContextRef ctx;
  int w, h;
  CanvasKind kind;
} Canvas;

/** A bitmap context of `kind`, `w` by `h` pixels. */
static Canvas makeCanvas(int w, int h, CanvasKind kind) {
  Canvas c = {NULL, w, h, kind};
  CGColorSpaceRef cs = NULL;
  CGBitmapInfo info = (CGBitmapInfo)kCGImageAlphaOnly;
  if (kind == CanvasSRGB8) {
    cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    info = (CGBitmapInfo)kCGImageAlphaPremultipliedLast;
  }
  c.ctx = CGBitmapContextCreate(NULL, (size_t)w, (size_t)h, 8, 0, cs, info);
  CGColorSpaceRelease(cs);
  if (!c.ctx) die("CGBitmapContextCreate failed");
  return c;
}

static void freeCanvas(Canvas c) { CGContextRelease(c.ctx); }

/**
 * Sets the text flags of a context: font smoothing, and subpixel quantization
 * of the pen. Antialiasing and subpixel positioning stay on.
 */
static void applyFlags(CGContextRef ctx, bool smooth, bool quantize) {
  CGContextSetAllowsAntialiasing(ctx, true);
  CGContextSetShouldAntialias(ctx, true);
  CGContextSetAllowsFontSmoothing(ctx, smooth);
  CGContextSetShouldSmoothFonts(ctx, smooth);
  CGContextSetAllowsFontSubpixelPositioning(ctx, true);
  CGContextSetShouldSubpixelPositionFonts(ctx, true);
  CGContextSetAllowsFontSubpixelQuantization(ctx, quantize);
  CGContextSetShouldSubpixelQuantizeFonts(ctx, quantize);
}

/** Sets the fill colour to an sRGB colour. */
static void fill(CGContextRef ctx, double r, double g, double b) {
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGFloat comps[4] = {(CGFloat)r, (CGFloat)g, (CGFloat)b, 1.0};
  CGColorRef color = CGColorCreate(cs, comps);
  CGContextSetFillColorWithColor(ctx, color);
  CGColorRelease(color);
  CGColorSpaceRelease(cs);
}

/** Fills the whole canvas with an sRGB colour. */
static void paintBackground(Canvas c, const double *rgb) {
  fill(c.ctx, rgb[0], rgb[1], rgb[2]);
  CGContextFillRect(c.ctx, CGRectMake(0, 0, c.w, c.h));
}

/** Writes the canvas's pixels to `name` in the output directory, rows top-down. */
static void writePixels(Canvas c, NSString *name) {
  size_t stride = CGBitmapContextGetBytesPerRow(c.ctx);
  size_t width = (size_t)c.w * (CGBitmapContextGetBitsPerPixel(c.ctx) / 8);
  const uint8_t *base = CGBitmapContextGetData(c.ctx);
  NSMutableData *packed = [NSMutableData dataWithLength:width * (size_t)c.h];

  for (int y = 0; y < c.h; y++) {
    memcpy(packed.mutableBytes + width * (size_t)y, base + stride * (size_t)y, width);
  }

  NSString *path = [gOut stringByAppendingPathComponent:name];
  if (![packed writeToFile:path atomically:YES]) die("write failed");
}

/**
 * A double as a decimal string with enough digits to read it back exactly.
 * The manifest keeps every fraction as such a string: it round-trips through
 * a correct parser, and CoreText's own JSON reader is off by one ulp on some
 * of the values CoreText produces.
 */
static NSString *num(double v) {
  NSString *text = [NSString stringWithFormat:@"%.17g", v];
  if (strtod(text.UTF8String, NULL) != v) die("a number does not survive its decimal form");
  return text;
}

/** Adds a record to the manifest as one line of JSON, keys sorted. */
static void emit(NSDictionary *record) {
  NSError *error = nil;
  NSData *json = [NSJSONSerialization dataWithJSONObject:record
                                                 options:NSJSONWritingSortedKeys
                                                   error:&error];
  if (!json) die(error.localizedDescription.UTF8String);
  [gLines addObject:[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]];
}

/** The outline of `glyph` as element lists, nil when the glyph has none. */
static NSArray *outlineOf(CTFontRef font, CGGlyph glyph, CGRect *box) {
  CGPathRef path = CTFontCreatePathForGlyph(font, glyph, NULL);
  *box = CGRectNull;
  if (!path) return nil;

  *box = CGPathGetBoundingBox(path);
  NSMutableArray *elements = [NSMutableArray array];
  CGPathApplyWithBlock(path, ^(const CGPathElement *e) {
    switch (e->type) {
      case kCGPathElementMoveToPoint:
        [elements addObject:@[ @"M", num(e->points[0].x), num(e->points[0].y) ]];
        break;
      case kCGPathElementAddLineToPoint:
        [elements addObject:@[ @"L", num(e->points[0].x), num(e->points[0].y) ]];
        break;
      case kCGPathElementAddQuadCurveToPoint:
        [elements addObject:@[
          @"Q", num(e->points[0].x), num(e->points[0].y), num(e->points[1].x), num(e->points[1].y)
        ]];
        break;
      case kCGPathElementAddCurveToPoint:
        [elements addObject:@[
          @"C", num(e->points[0].x), num(e->points[0].y), num(e->points[1].x), num(e->points[1].y),
          num(e->points[2].x), num(e->points[2].y)
        ]];
        break;
      case kCGPathElementCloseSubpath:
        [elements addObject:@[ @"Z" ]];
        break;
    }
  });
  CGPathRelease(path);

  return elements;
}

/** Where the outline of `ch` at this font and size is kept. */
static NSString *outlineKey(NSString *id, double ppem, unichar ch) {
  return [NSString stringWithFormat:@"%@|%.17g|%C", id, ppem, ch];
}

/** Records the outline of `ch` in `font` unless it is on record already. */
static void dumpOutline(CTFontRef font, NSString *id, double ppem, unichar ch) {
  NSString *key = outlineKey(id, ppem, ch);
  if (gOutlines[key]) return;

  CGRect box;
  NSArray *elements = outlineOf(font, glyphFor(font, ch), &box);
  gOutlines[key] = elements ?: @[];
  gBoxes[key] = [NSValue valueWithRect:box];
  emit(@{
    @"kind" : @"outline",
    @"font" : id,
    @"ppem" : num(ppem),
    @"char" : [NSString stringWithCharacters:&ch length:1],
    @"elements" : elements ?: @[]
  });
}

/**
 * The font of `spec` at `ppem` pixels, with the outline of every character of
 * `text` and the two glyphs the hinter measures recorded when this is the
 * first time they are needed.
 */
static CTFontRef openFont(NSDictionary *spec, double ppem, NSString *text) {
  NSString *id = spec[@"id"];
  NSString *file = spec[@"file"];
  NSDictionary<NSString *, NSNumber *> *location = spec[@"variation"];
  NSMutableDictionary<NSNumber *, NSNumber *> *variation = [NSMutableDictionary dictionary];

  for (NSString *axis in location) variation[@(tag4(axis.UTF8String))] = location[axis];

  CTFontRef font = makeFont(file, ppem, variation);

  if (![gFonts containsObject:id]) {
    [gFonts addObject:id];
    NSData *head = headTable(file);
    emit(@{
      @"kind" : @"font",
      @"id" : id,
      @"file" : file,
      @"variation" : location,
      @"upem" : num(headUnitsPerEm(head)),
      @"yMax" : num(headYMax(head))
    });
  }

  for (NSUInteger i = 0; i < text.length; i++) {
    dumpOutline(font, id, ppem, [text characterAtIndex:i]);
  }

  NSString *key = [NSString stringWithFormat:@"%@|%.17g", id, ppem];
  if (![gMetrics containsObject:key]) {
    [gMetrics addObject:key];
    dumpOutline(font, id, ppem, 'o');
    dumpOutline(font, id, ppem, 'X');
    emit(@{@"kind" : @"metrics", @"font" : id, @"ppem" : num(ppem), @"x" : @"o", @"cap" : @"X"});
  }

  return font;
}

/** How a case is drawn, next to the font and the text it is drawn with. */
typedef struct {
  double ppem;
  double phaseX, phaseY;
  bool smooth, quantize;
  const double *ink;
  const double *background;
} Draw;

static Draw draw(double ppem, double phaseX, double phaseY, bool smooth, bool quantize,
                 const double *ink, const double *background) {
  Draw d = {ppem, phaseX, phaseY, smooth, quantize, ink, background};
  return d;
}

/**
 * Stops when two glyphs of a run cover the same pixel. The renderer draws
 * every glyph on its own and keeps the darkest pixel, which is what CoreText
 * does only while glyphs do not overlap.
 */
static void checkNoOverlap(CTFontRef font, const CGGlyph *glyphs, const CGPoint *pens, size_t count,
                           int w, int h, Draw d) {
  uint8_t *seen = calloc((size_t)w * (size_t)h, 1);
  if (!seen) die("out of memory");

  Canvas c = makeCanvas(w, h, CanvasAlpha8);
  size_t stride = CGBitmapContextGetBytesPerRow(c.ctx);
  uint8_t *data = CGBitmapContextGetData(c.ctx);

  for (size_t i = 0; i < count; i++) {
    memset(data, 0, stride * (size_t)h);
    applyFlags(c.ctx, d.smooth, d.quantize);
    fill(c.ctx, d.ink[0], d.ink[1], d.ink[2]);
    CTFontDrawGlyphs(font, &glyphs[i], &pens[i], 1, c.ctx);

    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        if (data[(size_t)y * stride + (size_t)x] == 0) continue;
        if (seen[(size_t)y * w + (size_t)x]) die("two glyphs cover one pixel");
        seen[(size_t)y * w + (size_t)x] = 1;
      }
    }
  }

  freeCanvas(c);
  free(seen);
}

/**
 * Draws one case and records it: the glyphs of `text`, laid out from x = 4 on
 * a baseline that keeps descenders on the canvas. The result is a mask, and a
 * sheet over `d.background` when there is one. `penTag` and `inkTag` name the
 * pen and the ink in the case name and file name.
 */
static void emitCase(NSDictionary *spec, NSString *text, NSString *penTag, NSString *inkTag,
                     Draw d) {
  NSString *id = spec[@"id"];
  CTFontRef font = openFont(spec, d.ppem, text);
  size_t count = text.length;
  CGGlyph glyphs[count];
  CGPoint pens[count];
  NSMutableArray<NSArray<NSString *> *> *penList = [NSMutableArray array];
  CGRect bounds = CGRectNull;
  double base = fmax(12.0, ceil(0.3 * d.ppem) + 2.0) + d.phaseY;
  double x = 4.0 + d.phaseX;

  for (size_t i = 0; i < count; i++) {
    unichar ch = [text characterAtIndex:i];
    CGSize advance = CGSizeZero;
    glyphs[i] = glyphFor(font, ch);
    pens[i] = CGPointMake(x, base);
    if (!CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &glyphs[i], &advance, 1))
      die("no advance for a glyph");

    CGRect box = gBoxes[outlineKey(id, d.ppem, ch)].rectValue;
    if (!CGRectIsNull(box)) bounds = CGRectUnion(bounds, CGRectOffset(box, x, base));

    [penList addObject:@[ num(pens[i].x), num(pens[i].y) ]];
    x += advance.width;
  }

  if (CGRectIsNull(bounds)) die("nothing to draw");
  if (CGRectGetMinX(bounds) < kMargin || CGRectGetMinY(bounds) < kMargin)
    die("a glyph leaves the canvas");

  int w = (int)ceil(CGRectGetMaxX(bounds)) + kMargin;
  int h = (int)ceil(CGRectGetMaxY(bounds)) + kMargin;
  if (count > 1) checkNoOverlap(font, glyphs, pens, count, w, h, d);

  // A single glyph goes by its code point in file names: macOS file names are
  // case-insensitive, so 'H' and 'h' would share one file.
  NSString *tag = @"run";
  NSString *label = tag;
  if (text.length == 1) {
    tag = [NSString stringWithFormat:@"%04X", (unsigned)[text characterAtIndex:0]];
    label = text;
  }

  NSString *suffix = d.smooth ? @"on" : @"off";
  if (inkTag.length > 0) suffix = [NSString stringWithFormat:@"%@-%@", suffix, inkTag];
  NSString *stem = [NSString stringWithFormat:@"%@_%g_%@_%@_%@", id, d.ppem, tag, penTag, suffix];
  NSString *name = [NSString stringWithFormat:@"%@/%g/%@/%@/%@", id, d.ppem, label, penTag, suffix];

  Canvas mask = makeCanvas(w, h, CanvasAlpha8);
  applyFlags(mask.ctx, d.smooth, d.quantize);
  fill(mask.ctx, d.ink[0], d.ink[1], d.ink[2]);
  CTFontDrawGlyphs(font, glyphs, pens, (CFIndex)count, mask.ctx);
  NSString *maskFile =
      [@"masks" stringByAppendingPathComponent:[stem stringByAppendingPathExtension:@"mask"]];
  writePixels(mask, maskFile);
  freeCanvas(mask);

  NSString *sheetFile = nil;
  if (d.background) {
    Canvas sheet = makeCanvas(w, h, CanvasSRGB8);
    applyFlags(sheet.ctx, d.smooth, d.quantize);
    paintBackground(sheet, d.background);
    fill(sheet.ctx, d.ink[0], d.ink[1], d.ink[2]);
    CTFontDrawGlyphs(font, glyphs, pens, (CFIndex)count, sheet.ctx);
    sheetFile =
        [@"sheets" stringByAppendingPathComponent:[stem stringByAppendingPathExtension:@"rgba"]];
    writePixels(sheet, sheetFile);
    freeCanvas(sheet);
  }

  emit(@{
    @"kind" : @"case",
    @"name" : name,
    @"font" : id,
    @"text" : text,
    @"ppem" : num(d.ppem),
    @"pens" : penList,
    @"smoothing" : [NSNumber numberWithBool:d.smooth],
    @"quantize" : [NSNumber numberWithBool:d.quantize],
    @"ink" : @[ num(d.ink[0]), num(d.ink[1]), num(d.ink[2]) ],
    @"background" : d.background
        ? @[ num(d.background[0]), num(d.background[1]), num(d.background[2]) ]
        : [NSNull null],
    @"width" : @(w),
    @"height" : @(h),
    @"mask" : maskFile,
    @"sheet" : sheetFile ?: [NSNull null]
  });

  CFRelease(font);
}

/** Calls `block` with every character of `glyphs` as a one-character string. */
static void eachGlyph(NSString *glyphs, void (^block)(NSString *glyph)) {
  for (NSUInteger i = 0; i < glyphs.length; i++) {
    unichar ch = [glyphs characterAtIndex:i];
    block([NSString stringWithCharacters:&ch length:1]);
  }
}

/** Every mask of the reference: one glyph per mask, in black unless its name says otherwise. */
static void drawMasks(void) {
  NSArray<NSDictionary *> *regular = @[
    fontSpec(
        @"sans400", kSansFile,
        @{@"wght" : @400}),
    fontSpec(
        @"code400", kCodeFile,
        @{@"wght" : @400}),
  ];
  NSArray<NSDictionary *> *bold = @[
    fontSpec(
        @"sans700", kSansFile,
        @{@"wght" : @700}),
    fontSpec(
        @"code700", kCodeFile,
        @{@"wght" : @700}),
  ];

  for (NSDictionary *spec in regular) {
    for (size_t si = 0; si < COUNT(kSizes); si++) {
      double ppem = kSizes[si];
      eachGlyph(kGlyphs, ^(NSString *glyph) {
        for (int smooth = 0; smooth < 2; smooth++) {
          emitCase(spec, glyph, @"whole", @"", draw(ppem, 0.0, 0.0, smooth, true, kBlack, NULL));
          emitCase(spec, glyph, @"frac", @"", draw(ppem, 0.3, 0.5, smooth, true, kBlack, NULL));
        }
      });
    }

    // Sizes either side of the thresholds of the pen's subpixel grid.
    for (size_t si = 0; si < COUNT(kThresholds); si++) {
      double ppem = kThresholds[si];
      eachGlyph(@"Ho", ^(NSString *glyph) {
        for (int smooth = 0; smooth < 2; smooth++) {
          emitCase(spec, glyph, @"whole", @"", draw(ppem, 0.0, 0.0, smooth, true, kBlack, NULL));
          emitCase(spec, glyph, @"frac", @"", draw(ppem, 0.3, 0.5, smooth, true, kBlack, NULL));
        }
      });
    }

    // Pens that are not cut down to the grid.
    const double freeSizes[] = {9, 14.5, 20};
    for (size_t si = 0; si < COUNT(freeSizes); si++) {
      double ppem = freeSizes[si];
      eachGlyph(@"Hog", ^(NSString *glyph) {
        for (int smooth = 0; smooth < 2; smooth++) {
          emitCase(spec, glyph, @"free1", @"", draw(ppem, 0.3, 0.5, smooth, false, kBlack, NULL));
          emitCase(spec, glyph, @"free2", @"", draw(ppem, 0.7, 0.25, smooth, false, kBlack, NULL));
        }
      });
    }

    // One ink per bucket of the dilation.
    const double inkSizes[] = {12, 20};
    for (size_t si = 0; si < COUNT(inkSizes); si++) {
      double ppem = inkSizes[si];
      eachGlyph(@"og", ^(NSString *glyph) {
        Draw d = draw(ppem, 0.0, 0.0, true, true, kWhite, NULL);
        emitCase(spec, glyph, @"whole", @"white", d);
        d.ink = kGrey;
        emitCase(spec, glyph, @"whole", @"grey", d);
        d.ink = kGreen;
        emitCase(spec, glyph, @"whole", @"green", d);
        d.ink = kBlue;
        emitCase(spec, glyph, @"whole", @"blue", d);
      });
    }
  }

  // Other weights: the heights the hinter works from move with them.
  const double boldSizes[] = {10, 14, 20};
  for (NSDictionary *spec in bold) {
    for (size_t si = 0; si < COUNT(boldSizes); si++) {
      double ppem = boldSizes[si];
      eachGlyph(@"Hog", ^(NSString *glyph) {
        for (int smooth = 0; smooth < 2; smooth++) {
          emitCase(spec, glyph, @"whole", @"", draw(ppem, 0.0, 0.0, smooth, true, kBlack, NULL));
        }
      });
    }
  }
}

/** The composite sheets: a line of text over a flat colour, in a few colour pairs. */
static void drawSheets(void) {
  NSString *const text = @"Sphinx of black quartz, judge my vow";
  const double black[3] = {0, 0, 0};
  const double white[3] = {1, 1, 1};
  const double paper[3] = {1, 1, 1};
  const double night[3] = {0, 0, 0};
  const double red[3] = {0.8, 0.1, 0.1};
  const double slate[3] = {0.2, 0.4, 0.6};
  NSArray<NSDictionary *> *fonts = @[
    fontSpec(
        @"sans400", kSansFile,
        @{@"wght" : @400}),
    fontSpec(
        @"code400", kCodeFile,
        @{@"wght" : @400}),
  ];
  const double sizes[] = {12, 20};

  for (NSDictionary *spec in fonts) {
    for (size_t si = 0; si < COUNT(sizes); si++) {
      for (int smooth = 0; smooth < 2; smooth++) {
        emitCase(spec, text, @"whole", @"", draw(sizes[si], 0.0, 0.0, smooth, true, black, paper));
      }
    }

    emitCase(spec, text, @"whole", @"white", draw(20, 0.0, 0.0, true, true, white, night));
    emitCase(spec, text, @"whole", @"red", draw(20, 0.0, 0.0, true, true, red, slate));
  }
}

/** Empties the output directory of earlier artifacts and creates its folders. */
static void prepareOutput(void) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSArray<NSString *> *old = @[ @"manifest.jsonl", @"masks", @"sheets" ];
  NSArray<NSString *> *folders = @[ @"masks", @"sheets" ];

  for (NSString *name in old) {
    NSString *path = [gOut stringByAppendingPathComponent:name];
    if ([files fileExistsAtPath:path] && ![files removeItemAtPath:path error:NULL])
      die("could not remove an old artifact");
  }

  for (NSString *name in folders) {
    NSString *path = [gOut stringByAppendingPathComponent:name];
    if (![files createDirectoryAtPath:path
            withIntermediateDirectories:YES
                             attributes:nil
                                  error:NULL])
      die("could not create the output directory");
  }
}

static void writeManifest(void) {
  NSString *text = [[gLines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
  NSString *path = [gOut stringByAppendingPathComponent:@"manifest.jsonl"];
  if (![text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL])
    die("write failed");
}

/** The system the artifacts were rendered on, for the manifest. */
static NSString *systemDescription(void) {
  struct utsname host;
  if (uname(&host) != 0) die("uname failed");
  NSString *version = NSProcessInfo.processInfo.operatingSystemVersionString;
  version = [version stringByReplacingOccurrencesOfString:@"Version " withString:@""];
  return [NSString stringWithFormat:@"macOS %@, %s", version, host.machine];
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    if (argc != 2) {
      fprintf(stderr, "usage: reference OUT_DIR\n");
      return 2;
    }

    gOut = [NSString stringWithUTF8String:argv[1]];
    gLines = [NSMutableArray array];
    gFonts = [NSMutableSet set];
    gMetrics = [NSMutableSet set];
    gOutlines = [NSMutableDictionary dictionary];
    gBoxes = [NSMutableDictionary dictionary];

    prepareOutput();
    emit(@{@"kind" : @"generator", @"program" : @"reference.m", @"system" : systemDescription()});
    drawMasks();
    drawSheets();
    writeManifest();
  }
  return 0;
}
