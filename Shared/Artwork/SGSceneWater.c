#include "SGScenePaint.h"
#include <math.h>

// Gradients use each cutout's own unit box, so tall grasses and very flat
// ripples retain their illustrated light direction in either composition.
typedef struct {
    CGFloat offset;
    unsigned dream, lake;
    CGFloat alpha;
} WaterStop;

typedef struct {
    CGPoint origin, end;
    CGFloat radialRadius;
    size_t count;
    WaterStop stops[6];
} WaterWash;

static const WaterWash Field = {{.05,0},{.86,1},0,4,{
    {0,0x292746,0x86BCB3,1}, {.38,0x514772,0xB7DABE,1},
    {.78,0x826D96,0x84B8A6,1}, {1,0xA87E99,0x709D91,1}}};
static const WaterWash CoolGlow = {{.5,.5},{0,0},.5,3,{
    {0,0xBDCDE8,0xE6E4B8,.70}, {.51,0xB4BBDA,0xD4E4BE,.36}, {1,0x9C9BBF,0xBDE4BC,0}}};
static const WaterWash WarmGlow = {{.5,.5},{0,0},.5,3,{
    {0,0xF4BCB6,0xE6DDAE,.7}, {.48,0xE0A5BD,0xE2DDB9,.31}, {1,0xC5A3C5,0xBACDC0,0}}};
static const WaterWash Leaf = {{.73,.33},{0,0},.79,4,{
    {0,0xD9BCD0,0xDBEAB1,.15}, {.5,0xC0B5CE,0xB1D6AC,.18},
    {.79,0xE7BCC6,0x94C4AA,.67}, {1,0xB3C5D7,0x78AC9E,.26}}};
static const WaterWash Bed = {{0,0},{.8,1},0,3,{
    {0,0x767499,0x71AA99,1}, {.65,0x85789C,0x84AE98,1}, {1,0x625E81,0x528B80,1}}};
static const WaterWash Stone = {{0,0},{.5,1},0,3,{
    {0,0xBDADC3,0xBDD0AD,1}, {.72,0x9A92AF,0x96B6A1,1}, {1,0x787C9B,0x699C91,1}}};
static const WaterWash Sheet = {{0,.2},{1,.8},0,4,{
    {0,0x8989AC,0x599F97,.14}, {.35,0xC7D4DE,0x7BB4A3,.25},
    {.75,0xF2C4C9,0xB8CFAD,.4}, {1,0xA49EB9,0x97C8B2,.10}}};
static const WaterWash Rim = {{0,.12},{.96,.9},0,6,{
    {0,0x9FD7DF,0xA1CFC4,.10}, {.18,0xAFF4ED,0xE2DCBC,.82}, {.43,0xE9CAF0,0xE2DDBD,.80},
    {.61,0xFFDAC0,0xC6D6AF,.88}, {.78,0xE5A7C6,0xB4D8C3,.56}, {1,0xA7C8DB,0x8BB9A2,.08}}};
static const WaterWash Chalk = {{0,0},{1,1},0,4,{
    {0,0xC5D0F2,0xC3D8BD,.08}, {.32,0xFFE2D0,0xF8EBC1,.86},
    {.64,0xF6CDE2,0xE1E3BD,.74}, {1,0xBFCFE4,0xC1D1B8,.08}}};
static const WaterWash Blade = {{0,0},{.65,1},0,3,{
    {0,0xD9B7D6,0x8DB196,1}, {.46,0xA894BE,0x639E8C,1}, {1,0x635E83,0x488476,1}}};
static const WaterWash DeepBlade = {{0,0},{.7,1},0,3,{
    {0,0xBCA9C6,0x83AE91,1}, {.53,0x8A7CAA,0x598F7D,1}, {1,0x5B587B,0x427869,1}}};

