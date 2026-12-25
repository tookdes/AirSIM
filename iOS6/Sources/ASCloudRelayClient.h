#import <Foundation/Foundation.h>
#import "ASModels.h"

@class ASCloudRelayClient;
@protocol ASCloudRelayClientDelegate <NSObject>
@optional
- (void)cloudRelayClient:(ASCloudRelayClient *)client didUpdateOnline:(BOOL)online statusText:(NSString *)statusText;
- (void)cloudRelayClient:(ASCloudRelayClient *)client didUpdateCallState:(NSString *)state callInfo:(ASCloudCallInfo *)callInfo;
- (void)cloudRelayClient:(ASCloudRelayClient *)client didEndCloudCall:(ASCloudCallInfo *)callInfo error:(NSError *)error;
@end

/// Cloud Relay HTTPS + WSS client built on ASTLSHTTPClient & ASWebSocketClient (mbedTLS 1.2).
/// Supports:
/// - Deterministic device_id (UUIDv4 from SHA-256(device_secret))
/// - GET /healthz, POST /v1/devices/register, POST /v1/devices/status
/// - POST /v2/commands/enqueue & /v2/commands/result (dial, send_sms, dtmf)
/// - POST /v2/calls/<call_uuid>/actions (answer, reject, end)
/// - Full-duplex 8kHz s16le PCM over WSS (<media_url>?role=iphone&token=<call_secret>)
/// - 6-step diagnostic self-test
@interface ASCloudRelayClient : NSObject

+ (instancetype)sharedClient;

@property (nonatomic, weak) id<ASCloudRelayClientDelegate> delegate;
@property (nonatomic, readonly) NSString *deviceID;
@property (nonatomic, readonly) NSString *deviceSecret;
@property (nonatomic, readonly) BOOL isOnline;
@property (nonatomic, readonly) NSString *statusText;
@property (nonatomic, readonly) ASCloudCallInfo *activeCall;
@property (nonatomic, readonly) BOOL isMediaConnected;

- (void)startPolling;
- (void)stopPolling;
- (void)refreshStatusNow;

- (void)registerDeviceWithCompletion:(void (^)(BOOL ok, NSError *error))completion;

- (void)dialNumber:(NSString *)number
     targetAgentID:(NSString *)agentID
        simAccount:(NSString *)simAccount
        completion:(void (^)(ASCloudCallInfo *callInfo, NSError *error))completion;

- (void)sendSMSTo:(NSString *)number
          message:(NSString *)message
    targetAgentID:(NSString *)agentID
       simAccount:(NSString *)simAccount
       completion:(void (^)(NSError *error))completion;

- (void)sendDTMF:(NSString *)digit
   targetAgentID:(NSString *)agentID
      completion:(void (^)(NSError *error))completion;

- (void)performCallAction:(NSString *)action // "answer" / "reject" / "end"
                 callInfo:(ASCloudCallInfo *)callInfo
               completion:(void (^)(NSError *error))completion;

- (void)startMediaSessionForCall:(ASCloudCallInfo *)callInfo;
- (void)stopMediaSession;

/// Runs a 6-step Cloud Relay diagnostic self-test and returns a formatted report string.
- (void)runSelfTestWithCompletion:(void (^)(NSString *report))completion;

@end
