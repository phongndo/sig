// Only send synthetic events to this process and this hidden window.
#import <AppKit/AppKit.h>

@interface SigWheelPacket : NSEvent {
@public
    NSWindow *target;
    NSEventPhase contact, momentum;
    double time, dy;
}
@end

@implementation SigWheelPacket
- (NSWindow *)window { return target; }
- (NSInteger)windowNumber { return target.windowNumber; }
- (NSEventType)type { return NSEventTypeScrollWheel; }
- (NSPoint)locationInWindow { return NSMakePoint(480, 275); }
- (BOOL)hasPreciseScrollingDeltas { return YES; }
- (CGFloat)scrollingDeltaX { return 0; }
- (CGFloat)scrollingDeltaY { return dy; }
- (NSEventPhase)phase { return contact; }
- (NSEventPhase)momentumPhase { return momentum; }
- (NSTimeInterval)timestamp { return time; }
@end

bool sig_wheel_packet(NSWindow *window, double stamp, double dy, unsigned int index) {
    @autoreleasepool {
        if (!window || window.visible || NSApp.active) return false;
        SigWheelPacket *event = [SigWheelPacket new];
        event->target = window;
        event->time = stamp;
        event->dy = dy;
        event->contact = index == 0 ? NSEventPhaseBegan : NSEventPhaseChanged;
        if (index == 2) event->contact = NSEventPhaseEnded;
        event->momentum = NSEventPhaseNone;
        if (index == 5) {
            event->contact = NSEventPhaseMayBegin;
        } else if (index == 6) {
            event->contact = NSEventPhaseCancelled;
        } else if (index >= 3) {
            event->contact = NSEventPhaseNone;
            event->momentum = index == 3 ? NSEventPhaseBegan : NSEventPhaseEnded;
        }
        [NSApp sendEvent:event];
        return true;
    }
}
