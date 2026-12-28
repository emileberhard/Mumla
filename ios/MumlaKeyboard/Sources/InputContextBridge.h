#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class UIInputViewController;

FOUNDATION_EXPORT NSString * _Nullable WCHostBundleIdentifier(void) __attribute__((visibility("hidden")));

/// Process ID of the app currently hosting the keyboard, or 0. Unlike the
/// resolved bundle identifier this stays stable across transitions, so it is
/// the key a resolved identifier is remembered under.
FOUNDATION_EXPORT int WCHostProcessIdentifier(
    UIInputViewController *controller
) __attribute__((visibility("hidden")));

NS_ASSUME_NONNULL_END
