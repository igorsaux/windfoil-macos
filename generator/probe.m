/**
 * probe.m: stage 0 probes of CoreText's glyph pipeline.
 *
 * usage: probe <name> OUT_DIR
 *
 * Every probe draws into bitmap contexts with explicit flags, dumps raw pixel
 * buffers and a manifest.json describing them. What each one showed is in the
 * docstrings of the renderer.
 *
 * Conventions
 *   * Coordinates are device pixels, y up (the bitmap context's own space).
 *   * Raw buffers are stored top-down, so memory row r covers y in
 *     [h - 1 - r, h - r).
 *   * `ppem` is the font size in device pixels; `scale` is the CTM scale, so
 *     the CTFont size in points is ppem / scale.
 */

#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSString *gOut = nil;
static NSMutableArray<NSDictionary *> *gManifest = nil;

/** Stops the probe with a message on stderr. */
static void die(const char *msg) {
  fprintf(stderr, "probe: %s\n", msg);
  exit(1);
}

/** The four-character tag of an OpenType axis, as a number. */
static uint32_t tag4(const char *s) {
  return ((uint32_t)(unsigned char)s[0] << 24) | ((uint32_t)(unsigned char)s[1] << 16) |
         ((uint32_t)(unsigned char)s[2] << 8) | (uint32_t)(unsigned char)s[3];
}

/** The path of one of the font files the probes draw with. */
static NSString *fontFile(NSString *name) {
  return [NSHomeDirectory()
      stringByAppendingPathComponent:[@"Library/Fonts/" stringByAppendingString:name]];
}

static NSString *const kSansFile = @"GoogleSans-VariableFont_GRAD,opsz,wght.ttf";
static NSString *const kCodeFile = @"GoogleSansCode-VariableFont_MONO,wght.ttf";

/**
 * A CTFont of `file` at `size` points, at `variation` when one is given (axis
 * tag -> user coordinate).
 */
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

/** The variation dictionary of a weight alone. */
static NSDictionary<NSNumber *, NSNumber *> *variation(double wght) {
  return @{@(tag4("wght")) : @(wght)};
}

/** The glyph of a character; stops the probe when the font has none. */
static CGGlyph glyphFor(CTFontRef font, unichar ch) {
  CGGlyph g = 0;
  if (!CTFontGetGlyphsForCharacters(font, &ch, &g, 1)) die("character not in the font");
  return g;
}

/** A big-endian unsigned 16-bit value at `at`. */
static uint16_t be16(const uint8_t *bytes, size_t at) {
  return (uint16_t)((bytes[at] << 8) | bytes[at + 1]);
}

/** The `head` table of a font file; stops the probe when the file has none. */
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
  CanvasSRGB8,
  CanvasSRGB16,
  CanvasGray8,
  CanvasP3_8,
  CanvasAlpha8,
};

typedef struct {
  CGContextRef ctx;
  int w, h;
  CanvasKind kind;
} Canvas;

/** The name a canvas kind goes by in the manifest. */
static const char *kindName(CanvasKind k) {
  switch (k) {
    case CanvasSRGB8:
      return "srgb8";
    case CanvasSRGB16:
      return "srgb16";
    case CanvasGray8:
      return "gray8";
    case CanvasP3_8:
      return "p3_8";
    case CanvasAlpha8:
      return "alpha8";
  }
  return "?";
}