static const WaterWash Vapour = {{.5,.5},{0,0},.5,3,{
    {0,0xE1EBF8,0xE1EBF8,.31}, {.45,0xE3C8E4,0xE3C8E4,.22}, {1,0xDAC0DC,0xDAC0DC,0}}};
static const WaterWash Glass = {{.1,1},{.89,0},0,5,{
    {0,0x97D1C8,0x97D1C8,0}, {.22,0xA2E6D9,0xA2E6D9,.13}, {.53,0xFBE2D0,0xFBE2D0,.20},
    {.76,0xE1C2E3,0xE1C2E3,.12}, {1,0xFFDAB9,0xFFDAB9,0}}};
static const WaterWash Crest = {{0,0},{1,0},0,5,{
    {0,0xABDFD7,0xABDFD7,0}, {.32,0xBBE8DD,0xBBE8DD,.38}, {.59,0xFFF0D2,0xFFF0D2,.7},
    {.83,0xF5D5DD,0xF5D5DD,.18}, {1,0xF4D4D7,0xF4D4D7,0}}};

static void WashPath(CGContextRef ctx, const WaterWash *wash, CGFloat clarity, CGFloat opacity, CGFloat lineWidth) {
    CGPathRef path = CGContextCopyPath(ctx);
    CGRect bounds = CGPathGetPathBoundingBox(path);
    CGPathRelease(path);

    SGSceneStop stops[6];
    for (size_t i = 0; i < wash->count; i++) {
        WaterStop stop = wash->stops[i];
        stops[i] = (SGSceneStop){stop.offset, SGSceneMixColor(stop.dream, stop.lake, clarity), opacity * stop.alpha};
    }
    CGContextSaveGState(ctx);
    if (lineWidth > 0) {
        CGContextSetLineWidth(ctx, lineWidth);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextReplacePathWithStrokedPath(ctx);
    }
    CGContextClip(ctx);
    CGContextTranslateCTM(ctx, bounds.origin.x, bounds.origin.y);
    CGContextScaleCTM(ctx, bounds.size.width, bounds.size.height);
    if (wash->radialRadius > 0) {
        SGSceneRadialGradient(ctx, wash->origin, wash->radialRadius, wash->radialRadius, stops, wash->count);
    } else {
        SGSceneLinearGradient(ctx, wash->origin, wash->end, stops, wash->count);
    }
    CGContextRestoreGState(ctx);
}

static void Glow(CGContextRef ctx, CGPoint center, CGFloat rx, CGFloat ry, const WaterWash *wash, CGFloat clarity, CGFloat opacity) {
    CGContextAddEllipseInRect(ctx, CGRectMake(center.x-rx, center.y-ry, 2*rx, 2*ry));
    WashPath(ctx, wash, clarity, opacity, 0);
}

static void LeafOutline(CGContextRef ctx) {
    CGContextMoveToPoint(ctx, 0, .11);
    CGContextAddCurveToPoint(ctx, -.34,.20, -.80,.59, -1,.31);
    CGContextAddCurveToPoint(ctx, -1.18,-.16, -.74,-.69, -.12,-.73);
    CGContextAddCurveToPoint(ctx, .42,-.82, 1.11,-.46, 1.05,.02);
    CGContextAddCurveToPoint(ctx, 1.04,.48, .51,.73, .12,.66);
    CGContextAddCurveToPoint(ctx, -.25,.62, -.51,.58, -.72,.47);
    CGContextClosePath(ctx);
}

static void FloatingLeaf(CGContextRef ctx, CGFloat w, CGFloat h, CGFloat k, double slow, double far, int square) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, (-.63+.055*slow)*w, (-.40+.07*far)*h);
    CGContextRotateCTM(ctx, SGSceneMix(-13+6*far, -9+4*slow, k)*M_PI/180);
    CGContextScaleCTM(ctx, (square ? 13 : 16)+k, SGSceneMix(14,8.4,k));
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, .11, SGSceneMix(.19,.69,k));
    LeafOutline(ctx);
    SGSceneFill(ctx, 0x397C72, SGSceneMix(.045,.3,k));
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);
    LeafOutline(ctx);
    WashPath(ctx, &Leaf, k, SGSceneMix(.62,1,k), 0);
    CGContextMoveToPoint(ctx, -.7,.48);
    CGContextAddQuadCurveToPoint(ctx, -.31,.26, .33,-.19);
    CGContextSetLineWidth(ctx, .035);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    SGSceneStroke(ctx, 0xF3E7BB, SGSceneMix(.32,.7,k));
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

