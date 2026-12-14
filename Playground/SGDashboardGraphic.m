#import "SGDashboardGraphic.h"

#import <math.h>
#import <simd/simd.h>

typedef NS_ENUM(NSUInteger, SGGraphicKind) {
    SGGraphicHeading, SGGraphicMotion, SGGraphicAcceleration, SGGraphicGyro, SGGraphicMagnetic,
    SGGraphicSound, SGGraphicLocation, SGGraphicAltitude, SGGraphicSteps, SGGraphicBattery,
    SGGraphicBrightness, SGGraphicNetwork, SGGraphicDepth,
};

typedef struct {
    uint32_t ink, soft, accent, amber, line, tile, shadow, rose, peach, lavender;
} SGGraphicPalette;

static SGGraphicPalette SGPalette(BOOL dark) {
    return dark ?
        (SGGraphicPalette){0xfff1db, 0xc7b8d0, 0xf18c79, 0xd7ac77, 0x4d3f60, 0x302540, 0x3d3052, 0xd894a9, 0xffc186, 0xdbc9fa} :
        (SGGraphicPalette){0x332448, 0x6b5269, 0xb85861, 0x93603d, 0xdcd0ca, 0xfcf6ed, 0xe9e0f0, 0xa75670, 0xe4966b, 0x7c609b};
}

static CGFloat SGClamp(CGFloat value, CGFloat minimum, CGFloat maximum) {
    return fmax(minimum, fmin(maximum, value));
}

static void SGFillColor(CGContextRef ctx, uint32_t color) {
    CGContextSetRGBFillColor(ctx, (color >> 16) / 255., ((color >> 8) & 0xff) / 255., (color & 0xff) / 255., 1);
}

static void SGStrokeColor(CGContextRef ctx, uint32_t color, CGFloat width) {
    CGContextSetRGBStrokeColor(ctx, (color >> 16) / 255., ((color >> 8) & 0xff) / 255., (color & 0xff) / 255., 1);
    CGContextSetLineWidth(ctx, width);
}

static void SGAddPolygon(CGContextRef ctx, const CGPoint *points, size_t count, BOOL close) {
    CGContextAddLines(ctx, points, count);
    if (close) CGContextClosePath(ctx);
}

static void SGFillPolygon(CGContextRef ctx, const CGPoint *points, size_t count, uint32_t color) {
    CGContextBeginPath(ctx);
    SGAddPolygon(ctx, points, count, YES);
    SGFillColor(ctx, color);
    CGContextFillPath(ctx);
}

static void SGLine(CGContextRef ctx, CGPoint start, CGPoint end, uint32_t color, CGFloat width) {
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, start.x, start.y);
    CGContextAddLineToPoint(ctx, end.x, end.y);
    SGStrokeColor(ctx, color, width);
    CGContextStrokePath(ctx);
}

static void SGOval(CGContextRef ctx, CGPoint center, CGFloat rx, CGFloat ry, uint32_t fill) {
    SGFillColor(ctx, fill);
    CGContextFillEllipseInRect(ctx, CGRectMake(center.x - rx, center.y - ry, 2 * rx, 2 * ry));
}

static CGPoint SGOffset(CGPoint point, CGFloat x, CGFloat y) {
    return CGPointMake(point.x + x, point.y + y);
}

static CGPoint SGBetween(CGPoint a, CGPoint b, CGFloat fraction) {
    return CGPointMake(a.x + (b.x - a.x) * fraction, a.y + (b.y - a.y) * fraction);
}

static void SGDrawHeading(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    CGFloat radius = MIN(size.width, size.height) * .423;
    CGContextTranslateCTM(ctx, size.width / 2, size.height / 2 + radius * .035);
    CGFloat rim = radius * .96, dial = radius * .79;
    SGOval(ctx, CGPointZero, rim, rim, c.shadow);
    SGStrokeColor(ctx, c.amber, MAX(.65, radius * .019));
    CGContextStrokeEllipseInRect(ctx, CGRectMake(-rim, -rim, rim * 2, rim * 2));
    SGOval(ctx, CGPointZero, dial, dial, c.soft);
    const CGPoint leftEdge[] = {{-.897 * radius,-.168 * radius}, {-.924 * radius,-.23 * radius},
        {-.895 * radius,-.327 * radius}, {-.854 * radius,-.36 * radius}, {-.888 * radius,-.24 * radius}};
    const CGPoint rightEdge[] = {{.617 * radius,.657 * radius}, {.691 * radius,.61 * radius},
        {.738 * radius,.526 * radius}, {.774 * radius,.484 * radius}, {.73 * radius,.586 * radius}};
    SGFillPolygon(ctx, leftEdge, 5, c.rose);
    SGFillPolygon(ctx, rightEdge, 5, c.rose);

    // The triangular reference is fixed at magnetic north.
    CGFloat north = -radius * .88, cut = MAX(2.5, radius * .103);
    const CGPoint northMark[] = {{0,north - cut}, {cut * .84,north + cut * .56},
        {0,north + cut * .32}, {-cut * .84,north + cut * .56}};
    SGFillPolygon(ctx, northMark, 4, c.peach);

    CGContextRotateCTM(ctx, [sample[@"degrees"] doubleValue] * M_PI / 180);
    CGFloat length = radius * .68, span = radius * .176;
    const CGPoint nearRight[] = {{0,-length}, {span,radius * .08}, {0,radius * .023}};
    const CGPoint nearLeft[] = {{0,-length}, {0,radius * .023}, {-span,radius * .08}};
    const CGPoint tailLeft[] = {{-span * .72,radius * .077}, {0,radius * .025}, {0,length * .8}};
    const CGPoint tailRight[] = {{0,radius * .025}, {span * .72,radius * .077}, {0,length * .8}};
    SGFillPolygon(ctx, nearRight, 3, c.accent);
    SGFillPolygon(ctx, nearLeft, 3, c.peach);
    SGFillPolygon(ctx, tailLeft, 3, c.shadow);
    SGFillPolygon(ctx, tailRight, 3, c.lavender);
    SGOval(ctx, CGPointZero, radius * .049, radius * .049, c.amber);
}