/** A bitmap context of `kind`, `w` by `h` pixels. */
static Canvas makeCanvas(int w, int h, CanvasKind kind) {
  Canvas c = {NULL, w, h, kind};
  CGColorSpaceRef cs = NULL;
  CGBitmapInfo info = 0;
  size_t bpc = 8;
  switch (kind) {
    case CanvasSRGB8:
      cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
      info = (CGBitmapInfo)kCGImageAlphaPremultipliedLast;
      break;
    case CanvasSRGB16:
      cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
      info = (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder16Little;
      bpc = 16;
      break;
    case CanvasGray8:
      cs = CGColorSpaceCreateDeviceGray();
      info = (CGBitmapInfo)kCGImageAlphaNone;
      break;
    case CanvasP3_8:
      cs = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
      info = (CGBitmapInfo)kCGImageAlphaPremultipliedLast;
      break;
    case CanvasAlpha8:
      // Coverage only: no colour space, one alpha byte per pixel.
      info = (CGBitmapInfo)kCGImageAlphaOnly;
      break;
  }
  c.ctx = CGBitmapContextCreate(NULL, (size_t)w, (size_t)h, bpc, 0, cs, info);
  CGColorSpaceRelease(cs);
  if (!c.ctx) die("CGBitmapContextCreate failed");
  return c;
}

static void freeCanvas(Canvas c) { CGContextRelease(c.ctx); }

/**
 * The text flags of a context. CoreGraphics' LCD subpixel switches are not
 * exported, so LCD can only be observed (channels differing), not requested.
 */
typedef struct {
  bool aa, smooth, subpos, subquant;
} Flags;

/** CoreText with font smoothing off. */
static Flags flagsOff(void) { return (Flags){true, false, true, true}; }

/** CoreText with font smoothing on. */
static Flags flagsOn(void) { return (Flags){true, true, true, true}; }

/** Sets every text flag; CoreGraphics gates each `should` by its `allows`. */
static void applyFlags(CGContextRef ctx, Flags f) {
  CGContextSetAllowsAntialiasing(ctx, f.aa);
  CGContextSetShouldAntialias(ctx, f.aa);
  CGContextSetAllowsFontSmoothing(ctx, f.smooth);
  CGContextSetShouldSmoothFonts(ctx, f.smooth);
  CGContextSetAllowsFontSubpixelPositioning(ctx, f.subpos);
  CGContextSetShouldSubpixelPositionFonts(ctx, f.subpos);
  CGContextSetAllowsFontSubpixelQuantization(ctx, f.subquant);
  CGContextSetShouldSubpixelQuantizeFonts(ctx, f.subquant);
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
static void paintBackground(Canvas c, double r, double g, double b) {
  fill(c.ctx, r, g, b);
  CGContextFillRect(c.ctx, CGRectMake(0, 0, c.w, c.h));
}

/**
 * Writes the canvas's pixels to `name` in the output directory and records
 * them, with `meta`, in the manifest.
 */
static void dump(Canvas c, NSString *name, NSDictionary *meta) {
  size_t row = CGBitmapContextGetBytesPerRow(c.ctx);
  size_t bpp = CGBitmapContextGetBitsPerPixel(c.ctx) / 8;
  size_t len = row * (size_t)c.h;
  NSString *path = [gOut stringByAppendingPathComponent:name];
  NSData *bytes = [NSData dataWithBytes:CGBitmapContextGetData(c.ctx) length:len];
  if (![bytes writeToFile:path atomically:YES]) die("write failed");
  NSMutableDictionary *entry = [meta mutableCopy];
  entry[@"file"] = name;
  entry[@"width"] = @(c.w);
  entry[@"height"] = @(c.h);
  entry[@"kind"] = @(kindName(c.kind));
  entry[@"bytesPerRow"] = @(row);
  entry[@"bytesPerPixel"] = @(bpp);
  [gManifest addObject:entry];
}

/** A double with enough digits to read it back exactly. */
static NSString *num(double v) { return [NSString stringWithFormat:@"%.17g", v]; }

/**
 * A character as a file name part: its code point, not the character itself.
 * macOS file names are case-insensitive, so `X` and `x` would otherwise share
 * one dump.
 */
static NSString *glyphTag(unichar ch) { return [NSString stringWithFormat:@"%04X", (unsigned)ch]; }

/** Records the outline of `glyph` in the manifest under `name`. */
static void dumpOutline(NSString *name, CTFontRef font, CGGlyph glyph, NSDictionary *meta) {
  CGPathRef path = CTFontCreatePathForGlyph(font, glyph, NULL);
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
  NSMutableDictionary *entry = [meta mutableCopy];
  entry[@"file"] = name;
  entry[@"elements"] = elements;
  [gManifest addObject:entry];
}

static void writeManifest(void) {
  NSData *json =
      [NSJSONSerialization dataWithJSONObject:gManifest
                                      options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                        error:NULL];
  [json writeToFile:[gOut stringByAppendingPathComponent:@"manifest.json"] atomically:YES];
}

/** Draws one glyph with its origin at `(x, y)`. */
static void drawGlyph(Canvas c, CTFontRef font, CGGlyph glyph, double x, double y) {
  CGPoint p = CGPointMake(x, y);
  CTFontDrawGlyphs(font, &glyph, &p, 1, c.ctx);
}

/** Fills the glyph's outline with its origin at `(x, y)`. */
static void fillGlyphPath(Canvas c, CTFontRef font, CGGlyph glyph, double x, double y) {
  CGPathRef path = CTFontCreatePathForGlyph(font, glyph, NULL);
  CGContextSaveGState(c.ctx);
  CGContextTranslateCTM(c.ctx, x, y);
  CGContextAddPath(c.ctx, path);
  CGContextFillPath(c.ctx);
  CGContextRestoreGState(c.ctx);
  CGPathRelease(path);
}

/** A: what an untouched context does next to explicit flag sets. */
static void probeFlags(void) {
  const double ppems[] = {9, 12, 14, 18, 32};
  NSString *const profiles[] = {@"default", @"on", @"off", @"on_noquant", @"off_nopos"};
  for (size_t pi = 0; pi < sizeof(ppems) / sizeof(ppems[0]); pi++) {
    double ppem = ppems[pi];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    NSString *text = @"Hog8";
    NSUInteger n = text.length;
    CGGlyph glyphs[8];
    unichar chars[8];
    [text getCharacters:chars range:NSMakeRange(0, n)];
    CTFontGetGlyphsForCharacters(font, chars, glyphs, n);
    int w = (int)ceil(ppem * 4) + 16, h = (int)ceil(ppem * 2) + 8;
    double base = ceil(ppem * 0.75) + 2;
    for (size_t fi = 0; fi < sizeof(profiles) / sizeof(profiles[0]); fi++) {
      Canvas c = makeCanvas(w, h, CanvasSRGB8);
      paintBackground(c, 1, 1, 1);
      NSString *p = profiles[fi];
      if ([p isEqualToString:@"on"])
        applyFlags(c.ctx, flagsOn());
      else if ([p isEqualToString:@"off"])
        applyFlags(c.ctx, flagsOff());
      else if ([p isEqualToString:@"on_noquant"])
        applyFlags(c.ctx, (Flags){true, true, true, false});
      else if ([p isEqualToString:@"off_nopos"])
        applyFlags(c.ctx, (Flags){true, false, false, false});
      fill(c.ctx, 0, 0, 0);
      for (NSUInteger i = 0; i < n; i++) {
        // Whole-pixel pens for the first word, a 0.3 px phase for the second.
        drawGlyph(c, font, glyphs[i], 4 + (double)(i % 2 ? n : 0) * ppem * 0.7 + 0.3, base);
      }
      dump(
          c, [NSString stringWithFormat:@"flags_%@_%g.raw", p, ppem],
          @{@"probe" : @"flags",
            @"profile" : p,
            @"ppem" : @(ppem)});
      freeCanvas(c);
    }
    CFRelease(font);
  }
}

/**
 * B: a glyph against the fill of its own outline at the same pen, over a size
 * ladder fine enough to see where hinting switches on.
 */
static void probeGlyphPath(void) {
  NSString *const files[] = {kSansFile, kCodeFile};
  NSString *const chars = @"HoXxgE80aR";
  NSMutableArray<NSNumber *> *sizes = [NSMutableArray array];
  for (double s = 6; s <= 24.001; s += 0.25) [sizes addObject:@(s)];
  [sizes addObjectsFromArray:@[ @27, @32, @40, @48, @64 ]];
  for (size_t fi = 0; fi < 2; fi++) {
    CTFontRef unitFont = makeFont(files[fi], 1000, variation(400));
    CGFloat upem = CTFontGetUnitsPerEm(unitFont);
    for (NSUInteger ci = 0; ci < chars.length; ci++) {
      unichar ch = [chars characterAtIndex:ci];
      CGGlyph g = glyphFor(unitFont, ch);
      dumpOutline(
          [NSString stringWithFormat:@"outline_%zu_%@.json", fi, glyphTag(ch)], unitFont, g, @{
            @"probe" : @"outline",
            @"font" : files[fi],
            @"char" : [NSString stringWithCharacters:&ch length:1],
            @"upem" : @(upem)
          });
    }
    CFRelease(unitFont);
    // The fine size ladder only for Google Sans; the code face gets the coarse
    // one.
    NSUInteger step = fi == 0 ? 1 : 4;
    for (NSUInteger si = 0; si < sizes.count; si += step) {
      double ppem = sizes[si].doubleValue;
      CTFontRef font = makeFont(files[fi], ppem, variation(400));
      int w = (int)ceil(ppem * 1.6) + 12, h = (int)ceil(ppem * 2.2) + 8;
      double base = ceil(ppem * 0.75) + 2;
      for (NSUInteger ci = 0; ci < chars.length; ci++) {
        unichar ch = [chars characterAtIndex:ci];
        CGGlyph g = glyphFor(font, ch);
        NSDictionary *meta = @{
          @"probe" : @"glyphpath",
          @"font" : files[fi],
          @"char" : [NSString stringWithCharacters:&ch length:1],
          @"ppem" : @(ppem),
          @"pen" : @[ @4, @(base) ]
        };
        // The outline CoreText itself scales to this size, for the box-filter
        // comparison.
        NSMutableDictionary *outlineMeta = [meta mutableCopy];
        outlineMeta[@"probe"] = @"gpoutline";
        dumpOutline(
            [NSString stringWithFormat:@"gp_%zu_outline_%@_%g.json", fi, glyphTag(ch), ppem], font,
            g, outlineMeta);
        Canvas c = makeCanvas(w, h, CanvasSRGB8);
        paintBackground(c, 1, 1, 1);
        applyFlags(c.ctx, flagsOff());
        fill(c.ctx, 0, 0, 0);
        drawGlyph(c, font, g, 4, base);
        dump(c, [NSString stringWithFormat:@"gp_%zu_glyph_%@_%g.raw", fi, glyphTag(ch), ppem],
             meta);
        freeCanvas(c);

        c = makeCanvas(w, h, CanvasSRGB8);
        paintBackground(c, 1, 1, 1);
        applyFlags(c.ctx, flagsOff());
        fill(c.ctx, 0, 0, 0);
        fillGlyphPath(c, font, g, 4, base);
        dump(c, [NSString stringWithFormat:@"gp_%zu_path_%@_%g.raw", fi, glyphTag(ch), ppem], meta);
        freeCanvas(c);
      }
      CFRelease(font);
    }
  }
}

/** G: what CoreText does with a variable font's axes. */
static void probeVariations(void) {
  const double sizes[] = {9, 12, 14, 18, 24, 36, 72};
  for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
    CTFontRef font = makeFont(kSansFile, sizes[i], NULL);
    NSDictionary *v = CFBridgingRelease(CTFontCopyVariation(font));
    NSString *ps = CFBridgingRelease(CTFontCopyPostScriptName(font));
    printf("family-only size %g: ps=%s variation=%s\n", sizes[i], ps.UTF8String,
           v.description.UTF8String);
    CFRelease(font);
  }
  NSArray<NSDictionary *> *cases = @[
    @{@"wght" : @400},
    @{@"wght" : @500},
    @{@"wght" : @700},
    @{@"wght" : @450},
    @{@"wght" : @400,
      @"GRAD" : @100},
    @{@"wght" : @400,
      @"opsz" : @17},
    @{@"opsz" : @17},
  ];
  for (NSDictionary *c in cases) {
    NSMutableDictionary<NSNumber *, NSNumber *> *v = [NSMutableDictionary dictionary];
    for (NSString *k in c) v[@(tag4(k.UTF8String))] = c[k];
    CTFontRef font = makeFont(kSansFile, 14, v);
    NSDictionary *eff = CFBridgingRelease(CTFontCopyVariation(font));
    NSString *ps = CFBridgingRelease(CTFontCopyPostScriptName(font));
    printf("explicit %s: ps=%s variation=%s\n", c.description.UTF8String, ps.UTF8String,
           eff.description.UTF8String);
    CFRelease(font);
  }
  // Outlines at units-per-em for a few locations, to compare with fontTools
  // instancing.
  NSArray<NSDictionary *> *locs = @[
    @{@"wght" : @400},
    @{@"wght" : @500},
    @{@"wght" : @700},
    @{@"wght" : @450,
      @"GRAD" : @100}
  ];
  NSString *const chars = @"Hoa";
  for (NSDictionary *c in locs) {
    NSMutableDictionary<NSNumber *, NSNumber *> *v = [NSMutableDictionary dictionary];
    for (NSString *k in c) v[@(tag4(k.UTF8String))] = c[k];
    CTFontRef unit = makeFont(kSansFile, 1000, v);
    for (NSUInteger ci = 0; ci < chars.length; ci++) {
      unichar ch = [chars characterAtIndex:ci];
      NSString *tag = [c.description stringByReplacingOccurrencesOfString:@" " withString:@""];
      dumpOutline([NSString stringWithFormat:@"var_%@_%@.json", tag, glyphTag(ch)], unit,
                  glyphFor(unit, ch), @{
                    @"probe" : @"varoutline",
                    @"font" : kSansFile,
                    @"char" : [NSString stringWithCharacters:&ch length:1],
                    @"loc" : c
                  });
    }
    CFRelease(unit);
  }
  CTFontRef code = makeFont(kCodeFile, 14, variation(400));
  NSDictionary *v = CFBridgingRelease(CTFontCopyVariation(code));
  NSString *ps = CFBridgingRelease(CTFontCopyPostScriptName(code));
  printf("code wght=400 size 14: ps=%s variation=%s\n", ps.UTF8String, v.description.UTF8String);
  CFRelease(code);
}

/** The quadratic flatness tolerance CoreGraphics halves a curve to (`aa_create`). */
static const double kQuadFlatness = 0.6400000000000001;

/**
 * Whether the decision CoreGraphics makes about a quad sits on the tolerance:
 * one axis is within `window` of it and the other does not already exceed it.
 */
static bool quadOnTolerance(CGPoint p0, CGPoint p1, CGPoint p2) {
  const double window = 1e-4;
  double dx = p0.x + p2.x - 2.0 * p1.x;
  double dy = p0.y + p2.y - 2.0 * p1.y;
  double sx = dx * dx, sy = dy * dy;
  bool nearX = fabs(sx - kQuadFlatness) < window;
  bool nearY = fabs(sy - kQuadFlatness) < window;
  if (nearX && !nearY) return sy <= kQuadFlatness + window;
  if (nearY && !nearX) return sx <= kQuadFlatness + window;
  return false;
}

/** Whether any quad of `path` is decided on the tolerance. */
static bool hasQuadOnTolerance(CGPathRef path) {
  __block CGPoint current = CGPointZero;
  __block bool found = false;
  CGPathApplyWithBlock(path, ^(const CGPathElement *e) {
    switch (e->type) {
      case kCGPathElementMoveToPoint:
      case kCGPathElementAddLineToPoint:
        current = e->points[0];
        break;
      case kCGPathElementAddQuadCurveToPoint:
        if (quadOnTolerance(current, e->points[0], e->points[1])) found = true;
        current = e->points[1];
        break;
      case kCGPathElementAddCurveToPoint:
        current = e->points[2];
        break;
      case kCGPathElementCloseSubpath:
        break;
    }
  });
  return found;
}

/**
 * S: glyph renders for every character and size whose outline has a quad on
 * the flattening tolerance, where rounding decides whether CoreGraphics
 * flattens it to one line or halves it.
 */
static void probeSweep(void) {
  NSString *const files[] = {kSansFile, kCodeFile};
  NSString *const chars = @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789&@%Qgy";
  const double pens[] = {4, 7};
  for (size_t fi = 0; fi < 2; fi++) {
    for (double ppem = 6.25; ppem <= 64.001; ppem += 0.25) {
      CTFontRef font = makeFont(files[fi], ppem, variation(400));
      int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
      double base = ceil(ppem * 0.75) + 2;
      for (NSUInteger ci = 0; ci < chars.length; ci++) {
        unichar ch = [chars characterAtIndex:ci];
        CGGlyph g = glyphFor(font, ch);
        CGPathRef path = CTFontCreatePathForGlyph(font, g, NULL);
        bool onTolerance = hasQuadOnTolerance(path);
        CGPathRelease(path);
        if (!onTolerance) continue;
        for (size_t pi = 0; pi < sizeof(pens) / sizeof(pens[0]); pi++) {
          NSDictionary *meta = @{
            @"probe" : @"glyphpath",
            @"font" : files[fi],
            @"char" : [NSString stringWithCharacters:&ch length:1],
            @"ppem" : @(ppem),
            @"pen" : @[ @(pens[pi]), @(base) ]
          };
          NSMutableDictionary *outlineMeta = [meta mutableCopy];
          outlineMeta[@"probe"] = @"gpoutline";
          dumpOutline([NSString stringWithFormat:@"sw_%zu_outline_%@_%g_%zu.json", fi, glyphTag(ch),
                                                 ppem, pi],
                      font, g, outlineMeta);
          Canvas c = makeCanvas(w, h, CanvasSRGB8);
          paintBackground(c, 1, 1, 1);
          applyFlags(c.ctx, flagsOff());
          fill(c.ctx, 0, 0, 0);
          drawGlyph(c, font, g, pens[pi], base);
          dump(
              c,
              [NSString stringWithFormat:@"sw_%zu_glyph_%@_%g_%zu.raw", fi, glyphTag(ch), ppem, pi],
              meta);
          freeCanvas(c);
        }
      }
      CFRelease(font);
    }
  }
}

/**
 * H: how coverage becomes a byte. Rectangles of known area and a glyph go into
 * 8-bit, 16-bit, gray and alpha-only contexts; the last one holds the coverage
 * mask itself.
 */
static void probeCoverage(void) {
  const int w = 148, h = 48;
  const CanvasKind kinds[] = {CanvasSRGB8, CanvasSRGB16, CanvasGray8, CanvasAlpha8};
  const double ppem = 32;
  CTFontRef font = makeFont(kSansFile, ppem, variation(400));
  unichar ch = 'o';
  CGGlyph glyph = glyphFor(font, ch);
  NSMutableArray<NSArray<NSNumber *> *> *pens = [NSMutableArray array];
  for (int j = 0; j < 4; j++) [pens addObject:@[ @(4 + j * 34), @4 ]];

  dumpOutline(
      @"cov_outline.json", font, glyph, @{
        @"probe" : @"gpoutline",
        @"font" : kSansFile,
        @"char" : [NSString stringWithCharacters:&ch length:1],
        @"ppem" : @(ppem),
        @"pen" : pens[0]
      });

  for (size_t ki = 0; ki < sizeof(kinds) / sizeof(kinds[0]); ki++) {
    CanvasKind kind = kinds[ki];
    Canvas c = makeCanvas(w, h, kind);
    // An alpha-only canvas starts transparent, so its alpha is the coverage.
    if (kind != CanvasAlpha8) paintBackground(c, 1, 1, 1);
    applyFlags(c.ctx, flagsOff());
    fill(c.ctx, 0, 0, 0);

    // One pixel covered k/64 from the left, and one covered k/64 from below.
    for (int k = 0; k <= 64; k++) {
      double x = 4 + 2 * k;
      CGContextFillRect(c.ctx, CGRectMake(x, 40, k / 64.0, 1));
      CGContextFillRect(c.ctx, CGRectMake(x, 36, 1, k / 64.0));
    }

    for (NSArray<NSNumber *> *pen in pens)
      drawGlyph(c, font, glyph, pen[0].doubleValue, pen[1].doubleValue);

    dump(
        c, [NSString stringWithFormat:@"cov_%s.raw", kindName(kind)], @{
          @"probe" : @"coverage",
          @"font" : kSansFile,
          @"char" : [NSString stringWithCharacters:&ch length:1],
          @"ppem" : @(ppem),
          @"pens" : pens
        });
    freeCanvas(c);
  }

  // The same question at 1/2048 steps: one pixel covered (b + j/8) / 256 from
  // the left, for every byte b and j in 0..7. Index i is b = i / 8, j = i % 8.
  const int fineW = 4100, fineH = 4;
  const CanvasKind fineKinds[] = {CanvasSRGB8, CanvasAlpha8};
  for (size_t ki = 0; ki < sizeof(fineKinds) / sizeof(fineKinds[0]); ki++) {
    CanvasKind kind = fineKinds[ki];
    Canvas c = makeCanvas(fineW, fineH, kind);
    if (kind != CanvasAlpha8) paintBackground(c, 1, 1, 1);
    fill(c.ctx, 0, 0, 0);
    for (int i = 0; i < 2048; i++) {
      double coverage = (i / 8 + (i % 8) / 8.0) / 256.0;
      CGContextFillRect(c.ctx, CGRectMake(2 + 2 * i, 2, coverage, 1));
    }
    dump(
        c, [NSString stringWithFormat:@"cov_fine_%s.raw", kindName(kind)],
        @{@"probe" : @"coverage",
          @"fine" : @YES});
    freeCanvas(c);
  }
  CFRelease(font);
}

/** The sRGB-encoded value of a linear light level. */
static double srgbEncode(double linear) {
  return linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1.0 / 2.4) - 0.055;
}

