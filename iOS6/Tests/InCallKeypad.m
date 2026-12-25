// On-device UIKit smoke test. Link only the in-call controller and these fakes,
// never the real transport, audio engine, address book or application delegate.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "ASInCallViewController.h"
#import "ASAppController.h"
#import "ASContactStore.h"
#import "ASAudioEngine.h"

#define CHECK(cond) do { if (!(cond)) { fprintf(stderr, "Failed: %s (line %d)\n", #cond, __LINE__); exit(1); } } while (0)
static NSMutableString *sent;
static NSString *state = @"active";
NSString *const ASAppCallDidChangeNotification = @"TestCall";
NSString *ASActiveTransportTitle(ASActiveTransport tr) { return @"VoWLAN"; }

@interface ASFakeCall : NSObject
@end
@implementation ASFakeCall
- (NSString *)state { return state; }
- (NSString *)number { return @"测试通话"; }
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wobjc-property-implementation"
@implementation ASAppController
+ (instancetype)sharedController { static ASAppController *c; if (!c) c = [self new]; return c; }
- (ASCallRecord *)activeCall { return (id)[ASFakeCall new]; }
- (ASActiveTransport)activeCallTransport { return ASActiveTransportVoWLAN; }
- (void)sendDTMF:(NSString *)digit completion:(void (^)(NSError *))completion { [sent appendString:digit]; }
@end
@implementation ASContactStore
+ (instancetype)sharedStore { return [self new]; }
- (NSString *)displayNameForNumber:(NSString *)number { return number; }
@end
@implementation ASAudioEngine
+ (instancetype)sharedEngine { static ASAudioEngine *a; if (!a) a = [self new]; return a; }
- (BOOL)isRunning { return YES; }
- (uint64_t)uplinkBytes { return 0; }
- (uint64_t)downlinkBytes { return 0; }
@end
#pragma clang diagnostic pop

static void render(UIView *view, NSString *name) {
    UIGraphicsBeginImageContextWithOptions(view.bounds.size, YES, 2);
    [view.layer renderInContext:UIGraphicsGetCurrentContext()];
    NSData *data = UIImagePNGRepresentation(UIGraphicsGetImageFromCurrentImageContext());
    UIGraphicsEndImageContext();
    CHECK([data writeToFile:name atomically:YES]);
}

// A command-line test has no SpringBoard launch transaction. Bootstrap UIKit
// in this process only, without registering a second application on the phone.
extern void UIApplicationInitialize(void);
extern void UIApplicationInstantiateSingleton(Class principalClass);
int main(void) {
    @autoreleasepool {
        UIApplicationInitialize();
        UIApplicationInstantiateSingleton([UIApplication class]);
        sent = [NSMutableString string];
        ASInCallViewController *vc = [ASInCallViewController new];
        UIView *view = vc.view;
        CHECK(view != nil);
        UIView *pad = [vc valueForKey:@"dtmfOverlay"];
        UIButton *toggle = [vc valueForKey:@"keypadBtn"];
        UIButton *end = [vc valueForKey:@"hangupBtn"];
        CHECK(pad.hidden && pad.subviews.count == 12);
        view.frame = CGRectMake(0, 0, 320, 548);
        [view layoutIfNeeded];
        render(view, @"controls.png");
        [toggle sendActionsForControlEvents:UIControlEventTouchUpInside];
        CHECK(!pad.hidden);
        for (NSNumber *height in @[@460, @548]) {
            view.frame = CGRectMake(0, 0, 320, height.floatValue);
            [view layoutIfNeeded];
            CHECK(CGRectGetMaxY(pad.frame) <= CGRectGetMinY(toggle.frame));
            CHECK(CGRectGetMaxY(toggle.frame) <= CGRectGetMinY(end.frame));
            CHECK(!end.hidden && !toggle.hidden && CGRectContainsRect(view.bounds, end.frame));
        }
        render(view, @"normal.png");
        for (UIButton *key in pad.subviews) {
            CHECK(CGRectGetHeight(key.bounds) >= 44 && CGRectContainsRect(pad.bounds, key.frame));
            CHECK([pad hitTest:key.center withEvent:nil] == key);
            UIImage *up = key.currentBackgroundImage;
            key.highlighted = YES;
            CHECK(up && key.currentBackgroundImage && up != key.currentBackgroundImage);
            if (key.tag == 4) render(view, @"pressed.png");
            key.highlighted = NO;
            [key sendActionsForControlEvents:UIControlEventTouchCancel | UIControlEventTouchUpOutside];
            CHECK(sent.length == key.tag);
            [key sendActionsForControlEvents:UIControlEventTouchUpInside];
            CHECK(key.selected && key.currentBackgroundImage != up);
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.14]];
            CHECK(!key.selected && key.currentBackgroundImage == up);
        }
        CHECK([sent isEqualToString:@"123456789*0#"]);
        UIButton *five = pad.subviews[4];
        [five sendActionsForControlEvents:UIControlEventTouchUpInside];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.06]];
        [five sendActionsForControlEvents:UIControlEventTouchUpInside];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.06]];
        CHECK(five.selected && [sent isEqualToString:@"123456789*0#55"]);
        [toggle sendActionsForControlEvents:UIControlEventTouchUpInside];
        CHECK(pad.hidden && !five.selected);
        [five sendActionsForControlEvents:UIControlEventTouchUpInside];
        CHECK(sent.length == 14);
        [toggle sendActionsForControlEvents:UIControlEventTouchUpInside];
        state = @"incoming";
        [vc refreshUI];
        CHECK(pad.hidden && toggle.hidden && end.hidden);
        puts("PASS: 12 highlights/resets, hit targets, DTMF mapping, cancel, repeat, hide, incoming, 460/548pt");
    }
    return 0;
}
