#import "ASModels.h"
#import "ASTLSTransport.h"

// One verified gateway snapshot. Never look up the currently selected device
// halfway through a command, receipt, or media retry.
@interface ASVoWLANRoute : NSObject
@property (nonatomic, readonly) ASVoWLANEndpoint *endpoint;
@property (nonatomic, readonly) ASVoWLANCredential *credential;
@property (nonatomic, readonly) NSString *agentID;
@property (nonatomic, readonly) NSDictionary *health;
@property (nonatomic, readonly) BOOL scopedPCM;
@property (nonatomic, readonly) BOOL ownedDial;
+ (BOOL)permitsPlainHost:(NSString *)host;
+ (NSArray *)endpointsFromTXT:(NSDictionary *)txt;
+ (instancetype)probeEndpoint:(ASVoWLANEndpoint *)endpoint agentID:(NSString *)agentID credential:(ASVoWLANCredential *)credential;
- (BOOL)matchesRoute:(ASVoWLANRoute *)other;
- (ASHTTPResponse *)request:(NSString *)method path:(NSString *)path payload:(NSDictionary *)payload
                    timeout:(NSTimeInterval)timeout nonce:(NSString **)nonce error:(NSError **)error;
- (BOOL)confirmActiveBackend:(NSString *)backendID androidID:(NSString *)androidID;
@end
