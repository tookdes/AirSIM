#import <UIKit/UIKit.h>
#import "ASAppDelegate.h"

int main(int argc, char *argv[]) {
    // Q3: ARC requires @autoreleasepool instead of NSAutoreleasePool
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([ASAppDelegate class]));
    }
}