static simd_quatd SGAttitude(NSDictionary *sample) {
    return simd_normalize(simd_quaternion([sample[@"x"] doubleValue], [sample[@"y"] doubleValue],
                                         [sample[@"z"] doubleValue], [sample[@"w"] doubleValue]));
}

// The fixed observer looks down onto the reference frame at a slight slant.
static simd_double3 SGObserverPoint(simd_double3 point) {
    double yaw = -.45, inclination = .55, roll = .12;
    double x = point.x * cos(yaw) + point.y * sin(yaw);
    double depth = point.y * cos(yaw) - point.x * sin(yaw);
    double y = depth * sin(inclination) - point.z * cos(inclination);
    double z = -depth * cos(inclination) - point.z * sin(inclination);
    return (simd_double3){x * cos(roll) - y * sin(roll), x * sin(roll) + y * cos(roll), -z};
}

static void SGDrawMotion(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    const simd_double3 mesh[] = {{-.52,.27,.12}, {.42,.32,.14}, {.06,-.51,.11}, {-.23,-.12,-.48}};
    const NSUInteger faces[][3] = {{0,1,2}, {0,2,3}, {1,3,2}, {0,3,1}};
    const uint32_t fills[] = {c.peach, c.lavender, c.accent, c.rose};
    const CGFloat apertures[] = {.60,.59,.48,.57};
    CGFloat scale = MIN(size.width, size.height) * .76;
    CGPoint center = CGPointMake(size.width / 2, size.height / 2);
    simd_quatd attitude = SGAttitude(sample);
    simd_double3 view[4];
    CGPoint vertices[4];
    // Core Motion's reference-to-device direction cosine matrix is the
    // transpose of the active quaternion rotation used for this mesh.
    for (NSUInteger index = 0; index < 4; index++) {
        view[index] = SGObserverPoint(simd_act(attitude, mesh[index]));
        CGFloat perspective = 1 / (1 - .43 * view[index].z);
        vertices[index] = SGOffset(center, scale * view[index].x * perspective, scale * view[index].y * perspective);
    }
    NSUInteger order[] = {0,1,2,3};
    double depths[4];
    for (NSUInteger face = 0; face < 4; face++) {
        const NSUInteger *indices = faces[face];
        depths[face] = view[indices[0]].z + view[indices[1]].z + view[indices[2]].z;
        NSUInteger index = face;
        while (index > 0 && depths[face] < depths[order[index - 1]]) {
            order[index] = order[index - 1];
            index--;
        }
        order[index] = face;
    }
    CGFloat edge = MAX(.6, scale * .012);
    for (NSUInteger index = 0; index < 4; index++) {
        NSUInteger face = order[index];
        const NSUInteger *ids = faces[face];
        CGPoint outer[] = {vertices[ids[0]], vertices[ids[1]], vertices[ids[2]]};
        CGPoint middle = CGPointMake((outer[0].x + outer[1].x + outer[2].x) / 3,
                                     (outer[0].y + outer[1].y + outer[2].y) / 3);
        CGPoint inner[] = {SGBetween(middle, outer[0], apertures[face]), SGBetween(middle, outer[1], apertures[face]),
            SGBetween(middle, outer[2], apertures[face])};
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, edge, edge);
        CGContextBeginPath(ctx);
        SGAddPolygon(ctx, outer, 3, YES);
        SGAddPolygon(ctx, inner, 3, YES);
        SGFillColor(ctx, c.shadow);
        CGContextEOFillPath(ctx);
        CGContextRestoreGState(ctx);
        CGContextBeginPath(ctx);
        SGAddPolygon(ctx, outer, 3, YES);
        SGAddPolygon(ctx, inner, 3, YES);
        SGFillColor(ctx, fills[face]);
        CGContextEOFillPath(ctx);
        if (face == 0) {
            const CGPoint key[] = {outer[2], SGBetween(outer[2], outer[0], .24), inner[2], SGBetween(outer[2], outer[1], .24)};
            SGFillPolygon(ctx, key, 4, c.ink);
        }
    }
}

static simd_double3 SGVector(NSDictionary *sample) {
    return (simd_double3){[sample[@"x"] doubleValue], [sample[@"y"] doubleValue], [sample[@"z"] doubleValue]};
}

static void SGAccelerationFold(CGContextRef ctx, CGFloat edge, CGPoint bend, CGFloat tall) {
    CGContextMoveToPoint(ctx, edge, -tall);
    CGContextAddCurveToPoint(ctx, edge, -tall * .54, bend.x, bend.y - tall * .45, bend.x, bend.y);
    CGContextAddCurveToPoint(ctx, bend.x, bend.y + tall * .45, edge, tall * .54, edge, tall);
}

