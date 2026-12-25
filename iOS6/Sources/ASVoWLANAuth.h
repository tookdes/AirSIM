#import <Foundation/Foundation.h>
#import "ASModels.h"

@interface ASVoWLANAuth : NSObject

+ (ASVoWLANCredential *)generateCredential;
+ (BOOL)saveCredential:(ASVoWLANCredential *)credential forAgentID:(NSString *)agentID;
+ (ASVoWLANCredential *)loadCredentialForAgentID:(NSString *)agentID;
+ (void)removeCredentialForAgentID:(NSString *)agentID;

+ (NSDictionary *)signedHeadersForMethod:(NSString *)method
                                    path:(NSString *)path
                                    body:(NSData *)body
                              credential:(ASVoWLANCredential *)credential
                                outNonce:(NSString **)outNonce;

+ (NSData *)pcmHandshakeDataWithCredential:(ASVoWLANCredential *)credential;
+ (NSData *)callHandshakeWithCredential:(ASVoWLANCredential *)credential
                                agentID:(NSString *)agentID backendID:(NSString *)backendID androidID:(NSString *)androidID;
+ (BOOL)verifyDialReceipt:(NSDictionary *)receipt nonce:(NSString *)nonce
              operationID:(NSString *)operationID credential:(ASVoWLANCredential *)credential;

+ (BOOL)verifyHealthProof:(NSString *)signature
                    nonce:(NSString *)nonce
                  agentID:(NSString *)agentID
               credential:(ASVoWLANCredential *)credential;

+ (BOOL)verifyDirectRouteProof:(NSString *)proof
                        secret:(NSData *)secret
                     sessionID:(NSString *)sessionID
                     clientKey:(NSString *)clientKey
                       agentID:(NSString *)agentID
                   controlPort:(uint16_t)controlPort
                       pcmPort:(uint16_t)pcmPort;

+ (BOOL)verifyPairingAcknowledgement:(NSString *)proof
                              secret:(NSData *)secret
                           sessionID:(NSString *)sessionID
                           clientKey:(NSString *)clientKey
                             agentID:(NSString *)agentID
                        registration:(NSData *)registration;

@end
