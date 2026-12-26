#import <Foundation/Foundation.h>
#import "ASModels.h"

@class ASVoWLANClient;
@protocol ASVoWLANClientDelegate <NSObject>
@optional
- (void)vowlanClient:(ASVoWLANClient *)client didUpdateOnline:(BOOL)online agentID:(NSString *)agentID;
- (void)vowlanClient:(ASVoWLANClient *)client didReceiveCallStatus:(ASCallRecord *)activeCall history:(NSArray *)history;
- (void)vowlanClient:(ASVoWLANClient *)client didReceiveSMSMessages:(NSArray *)messages;
@end

@interface ASVoWLANClient : NSObject

+ (instancetype)sharedClient;

@property (nonatomic, weak) id<ASVoWLANClientDelegate> delegate;
@property (nonatomic, readonly) BOOL isOnline;
@property (nonatomic, readonly) NSString *activeAgentID;
@property (nonatomic, readonly) ASVoWLANEndpoint *activeEndpoint;
@property (nonatomic, readonly) BOOL isPCMConnected;

- (void)start;
- (void)stop;
- (void)probeNow;

- (void)dialNumber:(NSString *)number localID:(NSString *)localID simAccount:(NSString *)simAccount completion:(void (^)(NSError *error))completion;
- (void)answerCall:(NSString *)callID completion:(void (^)(NSError *error))completion;
- (void)rejectCall:(NSString *)callID completion:(void (^)(NSError *error))completion;
- (void)hangupCall:(NSString *)callID completion:(void (^)(NSError *error))completion;
- (void)sendDTMF:(NSString *)digit callID:(NSString *)callID completion:(void (^)(NSError *error))completion;
- (void)setMuted:(BOOL)muted;
- (void)fetchSMSWithCompletion:(void (^)(NSArray *messages, NSError *error))completion;
- (void)sendSMSTo:(NSString *)phone message:(NSString *)message simAccount:(NSString *)simAccount completion:(void (^)(NSError *error))completion;

- (void)startPCMForCall:(ASCallRecord *)call;
- (void)stopPCMAudio;

@end