static void SGDrawAcceleration(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    simd_double3 raw = simd_clamp(SGVector(sample) / 2, (simd_double3){-1,-1,-1}, (simd_double3){1,1,1});
    simd_double3 projected = SGObserverPoint(raw);
    CGFloat span = MIN(size.width, size.height), tall = span * .36, trim = span * .054;
    CGFloat thickness = span * (.12 + .04 * projected.z);
    CGPoint bend = CGPointMake(projected.x * span * .19, projected.y * span * .14);
    CGContextTranslateCTM(ctx, size.width / 2, size.height / 2);
    CGContextRotateCTM(ctx, -.24);
    for (NSInteger layer = -1; layer < 2; layer++) {
        CGFloat left = layer == 1 ? 0 : -trim, right = layer == 0 ? 0 : trim;
        CGFloat start = layer == 1 ? 0 : -thickness, end = layer == 0 ? 0 : thickness;
        CGContextSaveGState(ctx);
        if (layer == -1) CGContextTranslateCTM(ctx, 1, 1);
        CGContextBeginPath(ctx);
        SGAccelerationFold(ctx, left, SGOffset(bend, start, 0), tall);
        CGContextAddLineToPoint(ctx, right, tall);
        CGContextAddCurveToPoint(ctx, right, tall * .54, bend.x + end, bend.y + tall * .45, bend.x + end, bend.y);
        CGContextAddCurveToPoint(ctx, bend.x + end, bend.y - tall * .45, right, -tall * .54, right, -tall);
        CGContextClosePath(ctx);
        SGFillColor(ctx, layer == -1 ? c.shadow : layer == 0 ? c.accent : c.peach);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);
    }
    for (NSInteger end = -1; end <= 1; end += 2) {
        CGFloat y = end * tall, pin = span * .025;
        const CGPoint fastener[] = {{-.13 * span,y-pin}, {.12 * span,y-pin},
            {.135 * span,y+pin}, {-.125 * span,y+pin}};
        SGFillPolygon(ctx, fastener, 4, c.amber);
    }
}

static CGPoint SGArcPoint(simd_double3 u, simd_double3 v, CGFloat angle, CGFloat radius) {
    simd_double3 point = SGObserverPoint(radius * (u * cos(angle) + v * sin(angle)));
    return CGPointMake(point.x, point.y);
}

static void SGDrawGyro(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    simd_double3 rate = SGVector(sample);
    double speed = simd_length(rate);
    CGFloat radius = MIN(size.width, size.height) * .385;
    CGContextTranslateCTM(ctx, size.width / 2, size.height / 2);
    if (speed < .008) {
        CGFloat cut = MAX(2.4, radius * .10);
        const CGPoint rest[] = {{0,-cut}, {cut,0}, {0,cut}, {-cut,0}};
        SGFillPolygon(ctx, rest, 4, c.soft);
        return;
    }

    // The rate gives the plane's normal. Its sign controls the right-hand
    // direction of the arrow, while speed sets the swept angle.
    simd_double3 axis = rate / speed;
    const simd_double3 x = {1,0,0}, y = {0,1,0};
    simd_double3 u = simd_normalize(simd_cross(fabs(axis.x) < .82 ? x : y, axis));
    simd_double3 v = simd_cross(axis, u);
    const CGFloat start = -1.11, end = start + SGClamp(speed / 8, 0, 1) * 4.40;
    enum { Segments = 30 };
    CGPoint outline[(Segments + 1) * 2];
    for (NSUInteger index = 0; index <= Segments; index++) {
        CGFloat fraction = (CGFloat)index / Segments;
        CGFloat angle = start + (end - start) * fraction;
        CGFloat width = radius * (.025 + .047 * fraction);
        outline[index] = SGArcPoint(u, v, angle, radius + width);
        outline[2 * Segments + 1 - index] = SGArcPoint(u, v, angle, radius - width);
    }
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, .9, .9);
    SGFillPolygon(ctx, outline, sizeof(outline) / sizeof(*outline), c.shadow);
    CGContextRestoreGState(ctx);
    SGFillPolygon(ctx, outline, sizeof(outline) / sizeof(*outline), c.lavender);
    CGPoint tip = SGArcPoint(u, v, end, radius), previous = SGArcPoint(u, v, end - .04, radius);
    CGFloat slope = atan2(tip.y - previous.y, tip.x - previous.x), arrow = MAX(2.7, radius * .207);
    const CGPoint head[] = {SGOffset(tip, cos(slope)*arrow*.43, sin(slope)*arrow*.43),
        SGOffset(tip, -cos(slope+.55)*arrow, -sin(slope+.55)*arrow),
        SGOffset(tip, -cos(slope)*arrow*.57, -sin(slope)*arrow*.57),
        SGOffset(tip, -cos(slope-.55)*arrow, -sin(slope-.55)*arrow)};
    SGFillPolygon(ctx, head, 4, c.accent);
}