// Each contour uses the same cubic knots in both states. Their offsets follow
// independent phases; increasing clarity lowers the amplitude at the lake bed.
static void Morph(CGPoint *result, const CGPoint *dream, const CGPoint *lake, size_t count,
                 CGFloat w, CGFloat h, CGFloat k, double time, CGFloat dx, CGFloat dy) {
    for (size_t i=0; i<count; i++) {
        result[i].x = w*(SGSceneMix(dream[i].x,lake[i].x,k) + dx*sin(i*1.13+time*.34));
        result[i].y = h*(SGSceneMix(dream[i].y,lake[i].y,k) + dy*sin(i*.83+time*.47));
    }
}

static void Contour(CGContextRef ctx, const CGPoint *points, size_t count) {
    CGContextMoveToPoint(ctx, points[0].x,points[0].y);
    for (size_t i=1; i<count; i+=3) {
        CGContextAddCurveToPoint(ctx, points[i].x,points[i].y, points[i+1].x,points[i+1].y, points[i+2].x,points[i+2].y);
    }
}

static void Ribbon(CGContextRef ctx, const CGPoint *outer, const CGPoint *inner, size_t count) {
    Contour(ctx, outer, count);
    CGContextAddLineToPoint(ctx, inner[count-1].x,inner[count-1].y);
    for (size_t i=count-1; i>=3; i-=3) {
        CGContextAddCurveToPoint(ctx, inner[i-1].x,inner[i-1].y, inner[i-2].x,inner[i-2].y, inner[i-3].x,inner[i-3].y);
    }
    CGContextClosePath(ctx);
}

static void LakeBed(CGContextRef ctx, CGFloat w, CGFloat h, CGFloat k, double time, double slow, double far) {
    const CGPoint dream[] = {{-1.12,.73},{-.81,.39},{-.48,.83},{-.20,.81},{.15,.82},{.54,.32},{1.12,.56}};
    const CGPoint lake[] = {{-1.12,.75},{-.76,.55},{-.53,.79},{-.15,.83},{.34,.9},{.69,.52},{1.12,.57}};
    CGPoint bank[7];
    Morph(bank, dream,lake,7, w,h,k,time, .032*(1-k),.047*(1-k));
    Contour(ctx, bank,7);
    CGContextAddLineToPoint(ctx, bank[6].x,h+2);
    CGContextAddLineToPoint(ctx, -w-4,h+2);
    CGContextClosePath(ctx);
    WashPath(ctx, &Bed, k, SGSceneMix(.60,.89,k), 0);

    const CGFloat stones[][4] = {{.61,.68,.14,.14}, {-.41,.86,.078,.091}};
    for (int i=0; i<2; i++) {
        const CGFloat *s = stones[i];
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, (s[0]+(1-k)*.025*far)*w, (s[1]+(1-k)*.028*slow)*h);
        CGContextScaleCTM(ctx, s[2]*w, s[3]*h);
        CGContextMoveToPoint(ctx, -1,.16);
        CGContextAddCurveToPoint(ctx, -.89,-.14, -.37,-.70, .05,-.65);
        CGContextAddCurveToPoint(ctx, .41,-.60, .64,-.16, 1,.05);
        CGContextAddCurveToPoint(ctx, .89,.27, .40,.46, -.14,.46);
        CGContextAddCurveToPoint(ctx, -.58,.46, -.89,.35, -1,.16);
        CGContextClosePath(ctx);
        WashPath(ctx, &Stone, k, SGSceneMix(.48,1,k), 0);
        CGContextRestoreGState(ctx);
    }
}

