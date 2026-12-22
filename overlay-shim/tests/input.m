// Checks that -[WineApplication sendEvent:] drops game input while the overlay is open.
#import <CoreGraphics/CoreGraphics.h>

// Held when the overlay first opens: key 40, mouse button 5 and shift
static bool fake_key(CGEventSourceStateID s, CGKeyCode key) { (void)s; return key == 40; }
static bool fake_button(CGEventSourceStateID s, CGMouseButton button) { (void)s; return button == 5; }
static CGEventFlags fake_flags(CGEventSourceStateID s) { (void)s; return kCGEventFlagMaskShift; }
#define CGEventSourceKeyState fake_key
#define CGEventSourceButtonState fake_button
#define CGEventSourceFlagsState fake_flags
#import "../overlay_shim.m"
#import "check.h"

@interface WineApplication : NSObject
@property(nonatomic) int delivered;
- (void)sendEvent:(id)event;
@end

@implementation WineApplication
- (void)sendEvent:(id)event {
	(void)event;
	self.delivered++;
}
@end

// Stand-ins for AppKit's, which this test does not link.
static NSString *front_bundle;
static pid_t front_pid;
static int activated;

@interface FakeFront : NSObject
@end
@implementation FakeFront
- (pid_t)processIdentifier { return front_pid; }
- (NSString *)bundleIdentifier { return front_bundle; }
@end

@interface NSWorkspace : NSObject
@end
@implementation NSWorkspace
+ (id)sharedWorkspace { static NSWorkspace *one; return one ? one : (one = [[NSWorkspace alloc] init]); }
- (id)frontmostApplication { return front_pid ? [[[FakeFront alloc] init] autorelease] : nil; }
@end

@interface NSApplication : NSObject
@end
@implementation NSApplication
+ (id)sharedApplication { static NSApplication *one; return one ? one : (one = [[NSApplication alloc] init]); }
- (void)activateIgnoringOtherApps:(BOOL)force { activated += force; }
@end

static int takes_focus(pid_t pid, NSString *bundle)
{
	// Lets earlier closes finish first.
	CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
	front_pid = pid;
	front_bundle = bundle;
	activated = 0;
	np_overlay_shim_set_active(0);
	CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
	return activated;
}

@interface TestEvent : NSObject
@property(nonatomic) NSUInteger type;
@property(nonatomic) unsigned short keyCode;
@property(nonatomic) NSInteger buttonNumber;
@property(nonatomic) NSUInteger modifierFlags;
@end
@implementation TestEvent
@end

static int delivered_with(WineApplication *app, NSUInteger type, unsigned short key, NSInteger button,
                          NSUInteger flags)
{
	TestEvent *event = [[TestEvent alloc] init];
	event.type = type;
	event.keyCode = key;
	event.buttonNumber = button;
	event.modifierFlags = flags;
	int before = app.delivered;
	[app sendEvent:event];
	[event release];
	return app.delivered - before;
}

static int delivered(WineApplication *app, NSUInteger type)
{
	return delivered_with(app, type, 0, 0, 0);
}