static void SGDrawMagnetic(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    simd_double3 field = SGObserverPoint(SGVector(sample));
    double strength = simd_length(field);
    CGFloat power = SGClamp(strength / 100, 0, 1);
    CGFloat r = MIN(size.width, size.height) * .42, spread = r * (.08 + power * .49);
    CGFloat projectedFraction = strength > 0 ? hypot(field.x, field.y) / strength : 0;
    CGFloat end = r * (.25 + power * .67) * projectedFraction;
    CGContextTranslateCTM(ctx, size.width / 2, size.height / 2);
    CGContextRotateCTM(ctx, atan2(field.y, field.x));
    if (power < .003) {
        SGLine(ctx, CGPointMake(-r*.17,0), CGPointMake(r*.17,0), c.soft, MAX(.8,r*.055));
        return;
    }
    const uint32_t pigments[] = {c.lavender, c.rose, c.accent, c.peach, c.lavender};
    for (NSInteger blade = -2; blade <= 2; blade++) {
        CGFloat fan = blade * spread / 2;
        CGFloat edge = MAX(.55, r * (blade == 0 ? .072 : .047));
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, -end*.76, fan*.27);
        CGContextAddCurveToPoint(ctx, -end*.30, fan*.54, -end*.06, fan*1.04, end*.22, fan-edge);
        CGContextAddCurveToPoint(ctx, end*.56, fan*.81-edge, end*.70, fan*.41, end, fan*.16);
        CGContextAddCurveToPoint(ctx, end*.74, fan*.42+edge, end*.57, fan*.84+edge, end*.22, fan+edge);
        CGContextAddCurveToPoint(ctx, -end*.06, fan*1.04, -end*.27, fan*.58, -end*.76, fan*.27);
        SGFillColor(ctx, pigments[blade + 2]);
        CGContextFillPath(ctx);
    }
    CGFloat cut = MAX(2.3, r*.087);
    if (projectedFraction < .16) {
        CGFloat mark = cut + r * .14 * power;
        SGOval(ctx, CGPointZero, mark, mark, field.z > 0 ? c.accent : c.lavender);
    } else {
        const CGPoint tip[] = {{end+cut,0}, {end-cut*.5,cut*.72}, {end-cut*.5,-cut*.72}};
        SGFillPolygon(ctx, tip, 3, c.accent);
    }
}

static void SGSoundCurve(CGContextRef ctx, CGPoint a, CGPoint b, CGFloat span, CGFloat bend, CGFloat direction) {
    CGContextAddCurveToPoint(ctx, a.x + direction * span * .68, a.y - bend * 1.09,
                                 b.x - direction * span * .64, b.y - bend * .89, b.x, b.y);
}

static void SGSoundStrip(CGContextRef ctx, CGPoint a, CGPoint b, CGPoint d, CGPoint e,
                         CGFloat span, CGFloat lift, uint32_t color) {
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, a.x, a.y);
    SGSoundCurve(ctx, a, b, span, lift, 1);
    CGContextAddLineToPoint(ctx, d.x, d.y);
    SGSoundCurve(ctx, d, e, span, lift, -1);
    CGContextClosePath(ctx);
    SGFillColor(ctx, color);
    CGContextFillPath(ctx);
}

static void SGDrawSound(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    CGFloat x = size.width / 2, y = size.height * .58, span = size.width * .39, depth = size.height * .115;
    CGFloat peak = SGClamp([sample[@"peak"] doubleValue], 0, 1);
    CGFloat lift = peak * size.height * .43;
    CGPoint left = CGPointMake(x - span, y + depth * .45), right = CGPointMake(x + span, y - depth * .43);
    CGPoint rear = CGPointMake(x - span * .79, y - depth * .71), far = CGPointMake(x + span * .78, y - depth * 1.57);
    CGFloat offset = MIN(3, size.height * .04);
    SGSoundStrip(ctx, SGOffset(left, 0, offset), SGOffset(right, 0, offset), far, rear, span, lift, c.shadow);
    SGSoundStrip(ctx, left, right, far, rear, span, lift, c.rose);
    SGSoundStrip(ctx, SGBetween(left, rear, .51), SGBetween(right, far, .51), far, rear, span, lift * .93, c.peach);
}

static void SGDrawLocation(CGContextRef ctx, CGSize size, NSDictionary *sample, CGPoint anchor, SGGraphicPalette c) {
    CGPoint center = CGPointMake(size.width / 2, size.height * .53);
    CGFloat spanX = size.width * .37, spanY = size.height * .29;
    const CGPoint base[] = {SGOffset(center, -spanX, 0), SGOffset(center, 0, -spanY),
                            SGOffset(center, spanX, 0), SGOffset(center, 0, spanY)};
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, MIN(3, size.height * .045));
    SGFillPolygon(ctx, base, 4, c.shadow);
    CGContextRestoreGState(ctx);
    SGFillPolygon(ctx, base, 4, c.tile);
    CGContextBeginPath(ctx);
    SGAddPolygon(ctx, base, 4, YES);
    SGStrokeColor(ctx, c.soft, .8);
    CGContextStrokePath(ctx);

    // Local equirectangular projection around the first fix. The diamond
    // uses the same scale for the displacement and horizontal accuracy.
    const double metersPerDegree = 111195;
    double latitude = [sample[@"latitude"] doubleValue], longitude = [sample[@"longitude"] doubleValue];
    double accuracy = [sample[@"accuracy"] doubleValue];
    double east = remainder(longitude - anchor.x, 360) * metersPerDegree * cos((anchor.y + latitude) * M_PI / 360);
    double north = (latitude - anchor.y) * metersPerDegree;
    double required = fabs(east) + fabs(north) + M_SQRT2 * accuracy;
    double extent = 100 * pow(2, ceil(log2(fmax(100, required) / 100)));
    CGPoint fix = SGOffset(center, spanX * east / extent, -spanY * north / extent);
    CGFloat uncertaintyX = spanX * accuracy / extent, uncertaintyY = spanY * accuracy / extent;
    if (uncertaintyX > 0 && uncertaintyY > 0) {
        CGContextSaveGState(ctx);
        CGContextBeginPath(ctx);
        SGAddPolygon(ctx, base, 4, YES);
        CGContextClip(ctx);
        CGContextSetAlpha(ctx, .51);
        SGOval(ctx, fix, uncertaintyX, uncertaintyY, c.lavender);
        CGContextRestoreGState(ctx);
    }
    CGFloat radius = MIN(size.width, size.height) * .054;
    CGPoint marker = SGOffset(fix, 0, -radius * 2.8);
    SGLine(ctx, fix, marker, c.ink, 1);
    SGOval(ctx, marker, radius + .5, radius + .5, c.ink);
    SGOval(ctx, marker, radius, radius, c.accent);
}

