#import "../include/LiquidGlassEngine.h"
#import "LGEGlassIPC.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <notify.h>
#include <unistd.h>
#include <math.h>

static NSHashTable<LGEGlassView *> *gLiveGlassViews = nil;

// Forward declarations
static void LGEInstallGlobalReloadObserver(void);
static void LGEReloadAllGlassViews(void);
static void LGEColorToRGBA(UIColor *color, float outRGBA[4]);

static void LGEReloadAllGlassViews(void) {
    NSArray<LGEGlassView *> *views = gLiveGlassViews.allObjects;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (LGEGlassView *v in views) {
        [v refreshGlassFilter];
    }
    [CATransaction commit];
}

static void LGEInstallGlobalReloadObserver(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        int tokReload = 0;
        notify_register_dispatch(LGE_NOTIFY_PARAMS_RELOAD, &tokReload, dispatch_get_main_queue(), ^(__unused int t) {
            LGEReloadAllGlassViews();
        });
        int tokSafe = 0;
        notify_register_dispatch(LGE_NOTIFY_SAFE_MODE, &tokSafe, dispatch_get_main_queue(), ^(__unused int t) {
            LGEReloadAllGlassViews();
        });
    });
}

static void LGEColorToRGBA(UIColor *color, float outRGBA[4]) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (color && [color getRed:&r green:&g blue:&b alpha:&a]) {
        outRGBA[0] = (float)r;
        outRGBA[1] = (float)g;
        outRGBA[2] = (float)b;
        outRGBA[3] = (float)a;
    } else {
        outRGBA[0] = outRGBA[1] = outRGBA[2] = 1.0f;
        outRGBA[3] = 0.0f;
    }
}

__attribute__((visibility("default")))
@interface LGEGlassView () {
    LGEGlassConfiguration *_configuration;
    NSString *_groupName;
    BOOL _backdropConfigured;
    BOOL _filterAttached;
    BOOL _refreshVariant;
    double _appliedScale;
    int32_t _paramSlot;
    int32_t _sdfSlot;
    uint64_t _lastSdfHash;
    CGPathRef _customPath;
    CAShapeLayer *_customMaskLayer;
    UIVisualEffectView *_fallbackBlurView;
}
@end

@implementation LGEGlassView

+ (Class)layerClass {
    return NSClassFromString(@"CABackdropLayer") ?: CALayer.class;
}

+ (LGEBackendStatusCode)backendStatus {
    LGEBackendStatusCode code = LGEBackendStatusOffline;
    LGEQueryBackendStatus(&code, NULL, NULL);
    return code;
}

+ (LGEPerformanceTier)performanceTier {
    LGEPerformanceTier tier = LGEPerformanceTierBalanced;
    LGEQueryBackendStatus(NULL, &tier, NULL);
    return tier;
}

+ (BOOL)isEngineAvailable {
    return [self backendStatus] == LGEBackendStatusReady;
}

+ (NSString *)engineVersion {
    return @LGE_ENGINE_VERSION_STRING;
}

- (instancetype)initWithFrame:(CGRect)frame {
    return [self initWithFrame:frame configuration:[LGEGlassConfiguration new]];
}

- (instancetype)initWithFrame:(CGRect)frame configuration:(LGEGlassConfiguration *)configuration {
    if ((self = [super initWithFrame:frame])) {
        _configuration = [configuration copy] ?: [LGEGlassConfiguration new];
        _fallbackBlurWhenUnavailable = YES;
        _paramSlot = -1;
        _sdfSlot = -1;
        _appliedScale = -1.0;

        static unsigned int counter = 0;
        unsigned int viewId = __atomic_add_fetch(&counter, 1u, __ATOMIC_ACQ_REL);
        static uint32_t salt = 0;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ salt = arc4random(); });
        _groupName = [NSString stringWithFormat:@"com.ning.lge.p%d.%08x.g%u", getpid(), salt, viewId];

        self.userInteractionEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;

        if (!gLiveGlassViews) gLiveGlassViews = [NSHashTable weakObjectsHashTable];
        [gLiveGlassViews addObject:self];
        LGEInstallGlobalReloadObserver();

        [self syncSlotAllocationAndParams];
        [self applyGlassFilter];
    }
    return self;
}