static void SurfaceReflections(CGContextRef ctx, CGFloat w, CGFloat h, CGFloat k, double time) {
    const CGPoint nearDream[] = {{-1.19,-.17},{-.93,-1.34},{-.42,-1.43},{-.51,-.72},{-.67,-.04},
                                 {-.72,.64},{-.38,.91},{-.18,1.08},{.07,1.10},{.23,1.18}};
    const CGPoint nearLake[] = {{-1.13,.25},{-.97,.29},{-.85,.34},{-.66,.43},{-.53,.49},
                                {-.35,.55},{-.23,.63},{-.14,.69},{.16,.66},{.32,.84}};
    CGPoint near[10], nearEdge[10];
    Morph(near, nearDream,nearLake,10, w,h,k,time, SGSceneMix(.035,.012,k),SGSceneMix(.095,.025,k));
    for (size_t i=0; i<10; i++) {
        nearEdge[i].x = near[i].x-SGSceneMix(4.7,1.6,k)*(1+.9*sin(i*.93+time*.35));
        nearEdge[i].y = near[i].y+SGSceneMix(2.8,1.2,k)*(1+.63*sin(i+time*.42));
    }
    Contour(ctx, near,10);
    CGContextAddLineToPoint(ctx, -w-5,h+7);
    CGContextAddLineToPoint(ctx, -w-5,-h-9);
    CGContextClosePath(ctx);
    WashPath(ctx, &Sheet, k, 1, 0);
    Ribbon(ctx, near,nearEdge,10);
    WashPath(ctx, &Rim, k, 1, 0);
    Contour(ctx, near,7);
    WashPath(ctx, &Chalk, k, 1, SGSceneMix(1.05,.65,k));

    const CGPoint farDream[] = {{-.10,-1.21},{.06,-.57},{.56,-.27},{.78,-.54},{1.03,-.82},{.79,-1.43},{1.18,-1.08}};
    const CGPoint farLake[] = {{-.33,-.54},{-.10,-.50},{.26,-.61},{.46,-.53},{.71,-.45},{.94,-.55},{1.18,-.65}};
    CGPoint far[7], farEdge[7];
    Morph(far, farDream,farLake,7, w,h,k,time, .027,SGSceneMix(.06,.019,k));
    for (size_t i=0; i<7; i++) {
        farEdge[i].x = far[i].x-(1-k)*1.9;
        farEdge[i].y = far[i].y-SGSceneMix(6.9,2,k)*(1+.72*sin(i*1.19+time*.27));
    }
    Ribbon(ctx, far,farEdge,7);
    WashPath(ctx, &Rim, k, 1, 0);
    Contour(ctx, far,4);
    WashPath(ctx, &Chalk, k, 1, SGSceneMix(.82,.54,k));

    const CGFloat waves[][4] = {{-.67,-.55,.185,-12}, {.52,.17,.19,4}, {.06,.62,.12,-7}};
    for (int i=0; i<3; i++) {
        const CGFloat *wave = waves[i];
        double phase = time*(.36+.025*i)+i*2.3;
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, (wave[0]+.045*sin(phase))*w, (wave[1]+.035*sin(phase+.5))*h);
        CGContextRotateCTM(ctx, SGSceneMix(wave[3],wave[3]*.2,k)*M_PI/180);
        CGContextScaleCTM(ctx, w*wave[2]*(1+.14*sin(phase)), SGSceneMix(4.3,1.9,k)*(1+.22*sin(phase+.8)));
        CGContextMoveToPoint(ctx, -1,0);
        CGContextAddCurveToPoint(ctx, -.52,-.9, .22,-.63, 1,-.04);
        CGContextAddCurveToPoint(ctx, .38,-.29, -.34,-.26, -1,0);
        CGContextClosePath(ctx);
        WashPath(ctx, &Chalk, k, SGSceneMix(.42,.89,k), 0);
        CGContextRestoreGState(ctx);
    }
}