/**
 * I: font smoothing. Glyphs drawn with smoothing on and off in inks that walk
 * the luminance range, into an alpha-only canvas that holds the mask.
 */
static void probeSmoothing(void) {
  NSString *const chars = @"HEo";
  const double sizes[] = {8.5, 12.5, 14.5, 20, 24.5, 32, 48, 64};
  // Gray inks by linear luminance, on both sides of the quarter boundaries
  // 0.125, 0.375, 0.625 and 0.875, then four hues.
  const double luminances[] = {0.0, 0.06, 0.12, 0.13, 0.25, 0.37, 0.38,
                               0.5, 0.62, 0.63, 0.75, 0.87, 0.88, 1.0};
  NSMutableArray<NSArray<NSNumber *> *> *inks = [NSMutableArray array];
  for (size_t i = 0; i < sizeof(luminances) / sizeof(luminances[0]); i++) {
    double v = srgbEncode(luminances[i]);
    [inks addObject:@[ @(v), @(v), @(v) ]];
  }
  [inks addObjectsFromArray:@[
    @[ @1.0, @0.0, @0.0 ], @[ @0.0, @1.0, @0.0 ], @[ @0.0, @0.0, @1.0 ], @[ @1.0, @1.0, @0.0 ]
  ]];

  for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
    double ppem = sizes[si];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
    double base = ceil(ppem * 0.75) + 2;
    for (NSUInteger ci = 0; ci < chars.length; ci++) {
      unichar ch = [chars characterAtIndex:ci];
      CGGlyph g = glyphFor(font, ch);
      dumpOutline(
          [NSString stringWithFormat:@"sm_outline_%@_%g.json", glyphTag(ch), ppem], font, g, @{
            @"probe" : @"gpoutline",
            @"font" : kSansFile,
            @"char" : [NSString stringWithCharacters:&ch length:1],
            @"ppem" : @(ppem),
            @"pen" : @[ @4, @(base) ]
          });
      for (NSUInteger ii = 0; ii < inks.count; ii++) {
        for (int smooth = 0; smooth < 2; smooth++) {
          Canvas c = makeCanvas(w, h, CanvasAlpha8);
          applyFlags(c.ctx, (Flags){true, smooth != 0, true, true});
          fill(c.ctx, inks[ii][0].doubleValue, inks[ii][1].doubleValue, inks[ii][2].doubleValue);
          drawGlyph(c, font, g, 4, base);
          dump(
              c,
              [NSString stringWithFormat:@"sm_%@_%g_%lu_%d.raw", glyphTag(ch), ppem,
                                         (unsigned long)ii, smooth],
              @{
                @"probe" : @"smoothing",
                @"font" : kSansFile,
                @"char" : [NSString stringWithCharacters:&ch length:1],
                @"ppem" : @(ppem),
                @"pen" : @[ @4, @(base) ],
                @"ink" : inks[ii],
                @"smooth" : @(smooth != 0)
              });
          freeCanvas(c);
        }
      }
    }
    CFRelease(font);
  }
}