- (void)dealloc {
    [gLiveGlassViews removeObject:self];
    if (_customPath) {
        CGPathRelease(_customPath);
        _customPath = NULL;
    }
    if (_sdfSlot >= 0) {
        LGEReleaseSdfSlot(_sdfSlot);
        _sdfSlot = -1;
    }
    if (_paramSlot >= 0) {
        LGEReleaseParamSlot(_paramSlot);
        _paramSlot = -1;
    }
}

- (LGEGlassConfiguration *)configuration {
    return [_configuration copy];
}

- (void)setConfiguration:(LGEGlassConfiguration *)configuration {
    _configuration = [configuration copy] ?: [LGEGlassConfiguration new];
    [self syncSlotAllocationAndParams];
    _filterAttached = NO;
    [self applyGlassFilter];
}

- (BOOL)engineReady {
    return [LGEGlassView isEngineAvailable] && _filterAttached;
}

- (BOOL)filterAttached {
    return _filterAttached;
}

- (NSInteger)allocatedParamSlot {
    return (NSInteger)_paramSlot;
}

- (NSInteger)allocatedSdfSlot {
    return (NSInteger)_sdfSlot;
}

- (BOOL)needsDedicatedParamSlot {
    return _configuration.preset == LGEGlassPresetCustom ||
           _configuration.shapeKind == LGEShapeKindCustomSDF ||
           _customPath != NULL;
}

- (void)syncSlotAllocationAndParams {
    if (![self needsDedicatedParamSlot]) {
        if (_sdfSlot >= 0) {
            LGEReleaseSdfSlot(_sdfSlot);
            _sdfSlot = -1;
            _lastSdfHash = 0;
        }
        if (_paramSlot >= 0) {
            LGEReleaseParamSlot(_paramSlot);
            _paramSlot = -1;
        }
        return;
    }

    if (_paramSlot < 0) {
        _paramSlot = LGEAcquireParamSlot();
    }
    if (_customPath && _sdfSlot < 0) {
        _sdfSlot = LGEAcquireSdfSlot();
    } else if (!_customPath && _sdfSlot >= 0) {
        LGEReleaseSdfSlot(_sdfSlot);
        _sdfSlot = -1;
        _lastSdfHash = 0;
    }

    if (_paramSlot < 0) return;

    LGESlotParams sp{};
    sp.shapeKind = _customPath ? (uint32_t)LGEShapeKindCustomSDF : (uint32_t)_configuration.shapeKind;
    sp.sdfSlotIndex = _customPath ? _sdfSlot : -1;
    sp.cornerRadiusPt = (float)fmax(0.0, _configuration.cornerRadius);
    sp.bezelWidthPt = (float)fmax(1.0, _configuration.bezelWidth);
    sp.glassThickness = (float)fmax(1.0, _configuration.glassThickness);
    sp.refractionScale = (float)fmax(0.0, _configuration.refractionScale);
    sp.dispersionStrength = (float)fmax(0.0, _configuration.dispersionStrength);
    sp.clarityBoost = (float)fmin(fmax(0.0, _configuration.clarityBoost), 1.0);
    sp.rimGlowStrength = (float)fmax(0.0, _configuration.rimGlowStrength);
    sp.rimShadeStrength = (float)fmax(0.0, _configuration.rimShadeStrength);
    sp.backdropZoom = 1.0f;
    LGEColorToRGBA(_configuration.lightTintColor, sp.tintLight);
    LGEColorToRGBA(_configuration.darkTintColor, sp.tintDark);
    LGEWriteParamSlot(_paramSlot, &sp);
}

- (BOOL)setCustomShapePath:(CGPathRef)path {
    if (_customPath) {
        CGPathRelease(_customPath);
        _customPath = NULL;
    }
    if (path && !CGPathIsEmpty(path)) {
        _customPath = CGPathRetain(path);
        _configuration.preset = LGEGlassPresetCustom;
        _configuration.shapeKind = LGEShapeKindCustomSDF;
    } else {
        _lastSdfHash = 0;
        if (_configuration.shapeKind == LGEShapeKindCustomSDF) {
            _configuration.shapeKind = LGEShapeKindRoundedRect;
        }
    }
    [self syncSlotAllocationAndParams];
    BOOL uploaded = [self uploadCustomSdfIfNeeded];
    [self syncMaskAndCorners];
    _filterAttached = NO;
    [self applyGlassFilter];
    return uploaded;
}

