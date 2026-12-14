#include "SGScenePaint.h"

#include <math.h>
#include <stdbool.h>

// Each paper shape uses matching cubic control points at both ends of the turn.
// The wing cuts are shared by the left and right halves of the butterfly.
static const CGFloat Forewing[] = {
    0,3,   5,-10,17,-25,28,-25,   41,-25,38,-7,28,0,   20,7,10,8,0,3
};
static const CGFloat Hindwing[] = {
    1,0,   15,-4,29,1,28,9,   27,16,17,15,15,21,
    12,30,3,23,1,12,   1,8,1,4,1,0
};
static const CGFloat WingGlint[] = {
    10,0,   17,-2,24,-10,27,-16,   31,-9,23,-1,10,0
};
static const CGFloat LeftAntenna[] = {
    -.7,-3,   -2,-12,-6,-16,-8.6,-16.2,   -9.7,-17,-8.6,-18.3,-7.4,-17.8,
    -1,-15,.1,-6,.7,-3
};
static const CGFloat RightAntenna[] = {
    -.4,-3,   .1,-10,4,-15,7.7,-15.8,   9,-16.2,9.6,-14.7,8.2,-14.1,
    5,-14,2,-9,1,-3
};
static const CGFloat ButterflyBody[] = {
    -1.9,-3,   -1.4,-4,1.3,-4,1.9,-3,   2.7,0,1.6,9,1.4,13.2,
    1.1,15,-1.4,15,-1.6,13,   -1.7,9,-2.8,0,-1.9,-3
};

typedef enum { NoMotion, PectoralFin, MovingEye } DetailMotion;
typedef struct {
    unsigned wingColor, fishColor;
    int side;                       // -1 far wing, 0 body, 1 near wing.
    unsigned curves;                // A disk has center and radius in each pose.
    const CGFloat *butterfly, *fish;
    DetailMotion motion;
} PaperShape;

static const CGFloat WingSpot[] = {26.75, -4.25, 1.75};
static const PaperShape Shapes[] = {
    // Far wings form the two forks of the tail.
    {0xBFAAE5, 0xBFAAE5, -1, 4, Hindwing, (const CGFloat[]){
        -22,2,   -33,-1,-43,4,-47,8,   -51,12,-56,20,-51,21,
        -44,23,-34,15,-29,10,   -27,7,-24,5,-22,2}, NoMotion},
    {0xEC8E82, 0xEC8E82, -1, 3, Forewing, (const CGFloat[]){
        -22,2,   -33,-3,-38,-17,-49,-18,   -57,-19,-53,-8,-44,-1,
        -36,5,-28,6,-22,2}, NoMotion},
    {0xFFE1AD, 0xFFE1AD, -1, 2, WingGlint, (const CGFloat[]){
        -32,1,   -38,0,-44,-6,-49,-12,   -45,-5,-42,0,-32,1}, NoMotion},
    {0xFFE6BD, 0xFFE6BD, -1, 0, WingSpot, (const CGFloat[]){-44,-2,1.45}, NoMotion},

    // The small dorsal fold peeks out from behind the rounding near wing.
    {0xF3A088, 0xF3A088, 1, 2, WingGlint, (const CGFloat[]){
        -15,-14,   -10,-18,-9,-31,-2,-31,   3,-31,7,-27,11,-23}, NoMotion},
    {0xDAC7F2, 0xDAC7F2, 1, 4, Hindwing, (const CGFloat[]){
        10,13,   9,18,4,27,-4,29,   -8,30,-7,25,-6,21,
        -5,18,-3,15,2,14,   4,13,8,13,10,13}, NoMotion},
    {0xFFC38A, 0xFFC38A, 1, 3, Forewing, (const CGFloat[]){
        -24,2,   -15,-5,-13,-24,8,-25,   26,-28,43,-16,43,-1,
        44,30,-2,34,-24,2}, NoMotion},
    {0xFFF0C6, 0xFFF0C6, 1, 2, WingGlint, (const CGFloat[]){
        -10,-10,   -4,-18,6,-23,15,-21,   6,-22,-3,-13,-10,-10}, NoMotion},

    // Antennae become a belly highlight and a warm cheek. The dark body
    // becomes the paddling fin, while the head travels to the wing spot.
    {0xFFF0C6, 0xFFF0C6, 0, 3, LeftAntenna, (const CGFloat[]){
        2,19,   7,20,14,20,19,18.5,   20,18,20,17.7,19,17.8,
        14,18.6,7,19.5,2,19}, NoMotion},
    {0xFFEDC6, 0xF6A084, 0, 3, RightAntenna, (const CGFloat[]){
        22.3,4.7,   23.4,2.8,28.2,2,30.1,3.4,   32.4,5.1,30,7.9,26.6,8.1,
        23.5,8.3,20.8,7,22.3,4.7}, NoMotion},
    {0x614653, 0xDD8B76, 0, 4, ButterflyBody, (const CGFloat[]){
        7,1.8,   6,6,1.3,11.6,-4.2,11.1,   -7.6,10.8,-6.8,7.6,-5.3,5.3,
        -3.6,2.9,-.2,1,2.4,.8,   4.4,.7,6.3,1,7,1.8}, PectoralFin},
    {0xFFF0C6, 0xFFF0C6, 1, 0, WingSpot, (const CGFloat[]){28.6,-5.6,5.75}, NoMotion},
    {0x392D49, 0x392D49, 0, 0, (const CGFloat[]){0,-5,2.9},
        (const CGFloat[]){29.4,-5.8,4.8}, MovingEye},
    {0xFFF3D9, 0xFFF3D9, 0, 0, (const CGFloat[]){0,-5,0},
        (const CGFloat[]){28.2,-7.5,1.35}, MovingEye},
};