/**
 * E: CoreGraphics' small-size autohinter. Whole sizes 5 to 20 and three
 * fractional ones, at whole-pixel and fractional pens with subpixel
 * quantization on and off, in black and in white, with smoothing on and off.
 * The glyphs reach every band of the hinter's y transform: ascenders above the
 * cap height, descenders below the baseline, flat tops at the x-height. The
 * manifest also carries what the hinter works from: the outlines of 'o' and
 * 'X' at units-per-em, and the font bounding box's top.
 */
static void probeSizes(void) {
  NSString *const chars = @"oXHdhlkgypqjnmuzx0123456789";
  const double sizes[] = {5,  6,  7,  8,  9,  10, 11,  12,   13,  14,
                          15, 16, 17, 18, 19, 20, 7.5, 12.5, 18.5};
  const struct {
    double x, y;
    bool quant;
  } cases[] = {{4, 12, true}, {4.5, 12.5, true}, {4.5, 12.5, false}, {4, 12.5, false}};
  NSArray<NSString *> *const fonts = @[ kSansFile, kCodeFile ];

  for (NSUInteger fi = 0; fi < fonts.count; fi++) {
    NSString *file = fonts[fi];
    NSData *head = headTable(file);
    double upem = headUnitsPerEm(head);
    double yMax = headYMax(head);
    CTFontRef metrics = makeFont(file, upem, variation(400));
    for (NSUInteger ci = 0; ci < 2; ci++) {
      unichar ch = [chars characterAtIndex:ci];
      dumpOutline(
          [NSString stringWithFormat:@"sz_metric_%lu_%04X.json", (unsigned long)fi, (unsigned)ch],
          metrics, glyphFor(metrics, ch), @{
            @"probe" : @"hintmetrics",
            @"font" : file,
            @"char" : [NSString stringWithCharacters:&ch length:1],
            @"upem" : @(upem),
            @"yMax" : @(yMax)
          });
    }
    CFRelease(metrics);

    for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
      double ppem = sizes[si];
      CTFontRef font = makeFont(file, ppem, variation(400));
      int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
      for (NSUInteger ci = 0; ci < chars.length; ci++) {
        unichar ch = [chars characterAtIndex:ci];
        CGGlyph g = glyphFor(font, ch);
        dumpOutline(
            [NSString stringWithFormat:@"sz_outline_%lu_%04X_%g.json", (unsigned long)fi,
                                       (unsigned)ch, ppem],
            font, g, @{
              @"probe" : @"gpoutline",
              @"font" : file,
              @"char" : [NSString stringWithCharacters:&ch length:1],
              @"ppem" : @(ppem),
              @"pen" : @[ @4, @12 ]
            });
        for (size_t ki = 0; ki < sizeof(cases) / sizeof(cases[0]); ki++) {
          for (int ink = 0; ink < 2; ink++) {
            for (int smooth = 0; smooth < 2; smooth++) {
              Canvas c = makeCanvas(w, h, CanvasAlpha8);
              applyFlags(c.ctx, (Flags){true, smooth != 0, true, cases[ki].quant});
              fill(c.ctx, ink, ink, ink);
              drawGlyph(c, font, g, cases[ki].x, cases[ki].y);
              dump(
                  c,
                  [NSString stringWithFormat:@"sz_%lu_%04X_%g_%zu_%d_%d.raw", (unsigned long)fi,
                                             (unsigned)ch, ppem, ki, ink, smooth],
                  @{
                    @"probe" : @"sizes",
                    @"font" : file,
                    @"char" : [NSString stringWithCharacters:&ch length:1],
                    @"ppem" : @(ppem),
                    @"pen" : @[ @(cases[ki].x), @(cases[ki].y) ],
                    @"quantize" : @(cases[ki].quant),
                    @"ink" : @[ @(ink), @(ink), @(ink) ],
                    @"smooth" : @(smooth != 0)
                  });
              freeCanvas(c);
            }
          }
        }
      }
      CFRelease(font);
    }
  }
}

/**
 * D5: the grid CoreText cuts the y pen to. The y pen walks 1/32 px from 12 to
 * 13 at sizes with five, four, three and two steps, and at sizes around
 * 100/12 px in 0.001 px steps to see where that grid changes.
 */
static void probeYGrid(void) {
  NSString *const chars = @"Ho";
  const double sizes[] = {6, 8.3, 8.5, 11.5, 20};

  for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
    double ppem = sizes[si];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
    for (NSUInteger ci = 0; ci < chars.length; ci++) {
      unichar ch = [chars characterAtIndex:ci];
      CGGlyph g = glyphFor(font, ch);
      dumpOutline(
          [NSString stringWithFormat:@"yg_outline_%04X_%g.json", (unsigned)ch, ppem], font, g, @{
            @"probe" : @"gpoutline",
            @"font" : kSansFile,
            @"char" : [NSString stringWithCharacters:&ch length:1],
            @"ppem" : @(ppem),
            @"pen" : @[ @4, @12 ]
          });
      for (int step = 0; step <= 32; step++) {
        double y = 12 + step / 32.0;
        Canvas c = makeCanvas(w, h, CanvasAlpha8);
        applyFlags(c.ctx, flagsOff());
        fill(c.ctx, 0, 0, 0);
        drawGlyph(c, font, g, 4.5, y);
        dump(
            c, [NSString stringWithFormat:@"yg_%04X_%g_%d.raw", (unsigned)ch, ppem, step], @{
              @"probe" : @"ygrid",
              @"font" : kSansFile,
              @"char" : [NSString stringWithCharacters:&ch length:1],
              @"ppem" : @(ppem),
              @"pen" : @[ @4.5, @(y) ],
              @"quantize" : @YES
            });
        freeCanvas(c);
      }
    }
    CFRelease(font);
  }

  unichar ch = 'H';
  for (int k = -5; k <= 5; k++) {
    double ppem = 100.0 / 12.0 + k * 0.001;
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
    CGGlyph g = glyphFor(font, ch);
    dumpOutline(
        [NSString stringWithFormat:@"yg_outline_%04X_%d.json", (unsigned)ch, k], font, g, @{
          @"probe" : @"gpoutline",
          @"font" : kSansFile,
          @"char" : [NSString stringWithCharacters:&ch length:1],
          @"ppem" : @(ppem),
          @"pen" : @[ @4, @12 ]
        });
    Canvas c = makeCanvas(w, h, CanvasAlpha8);
    applyFlags(c.ctx, flagsOff());
    fill(c.ctx, 0, 0, 0);
    drawGlyph(c, font, g, 4.5, 12.5);
    dump(
        c, [NSString stringWithFormat:@"yg_%04X_b%d.raw", (unsigned)ch, k], @{
          @"probe" : @"ygrid",
          @"font" : kSansFile,
          @"char" : [NSString stringWithCharacters:&ch length:1],
          @"ppem" : @(ppem),
          @"pen" : @[ @4.5, @12.5 ],
          @"boundary" : @YES,
          @"quantize" : @YES
        });
    freeCanvas(c);
    CFRelease(font);
  }
}

/**
 * D4: when the y pen is cut to a whole pixel. Sizes on both sides of every
 * step count, at pens with a fractional x and y, with quantization on and one
 * control with it off.
 */