- (BOOL)uploadCustomSdfIfNeeded {
    if (!_customPath || _sdfSlot < 0) return YES;
    CGSize sz = self.bounds.size;
    if (!(sz.width > 1.0) || !(sz.height > 1.0)) return NO;
    // Compact 0.5x SDF scale (or 0.75x in High tier) — keeps payload ~30-80KB instead of 3.6MB!
    LGEPerformanceTier tier = [LGEGlassView performanceTier];
    float sdfScale = (tier == LGEPerformanceTierHigh) ? 0.75f : 0.5f;
    return LGEPublishCompactPathSdf(_sdfSlot, _customPath, sz, sdfScale, (float)_configuration.bezelWidth, &_lastSdfHash);
}

- (void)syncMaskAndCorners {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (_customPath) {
        if (!_customMaskLayer) {
            _customMaskLayer = [CAShapeLayer layer];
            _customMaskLayer.fillColor = UIColor.blackColor.CGColor;
        }
        _customMaskLayer.frame = self.bounds;
        _customMaskLayer.path = _customPath;
        self.layer.mask = _customMaskLayer;
        self.layer.cornerRadius = 0.0;
    } else {
        if (self.layer.mask == _customMaskLayer) {
            self.layer.mask = nil;
        }
        CGFloat shortest = fmin(CGRectGetWidth(self.bounds), CGRectGetHeight(self.bounds));
        CGFloat r = (_configuration.shapeKind == LGEShapeKindCapsule || _configuration.preset == LGEGlassPresetCapsule)
            ? (shortest * 0.5)
            : fmin(fmax(0.0, _configuration.cornerRadius), shortest * 0.5);
        self.layer.cornerRadius = r;
        self.layer.cornerCurve = kCACornerCurveCircular;
        self.layer.masksToBounds = YES;
    }
    [CATransaction commit];
}

- (NSString *)effectiveFilterType {
    BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    NSString *modeSuffix = dark ? @"dark" : @"light";
    NSString *refreshSuffix = _refreshVariant ? @".r" : @"";
    if (_paramSlot >= 0) {
        return [NSString stringWithFormat:@LGE_FILTER_PREFIX "slot.%d.%@%@", _paramSlot, modeSuffix, refreshSuffix];
    }
    switch (_configuration.preset) {
        case LGEGlassPresetCapsule:
            return [NSString stringWithFormat:@LGE_FILTER_PREFIX "capsule.%@%@", modeSuffix, refreshSuffix];
        case LGEGlassPresetClear:
            return [NSString stringWithFormat:@LGE_FILTER_PREFIX "clear.%@%@", modeSuffix, refreshSuffix];
        case LGEGlassPresetRoundedRect:
        case LGEGlassPresetCustom:
        default:
            return [NSString stringWithFormat:@LGE_FILTER_PREFIX "rect.%@%@", modeSuffix, refreshSuffix];
    }
}

- (void)updateFallbackBlurVisibility:(BOOL)showFallback {
    if (!showFallback || !_fallbackBlurWhenUnavailable) {
        if (_fallbackBlurView) {
            [_fallbackBlurView removeFromSuperview];
            _fallbackBlurView = nil;
        }
        return;
    }
    if (!_fallbackBlurView) {
        UIBlurEffect *eff = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial];
        _fallbackBlurView = [[UIVisualEffectView alloc] initWithEffect:eff];
        _fallbackBlurView.userInteractionEnabled = NO;
        _fallbackBlurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self insertSubview:_fallbackBlurView atIndex:0];
    }
    _fallbackBlurView.frame = self.bounds;
}

