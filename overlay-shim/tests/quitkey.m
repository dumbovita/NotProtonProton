// Checks that Wine's Quit menu item answers to Command-Q and that no other item changes.
#import "../overlay_shim.m"
#import "check.h"

// Stands in for AppKit's class, which this test does not link
@interface NSMenuItem : NSObject
@property(nonatomic) SEL action;
@property(nonatomic) NSUInteger keyEquivalentModifierMask;
@end
@implementation NSMenuItem
@end

static NSUInteger mask_after(SEL action, NSUInteger mask)
{
	NSMenuItem *item = [[NSMenuItem alloc] init];
	item.action = action;
	item.keyEquivalentModifierMask = mask;
	NSUInteger result = item.keyEquivalentModifierMask;
	[item release];
	return result;
}

int main(void)
{
	@autoreleasepool {
		const NSUInteger both = modifier_command | modifier_option;
		SEL quit = sel_registerName("terminate:"), other = sel_registerName("hideOtherApplications:");

		CHECK(mask_after(quit, both) == modifier_command, "Quit moves to Command-Q");
		CHECK(mask_after(quit, modifier_command) == modifier_command, "Command-Q stays");
		CHECK(mask_after(other, both) == both, "other Command-Option items are left alone");
	}
	printf("Quit answers to Command-Q and other menu items keep their keys\n");
	return 0;
}