static void probeYQuant(void) {
  NSString *const chars = @"oXH";
  const double sizes[] = {5,    6,    6.5,  7.5,  8.3,  8.34, 8.5, 9.5, 10.5, 11,   11.2,
                          11.5, 12.5, 13.5, 16.6, 16.7, 18.5, 20,  25,  33.3, 33.4, 40};
  const struct {
    double x, y;
    bool quant;
  } cases[] = {
      {4.5, 12.5, true}, {4.3, 12.8, true}, {4.7, 12.2, true}, {4.5, 12, true}, {4.5, 12.5, false}};
  NSArray<NSString *> *const fonts = @[ kSansFile, kCodeFile ];

  for (NSUInteger fi = 0; fi < fonts.count; fi++) {
    NSString *file = fonts[fi];
    for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
      double ppem = sizes[si];
      CTFontRef font = makeFont(file, ppem, variation(400));
      int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
      for (NSUInteger ci = 0; ci < chars.length; ci++) {
        unichar ch = [chars characterAtIndex:ci];
        CGGlyph g = glyphFor(font, ch);
        dumpOutline(
            [NSString stringWithFormat:@"yq_outline_%lu_%04X_%g.json", (unsigned long)fi,
                                       (unsigned)ch, ppem],
            font, g, @{
              @"probe" : @"gpoutline",
              @"font" : file,
              @"char" : [NSString stringWithCharacters:&ch length:1],
              @"ppem" : @(ppem),
              @"pen" : @[ @4, @12 ]
            });
        for (size_t ki = 0; ki < sizeof(cases) / sizeof(cases[0]); ki++) {
          Canvas c = makeCanvas(w, h, CanvasAlpha8);
          applyFlags(c.ctx, (Flags){true, false, true, cases[ki].quant});
          fill(c.ctx, 0, 0, 0);
          drawGlyph(c, font, g, cases[ki].x, cases[ki].y);
          dump(
              c,
              [NSString stringWithFormat:@"yq_%lu_%04X_%g_%zu.raw", (unsigned long)fi, (unsigned)ch,
                                         ppem, ki],
              @{
                @"probe" : @"yquant",
                @"font" : file,
                @"char" : [NSString stringWithCharacters:&ch length:1],
                @"ppem" : @(ppem),
                @"pen" : @[ @(cases[ki].x), @(cases[ki].y) ],
                @"quantize" : @(cases[ki].quant)
              });
          freeCanvas(c);
        }
      }
      CFRelease(font);
    }
  }
}

/**
 * F2: the blend of a solid colour through a coverage mask. Every column holds a
 * one-pixel-wide rectangle whose height is a coverage in 1/256 steps, drawn
 * over a flat background; the same rectangles go into an alpha-only canvas
 * that holds the mask alone. The three channels carry three colour pairs at
 * once, so one canvas covers three pairs of 8-bit values.
 */
static void probeBlend(void) {
  const int values[] = {0, 1, 2, 51, 64, 100, 127, 128, 153, 179, 200, 204, 254, 255};
  const size_t count = sizeof(values) / sizeof(values[0]);
  const size_t pairs = count * count;
  const int w = 4 + 256, h = 4;
  const double offsets[] = {0.25, 0.75};

  for (int row = 0; row < 2; row++) {
    Canvas c = makeCanvas(w, h, CanvasAlpha8);
    applyFlags(c.ctx, flagsOff());
    fill(c.ctx, 1, 1, 1);
    for (int m = 0; m < 256; m++) {
      CGContextFillRect(c.ctx, CGRectMake(4 + m, 1 + row, 1.0, (m + offsets[row]) / 256.0));
    }
    dump(
        c, [NSString stringWithFormat:@"blendmask_%d.raw", row],
        @{@"probe" : @"blendmask",
          @"row" : @(row),
          @"offset" : @(offsets[row])});
    freeCanvas(c);
  }

  for (size_t first = 0; first < pairs; first += 3) {
    double bg[3], ink[3];
    for (size_t k = 0; k < 3; k++) {
      size_t index = first + k;
      if (index >= pairs) index = pairs - 1;
      bg[k] = values[index / count] / 255.0;
      ink[k] = values[index % count] / 255.0;
    }
    Canvas c = makeCanvas(w, h, CanvasSRGB8);
    applyFlags(c.ctx, flagsOff());
    paintBackground(c, bg[0], bg[1], bg[2]);
    fill(c.ctx, ink[0], ink[1], ink[2]);
    for (int row = 0; row < 2; row++) {
      for (int m = 0; m < 256; m++) {
        CGContextFillRect(c.ctx, CGRectMake(4 + m, 1 + row, 1.0, (m + offsets[row]) / 256.0));
      }
    }
    dump(
        c, [NSString stringWithFormat:@"blend_%zu.raw", first], @{
          @"probe" : @"blend",
          @"background" : @[ @(bg[0]), @(bg[1]), @(bg[2]) ],
          @"ink" : @[ @(ink[0]), @(ink[1]), @(ink[2]) ],
          @"first" : @(first)
        });
    freeCanvas(c);

    Canvas wide = makeCanvas(w, h, CanvasSRGB16);
    applyFlags(wide.ctx, flagsOff());
    paintBackground(wide, bg[0], bg[1], bg[2]);
    fill(wide.ctx, ink[0], ink[1], ink[2]);
    for (int row = 0; row < 2; row++) {
      for (int m = 0; m < 256; m++) {
        CGContextFillRect(wide.ctx, CGRectMake(4 + m, 1 + row, 1.0, (m + offsets[row]) / 256.0));
      }
    }
    dump(
        wide, [NSString stringWithFormat:@"blend16_%zu.raw", first], @{
          @"probe" : @"blend16",
          @"background" : @[ @(bg[0]), @(bg[1]), @(bg[2]) ],
          @"ink" : @[ @(ink[0]), @(ink[1]), @(ink[2]) ],
          @"first" : @(first)
        });
    freeCanvas(wide);
  }

  // A pure black ink over three grey backgrounds: the loop above never puts
  // the same ink in all three channels.
  const double grey[3] = {0.0, 1.0 / 255.0, 2.0 / 255.0};
  Canvas black = makeCanvas(w, h, CanvasSRGB8);
  applyFlags(black.ctx, flagsOff());
  paintBackground(black, grey[0], grey[1], grey[2]);
  fill(black.ctx, 0, 0, 0);
  for (int row = 0; row < 2; row++) {
    for (int m = 0; m < 256; m++) {
      CGContextFillRect(black.ctx, CGRectMake(4 + m, 1 + row, 1.0, (m + offsets[row]) / 256.0));
    }
  }
  dump(
      black, @"blend_black.raw", @{
        @"probe" : @"blend",
        @"background" : @[ @(grey[0]), @(grey[1]), @(grey[2]) ],
        @"ink" : @[ @0, @0, @0 ],
        @"first" : @(-1)
      });
  freeCanvas(black);
}

/**
 * F3: the glyph mask blend over the colour pairs of the rectangle probe. The
 * glyphs of probe F are drawn over every pair with smoothing off, so one pixel
 * of the mask is seen through 196 pairs of 8-bit values, and the mask itself
 * goes into an alpha-only canvas.
 */
static void probeBlendGlyph(void) {
  const int values[] = {0, 1, 2, 51, 64, 100, 127, 128, 153, 179, 200, 204, 254, 255};
  const size_t count = sizeof(values) / sizeof(values[0]);
  const size_t pairs = count * count;
  NSString *const chars = @"Hog";
  const double sizes[] = {12, 20};

  for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
    double ppem = sizes[si];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
    double base = 12, advance = ppem * 0.62;
    CGGlyph glyphs[8];
    unichar codes[8];
    [chars getCharacters:codes range:NSMakeRange(0, chars.length)];
    CTFontGetGlyphsForCharacters(font, codes, glyphs, chars.length);
    CGPoint pens[8];
    NSMutableArray<NSNumber *> *penList = [NSMutableArray array];
    for (NSUInteger i = 0; i < chars.length; i++) {
      pens[i] = CGPointMake(4.3 + advance * (double)i, base);
      [penList addObjectsFromArray:@[ @(pens[i].x), @(pens[i].y) ]];
    }

    Canvas mask = makeCanvas(w, h, CanvasAlpha8);
    applyFlags(mask.ctx, flagsOff());
    fill(mask.ctx, 0, 0, 0);
    CTFontDrawGlyphs(font, glyphs, pens, chars.length, mask.ctx);
    dump(
        mask, [NSString stringWithFormat:@"bgmask_%g.raw", ppem], @{
          @"probe" : @"bgmask",
          @"font" : kSansFile,
          @"text" : chars,
          @"ppem" : @(ppem),
          @"pens" : penList
        });
    freeCanvas(mask);

    for (size_t first = 0; first < pairs; first += 3) {
      double bg[3], ink[3];
      for (size_t k = 0; k < 3; k++) {
        size_t index = first + k;
        if (index >= pairs) index = pairs - 1;
        bg[k] = values[index / count] / 255.0;
        ink[k] = values[index % count] / 255.0;
      }
      Canvas c = makeCanvas(w, h, CanvasSRGB8);
      applyFlags(c.ctx, flagsOff());
      paintBackground(c, bg[0], bg[1], bg[2]);
      fill(c.ctx, ink[0], ink[1], ink[2]);
      CTFontDrawGlyphs(font, glyphs, pens, chars.length, c.ctx);
      dump(
          c, [NSString stringWithFormat:@"bgglyph_%g_%zu.raw", ppem, first], @{
            @"probe" : @"bgglyph",
            @"font" : kSansFile,
            @"text" : chars,
            @"ppem" : @(ppem),
            @"pens" : penList,
            @"background" : @[ @(bg[0]), @(bg[1]), @(bg[2]) ],
            @"ink" : @[ @(ink[0]), @(ink[1]), @(ink[2]) ],
            @"first" : @(first)
          });
      freeCanvas(c);
    }
    CFRelease(font);
  }
}

