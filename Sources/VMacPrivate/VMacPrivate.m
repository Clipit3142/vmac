#import "VMacPrivate.h"
#import <AppKit/AppKit.h>
#import <objc/message.h>

#if !__has_feature(objc_arc)
#error "VMacPrivate must be compiled with ARC"
#endif

// Signatures of the hidden selectors we call (checked with respondsToSelector: first).
@interface NSObject (VMPrivateSelectors)
- (instancetype)initWithType:(NSInteger)type keyCode:(uint16_t)keyCode;
- (void)sendKeyEvents:(NSArray *)events;
- (instancetype)initWithLocation:(CGPoint)location pressedButtons:(NSInteger)buttons;
- (void)sendPointerEvents:(NSArray *)events;
- (instancetype)initWithScrollingDeltaX:(double)dx scrollingDeltaY:(double)dy
             acceleratedScrollingDeltaX:(double)adx acceleratedScrollingDeltaY:(double)ady
                            scrollPhase:(NSUInteger)phase momentumPhase:(NSUInteger)momentum;
- (void)sendScrollWheelEvents:(NSArray *)events;
- (NSArray *)_keyboards;
- (NSArray *)_pointingDevices;
- (void)setSuppressFrameUpdates:(BOOL)suppress;
@end

static NSString *const VMPErrorDomain = @"vmac.private";

static NSError *VMPError(NSString *msg) {
    return [NSError errorWithDomain:VMPErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: msg}];
}

static BOOL VMPFail(NSError **error, NSString *msg) {
    if (error) *error = VMPError(msg);
    return NO;
}

/// Hidden device arrays are read on the VM's queue (main for our host), like the public API.
static NSArray *VMPDevices(VZVirtualMachine *vm, SEL sel) {
    if (![vm respondsToSelector:sel]) return nil;
    return ((NSArray * (*)(id, SEL))objc_msgSend)(vm, sel);
}

@implementation VMPrivate

+ (NSArray<NSString *> *)missingClasses {
    NSMutableArray *missing = [NSMutableArray array];
    for (NSString *n in @[@"_VZKeyboard", @"_VZKeyEvent", @"_VZScreenCoordinatePointingDevice",
                          @"_VZScreenCoordinatePointerEvent", @"_VZScrollWheelEvent", @"_VZFramebufferView"]) {
        if (!NSClassFromString(n)) [missing addObject:n];
    }
    return missing;
}

+ (BOOL)sendKeyCode:(uint16_t)keyCode down:(BOOL)down toVM:(VZVirtualMachine *)vm error:(NSError **)error {
    Class eventClass = NSClassFromString(@"_VZKeyEvent");
    if (!eventClass || ![eventClass instancesRespondToSelector:@selector(initWithType:keyCode:)])
        return VMPFail(error, @"this macOS has no private keyboard event API (_VZKeyEvent)");
    NSArray *keyboards = VMPDevices(vm, @selector(_keyboards));
    id keyboard = nil;
    for (id k in keyboards) if ([k respondsToSelector:@selector(sendKeyEvents:)]) { keyboard = k; break; }
    if (!keyboard) return VMPFail(error, @"the VM has no keyboard that accepts injected events");
    // _VZKeyEventType: 0 = key down, 1 = key up.
    id ev = [[eventClass alloc] initWithType:(down ? 0 : 1) keyCode:keyCode];
    [keyboard sendKeyEvents:@[ev]];
    return YES;
}

+ (BOOL)sendPointerAt:(CGPoint)location buttons:(VMPButtons)buttons toVM:(VZVirtualMachine *)vm error:(NSError **)error {
    Class deviceClass = NSClassFromString(@"_VZScreenCoordinatePointingDevice");
    Class eventClass = NSClassFromString(@"_VZScreenCoordinatePointerEvent");
    if (!deviceClass || !eventClass || ![eventClass instancesRespondToSelector:@selector(initWithLocation:pressedButtons:)])
        return VMPFail(error, @"this macOS has no private pointer event API (_VZScreenCoordinatePointerEvent)");
    id device = nil;
    for (id p in VMPDevices(vm, @selector(_pointingDevices))) if ([p isKindOfClass:deviceClass]) { device = p; break; }
    if (!device) return VMPFail(error, @"the VM has no absolute (screen-coordinate) pointing device; it needs a USB screen-coordinate pointer in its configuration");
    id ev = [[eventClass alloc] initWithLocation:location pressedButtons:buttons];
    [device sendPointerEvents:@[ev]];
    return YES;
}

+ (BOOL)sendScrollDX:(double)dx dy:(double)dy phase:(NSUInteger)phase momentum:(NSUInteger)momentum
                toVM:(VZVirtualMachine *)vm error:(NSError **)error {
    Class eventClass = NSClassFromString(@"_VZScrollWheelEvent");
    SEL init = @selector(initWithScrollingDeltaX:scrollingDeltaY:acceleratedScrollingDeltaX:acceleratedScrollingDeltaY:scrollPhase:momentumPhase:);
    if (!eventClass || ![eventClass instancesRespondToSelector:init])
        return VMPFail(error, @"this macOS has no private scroll event API (_VZScrollWheelEvent)");
    // Prefer the screen-coordinate device so scrolls land where the pointer is; any device that scrolls will do.
    Class abs = NSClassFromString(@"_VZScreenCoordinatePointingDevice");
    id device = nil;
    for (id p in VMPDevices(vm, @selector(_pointingDevices))) {
        if (![p respondsToSelector:@selector(sendScrollWheelEvents:)]) continue;
        if (!device || (abs && [p isKindOfClass:abs])) device = p;
    }
    if (!device) return VMPFail(error, @"the VM has no pointing device that accepts scroll events");
    id ev = [[eventClass alloc] initWithScrollingDeltaX:dx scrollingDeltaY:dy acceleratedScrollingDeltaX:dx
                             acceleratedScrollingDeltaY:dy scrollPhase:phase momentumPhase:momentum];
    [device sendScrollWheelEvents:@[ev]];
    return YES;
}

+ (BOOL)setSuppressFrameUpdates:(BOOL)suppress inView:(NSObject *)vmView {
    Class fbClass = NSClassFromString(@"_VZFramebufferView");
    if (!fbClass || ![vmView isKindOfClass:[NSView class]]) return NO;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:vmView];
    BOOL found = NO;
    while (stack.count) {
        NSView *v = stack.lastObject; [stack removeLastObject];
        if ([v isKindOfClass:fbClass] && [v respondsToSelector:@selector(setSuppressFrameUpdates:)]) {
            [v setSuppressFrameUpdates:suppress]; found = YES;
        }
        [stack addObjectsFromArray:v.subviews];
    }
    return found;
}

@end