int main(void)
{
	@autoreleasepool {
		WineApplication *app = [[WineApplication alloc] init];
		static const NSUInteger blocked[] = {
			event_left_down, event_left_up, event_right_down, event_right_up,
			event_mouse_moved, event_left_dragged, event_right_dragged,
			event_key_down, event_key_up, event_flags_changed, event_scroll_wheel,
			event_other_down, event_other_up, event_other_dragged,
		};
		// ApplicationDefined, SystemDefined, AppKitDefined
		static const NSUInteger passed[] = { 15, 14, 13 };

		CHECK(delivered(app, event_mouse_moved) == 1, "input is sent to the game when the overlay is not open");

		np_overlay_shim_set_active(1);
		CHECK(delivered_with(app, event_key_up, 40, 0, 0) == 1, "a key held when the overlay first opens is released");
		CHECK(delivered_with(app, event_key_up, 40, 0, 0) == 0, "and only once");
		CHECK(delivered_with(app, event_other_up, 0, 5, 0) == 1, "so is a mouse button");
		CHECK(delivered_with(app, event_flags_changed, 0, 0, 1 << 17 | 1 << 18) == 0, "control pressed next to a held shift is not sent");
		CHECK(delivered_with(app, event_flags_changed, 0, 0, 0) == 1, "and a held shift is released");
		for (size_t i = 0; i < sizeof(blocked) / sizeof(*blocked); i++)
			CHECK(delivered(app, blocked[i]) == 0, "event type %lu is not sent to the game when the overlay is open",
			      (unsigned long)blocked[i]);
		for (size_t i = 0; i < sizeof(passed) / sizeof(*passed); i++)
			CHECK(delivered(app, passed[i]) == 1, "event type %lu is still sent to the game when the overlay is open",
			      (unsigned long)passed[i]);
		[app sendEvent:nil];

		np_overlay_shim_set_active(0);
		for (size_t i = 0; i < sizeof(blocked) / sizeof(*blocked); i++)
			CHECK(delivered(app, blocked[i]) == 1, "event type %lu is sent to the game again after the overlay closes",
			      (unsigned long)blocked[i]);

		// Something the game saw pressed is released for it while the overlay is open, once;
		// something pressed while it is open never reaches the game, its release neither.
		enum { shift = 1 << 17, control = 1 << 18 };
		CHECK(delivered_with(app, event_key_down, 13, 0, 0) == 1, "W goes down for the game");
		CHECK(delivered_with(app, event_left_down, 0, 0, 0) == 1, "the left button goes down for the game");
		CHECK(delivered_with(app, event_other_down, 0, 3, 0) == 1, "button 3 goes down for the game");
		CHECK(delivered_with(app, event_flags_changed, 0, 0, shift) == 1, "shift goes down for the game");
		np_overlay_shim_set_active(1);
		CHECK(delivered_with(app, event_key_down, 14, 0, 0) == 0, "E pressed in the overlay is not sent");
		CHECK(delivered_with(app, event_key_up, 13, 0, 0) == 1, "W held before the overlay opened is released for the game");
		CHECK(delivered_with(app, event_key_up, 13, 0, 0) == 0, "W is released once");
		CHECK(delivered_with(app, event_key_up, 14, 0, 0) == 0, "E released in the overlay is not sent");
		CHECK(delivered_with(app, event_left_up, 0, 0, 0) == 1, "the left button is released for the game");
		CHECK(delivered_with(app, event_other_up, 0, 3, 0) == 1, "button 3 is released for the game");
		CHECK(delivered_with(app, event_other_up, 0, 4, 0) == 0, "button 4, never pressed for the game, is not released");
		CHECK(delivered_with(app, event_flags_changed, 0, 0, shift | control) == 0, "control pressed in the overlay is not sent");
		CHECK(delivered_with(app, event_flags_changed, 0, 0, shift) == 0, "control released in the overlay is not sent");
		CHECK(delivered_with(app, event_flags_changed, 0, 0, 0) == 1, "shift held before the overlay opened is released for the game");
		CHECK(delivered_with(app, event_flags_changed, 0, 0, 0) == 0, "shift is released once");
		np_overlay_shim_set_active(0);
		CHECK(delivered_with(app, event_key_up, 14, 0, 0) == 1, "input is sent again after the overlay closes");
		CHECK(takes_focus(1, @"com.valvesoftware.steam") == 1, "closing the overlay takes focus back from Steam");
		CHECK(takes_focus(1, @"com.valvesoftware.steam.helper") == 1, "and from Big Picture's window");
		CHECK(takes_focus(getpid(), nil) == 1, "the game keeps it");
		CHECK(takes_focus(0, nil) == 1, "and gets it when no app is in front");
		CHECK(takes_focus(1, @"com.apple.Safari") == 0, "an app the user switched to is left in front");
		CHECK(takes_focus(1, nil) == 0, "also one without a bundle id");
		[app release];
	}
	printf("input is blocked while the overlay is open, held input is still released, and input comes back when it closes\n");
	return 0;
}