/**
 * F4: whether the canvas that rasterizes a glyph first decides the coverage
 * the other canvas gets. The same glyphs go into an sRGB8 canvas over a flat
 * background and into an alpha-only canvas; `maskFirst` picks the order. One
 * run draws one size over one background, so the glyph cache starts empty.
 */
static void probeOrder(bool maskFirst, double ppem, int backgroundIndex, int inkIndex) {
  NSString *const chars = @"Hog";
  const double backgrounds[] = {0.5, 128.0 / 255.0};
  const double inks[][3] = {
      {0, 0, 0}, {1, 1, 1}, {0.5, 0.5, 0.5}, {254.0 / 255.0, 1, 0}, {0, 0, 1}};
  double background = backgrounds[backgroundIndex];
  const double *ink = inks[inkIndex];

  CTFontRef font = makeFont(kSansFile, ppem, variation(400));
  int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
  double base = 12, advance = ppem * 0.62;
  CGGlyph glyphs[8];
  unichar codes[8];
  [chars getCharacters:codes range:NSMakeRange(0, chars.length)];
  CTFontGetGlyphsForCharacters(font, codes, glyphs, chars.length);
  CGPoint pens[8];
  NSMutableArray<NSNumber *> *penList = [NSMutableArray array];
  for (NSUInteger i = 0; i < chars.length; i++) {
    pens[i] = CGPointMake(4.3 + advance * (double)i, base);
    [penList addObjectsFromArray:@[ @(pens[i].x), @(pens[i].y) ]];
  }

  Canvas comp = makeCanvas(w, h, CanvasSRGB8);
  applyFlags(comp.ctx, flagsOff());
  paintBackground(comp, background, background, background);
  fill(comp.ctx, ink[0], ink[1], ink[2]);

  Canvas mask = makeCanvas(w, h, CanvasAlpha8);
  applyFlags(mask.ctx, flagsOff());
  fill(mask.ctx, ink[0], ink[1], ink[2]);

  if (maskFirst) {
    CTFontDrawGlyphs(font, glyphs, pens, chars.length, mask.ctx);
    CTFontDrawGlyphs(font, glyphs, pens, chars.length, comp.ctx);
  } else {
    CTFontDrawGlyphs(font, glyphs, pens, chars.length, comp.ctx);
    CTFontDrawGlyphs(font, glyphs, pens, chars.length, mask.ctx);
  }

  NSDictionary *meta = @{
    @"probe" : @"order",
    @"font" : kSansFile,
    @"text" : chars,
    @"ppem" : @(ppem),
    @"pens" : penList,
    @"background" : @[ @(background), @(background), @(background) ],
    @"ink" : @[ @(ink[0]), @(ink[1]), @(ink[2]) ],
    @"maskFirst" : @(maskFirst)
  };
  dump(mask, [NSString stringWithFormat:@"order_mask_%g.raw", ppem], meta);
  dump(comp, [NSString stringWithFormat:@"order_comp_%g.raw", ppem], meta);
  freeCanvas(mask);
  freeCanvas(comp);
  CFRelease(font);
}

/**
 * F5: which ink colours drop the source term of the blend. The glyphs of probe
 * F are drawn with one ink colour over every 8-bit grey background, so the
 * blend of one mask is sampled at 256 backgrounds per pixel.
 */
static void probeInkScan(double ppem, double r, double g, double b) {
  NSString *const chars = @"Hog";
  CTFontRef font = makeFont(kSansFile, ppem, variation(400));
  int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
  double base = 12, advance = ppem * 0.62;
  CGGlyph glyphs[8];
  unichar codes[8];
  [chars getCharacters:codes range:NSMakeRange(0, chars.length)];
  CTFontGetGlyphsForCharacters(font, codes, glyphs, chars.length);
  CGPoint pens[8];
  NSMutableArray<NSNumber *> *penList = [NSMutableArray array];
  for (NSUInteger i = 0; i < chars.length; i++) {
    pens[i] = CGPointMake(4.3 + advance * (double)i, base);
    [penList addObjectsFromArray:@[ @(pens[i].x), @(pens[i].y) ]];
  }

  NSDictionary *meta = @{
    @"probe" : @"inkscan",
    @"font" : kSansFile,
    @"text" : chars,
    @"ppem" : @(ppem),
    @"pens" : penList,
    @"ink" : @[ @(r), @(g), @(b) ]
  };

  Canvas mask = makeCanvas(w, h, CanvasAlpha8);
  applyFlags(mask.ctx, flagsOff());
  fill(mask.ctx, r, g, b);
  CTFontDrawGlyphs(font, glyphs, pens, chars.length, mask.ctx);
  dump(mask, [NSString stringWithFormat:@"inkscan_mask_%g.raw", ppem], meta);
  freeCanvas(mask);

  for (int first = 0; first < 256; first += 3) {
    double bg[3];
    for (int k = 0; k < 3; k++) {
      int v = first + k;
      if (v > 255) v = 255;
      bg[k] = v / 255.0;
    }
    Canvas c = makeCanvas(w, h, CanvasSRGB8);
    applyFlags(c.ctx, flagsOff());
    paintBackground(c, bg[0], bg[1], bg[2]);
    fill(c.ctx, r, g, b);
    CTFontDrawGlyphs(font, glyphs, pens, chars.length, c.ctx);
    NSMutableDictionary *entry = [meta mutableCopy];
    entry[@"background"] = @[ @(bg[0]), @(bg[1]), @(bg[2]) ];
    dump(c, [NSString stringWithFormat:@"inkscan_%g_%d.raw", ppem, first], entry);
    freeCanvas(c);
  }
  CFRelease(font);
}

/**
 * F: how a glyph mask is composited. The same glyphs are drawn over a painted
 * background and into an alpha-only canvas that holds the mask alone; the
 * colour pairs walk the range. Three of the pairs are also drawn into 16-bit,
 * gray and P3 canvases.
 */