static CGPoint ControlPoint(const CGFloat *coordinates, unsigned i, bool disk) {
    if (!disk) return CGPointMake(coordinates[2*i], coordinates[2*i+1]);
    static const CGPoint unit[] = {
        {1,0}, {1,.552285}, {.552285,1}, {0,1},
        {-.552285,1}, {-1,.552285}, {-1,0}, {-1,-.552285}, {-.552285,-1}, {0,-1},
        {.552285,-1}, {1,-.552285}, {1,0}
    };
    return CGPointMake(coordinates[0] + coordinates[2]*unit[i].x,
                       coordinates[1] + coordinates[2]*unit[i].y);
}

typedef struct {
    CGFloat x, y, angle, scale;
    CGFloat lift, tilt, glide, paddle, flap[3];
} AnimalPose;

static AnimalPose PoseAt(CGFloat p, double time, int square) {
    CGFloat current = sin(time*.38+.45);
    CGFloat breath = sin(time*2*M_PI/7.2);
    CGFloat wingBeat = time*2*M_PI/5.25;
    return (AnimalPose){
        .x = SGSceneMix(-2+8*sin(time*.35), (square ? 90 : 180)*.17*current, p),
        .y = SGSceneMix(-6+5*sin(time*.57-.8), 1.3+5*sin(time*.56+.3), p),
        .angle = SGSceneMix(2.3*current, -4.3+2.7*sin(time*.58), p) * M_PI/180,
        .scale = square ? SGSceneMix(1.04,.99,p) : SGSceneMix(1.08,1.01,p),
        .lift = SGSceneMix(1.5,1.15,p)*breath,
        .tilt = SGSceneMix(-.19+.025*breath, -.025+.026*breath, p),
        .glide = sin(time*2*M_PI/4.75),
        .paddle = 2.6*sin(time*2*M_PI/3.7+.7),
        .flap = {-.91*(.90+.10*cos(wingBeat+.45)), 1, .90+.10*cos(wingBeat)}
    };
}

static void DrawPaperShapes(CGContextRef ctx, AnimalPose pose, CGFloat p, bool shadow) {
    CGContextTranslateCTM(ctx, 0, pose.lift);
    CGContextRotateCTM(ctx, pose.tilt);
    for (unsigned s = 0; s < sizeof(Shapes)/sizeof(Shapes[0]); ++s) {
        const PaperShape *shape = &Shapes[s];
        bool disk = shape->curves == 0;
        unsigned count = disk ? 4 : shape->curves;
        CGFloat eyeTravel = shape->motion == MovingEye ? 29*p*(1-p) : 0;
        CGFloat wingWidth = 1.25*pose.flap[shape->side+1];
        CGFloat wingHeight = shape->side < 0 ? .92*1.25 : 1.25;
        CGPoint points[1 + 3*count];
        for (unsigned i = 0; i < 1+3*count; ++i) {
            CGPoint wing = ControlPoint(shape->butterfly, i, disk);
            CGPoint fish = ControlPoint(shape->fish, i, disk);
            CGFloat tail = fmin(1, fmax(0, (-fish.x-20)/33));
            CGFloat paddle = shape->motion == PectoralFin ? fmax(0, (7-fish.x)/15) : 0;
            CGFloat x = SGSceneMix(wing.x*wingWidth, fish.x+tail*tail*(2.4+2.4*pose.glide), p) + eyeTravel;
            CGFloat y = SGSceneMix(wing.y*wingHeight, fish.y+tail*tail*4.2*pose.glide+paddle*pose.paddle, p);
            points[i] = CGPointMake(x,y);
        }
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, points[0].x, points[0].y);
        for (unsigned i = 1; i < 1+3*count; i += 3) {
            CGContextAddCurveToPoint(ctx, points[i].x, points[i].y,
                points[i+1].x, points[i+1].y, points[i+2].x, points[i+2].y);
        }
        CGContextClosePath(ctx);
        unsigned rgb = shadow ? 0x426963 : SGSceneMixColor(shape->wingColor, shape->fishColor, p);
        SGSceneFill(ctx, rgb, 1);
        CGContextFillPath(ctx);
    }
}

static void DrawBody(CGContextRef ctx, AnimalPose pose, CGFloat p, CGFloat refraction) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, pose.x+refraction, pose.y-.4*refraction);
    CGContextRotateCTM(ctx, pose.angle);
    CGFloat scale = pose.scale*(1+refraction*.003);
    CGContextScaleCTM(ctx, scale, scale);
    DrawPaperShapes(ctx, pose, p, false);
    CGContextRestoreGState(ctx);
}

void SGDrawSceneAnimal(CGContextRef ctx, CGFloat progress, double time, int square) {
    AnimalPose pose = PoseAt(progress, time, square);
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, pose.x+SGSceneMix(8,4.2,progress),
                         pose.y+SGSceneMix(24,11.8,progress)+1.15*sin(time));
    CGContextRotateCTM(ctx, pose.angle-2*M_PI/180);
    CGContextScaleCTM(ctx, pose.scale*.99, pose.scale*SGSceneMix(.65,.87,progress));
    // Compositing the cutouts together keeps overlapping fins from darkening
    // the water twice. The layer only needs to cover the animal itself.
    CGContextSetAlpha(ctx, SGSceneMix(.035,.27,progress));
    CGContextBeginTransparencyLayerWithRect(ctx, CGRectMake(-85,-65,170,130), NULL);
    DrawPaperShapes(ctx, pose, progress, true);
    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
    DrawBody(ctx, pose, progress, 0);
}

void SGDrawSceneRefractedAnimal(CGContextRef ctx, CGFloat progress, double time, int square) {
    DrawBody(ctx, PoseAt(progress,time,square), progress, (1-progress)*2.7);
}