- (void)applyGlassFilter {
    [self syncMaskAndCorners];
    LGEBackendStatusCode status = [LGEGlassView backendStatus];
    if (status != LGEBackendStatusReady) {
        self.layer.filters = nil;
        _filterAttached = NO;
        [self updateFallbackBlurVisibility:YES];
        return;
    }

    CALayer *layer = self.layer;
    @try {
        Class backdropClass = NSClassFromString(@"CABackdropLayer");
        if (!backdropClass || ![layer isKindOfClass:backdropClass]) {
            [self updateFallbackBlurVisibility:YES];
            return;
        }
        if (!_backdropConfigured) {
            [layer setValue:@NO forKey:@"layerUsesCoreImageFilters"];
            [layer setValue:@NO forKey:@"windowServerAware"];
            [layer setValue:_groupName forKey:@"groupName"];
            [layer setValue:@"com.ning.lge" forKey:@"groupNamespace"];
            [layer setValue:@YES forKey:@"ignoresScreenClip"];
            _backdropConfigured = YES;
        }
        LGEPerformanceTier tier = [LGEGlassView performanceTier];
        double targetScale = (tier == LGEPerformanceTierHigh) ? fmin(fmax(_configuration.backdropScale, 0.5), 0.75) : 0.5;
        if (fabs(targetScale - _appliedScale) > 0.02) {
            [layer setValue:@(targetScale) forKey:@"scale"];
            _appliedScale = targetScale;
        }

        NSString *effective = [self effectiveFilterType];
        NSArray *existing = layer.filters;
        if (_filterAttached && existing.count == 1) {
            NSString *cur = nil;
            @try { cur = [existing.firstObject valueForKey:@"type"]; }
            @catch (__unused NSException *e) {}
            if ([cur isEqualToString:effective]) {
                [self updateFallbackBlurVisibility:NO];
                return;
            }
        }

        Class filterClass = NSClassFromString(@"CAFilter");
        if (!filterClass) {
            [self updateFallbackBlurVisibility:YES];
            return;
        }
        id filter = ((id (*)(id, SEL, id))objc_msgSend)(filterClass, NSSelectorFromString(@"filterWithType:"), effective);
        if (!filter) {
            [self updateFallbackBlurVisibility:YES];
            return;
        }
        layer.filters = @[filter];
        _filterAttached = YES;
        [self updateFallbackBlurVisibility:NO];
    } @catch (__unused NSException *e) {
        _filterAttached = NO;
        [self updateFallbackBlurVisibility:YES];
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) {
        [self uploadCustomSdfIfNeeded];
        [self applyGlassFilter];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self syncMaskAndCorners];
    if (_customPath) {
        [self uploadCustomSdfIfNeeded];
    }
    if (_fallbackBlurView) {
        _fallbackBlurView.frame = self.bounds;
    }
    if (!_filterAttached) {
        [self applyGlassFilter];
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle) {
        _filterAttached = NO;
        [self applyGlassFilter];
    }
}

- (void)refreshGlassFilter {
    _refreshVariant = !_refreshVariant;
    _appliedScale = -1.0;
    _filterAttached = NO;
    [self syncSlotAllocationAndParams];
    [self uploadCustomSdfIfNeeded];
    [self applyGlassFilter];
    [self.layer setNeedsDisplay];
}

@end

extern "C" {

__attribute__((visibility("default")))
UIView *LGECreateGlassView(CGRect frame, NSInteger preset, CGFloat cornerRadius) {
    LGEGlassConfiguration *cfg = nil;
    switch ((LGEGlassPreset)preset) {
        case LGEGlassPresetCapsule:
            cfg = [LGEGlassConfiguration capsuleConfiguration];
            break;
        case LGEGlassPresetClear:
            cfg = [LGEGlassConfiguration clearGlassConfigurationWithCornerRadius:cornerRadius];
            break;
        case LGEGlassPresetCustom:
            cfg = [LGEGlassConfiguration customPathConfiguration];
            cfg.cornerRadius = cornerRadius;
            break;
        case LGEGlassPresetRoundedRect:
        default:
            cfg = [LGEGlassConfiguration roundedRectConfigurationWithCornerRadius:cornerRadius];
            break;
    }
    return [[LGEGlassView alloc] initWithFrame:frame configuration:cfg];
}

__attribute__((visibility("default")))
BOOL LGESetGlassViewCustomPath(UIView *view, CGPathRef path) {
    if (![view isKindOfClass:LGEGlassView.class]) return NO;
    return [(LGEGlassView *)view setCustomShapePath:path];
}

__attribute__((visibility("default")))
uint32_t LGEGetBackendStatusCode(void) {
    return (uint32_t)[LGEGlassView backendStatus];
}

} // extern "C"
