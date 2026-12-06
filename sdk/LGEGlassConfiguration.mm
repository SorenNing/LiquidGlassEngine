#import "../include/LiquidGlassEngine.h"

__attribute__((visibility("default")))
@implementation LGEGlassConfiguration

- (instancetype)init {
    if ((self = [super init])) {
        _preset = LGEGlassPresetRoundedRect;
        _shapeKind = LGEShapeKindRoundedRect;
        _cornerRadius = 20.0;
        _bezelWidth = 14.0;
        _glassThickness = 16.0;
        _refractionScale = 2.4;
        _dispersionStrength = 1.2;
        _clarityBoost = 0.55;
        _rimGlowStrength = 1.0;
        _rimShadeStrength = 1.0;
        _backdropScale = 0.5;
        _lightTintColor = [UIColor colorWithRed:0.96 green:0.97 blue:1.00 alpha:0.12];
        _darkTintColor  = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:0.14];
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    LGEGlassConfiguration *c = [[[self class] allocWithZone:zone] init];
    c.preset = self.preset;
    c.shapeKind = self.shapeKind;
    c.cornerRadius = self.cornerRadius;
    c.bezelWidth = self.bezelWidth;
    c.glassThickness = self.glassThickness;
    c.refractionScale = self.refractionScale;
    c.dispersionStrength = self.dispersionStrength;
    c.clarityBoost = self.clarityBoost;
    c.rimGlowStrength = self.rimGlowStrength;
    c.rimShadeStrength = self.rimShadeStrength;
    c.backdropScale = self.backdropScale;
    c.lightTintColor = self.lightTintColor;
    c.darkTintColor = self.darkTintColor;
    return c;
}

+ (instancetype)roundedRectConfigurationWithCornerRadius:(CGFloat)cornerRadius {
    LGEGlassConfiguration *c = [self new];
    c.preset = LGEGlassPresetRoundedRect;
    c.shapeKind = LGEShapeKindRoundedRect;
    c.cornerRadius = cornerRadius;
    return c;
}

+ (instancetype)capsuleConfiguration {
    LGEGlassConfiguration *c = [self new];
    c.preset = LGEGlassPresetCapsule;
    c.shapeKind = LGEShapeKindCapsule;
    return c;
}

+ (instancetype)clearGlassConfigurationWithCornerRadius:(CGFloat)cornerRadius {
    LGEGlassConfiguration *c = [self new];
    c.preset = LGEGlassPresetClear;
    c.shapeKind = LGEShapeKindRoundedRect;
    c.cornerRadius = cornerRadius;
    c.clarityBoost = 0.25;
    c.lightTintColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    c.darkTintColor  = [UIColor colorWithWhite:0.1 alpha:0.06];
    return c;
}

+ (instancetype)customPathConfiguration {
    LGEGlassConfiguration *c = [self new];
    c.preset = LGEGlassPresetCustom;
    c.shapeKind = LGEShapeKindCustomSDF;
    c.bezelWidth = 16.0;
    c.glassThickness = 18.0;
    c.refractionScale = 2.6;
    c.clarityBoost = 0.65;
    return c;
}

@end
