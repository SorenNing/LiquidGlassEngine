#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#include <notify.h>
#include <unistd.h>
#include "../common/LGEProtocol.h"

@interface PSSpecifier : NSObject
- (id)propertyForKey:(NSString *)key;
- (void)setProperty:(id)value forKey:(NSString *)key;
@end

@interface PSListController : UIViewController {
    NSArray *_specifiers;
}
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (id)readPreferenceValue:(PSSpecifier *)specifier;
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier;
- (void)reloadSpecifiers;
@end

static NSString * const kLGEDomain = @LGE_ENGINE_DOMAIN;

// Forward declarations
static void LGEPostPrefsChanged(void);
static NSString *LGEStatusLabelFromDarwin(void);

static void LGEPostPrefsChanged(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kLGEDomain);
    notify_post(LGE_NOTIFY_PREFS_CHANGED);
}

static NSString *LGEStatusLabelFromDarwin(void) {
    int tok = -1;
    if (notify_register_check(LGE_STATUS_STATE_SLOT, &tok) != NOTIFY_STATUS_OK || tok < 0) {
        return @"未连接";
    }
    uint64_t raw = 0;
    uint32_t st = notify_get_state(tok, &raw);
    notify_cancel(tok);
    if (st != NOTIFY_STATUS_OK) return @"未连接";
    LGEBackendStatusCode code = LGEBackendStatusOffline;
    LGEPerformanceTier tier = LGEPerformanceTierBalanced;
    uint32_t pid = 0;
    if (!LGEUnpackStatusSlot(raw, &code, &tier, &pid)) {
        return @"未就绪（需重启用户空间）";
    }
    switch (code) {
        case LGEBackendStatusReady:
            return [NSString stringWithFormat:@"运行中 (PID %u)", pid];
        case LGEBackendStatusSafeMode:
            return @"安全模式（已暂停）";
        case LGEBackendStatusDisabled:
            return @"已关闭";
        case LGEBackendStatusOffline:
        default:
            return @"未连接";
    }
}

__attribute__((visibility("default")))
@interface LiquidGlassEngineListController : PSListController
@end

@implementation LiquidGlassEngineListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"LiquidGlassEngine" target:self];
    }
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!key.length) return [super readPreferenceValue:specifier];
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kLGEDomain);
    if (v) return CFBridgingRelease(v);
    return [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length) {
        CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kLGEDomain);
        LGEPostPrefsChanged();
    } else {
        [super setPreferenceValue:value specifier:specifier];
    }
}

- (NSString *)backendStatusText:(PSSpecifier *)specifier {
    (void)specifier;
    return LGEStatusLabelFromDarwin();
}

- (void)clearSafeModeGuard {
    unlink(LGE_BACKBOARD_GUARD_PATH);
    unlink(LGE_IDENTITY_PROBE_PATH);
    LGEPostPrefsChanged();
    [self reloadSpecifiers];
}

- (void)resetDefaults {
    NSBundle *bundle = [NSBundle bundleForClass:self.class];
    NSString *path = [bundle pathForResource:@"Defaults" ofType:@"plist"];
    NSDictionary *defaults = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    if ([defaults isKindOfClass:NSDictionary.class]) {
        for (NSString *key in defaults) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                     (__bridge CFPropertyListRef)defaults[key],
                                     (__bridge CFStringRef)kLGEDomain);
        }
    }
    LGEPostPrefsChanged();
    [self reloadSpecifiers];
}

@end