static void SGDrawAltitude(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    CGFloat x = size.width / 2, top = size.height * .16, bottom = size.height * .86;
    CGFloat r = MIN(size.width * .25, size.height * .16);
    CGFloat level = SGClamp([sample[@"altitude"] doubleValue] / 12, -1, 1);
    CGFloat y = size.height * (.51 - level * .27);
    SGLine(ctx, CGPointMake(x, top), CGPointMake(x, bottom), c.line, 1);
    SGLine(ctx, CGPointMake(x-r*.45, top), CGPointMake(x+r*.45, top), c.soft, 1);
    SGLine(ctx, CGPointMake(x-r*.45, bottom), CGPointMake(x+r*.45, bottom), c.soft, 1);
    const CGPoint profile[] = {{-1.48,-.38}, {-.25,-.38}, {-.25,-.06}, {.41,-.06},
        {.41,-.38}, {1.48,-.38}, {1.48,.25}, {.88,.55}, {-1.48,.55}};
    CGPoint slab[sizeof(profile) / sizeof(*profile)];
    for (NSUInteger index = 0; index < sizeof(slab) / sizeof(*slab); index++) {
        CGPoint point = profile[index];
        slab[index] = CGPointMake(x + point.x*r, y + (point.y - point.x * .20)*r);
    }
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, r*.23);
    SGFillPolygon(ctx, slab, sizeof(slab) / sizeof(*slab), c.rose);
    CGContextRestoreGState(ctx);
    SGFillPolygon(ctx, slab, sizeof(slab) / sizeof(*slab), c.lavender);
}

static void SGDrawSteps(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    NSUInteger steps = [sample[@"steps"] unsignedIntegerValue], impressions = MIN(5, steps);
    CGFloat stride = MIN(size.width * .10, size.height * .17);
    CGFloat scale = MIN(size.width * .047, size.height * .102);
    for (NSUInteger index = 0; index < impressions; index++) {
        CGFloat progress = (CGFloat)index / 4;
        CGFloat side = (steps - impressions + index) % 2 == 0 ? -1 : 1;
        CGFloat x = size.width * (.20 + .60 * progress);
        CGFloat y = size.height * (.63 - .23 * progress) + side * stride * .69;
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, x, y);
        CGContextRotateCTM(ctx, -.19 + side * .19);
        CGContextScaleCTM(ctx, scale, scale);
        CGContextSetAlpha(ctx, .44 + .56 * (index + 1) / impressions);
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, -.54, -.49);
        CGContextAddQuadCurveToPoint(ctx, .34, -.63, .64, -.31);
        CGContextAddQuadCurveToPoint(ctx, .86, 0, .58, .37);
        CGContextAddQuadCurveToPoint(ctx, .31, .62, -.61, .49);
        CGContextAddQuadCurveToPoint(ctx, -.89, .36, -.83, 0);
        CGContextAddQuadCurveToPoint(ctx, -.91, -.36, -.54, -.49);
        SGFillColor(ctx, side < 0 ? c.lavender : c.peach);
        CGContextFillPath(ctx);
        SGLine(ctx, CGPointMake(.08,-.38), CGPointMake(.08,.38), c.tile, .15);
        SGLine(ctx, CGPointMake(.40,-.26), CGPointMake(.40,.26), c.tile, .12);
        CGContextRestoreGState(ctx);
    }
}

static void SGBatteryPaper(CGContextRef ctx, const CGPoint *shape, size_t count, CGFloat shift,
                           uint32_t fill, uint32_t shadow) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, shift, 0);
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, .105);
    SGFillPolygon(ctx, shape, count, shadow);
    CGContextRestoreGState(ctx);
    SGFillPolygon(ctx, shape, count, fill);
    CGContextRestoreGState(ctx);
}

static void SGDrawBattery(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    NSInteger state = [sample[@"state"] integerValue];
    CGFloat slide = state == UIDeviceBatteryStateCharging || state == UIDeviceBatteryStateFull ? 0 : .53;
    CGFloat r = MIN(size.width * .145, size.height * .27);
    CGContextTranslateCTM(ctx, size.width / 2, size.height / 2);
    CGContextScaleCTM(ctx, r, r);
    CGContextConcatCTM(ctx, CGAffineTransformMake(1, -.075, 0, 1, 0, 0));
    const CGPoint tongue[] = {{-2.48,-.65}, {-2.17,-.96}, {-.61,-.96}, {-.61,-.31}, {.27,-.31},
        {.27,.29}, {-.82,.29}, {-.82,.80}, {-2.48,.80}};
    const CGPoint socket[] = {{-.22,-.78}, {1.99,-.78}, {2.44,-.40}, {2.44,.87},
        {-.22,.87}, {-.22,.41}, {.27,.41}, {.27,-.43}, {-.22,-.43}};
    const CGPoint corner[] = {{1.99+slide,-.78}, {1.99+slide,-.40}, {2.44+slide,-.40}};
    SGBatteryPaper(ctx, tongue, 9, -slide, c.rose, c.shadow);
    SGBatteryPaper(ctx, socket, 9, slide, c.peach, c.shadow);
    SGFillPolygon(ctx, corner, 3, c.amber);
}

