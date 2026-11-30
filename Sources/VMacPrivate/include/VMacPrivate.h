// Thin, runtime-checked access to hidden Virtualization.framework classes (PLAN.md D7, §13).
// Nothing here links against private symbols: every class is looked up with NSClassFromString and every
// selector is checked with respondsToSelector before use, so a macOS update that removes one makes the
// call fail with an NSError instead of crashing.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Virtualization/Virtualization.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(NSInteger, VMPButtons) {
    VMPButtonNone = 0,
    VMPButtonLeft = 1 << 0,
    VMPButtonRight = 1 << 1,
    VMPButtonMiddle = 1 << 2,
};

@interface VMPrivate : NSObject

/// Hidden classes this build relies on that are missing from the running macOS.
+ (NSArray<NSString *> *)missingClasses;

// Not wrapped on purpose: VZGraphicsDisplay's hidden _takeScreenshotWithCompletionHandler: is a restricted
// operation on macOS 27; without Apple's private entitlement the VM service traps and the VM stops.
// Frames come from the VM view's framebuffer layer instead (see VMHostScreen.swift).

/// Sends one key transition (macOS virtual key code, kVK_*).
+ (BOOL)sendKeyCode:(uint16_t)keyCode down:(BOOL)down toVM:(VZVirtualMachine *)vm error:(NSError **)error;

/// Moves the absolute pointer to `location` with `buttons` held. `location` is in the device's own space
/// (see VMacCore's PointerSpace for how the host maps guest pixels into it).
+ (BOOL)sendPointerAt:(CGPoint)location buttons:(VMPButtons)buttons toVM:(VZVirtualMachine *)vm error:(NSError **)error;

/// Sends one scroll-wheel event (deltas in points, positive dy scrolls content down like a wheel turned
/// towards the user). `phase` / `momentum` are NSEventPhase raw values.
+ (BOOL)sendScrollDX:(double)dx dy:(double)dy phase:(NSUInteger)phase momentum:(NSUInteger)momentum
                toVM:(VZVirtualMachine *)vm error:(NSError **)error;

/// Turns off frame delivery to a VZVirtualMachineView's inner framebuffer view (performance lever R4).
+ (BOOL)setSuppressFrameUpdates:(BOOL)suppress inView:(NSObject *)vmView;

@end

NS_ASSUME_NONNULL_END
