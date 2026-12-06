#pragma once
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include "../common/LGEProtocol.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LGEGlassPreset) {
    LGEGlassPresetRoundedRect = 0, // Zero-IPC analytic rounded rect glass
    LGEGlassPresetCapsule     = 1, // Zero-IPC analytic pill/capsule glass (Dock, TabBar, Slider)
    LGEGlassPresetClear       = 2, // Zero-IPC ultra-clear low-frost glass
    LGEGlassPresetCustom      = 3, // Uses a dedicated parameter slot (custom params or compact SDF path)
};

@interface LGEGlassConfiguration : NSObject <NSCopying>

@property (nonatomic) LGEGlassPreset preset;
@property (nonatomic) LGEShapeKind shapeKind;
@property (nonatomic) CGFloat cornerRadius;          // Points (for RoundedRect)
@property (nonatomic) CGFloat bezelWidth;            // Points (default 14.0)
@property (nonatomic) CGFloat glassThickness;        // Optical curve thickness (default 16.0)
@property (nonatomic) CGFloat refractionScale;       // Refraction strength (default 2.4)
@property (nonatomic) CGFloat dispersionStrength;    // 0 = off, default 1.2 (3-tap RGB prism split)
@property (nonatomic) CGFloat clarityBoost;          // 0.0 .. 1.0 adaptive Rec.709 frost (default 0.55)
@property (nonatomic) CGFloat rimGlowStrength;       // GPU inner highlight intensity (default 1.0)
@property (nonatomic) CGFloat rimShadeStrength;      // GPU outer/inner shade intensity (default 1.0)
@property (nonatomic) CGFloat backdropScale;         // Default 0.5 (auto-clamped to performance tier)
@property (nonatomic, strong) UIColor *lightTintColor;
@property (nonatomic, strong) UIColor *darkTintColor;

+ (instancetype)roundedRectConfigurationWithCornerRadius:(CGFloat)cornerRadius;
+ (instancetype)capsuleConfiguration;
+ (instancetype)clearGlassConfigurationWithCornerRadius:(CGFloat)cornerRadius;
+ (instancetype)customPathConfiguration;

@end

@interface LGEGlassView : UIView

@property (nonatomic, copy) LGEGlassConfiguration *configuration;
@property (nonatomic, readonly) BOOL engineReady;
@property (nonatomic, readonly) BOOL filterAttached;
@property (nonatomic, readonly) NSInteger allocatedParamSlot; // -1 if using zero-IPC preset
@property (nonatomic, readonly) NSInteger allocatedSdfSlot;   // -1 unless CustomSDF is active
@property (nonatomic) BOOL fallbackBlurWhenUnavailable;       // Default YES (fail-closed soft fallback)

- (instancetype)initWithFrame:(CGRect)frame configuration:(LGEGlassConfiguration *)configuration;

/// Supply an arbitrary CGPath (in view-local coordinates) for CustomSDF mode.
/// Automatically rasterizes a compact 0.5x R8Unorm SDF (typically <60KB) and uploads only on hash change.
/// Pass NULL to clear custom SDF and revert to analytic shape.
- (BOOL)setCustomShapePath:(nullable CGPathRef)path;

/// Force filter rebind (called automatically on appearance change and preferences reload).
- (void)refreshGlassFilter;

/// Engine-wide runtime queries (zero disk I/O, reads Darwin state slot).
+ (LGEBackendStatusCode)backendStatus;
+ (LGEPerformanceTier)performanceTier;
+ (BOOL)isEngineAvailable;
+ (NSString *)engineVersion;

@end

#ifdef __cplusplus
extern "C" {
#endif

/// C convenience entrypoints for tweaks using dlsym() without hard ObjC link dependency.
UIView * _Nullable LGECreateGlassView(CGRect frame, NSInteger preset, CGFloat cornerRadius);
BOOL LGESetGlassViewCustomPath(UIView *view, CGPathRef _Nullable path);
uint32_t LGEGetBackendStatusCode(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