static void SGDrawBrightness(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    CGFloat tone = .43 + .57 * SGClamp([sample[@"level"] doubleValue], 0, 1);
    CGFloat rx = size.width * .34, ry = size.height * .25;
    CGFloat x = size.width / 2, y = size.height * .48, shear = rx * .18;
    const CGPoint sheet[] = {{x-rx+shear,y-ry}, {x+rx+shear-ry*.48,y-ry}, {x+rx+shear,y-ry*.52},
        {x+rx-shear,y+ry}, {x-rx-shear,y+ry}};
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, 2);
    SGFillPolygon(ctx, sheet, 5, c.shadow);
    CGContextRestoreGState(ctx);
    uint32_t red = (uint32_t)lround((c.peach >> 16) * tone);
    uint32_t green = (uint32_t)lround(((c.peach >> 8) & 0xff) * tone);
    uint32_t blue = (uint32_t)lround((c.peach & 0xff) * tone);
    SGFillPolygon(ctx, sheet, 5, (red << 16) | (green << 8) | blue);
}

static void SGDrawNetwork(CGContextRef ctx, CGSize size, NSDictionary *sample, SGGraphicPalette c) {
    BOOL online = [sample[@"online"] boolValue];
    BOOL needsConnection = [sample[@"requiresConnection"] boolValue];
    CGFloat y = size.height * .43, r = MIN(size.width * .08, size.height * .19), mid = size.width / 2;
    CGFloat lean = size.height * .10, joint = y + size.height * .26;
    CGFloat split = online ? 0 : r * (needsConnection ? .43 : .75);
    CGPoint left = CGPointMake(size.width * .21, y + lean), right = CGPointMake(size.width * .79, y - lean);
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, left.x, left.y);
    CGContextAddQuadCurveToPoint(ctx, mid - r*1.8, joint, mid - split, joint);
    if (!online) CGContextMoveToPoint(ctx, mid + split, joint);
    CGContextAddQuadCurveToPoint(ctx, mid + r*1.8, joint, right.x, right.y);
    SGStrokeColor(ctx, online ? c.lavender : c.soft, MAX(1.5, r*.34));
    CGContextStrokePath(ctx);
    const CGPoint plugs[] = {left, right};
    for (NSUInteger index = 0; index < 2; index++) {
        CGPoint plug = plugs[index];
        SGOval(ctx, SGOffset(plug, 0, 2), r, r, c.shadow);
        SGOval(ctx, plug, r, r, online ? c.lavender : needsConnection ? c.amber : c.rose);
        SGOval(ctx, plug, r*.31, r*.31, c.tile);
    }
}

typedef struct { CGPoint point; CGFloat level, distance; } SGDepthVertex;
typedef struct { CGPoint corners[4]; CGFloat level, distance; } SGDepthFace;

static int SGDepthFaceOrder(const void *left, const void *right) {
    CGFloat a = ((const SGDepthFace *)left)->distance, b = ((const SGDepthFace *)right)->distance;
    return (a > b) - (a < b);
}