static void probeColors(void) {
  NSString *const chars = @"Hog";
  const double sizes[] = {12, 20};
  const struct {
    double bg[3];
    double ink[3];
  } pairs[] = {
      {{1, 1, 1}, {0, 0, 0}},
      {{0, 0, 0}, {1, 1, 1}},
      {{0.5, 0.5, 0.5}, {0, 0, 0}},
      {{1, 1, 1}, {1, 0, 0}},
      {{1, 0, 0}, {0, 0, 1}},
      {{0.2, 0.4, 0.6}, {0.8, 0.7, 0.1}},
      {{0.5, 0.5, 0.5}, {0.25, 0.25, 0.25}},
  };
  const CanvasKind kinds[] = {CanvasSRGB8, CanvasSRGB16, CanvasGray8, CanvasP3_8};
  const size_t extraPairs[] = {0, 1, 5};
  const size_t pairCount = sizeof(pairs) / sizeof(pairs[0]);

  for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
    double ppem = sizes[si];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
    double base = 12, advance = ppem * 0.62;
    CGGlyph glyphs[8];
    unichar codes[8];
    [chars getCharacters:codes range:NSMakeRange(0, chars.length)];
    CTFontGetGlyphsForCharacters(font, codes, glyphs, chars.length);
    CGPoint pens[8];
    NSMutableArray<NSNumber *> *penList = [NSMutableArray array];
    for (NSUInteger i = 0; i < chars.length; i++) {
      pens[i] = CGPointMake(4.3 + advance * (double)i, base);
      [penList addObjectsFromArray:@[ @(pens[i].x), @(pens[i].y) ]];
    }
    dumpOutline(
        [NSString stringWithFormat:@"col_outline_%04X_%g.json", (unsigned)codes[0], ppem], font,
        glyphs[0], @{
          @"probe" : @"gpoutline",
          @"font" : kSansFile,
          @"char" : [chars substringToIndex:1],
          @"ppem" : @(ppem),
          @"pen" : @[ @4, @12 ]
        });

    for (int smooth = 0; smooth < 2; smooth++) {
      for (size_t pi = 0; pi < pairCount; pi++) {
        for (size_t ki = 0; ki < sizeof(kinds) / sizeof(kinds[0]); ki++) {
          bool extra = false;
          for (size_t ei = 0; ei < sizeof(extraPairs) / sizeof(extraPairs[0]); ei++)
            extra = extra || extraPairs[ei] == pi;
          if (ki > 0 && !extra) continue;

          Canvas c = makeCanvas(w, h, kinds[ki]);
          applyFlags(c.ctx, (Flags){true, smooth != 0, true, true});
          paintBackground(c, pairs[pi].bg[0], pairs[pi].bg[1], pairs[pi].bg[2]);
          fill(c.ctx, pairs[pi].ink[0], pairs[pi].ink[1], pairs[pi].ink[2]);
          CTFontDrawGlyphs(font, glyphs, pens, chars.length, c.ctx);
          dump(
              c, [NSString stringWithFormat:@"col_%g_%d_%zu_%zu.raw", ppem, smooth, pi, ki], @{
                @"probe" : @"colors",
                @"font" : kSansFile,
                @"text" : chars,
                @"ppem" : @(ppem),
                @"pens" : penList,
                @"smooth" : @(smooth != 0),
                @"background" : @[ @(pairs[pi].bg[0]), @(pairs[pi].bg[1]), @(pairs[pi].bg[2]) ],
                @"ink" : @[ @(pairs[pi].ink[0]), @(pairs[pi].ink[1]), @(pairs[pi].ink[2]) ]
              });
          freeCanvas(c);
        }

        Canvas c = makeCanvas(w, h, CanvasAlpha8);
        applyFlags(c.ctx, (Flags){true, smooth != 0, true, true});
        fill(c.ctx, pairs[pi].ink[0], pairs[pi].ink[1], pairs[pi].ink[2]);
        CTFontDrawGlyphs(font, glyphs, pens, chars.length, c.ctx);
        dump(
            c, [NSString stringWithFormat:@"colmask_%g_%d_%zu.raw", ppem, smooth, pi], @{
              @"probe" : @"colormask",
              @"font" : kSansFile,
              @"text" : chars,
              @"ppem" : @(ppem),
              @"pens" : penList,
              @"smooth" : @(smooth != 0),
              @"ink" : @[ @(pairs[pi].ink[0]), @(pairs[pi].ink[1]), @(pairs[pi].ink[2]) ]
            });
        freeCanvas(c);
      }
    }
    CFRelease(font);
  }
}

/**
 * I2: the shape of the dilated outline where a curve ends on an extremum. The
 * glyph is drawn at every subpixel pen offset of an N by N grid with
 * quantization off, so the masks sample the outline at N * N places, with
 * smoothing on and off.
 */
static void probeSmoothScan(void) {
  unichar ch = 'o';
  // Pairs of size and linear luminance: one ink per dilation bucket, sizes
  // where the probes saw the dilated outline differ from the port.
  const double cases[][2] = {{12.5, 1.0}, {12.5, 0.0}, {64, 0.0},
                             {32, 1.0},   {20, 0.5},   {8.5, 0.25}};
  const int steps = 16;
  for (size_t ci = 0; ci < sizeof(cases) / sizeof(cases[0]); ci++) {
    double ppem = cases[ci][0], luminance = cases[ci][1];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
    double base = ceil(ppem * 0.75) + 2;
    CGGlyph g = glyphFor(font, ch);
    double v = srgbEncode(luminance);
    dumpOutline(
        [NSString stringWithFormat:@"sc_outline_%g_%g.json", ppem, luminance], font, g, @{
          @"probe" : @"gpoutline",
          @"font" : kSansFile,
          @"char" : [NSString stringWithCharacters:&ch length:1],
          @"ppem" : @(ppem),
          @"pen" : @[ @4, @(base) ]
        });
    for (int i = 0; i < steps; i++) {
      for (int j = 0; j < steps; j++) {
        double penX = 4 + i / (double)steps, penY = base + j / (double)steps;
        for (int smooth = 0; smooth < 2; smooth++) {
          Canvas c = makeCanvas(w, h, CanvasAlpha8);
          applyFlags(c.ctx, (Flags){true, smooth != 0, true, false});
          fill(c.ctx, v, v, v);
          drawGlyph(c, font, g, penX, penY);
          dump(
              c,
              [NSString stringWithFormat:@"sc_%g_%g_%d_%d_%d.raw", ppem, luminance, i, j, smooth],
              @{
                @"probe" : @"smoothscan",
                @"font" : kSansFile,
                @"char" : [NSString stringWithCharacters:&ch length:1],
                @"ppem" : @(ppem),
                @"pen" : @[ @(penX), @(penY) ],
                @"ink" : @[ @(v), @(v), @(v) ],
                @"smooth" : @(smooth != 0)
              });
          freeCanvas(c);
        }
      }
    }
    CFRelease(font);
  }
}

/**
 * D: where a glyph really lands when the pen is not on a whole pixel. The pen
 * moves in 1/64 px steps along x and, separately, along y, with subpixel
 * quantization on and off.
 */
static void probePen(void) {
  NSString *const chars = @"Ho";
  const double sizes[] = {8.5, 9.5, 12.5, 14.5, 19, 20.5, 24.5, 32, 40.5, 48, 64};
  const bool quant[] = {true, false};
  for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
    double ppem = sizes[si];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
    double base = ceil(ppem * 0.75) + 2;
    for (NSUInteger ci = 0; ci < chars.length; ci++) {
      unichar ch = [chars characterAtIndex:ci];
      CGGlyph g = glyphFor(font, ch);
      dumpOutline(
          [NSString stringWithFormat:@"pen_outline_%@_%g.json", glyphTag(ch), ppem], font, g, @{
            @"probe" : @"gpoutline",
            @"font" : kSansFile,
            @"char" : [NSString stringWithCharacters:&ch length:1],
            @"ppem" : @(ppem),
            @"pen" : @[ @4, @(base) ]
          });
      for (int step = 0; step < 64; step++) {
        for (int axis = 0; axis < 2; axis++) {
          for (size_t qi = 0; qi < sizeof(quant) / sizeof(quant[0]); qi++) {
            double penX = 4 + (axis == 0 ? step / 64.0 : 0.0);
            double penY = base + (axis == 1 ? step / 64.0 : 0.0);
            Canvas c = makeCanvas(w, h, CanvasAlpha8);
            applyFlags(c.ctx, (Flags){true, false, true, quant[qi]});
            fill(c.ctx, 0, 0, 0);
            drawGlyph(c, font, g, penX, penY);
            dump(
                c,
                [NSString stringWithFormat:@"pen_%@_%g_%d_%d_%d.raw", glyphTag(ch), ppem, step,
                                           axis, (int)qi],
                @{
                  @"probe" : @"pen",
                  @"font" : kSansFile,
                  @"char" : [NSString stringWithCharacters:&ch length:1],
                  @"ppem" : @(ppem),
                  @"pen" : @[ @(penX), @(penY) ],
                  @"axis" : @(axis),
                  @"quant" : @(quant[qi])
                });
            freeCanvas(c);
          }
        }
      }
    }
    CFRelease(font);
  }
}

/**
 * D2: how many subpixel steps the pen gets at each size. The pen moves in
 * 1/32 px steps along x for every size from 6 to 40; two sizes that draw
 * identical masks landed on the same quantized pen.
 */
static void probePenSteps(void) {
  unichar ch = 'H';
  for (double ppem = 6; ppem <= 40.001; ppem += 0.25) {
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
    double base = ceil(ppem * 0.75) + 2;
    CGGlyph g = glyphFor(font, ch);
    for (int step = 0; step < 32; step++) {
      double penX = 4 + step / 32.0;
      Canvas c = makeCanvas(w, h, CanvasAlpha8);
      applyFlags(c.ctx, flagsOff());
      fill(c.ctx, 0, 0, 0);
      drawGlyph(c, font, g, penX, base);
      dump(
          c, [NSString stringWithFormat:@"ps_%g_%d.raw", ppem, step], @{
            @"probe" : @"pensteps",
            @"font" : kSansFile,
            @"char" : [NSString stringWithCharacters:&ch length:1],
            @"ppem" : @(ppem),
            @"pen" : @[ @(penX), @(base) ]
          });
      freeCanvas(c);
    }
    CFRelease(font);
  }
}

/**
 * D3: where the number of subpixel steps changes. Sizes around 100/12, 100/9,
 * 100/6 and 100/3 in 0.001 px steps, the pen moving in 1/32 px steps along x.
 */
