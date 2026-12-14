#import "SGDreamSceneView.h"
#import <QuartzCore/CADisplayLink.h>

@implementation SGDreamSceneView {
    CADisplayLink *_displayLink;
    double _sceneTime, _lastFrame, _transitionAge;
    CGFloat _progress, _start, _target;
    BOOL _hasState, _inactive;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.backgroundColor = UIColor.clearColor;
        self.contentMode = UIViewContentModeRedraw;
        self.userInteractionEnabled = NO;
        self.isAccessibilityElement = NO;
        _sceneTime = .35;
        _inactive = UIApplication.sharedApplication.applicationState != UIApplicationStateActive;
        NSNotificationCenter *notifications = NSNotificationCenter.defaultCenter;
        [notifications addObserver:self selector:@selector(willResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
        [notifications addObserver:self selector:@selector(didBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [notifications addObserver:self selector:@selector(motionChanged:) name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
    }
    return self;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updatePlayback];
}

- (void)willResignActive:(NSNotification *)note { _inactive = YES; [self updatePlayback]; }
- (void)didBecomeActive:(NSNotification *)note { _inactive = NO; [self updatePlayback]; }
- (void)motionChanged:(NSNotification *)note { [self updatePlayback]; }

- (void)updatePlayback {
    BOOL reducedMotion = UIAccessibilityIsReduceMotionEnabled();
    BOOL canPlay = _hasState && self.window && !_inactive && !reducedMotion;
    if (!canPlay) {
        [_displayLink invalidate];
        _displayLink = nil;
        _lastFrame = 0;
        // A table reload may briefly detach a card in the middle of a morph.
        if (reducedMotion || _inactive) _progress = _target;
        [self setNeedsDisplay];
    } else if (!_displayLink) {
        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(frame:)];
        _displayLink.preferredFramesPerSecond = 30;
        [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}

- (void)setProtectionEnabled:(BOOL)enabled animated:(BOOL)animated {
    CGFloat next = enabled ? 0 : 1;
    if (_hasState && next == _target && animated) return;
    BOOL transition = _hasState && animated && _displayLink;
    _hasState = YES;
    _start = _progress;
    _target = next;
    _transitionAge = 0;
    if (!transition) _progress = next;
    [self setNeedsDisplay];
    [self updatePlayback];
}

- (void)frame:(CADisplayLink *)link {
    CFTimeInterval dt = _lastFrame ? link.timestamp - _lastFrame : 0;
    _lastFrame = link.timestamp;
    // A table header can remain in its window after scrolling offscreen.
    CGRect inWindow = [self convertRect:self.bounds toView:self.window];
    if (!CGRectIntersectsRect(inWindow, self.window.bounds)) return;
    _sceneTime += dt;
    if (_progress != _target) {
        _transitionAge += dt;
        double duration = fmax(.12, 1.85 * fabs(_target - _start));
        CGFloat t = fmin(1, _transitionAge / duration);
        _progress = t >= 1 ? _target : _start + (_target - _start) * t * t * (3 - 2 * t);
    }
    [self setNeedsDisplay];
}

- (void)setSceneOptions:(SGDreamSceneOptions)sceneOptions {
    if (_sceneOptions == sceneOptions) return;
    _sceneOptions = sceneOptions;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    if (!_hasState) return;
    CGSize size = self.bounds.size;
    SGDrawDreamSceneWithOptions(UIGraphicsGetCurrentContext(), self.bounds, size.width < size.height * 1.5,
                               _progress, _sceneTime, self.sceneOptions);
}
@end