static void SGDrawDepth(CGContextRef ctx, CGSize size, NSDictionary *sample, CGFloat orbit) {
    NSData *data = sample[@"pixels"];
    NSUInteger width = [sample[@"width"] unsignedIntegerValue], height = [sample[@"height"] unsignedIntegerValue];
    if (width < 2 || height < 2 || data.length / sizeof(float) != width * height) return;
    const float *pixels = data.bytes;
    BOOL disparity = [sample[@"disparity"] boolValue];
    enum { MaxColumns = 34, MaxRows = 25 };
    NSUInteger columnCount = MIN(MaxColumns, width), rowCount = MIN(MaxRows, height);
    const CGFloat rasterScale = MAX(width, height), aspectX = width / rasterScale, aspectY = height / rasterScale;
    CGFloat yaw = (orbit - 13) * M_PI / 180, ca = cos(yaw), sa = sin(yaw), cp = cos(.55), sp = sin(.55);
    CGFloat scale = MIN(size.width / 1.21, size.height / .86);
    CGPoint center = CGPointMake(size.width / 2, size.height * .57);
    SGDepthVertex vertices[MaxRows][MaxColumns];
    for (NSUInteger row = 0; row < rowCount; row++) {
        NSUInteger sourceY = (row * (height - 1)) / (rowCount - 1);
        for (NSUInteger col = 0; col < columnCount; col++) {
            NSUInteger sourceX = (col * (width - 1)) / (columnCount - 1);
            double value = pixels[sourceY * width + sourceX];
            SGDepthVertex *vertex = &vertices[row][col];
            if (!isfinite(value) || value <= 0) {
                *vertex = (SGDepthVertex){.level = NAN};
                continue;
            }
            // The raster positions stay screen-relative. Height and color
            // encode the same fixed range, without reconstructing world points.
            CGFloat level = disparity ? SGClamp((value - .25) / 4.75, 0, 1) : SGClamp((4 - value) / 3.8, 0, 1);
            CGFloat x = aspectX * ((CGFloat)col / (columnCount - 1) - .5);
            CGFloat y = aspectY * ((CGFloat)row / (rowCount - 1) - .5);
            CGFloat px = x * ca - y * sa, py = x * sa + y * ca, relief = (level - .08) * .38;
            CGFloat screenY = py * sp - relief * cp, distance = py * cp + relief * sp;
            CGFloat zoom = 1 + distance * .13;
            *vertex = (SGDepthVertex){SGOffset(center, px * scale * zoom, screenY * scale * zoom), level, distance};
        }
    }
    SGDepthFace faces[(MaxRows - 1) * (MaxColumns - 1)];
    NSUInteger count = 0;
    for (NSUInteger row = 0; row + 1 < rowCount; row++) {
        for (NSUInteger col = 0; col + 1 < columnCount; col++) {
            const SGDepthVertex *a = &vertices[row][col], *b = &vertices[row][col + 1];
            const SGDepthVertex *d = &vertices[row + 1][col], *e = &vertices[row + 1][col + 1];
            if (isnan(a->level) || isnan(b->level) || isnan(d->level) || isnan(e->level)) continue;
            CGFloat low = MIN(MIN(a->level, b->level), MIN(d->level, e->level));
            CGFloat high = MAX(MAX(a->level, b->level), MAX(d->level, e->level));
            // Do not bridge an undefined sample or a sharp discontinuity.
            if (high - low > .125) continue;
            faces[count++] = (SGDepthFace){{a->point, b->point, e->point, d->point},
                (a->level + b->level + d->level + e->level) / 4, (a->distance + b->distance + d->distance + e->distance) / 4};
        }
    }
    qsort(faces, count, sizeof(*faces), SGDepthFaceOrder);
    const uint32_t pigments[] = {0x625079, 0x6e5b88, 0x80709a, 0x9c86b6, 0xb8a1cf,
        0xd6b3ca, 0xdba3ac, 0xe3988d, 0xedaf94, 0xffc186};
    if (!count) {
        // A sparse map can contain measurements without any complete faces.
        for (NSUInteger row = 0; row < rowCount; row++) {
            for (NSUInteger col = 0; col < columnCount; col++) {
                SGDepthVertex vertex = vertices[row][col];
                if (!isnan(vertex.level)) {
                    SGOval(ctx, vertex.point, 1, 1, pigments[MIN(9, (NSUInteger)(vertex.level * 10))]);
                }
            }
        }
        return;
    }
    for (NSUInteger index = 0; index < count; index++) {
        SGDepthFace *face = &faces[index];
        CGContextBeginPath(ctx);
        SGAddPolygon(ctx, face->corners, 4, YES);
        SGFillColor(ctx, pigments[MIN(9, (NSUInteger)(face->level * 10))]);
        CGContextSetRGBStrokeColor(ctx, .20, .14, .28, .22);
        CGContextSetLineWidth(ctx, .42);
        CGContextDrawPath(ctx, kCGPathFillStroke);
    }
}

@implementation SGDashboardGraphic {
    SGGraphicKind _kind;
    NSDictionary<NSString *, id> *_sample;
    CGPoint _locationAnchor;
    BOOL _hasLocationAnchor;
    CGFloat _depthOrbit;
}

- (instancetype)initWithIdentifier:(NSString *)identifier {
    if ((self = [super initWithFrame:CGRectZero])) {
        NSArray<NSString *> *identifiers = @[@"heading", @"motion", @"accel", @"gyro", @"magnetic", @"engine",
            @"location", @"altitude", @"steps", @"battery", @"brightness", @"network", @"camera-depth"];
        NSUInteger kind = [identifiers indexOfObject:identifier];
        NSAssert(kind != NSNotFound, @"Missing dashboard graphic for %@", identifier);
        _kind = (SGGraphicKind)kind;
        self.opaque = NO;
        self.contentMode = UIViewContentModeRedraw;
        self.userInteractionEnabled = NO;
    }
    return self;
}

- (void)displaySample:(NSDictionary<NSString *, id> *)sample {
    if (sample == _sample || [sample isEqualToDictionary:_sample]) return;
    _sample = [sample copy];
    if (_kind == SGGraphicLocation && sample && !_hasLocationAnchor) {
        _locationAnchor = CGPointMake([sample[@"longitude"] doubleValue], [sample[@"latitude"] doubleValue]);
        _hasLocationAnchor = YES;
    }
    [self setNeedsDisplay];
}

- (void)rotateDepthBy:(CGFloat)degrees {
    if (_kind != SGGraphicDepth || !_sample) return;
    _depthOrbit = SGClamp(_depthOrbit + degrees, -70, 70);
    [self setNeedsDisplay];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (@available(iOS 13.0, *)) {
        if (previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle) [self setNeedsDisplay];
    }
}

- (void)drawRect:(CGRect)rect {
    if (!_sample) return;
    BOOL dark = NO;
    if (@available(iOS 13.0, *)) dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    SGGraphicPalette c = SGPalette(dark);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGSize size = self.bounds.size;
    switch (_kind) {
        case SGGraphicHeading: SGDrawHeading(ctx, size, _sample, c); break;
        case SGGraphicMotion: SGDrawMotion(ctx, size, _sample, c); break;
        case SGGraphicAcceleration: SGDrawAcceleration(ctx, size, _sample, c); break;
        case SGGraphicGyro: SGDrawGyro(ctx, size, _sample, c); break;
        case SGGraphicMagnetic: SGDrawMagnetic(ctx, size, _sample, c); break;
        case SGGraphicSound: SGDrawSound(ctx, size, _sample, c); break;
        case SGGraphicLocation: SGDrawLocation(ctx, size, _sample, _locationAnchor, c); break;
        case SGGraphicAltitude: SGDrawAltitude(ctx, size, _sample, c); break;
        case SGGraphicSteps: SGDrawSteps(ctx, size, _sample, c); break;
        case SGGraphicBattery: SGDrawBattery(ctx, size, _sample, c); break;
        case SGGraphicBrightness: SGDrawBrightness(ctx, size, _sample, c); break;
        case SGGraphicNetwork: SGDrawNetwork(ctx, size, _sample, c); break;
        case SGGraphicDepth: SGDrawDepth(ctx, size, _sample, _depthOrbit); break;
    }
}

