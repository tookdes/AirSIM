#import <Foundation/Foundation.h>
#import "ASModels.h"

extern NSString * const ASAppStateDidChangeNotification;
extern NSString * const ASAppCallDidChangeNotification;
extern NSString * const ASAppSMSDidUpdateNotification;

/// Unified coordinator routing calls & SMS across VoWLAN, VoBLE, and Cloud Relay,
/// managing iOS 6 UILocalNotification alerts and background VoIP keepalive.
@interface ASAppController : NSObject

+ (instancetype)sharedController;

@property (nonatomic, readonly) ASActiveTransport activeTransport;
@property (nonatomic, readonly) ASCallRecord *activeCall;
@property (nonatomic, readonly) ASActiveTransport activeCallTransport;
@property (nonatomic, readonly) NSString *statusSummary;
- (NSString *)activeAgentID;

- (void)startAllServices;
- (void)stopAllServices;
- (void)refreshNow;

// Unified Call Controls
- (void)dialNumber:(NSString *)number simAccount:(NSString *)simAccount completion:(void (^)(NSError *error))completion;
- (void)answerActiveCallWithCompletion:(void (^)(NSError *error))completion;
- (void)rejectActiveCallWithCompletion:(void (^)(NSError *error))completion;
- (void)hangupActiveCallWithCompletion:(void (^)(NSError *error))completion;
- (void)sendDTMF:(NSString *)digit completion:(void (^)(NSError *error))completion;

// Unified SMS
- (void)sendSMSTo:(NSString *)number message:(NSString *)message simAccount:(NSString *)simAccount completion:(void (^)(NSError *error))completion;

// Background VoIP keepalive hook (called from UIApplication setKeepAliveTimeout:handler:)
- (void)performBackgroundKeepAliveTick;

@end