static void probePenThresholds(void) {
  unichar ch = 'H';
  const double centres[] = {100.0 / 12.0, 100.0 / 9.0, 100.0 / 6.0, 100.0 / 3.0};
  for (size_t ci = 0; ci < sizeof(centres) / sizeof(centres[0]); ci++) {
    for (int k = -10; k <= 10; k++) {
      double ppem = centres[ci] + k * 0.001;
      CTFontRef font = makeFont(kSansFile, ppem, variation(400));
      int w = (int)ceil(ppem * 1.6) + 16, h = (int)ceil(ppem * 2.2) + 8;
      double base = ceil(ppem * 0.75) + 2;
      CGGlyph g = glyphFor(font, ch);
      for (int step = 0; step < 32; step++) {
        double penX = 4 + step / 32.0;
        Canvas c = makeCanvas(w, h, CanvasAlpha8);
        applyFlags(c.ctx, flagsOff());
        fill(c.ctx, 0, 0, 0);
        drawGlyph(c, font, g, penX, base);
        dump(
            c, [NSString stringWithFormat:@"pt_%zu_%d_%d.raw", ci, k, step], @{
              @"probe" : @"pensteps",
              @"font" : kSansFile,
              @"char" : [NSString stringWithCharacters:&ch length:1],
              @"ppem" : @(ppem),
              @"pen" : @[ @(penX), @(base) ]
            });
        freeCanvas(c);
      }
      CFRelease(font);
    }
  }
}

/**
 * D6: how the pen is rounded before it is cut to its subpixel grid. The pen
 * sits a hair under a grid point, and the mask tells whether CoreText puts
 * the glyph on that point or on the one below it.
 */
static void probePenRound(void) {
  unichar ch = 'H';
  const double sizes[] = {8, 12, 20};
  const int steps[] = {5, 4, 2};
  const double bases[] = {8, 20, 100, 300};
  const double epsilons[] = {1e-13, 1e-10, 1e-8, 1e-7, 1e-6, 3e-6, 6e-6, 7e-6,
                             8e-6,  1e-5,  2e-5, 3e-5, 5e-5, 1e-4, 1e-3};
  size_t epsCount = sizeof(epsilons) / sizeof(epsilons[0]);

  for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
    double ppem = sizes[si];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    CGGlyph g = glyphFor(font, ch);

    for (size_t bi = 0; bi < sizeof(bases) / sizeof(bases[0]); bi++) {
      double base = bases[bi];
      for (int axis = 0; axis < 2; axis++) {
        double grid = axis == 0 ? steps[si] : (steps[si] == 5 ? 2 : 1);
        int w = (int)ceil(ppem * 1.6) + 8, h = w;
        if (axis == 0)
          w = (int)(base + ppem * 2) + 8;
        else
          h = (int)(base + ppem * 2) + 8;

        for (int k = 1; k <= 2; k++) {
          double on = base + k / grid;
          for (int ei = -2; ei < (int)epsCount; ei++) {
            // -2 is the grid point below, -1 the point itself, the rest a hair under it.
            double pen = ei == -2 ? on - 1 / grid : (ei == -1 ? on : on - epsilons[ei]);
            Canvas c = makeCanvas(w, h, CanvasAlpha8);
            applyFlags(c.ctx, flagsOff());
            fill(c.ctx, 0, 0, 0);
            drawGlyph(c, font, g, axis == 0 ? pen : 4, axis == 1 ? pen : 4);
            dump(
                c,
                [NSString stringWithFormat:@"pr_%g_%g_%d_%d_%d.raw", ppem, base, k, axis, ei + 2],
                @{
                  @"probe" : @"penround",
                  @"font" : kSansFile,
                  @"char" : [NSString stringWithCharacters:&ch length:1],
                  @"ppem" : @(ppem),
                  @"base" : @(base),
                  @"k" : @(k),
                  @"axis" : @(axis),
                  @"index" : @(ei + 2),
                  @"grid" : @(grid),
                  @"epsilon" : ei < 0 ? @0 : @(epsilons[ei]),
                  @"pen" : @[ @(axis == 0 ? pen : 4), @(axis == 1 ? pen : 4) ]
                });
            freeCanvas(c);
          }
        }
      }
    }
    CFRelease(font);
  }
}

/**
 * D7: the grid the pen lands on when subpixel quantization is off. The pen
 * moves in 1/1024 px steps along x and, separately, along y; masks that are
 * identical tell which steps share a pen. The last few masks of each size draw
 * the quantized pens of that size, to compare with the grid.
 */
static void probePenPhase(void) {
  unichar ch = 'H';
  const double sizes[] = {8, 12, 20, 32};
  const int steps[] = {5, 3, 2, 1};
  const int stepsY[] = {2, 1, 1, 1};
  const int w = 40, h = 40, fine = 1024;

  for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); si++) {
    double ppem = sizes[si];
    CTFontRef font = makeFont(kSansFile, ppem, variation(400));
    CGGlyph g = glyphFor(font, ch);

    for (int axis = 0; axis < 2; axis++) {
      int grid = axis == 0 ? steps[si] : stepsY[si];

      for (int k = 0; k <= fine; k++) {
        double pen = 6 + k / (double)fine;
        Canvas c = makeCanvas(w, h, CanvasAlpha8);
        applyFlags(c.ctx, (Flags){true, false, true, false});
        fill(c.ctx, 0, 0, 0);
        drawGlyph(c, font, g, axis == 0 ? pen : 6, axis == 1 ? pen : 6);
        dump(
            c, [NSString stringWithFormat:@"pp_%g_%d_%04d.raw", ppem, axis, k], @{
              @"probe" : @"penphase",
              @"font" : kSansFile,
              @"char" : [NSString stringWithCharacters:&ch length:1],
              @"ppem" : @(ppem),
              @"axis" : @(axis),
              @"k" : @(k),
              @"quant" : @NO,
              @"pen" : @[ @(axis == 0 ? pen : 6), @(axis == 1 ? pen : 6) ]
            });
        freeCanvas(c);
      }

      for (int j = 1; j < grid; j++) {
        double pen = 6 + j / (double)grid;
        Canvas c = makeCanvas(w, h, CanvasAlpha8);
        applyFlags(c.ctx, (Flags){true, false, true, true});
        fill(c.ctx, 0, 0, 0);
        drawGlyph(c, font, g, axis == 0 ? pen : 6, axis == 1 ? pen : 6);
        dump(
            c, [NSString stringWithFormat:@"pp_%g_%d_q%d.raw", ppem, axis, j], @{
              @"probe" : @"penphase",
              @"font" : kSansFile,
              @"char" : [NSString stringWithCharacters:&ch length:1],
              @"ppem" : @(ppem),
              @"axis" : @(axis),
              @"k" : @(j),
              @"quant" : @YES,
              @"pen" : @[ @(axis == 0 ? pen : 6), @(axis == 1 ? pen : 6) ]
            });
        freeCanvas(c);
      }
    }
    CFRelease(font);
  }
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    if (argc < 3) {
      fprintf(stderr, "usage: probe <flags|glyphpath|variations|sweep|coverage|smoothing|"
                      "smoothscan|sizes|yquant|ygrid|colors|blend|blendglyph|order|"
                      "inkscan|pen|pensteps|penthresholds|penround|penphase> OUT_DIR\n");
      return 2;
    }
    gOut = [NSString stringWithUTF8String:argv[2]];
    [[NSFileManager defaultManager] createDirectoryAtPath:gOut
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    gManifest = [NSMutableArray array];
    NSString *name = [NSString stringWithUTF8String:argv[1]];
    if ([name isEqualToString:@"flags"])
      probeFlags();
    else if ([name isEqualToString:@"glyphpath"])
      probeGlyphPath();
    else if ([name isEqualToString:@"variations"])
      probeVariations();
    else if ([name isEqualToString:@"sweep"])
      probeSweep();
    else if ([name isEqualToString:@"coverage"])
      probeCoverage();
    else if ([name isEqualToString:@"smoothing"])
      probeSmoothing();
    else if ([name isEqualToString:@"smoothscan"])
      probeSmoothScan();
    else if ([name isEqualToString:@"sizes"])
      probeSizes();
    else if ([name isEqualToString:@"yquant"])
      probeYQuant();
    else if ([name isEqualToString:@"ygrid"])
      probeYGrid();
    else if ([name isEqualToString:@"colors"])
      probeColors();
    else if ([name isEqualToString:@"blend"])
      probeBlend();
    else if ([name isEqualToString:@"blendglyph"])
      probeBlendGlyph();
    else if ([name isEqualToString:@"order"]) {
      if (argc < 7) die("usage: probe order OUT_DIR maskfirst|compfirst PPEM BACKGROUND INK");
      probeOrder(strcmp(argv[3], "maskfirst") == 0, atof(argv[4]), atoi(argv[5]), atoi(argv[6]));
    } else if ([name isEqualToString:@"inkscan"]) {
      if (argc < 7) die("usage: probe inkscan OUT_DIR PPEM R G B");
      probeInkScan(atof(argv[3]), atof(argv[4]), atof(argv[5]), atof(argv[6]));
    } else if ([name isEqualToString:@"pen"])
      probePen();
    else if ([name isEqualToString:@"pensteps"])
      probePenSteps();
    else if ([name isEqualToString:@"penthresholds"])
      probePenThresholds();
    else if ([name isEqualToString:@"penround"])
      probePenRound();
    else if ([name isEqualToString:@"penphase"])
      probePenPhase();
    else
      die("unknown probe");
    writeManifest();
  }
  return 0;
}