- (NSString *)readingDescription {
    if (!_sample) return nil;
    switch (_kind) {
        case SGGraphicHeading: {
            double degrees = fmod(round([_sample[@"degrees"] doubleValue]), 360);
            NSNumber *accuracy = _sample[@"accuracy"];
            if (!accuracy) return [NSString localizedStringWithFormat:@"%.0f°", degrees];
            return [NSString localizedStringWithFormat:@"%.0f°, %@ ±%.0f°",
                degrees, NSLocalizedString(@"Accuracy", nil), accuracy.doubleValue];
        }
        case SGGraphicMotion: {
            simd_double4 q = SGAttitude(_sample).vector;
            double roll = atan2(2 * (q.w*q.y - q.x*q.z), 1 - 2 * (q.x*q.x + q.y*q.y));
            double pitch = asin(SGClamp(2 * (q.w*q.x + q.y*q.z), -1, 1));
            double yaw = atan2(2 * (q.w*q.z - q.x*q.y), 1 - 2 * (q.x*q.x + q.z*q.z));
            return [NSString localizedStringWithFormat:@"%@ %.0f°, %@ %.0f°, %@ %.0f°",
                NSLocalizedString(@"Roll", nil), roll * 180 / M_PI, NSLocalizedString(@"Pitch", nil), pitch * 180 / M_PI,
                NSLocalizedString(@"Yaw", nil), yaw * 180 / M_PI];
        }
        case SGGraphicAcceleration:
        case SGGraphicGyro:
        case SGGraphicMagnetic: {
            simd_double3 v = SGVector(_sample);
            NSString *units = _kind == SGGraphicAcceleration ? @"g" : _kind == SGGraphicGyro ? @"rad/s" : @"µT";
            return [NSString localizedStringWithFormat:@"X %+.2f %@, Y %+.2f %@, Z %+.2f %@", v.x, units, v.y, units, v.z, units];
        }
        case SGGraphicSound: {
            double peak = [_sample[@"peak"] doubleValue];
            return peak > 0 ? [NSString localizedStringWithFormat:@"%.0f dBFS", 20 * log10(peak)] : @"−∞ dBFS";
        }
        case SGGraphicLocation:
            return [NSString localizedStringWithFormat:@"%@ %+.5f°, %@ %+.5f°, %@ %.0f m",
                NSLocalizedString(@"Latitude", nil), [_sample[@"latitude"] doubleValue],
                NSLocalizedString(@"Longitude", nil), [_sample[@"longitude"] doubleValue],
                NSLocalizedString(@"Horizontal accuracy", nil), [_sample[@"accuracy"] doubleValue]];
        case SGGraphicAltitude:
            return [NSString localizedStringWithFormat:@"%+.2f m", [_sample[@"altitude"] doubleValue]];
        case SGGraphicSteps:
            return [NSString localizedStringWithFormat:@"%llu", [_sample[@"steps"] unsignedLongLongValue]];
        case SGGraphicBattery: {
            NSInteger state = [_sample[@"state"] integerValue];
            NSString *status = NSLocalizedString(state == UIDeviceBatteryStateCharging ? @"Charging" :
                state == UIDeviceBatteryStateFull ? @"Full" : state == UIDeviceBatteryStateUnplugged ? @"Not charging" : @"Unknown", nil);
            NSNumber *level = _sample[@"level"];
            return level ? [NSString localizedStringWithFormat:@"%@, %.0f%%", status, level.doubleValue * 100] : status;
        }
        case SGGraphicBrightness:
            return [NSString localizedStringWithFormat:@"%.0f%%", [_sample[@"level"] doubleValue] * 100];
        case SGGraphicNetwork: {
            NSString *status = [_sample[@"online"] boolValue] ? @"Available" :
                [_sample[@"requiresConnection"] boolValue] ? @"Connection required" : @"Unavailable";
            return NSLocalizedString(status, nil);
        }
        case SGGraphicDepth: {
            BOOL disparity = [_sample[@"disparity"] boolValue];
            NSString *type = NSLocalizedString(disparity ? @"Disparity map" : @"Depth map", nil);
            NSString *accuracy = NSLocalizedString([_sample[@"relative"] boolValue] ? @"Relative accuracy" : @"Absolute accuracy", nil);
            NSData *data = _sample[@"pixels"];
            NSUInteger width = [_sample[@"width"] unsignedIntegerValue], height = [_sample[@"height"] unsignedIntegerValue];
            if (!width || !height || data.length / sizeof(float) != width * height) return nil;
            const float *values = data.bytes;
            float center = values[(height / 2) * width + (width / 2)];
            NSString *value = isfinite(center) && center > 0 ?
                [NSString localizedStringWithFormat:@"%.2f %@", center, disparity ? @"m⁻¹" : @"m"] : NSLocalizedString(@"No value", nil);
            return [NSString stringWithFormat:@"%@, %@, %@ %@", type, accuracy, NSLocalizedString(@"Center reading", nil), value];
        }
    }
    return nil;
}
@end
