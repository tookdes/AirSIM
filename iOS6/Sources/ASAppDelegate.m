#import "ASAppDelegate.h"
#import "ASAppController.h"
#import "ASLocalHistoryStore.h"
#import "ASDialerViewController.h"
#import "ASRecentsViewController.h"
#import "ASSMSViewControllers.h"
#import "ASSettingsViewControllers.h"
#import "ASInCallViewController.h"

@interface ASAppDelegate () {
    UITabBarController *_tabController;
    ASInCallViewController *_inCallVC;
}
@end

@implementation ASAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)launchOptions;

    // Q9: Explicit whiteColor on UIWindow so iOS 6 never shows black underlay
    self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    self.window.backgroundColor = [UIColor whiteColor];

    UINavigationController *dialNav = [[UINavigationController alloc] initWithRootViewController:[[ASDialerViewController alloc] init]];
    UINavigationController *recNav  = [[UINavigationController alloc] initWithRootViewController:[[ASRecentsViewController alloc] init]];
    UINavigationController *smsNav  = [[UINavigationController alloc] initWithRootViewController:[[ASSMSListViewController alloc] init]];
    UINavigationController *setNav  = [[UINavigationController alloc] initWithRootViewController:[[ASSettingsViewController alloc] init]];

    [dialNav setNavigationBarHidden:YES animated:NO];
    // Keep each tab on its navigation controller when pushing a detail screen.
    dialNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:dialNav.topViewController.title image:[UIImage imageNamed:@"TabDialer"] tag:0];
    recNav.tabBarItem  = [[UITabBarItem alloc] initWithTitle:recNav.topViewController.title image:[UIImage imageNamed:@"TabRecents"] tag:1];
    smsNav.tabBarItem  = [[UITabBarItem alloc] initWithTitle:smsNav.topViewController.title image:[UIImage imageNamed:@"TabSMS"] tag:2];
    setNav.tabBarItem  = [[UITabBarItem alloc] initWithTitle:setNav.topViewController.title image:[UIImage imageNamed:@"TabSettings"] tag:3];

    _tabController = [[UITabBarController alloc] init];
    _tabController.viewControllers = @[dialNav, recNav, smsNav, setNav];
    self.window.rootViewController = _tabController;
    [self.window makeKeyAndVisible];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onCallStateChanged)
                                                 name:ASAppCallDidChangeNotification
                                               object:nil];

    [[ASAppController sharedController] startAllServices];

    // iOS 6 native VoIP background keepalive (600s minimum)
    if ([[ASLocalHistoryStore sharedStore] backgroundVoIPKeepAlive]) {
        [application setKeepAliveTimeout:600 handler:^{
            [[ASAppController sharedController] performBackgroundKeepAliveTick];
        }];
    }

    return YES;
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    if ([[ASLocalHistoryStore sharedStore] backgroundVoIPKeepAlive]) {
        [application setKeepAliveTimeout:600 handler:^{
            [[ASAppController sharedController] performBackgroundKeepAliveTick];
        }];
    } else {
        [application clearKeepAliveTimeout];
    }
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    [application clearKeepAliveTimeout];
    [[ASAppController sharedController] refreshNow];
}

- (void)onCallStateChanged {
    ASCallRecord *call = [ASAppController sharedController].activeCall;
    if (call && !_inCallVC) {
        _inCallVC = [[ASInCallViewController alloc] init];
        [_tabController presentViewController:_inCallVC animated:NO completion:nil];
    } else if (!call && _inCallVC) {
        ASInCallViewController *vc = _inCallVC;
        _inCallVC = nil;
        [vc dismissViewControllerAnimated:NO completion:nil];
    } else if (call && _inCallVC) {
        [_inCallVC refreshUI];
    }
}

@end