static void Grasses(CGContextRef ctx, CGFloat w, CGFloat h, CGFloat k, double time, int square) {
    const CGFloat shore[][4] = {{-.94,.86,.22,-.72}, {-.97,.90,.10,-.55}, {-.91,.92,.34,-.42},
                                 {.94,.97,-.19,-.53}, {.97,.97,-.095,-.70}};
    for (int i=0; i<5; i++) {
        const CGFloat *blade = shore[i];
        CGFloat dir = blade[2]>0 ? 1 : -1;
        CGFloat flow = sin(time*.56-i*.62);
        CGFloat bx = blade[0]*w, by = blade[1]*h+5, length = blade[3]*h*(square ? 1 : .94);
        CGFloat tx = bx+blade[2]*w*SGSceneMix(.54,1,k)+dir*flow*SGSceneMix(5.9,2.6,k);
        CGFloat ty = by+length*SGSceneMix(1.09,1,k);
        CGFloat width = SGSceneMix(9,3.9,k)*(i%2 ? .78 : 1);
        CGFloat bend = SGSceneMix(6.4,3,k)*dir+flow*2;
        CGFloat mx = bx+(tx-bx)*.60+bend, my = by+length*.55;
        CGContextMoveToPoint(ctx, bx-dir*width*.94,by);
        CGContextAddCurveToPoint(ctx, bx+bend-dir*width*.72,by+length*.32, mx-dir*width,my, tx,ty);
        CGContextAddCurveToPoint(ctx, mx+dir*width*.66,my+length*.15, bx+bend+dir*width*.31,by+length*.23, bx+dir*width*.45,by);
        CGContextClosePath(ctx);
        WashPath(ctx, i%2 ? &Blade : &DeepBlade, k, SGSceneMix(.45,.89,k), 0);
    }
}

void SGDrawSceneWater(CGContextRef ctx, CGFloat progress, double time, int square) {
    CGFloat w = square ? 90 : 180, h = square ? 90 : 66;
    CGFloat k = progress*progress*(3-2*progress);
    double slow = sin(time*.43), far = sin(time*.26-.8);
    CGContextAddRect(ctx, CGRectMake(-w-1,-h-1,2*w+2,2*h+2));
    WashPath(ctx, &Field, k, 1, 0);
    Glow(ctx, CGPointMake(w*(-.54+.13*far),h*(-.47+.07*slow)), w*.85,h*1.20, &CoolGlow,k,1);
    Glow(ctx, CGPointMake(w*(.36+.075*slow),h*(-.4+.07*far)), w*.91,h*1.28, &WarmGlow,k,1);
    FloatingLeaf(ctx, w,h,k,slow,far,square);
    LakeBed(ctx, w,h,k,time,slow,far);
    SurfaceReflections(ctx, w,h,k,time);
    Grasses(ctx, w,h,k,time,square);
}

// A drawn phrase sampled at even intervals. Each peak keeps its height as it
// travels downstream. The small gaps separate syllables even in a still frame.
static const unsigned char SpeechPeaks[] = {
    0, 1, 4, 10, 15, 8, 11, 5, 2, 0, 0, 0,
    1, 3, 8, 13, 6, 9, 4, 1, 0, 0,
    2, 5, 11, 8, 4, 1, 0, 0, 0,
    1, 4, 9, 14, 11, 6, 9, 4, 2, 0, 0, 0
};

