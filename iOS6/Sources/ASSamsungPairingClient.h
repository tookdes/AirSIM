#import <Foundation/Foundation.h>
#import "ASModels.h"

@interface ASSamsungPairingCandidate : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, strong) NSData *serverPublicKey;
@property (nonatomic, strong) NSDate *expiresAt;
@property (nonatomic, assign) BOOL supportsPairingClientID;
@end

@class ASSamsungPairingClient;
@protocol ASSamsungPairingClientDelegate <NSObject>
@optional
- (void)pairingClient:(ASSamsungPairingClient *)client didUpdateCandidates:(NSArray *)candidates;
@end

@interface ASSamsungPairingClient : NSObject

@property (nonatomic, weak) id<ASSamsungPairingClientDelegate> delegate;
@property (nonatomic, readonly) NSArray *candidates;

- (void)startBonjourDiscovery;
- (void)stopBonjourDiscovery;

/// Pair with a discovered Bonjour candidate using 6-digit code.
- (void)pairWithCandidate:(ASSamsungPairingCandidate *)candidate
                     code:(NSString *)sixDigitCode
                localOnly:(BOOL)localOnly
               completion:(void (^)(ASPairedDevice *device, NSString *message, NSError *error))completion;

/// Manual IP/Port (or Self-Hosted HTTPS Domain/Port) pairing.
- (void)pairManuallyWithHost:(NSString *)host
                        port:(uint16_t)port
                      useTLS:(BOOL)useTLS
           remoteControlPort:(uint16_t)remoteControlPort
               remotePCMPort:(uint16_t)remotePCMPort
                        code:(NSString *)sixDigitCode
                   localOnly:(BOOL)localOnly
                  completion:(void (^)(ASPairedDevice *device, NSString *message, NSError *error))completion;

+ (NSError *)errorForClaimStatusCode:(NSInteger)statusCode;

@end