void SGDrawSceneMicrophoneWaveform(CGContextRef ctx, CGFloat progress, double time, CGFloat silence) {
    const CGFloat left = 79, length = 80, pitch = 3.5, barWidth = 1.85;
    const int count = sizeof(SpeechPeaks) / sizeof(SpeechPeaks[0]);
    double cursor = fmod(time * 5.3 + 17, count);
    if (cursor < 0) cursor += count;
    int latest = (int)floor(cursor);
    CGFloat offset = cursor - latest;
    CGFloat centerY = SGSceneMix(1.7, 5.1, progress) + .7 * sin(time * .41);
    unsigned rim = SGSceneMixColor(0x655271, 0x366c6e, progress);
    unsigned face = SGSceneMixColor(0xffe4d8, 0x447f79, progress);

    for (int slot = 0; (slot + offset) * pitch < length; ++slot) {
        CGFloat u = (slot + offset) * pitch / length;
        CGFloat edge = fmin(1, fmin(u, 1 - u) * 9);
        CGFloat alpha = edge * edge * (3 - 2 * edge);
        int sample = (latest - slot + count) % count;
        CGFloat peak = SpeechPeaks[sample] * (1 - silence);
        CGFloat x = left + u * length;
        // A fully muted sample is a round dot with the same spacing as a voiced bar.
        CGRect bar = CGRectMake(x - barWidth/2, centerY - (barWidth + peak)/2,
                                barWidth, barWidth + peak);
        CGPathRef capsule = CGPathCreateWithRoundedRect(bar, barWidth/2, barWidth/2, NULL);
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, .35, .55);
        SGSceneFill(ctx, rim, .65 * alpha);
        CGContextAddPath(ctx, capsule);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);

        double glint = .5 + .5 * cos(2 * M_PI * (u - time / 8.5));
        SGSceneFill(ctx, face, alpha * (.78 + .22 * glint));
        CGContextAddPath(ctx, capsule);
        CGContextFillPath(ctx);
        CGPathRelease(capsule);
    }
}

void SGDrawSceneFilm(CGContextRef ctx, CGFloat p, double time, int square) {
    CGFloat w = square ? 90 : 180, h = square ? 90 : 66;
    double sweep = sin(time*.34-.60), deep = sin(time*.29+.35);
    CGFloat y0 = SGSceneMix(-h*.23,h*.25,p)+SGSceneMix(10,2.5,p)*sweep;
    CGFloat y1 = SGSceneMix(32,-1,p)+SGSceneMix(8,2,p)*deep;
    CGFloat y2 = SGSceneMix(-38,9,p)+SGSceneMix(11,3,p)*sweep;
    CGFloat y3 = SGSceneMix(12,20,p)+SGSceneMix(10,3,p)*deep;
    CGFloat thickness = SGSceneMix(8,2.7,p);

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, w*.29*sin(.26*time-.43),y0+6);
    CGContextRotateCTM(ctx, (-9+3*sweep)*M_PI/180);
    CGContextScaleCTM(ctx, SGSceneMix(.98,.78,p),SGSceneMix(1.13,.23,p));
    Glow(ctx, CGPointZero, 90,18, &Vapour,0,SGSceneMix(1,.45,p));
    CGContextRestoreGState(ctx);

    // Only the slice of the animal beneath the moving film is displaced.
    const CGPoint edge[] = {{-w-5,y0},{-w*.60,y1},{w*.26,y2},{w+5,y3}};
    Contour(ctx, edge,4);
    CGContextAddLineToPoint(ctx, w+5,y3+thickness*.65);
    CGContextAddCurveToPoint(ctx, w*.30,y2+thickness*.65, -w*.54,y1+thickness*1.5, -w-5,y0+thickness*.8);
    CGContextClosePath(ctx);
    CGPathRef film = CGContextCopyPath(ctx);
    CGContextSaveGState(ctx);
    CGContextClip(ctx);
    SGDrawSceneRefractedAnimal(ctx,p,time,square);
    CGContextRestoreGState(ctx);
    CGContextAddPath(ctx, film);
    CGPathRelease(film);
    WashPath(ctx, &Glass, 0, 1, 0);
    Contour(ctx, edge,4);
    WashPath(ctx, &Crest, 0, 1, SGSceneMix(.78,.42,p));
}
