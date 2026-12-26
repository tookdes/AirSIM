#import "ASVoWLANAuth.h"
#import "ASCrypto.h"
#import "ASKeychainStore.h"

static NSString *const kASVoWLANService = @"com.airsim.ios6.vowlan";

@implementation ASVoWLANAuth

+ (ASVoWLANCredential *)generateCredential {
    ASVoWLANCredential *cred = [[ASVoWLANCredential alloc] init];
    cred.secret = [ASCrypto randomBytes:32];
    cred.clockOffset = 0;
    return cred;
}

+ (NSString *)accountForAgentID:(NSString *)agentID {
    NSString *hash = [ASCrypto sha256Hex:[agentID dataUsingEncoding:NSUTF8StringEncoding]];
    return [@"agent-v1-" stringByAppendingString:hash];
}

+ (BOOL)saveCredential:(ASVoWLANCredential *)credential forAgentID:(NSString *)agentID {
    if (!credential || credential.secret.length < 32 || agentID.length == 0) return NO;
    NSDictionary *dict = @{
        @"secret": [ASCrypto base64URLEncode:credential.secret],
        @"clockOffset": @(credential.clockOffset)
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!json) return NO;
    return [ASKeychainStore saveData:json service:kASVoWLANService account:[self accountForAgentID:agentID]];
}

+ (ASVoWLANCredential *)loadCredentialForAgentID:(NSString *)agentID {
    if (agentID.length == 0) return nil;
    NSData *raw = [ASKeychainStore loadDataForService:kASVoWLANService account:[self accountForAgentID:agentID]];
    if (!raw) return nil;
    NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
    if ([dict isKindOfClass:[NSDictionary class]]) {
        NSData *sec = [dict[@"secret"] isKindOfClass:[NSString class]] ? [ASCrypto base64URLDecode:dict[@"secret"]] : nil;
        if (sec.length >= 32) {
            ASVoWLANCredential *c = [[ASVoWLANCredential alloc] init];
            c.secret = sec;
            c.clockOffset = [dict[@"clockOffset"] isKindOfClass:[NSNumber class]] ? [dict[@"clockOffset"] doubleValue] : 0;
            return c;
        }
    }
    if (raw.length == 32) {
        ASVoWLANCredential *c = [[ASVoWLANCredential alloc] init];
        c.secret = raw;
        return c;
    }
    return nil;
}

+ (void)removeCredentialForAgentID:(NSString *)agentID {
    if (agentID.length == 0) return;
    [ASKeychainStore deleteForService:kASVoWLANService account:[self accountForAgentID:agentID]];
}

+ (NSDictionary *)signedHeadersForMethod:(NSString *)method
                                    path:(NSString *)path
                                    body:(NSData *)body
                              credential:(ASVoWLANCredential *)credential
                                outNonce:(NSString **)outNonce {
    if (!credential || credential.secret.length < 32) return @{};
    NSString *nonce = [ASCrypto base64URLEncode:[ASCrypto randomBytes:16]];
    int64_t ts = (int64_t)([[NSDate date] timeIntervalSince1970] + credential.clockOffset);
    NSString *digest = [ASCrypto sha256Hex:body ?: [NSData data]];
    NSString *canonical = [NSString stringWithFormat:@"%@\n%@\n%@\n%lld\n%@",
                           [method uppercaseString], path ?: @"/", digest, ts, nonce];
    NSData *mac = [ASCrypto hmacSHA256:[canonical dataUsingEncoding:NSUTF8StringEncoding] key:credential.secret];
    NSString *sig = [ASCrypto base64URLEncode:mac];
    if (outNonce) *outNonce = nonce;
    return @{
        @"X-AirSIM-VoWLAN-Version": @"1",
        @"X-AirSIM-VoWLAN-Timestamp": [NSString stringWithFormat:@"%lld", ts],
        @"X-AirSIM-VoWLAN-Nonce": nonce,
        @"X-AirSIM-VoWLAN-Signature": sig
    };
}

+ (NSData *)pcmHandshakeDataWithCredential:(ASVoWLANCredential *)credential {
    NSString *nonce = [ASCrypto base64URLEncode:[ASCrypto randomBytes:16]];
    int64_t ts = (int64_t)([[NSDate date] timeIntervalSince1970] + credential.clockOffset);
    NSString *digest = [ASCrypto sha256Hex:[NSData data]];
    NSString *canonical = [NSString stringWithFormat:@"PCM\n/v1/pcm\n%@\n%lld\n%@", digest, ts, nonce];
    NSData *mac = [ASCrypto hmacSHA256:[canonical dataUsingEncoding:NSUTF8StringEncoding] key:credential.secret];
    NSString *sig = [ASCrypto base64URLEncode:mac];
    NSString *line = [NSString stringWithFormat:@"AIRSIMVWL1 %lld %@ %@\n", ts, nonce, sig];
    return [line dataUsingEncoding:NSUTF8StringEncoding];
}

static BOOL ASValidBindingID(NSString *value) {
    return [value isKindOfClass:[NSString class]] && value.length <= 128 &&
        [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length > 0 &&
        [value rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location == NSNotFound;
}

+ (NSData *)callHandshakeWithCredential:(ASVoWLANCredential *)credential
                                agentID:(NSString *)agentID backendID:(NSString *)backendID androidID:(NSString *)androidID {
    if (!ASValidBindingID(agentID) || !ASValidBindingID(backendID) || !ASValidBindingID(androidID)) return nil;
    NSString *binding = [NSString stringWithFormat:@"%@\n%@\n%@", agentID, backendID, androidID];
    NSData *body = [binding dataUsingEncoding:NSUTF8StringEncoding];
    if (!body.length) return nil;
    NSDictionary *headers = [self signedHeadersForMethod:@"PCM" path:@"/v2/pcm/call" body:body credential:credential outNonce:nil];
    if (!headers.count) return nil;
    // Only the body is standard padded Base64; nonce and signature remain Base64URL.
    NSString *line = [NSString stringWithFormat:@"AIRSIMVWL2 %@ %@ %@ %@\n",
        headers[@"X-AirSIM-VoWLAN-Timestamp"], headers[@"X-AirSIM-VoWLAN-Nonce"],
        headers[@"X-AirSIM-VoWLAN-Signature"], [ASCrypto base64Encode:body]];
    return line.length <= 1024 ? [line dataUsingEncoding:NSASCIIStringEncoding] : nil;
}

+ (BOOL)verifyDialReceipt:(NSDictionary *)receipt nonce:(NSString *)nonce
              operationID:(NSString *)operationID credential:(ASVoWLANCredential *)credential {
    if (![receipt isKindOfClass:[NSDictionary class]] || !ASValidBindingID(nonce) || !ASValidBindingID(operationID) ||
        ![operationID isEqual:receipt[@"operation_id"]] || !ASValidBindingID(receipt[@"android_id"]) ||
        !ASValidBindingID(receipt[@"backend_id"]) || ![receipt[@"operation_proof"] isKindOfClass:[NSString class]] ||
        credential.secret.length < 32) return NO;
    NSString *message = [NSString stringWithFormat:@"AIRSIM-DIAL1\n%@\n%@\n%@\n%@", nonce, operationID,
                         receipt[@"android_id"], receipt[@"backend_id"]];
    NSData *mac = [ASCrypto hmacSHA256:[message dataUsingEncoding:NSUTF8StringEncoding] key:credential.secret];
    NSData *proof = [ASCrypto base64URLDecode:receipt[@"operation_proof"]];
    return proof.length == 32 && [ASCrypto constantTimeEqual:proof to:mac];
}

+ (BOOL)verifyHealthProof:(NSString *)signature
                    nonce:(NSString *)nonce
                  agentID:(NSString *)agentID
               credential:(ASVoWLANCredential *)credential {
    if (signature.length == 0 || nonce.length == 0 || agentID.length == 0 || credential.secret.length < 32) return NO;
    NSData *supplied = [ASCrypto base64URLDecode:signature];
    NSString *msg = [NSString stringWithFormat:@"AIRSIM-HEALTH1\n%@\n%@", nonce, agentID];
    NSData *expected = [ASCrypto hmacSHA256:[msg dataUsingEncoding:NSUTF8StringEncoding] key:credential.secret];
    return [ASCrypto constantTimeEqual:supplied to:expected];
}

+ (BOOL)verifyDirectRouteProof:(NSString *)proof
                        secret:(NSData *)secret
                     sessionID:(NSString *)sessionID
                     clientKey:(NSString *)clientKey
                       agentID:(NSString *)agentID
                   controlPort:(uint16_t)controlPort
                       pcmPort:(uint16_t)pcmPort {
    if (proof.length == 0 || secret.length < 32) return NO;
    NSData *supplied = [ASCrypto base64URLDecode:proof];
    NSString *canonical = [NSString stringWithFormat:@"AIRSIM-DIRECT1\n%@\n%@\n%@\n%u\n%u",
                           sessionID ?: @"", clientKey ?: @"", agentID ?: @"", (unsigned)controlPort, (unsigned)pcmPort];
    NSData *expected = [ASCrypto hmacSHA256:[canonical dataUsingEncoding:NSUTF8StringEncoding] key:secret];
    return [ASCrypto constantTimeEqual:supplied to:expected];
}

+ (BOOL)verifyPairingAcknowledgement:(NSString *)proof
                              secret:(NSData *)secret
                           sessionID:(NSString *)sessionID
                           clientKey:(NSString *)clientKey
                             agentID:(NSString *)agentID
                        registration:(NSData *)registration {
    if (proof.length == 0 || secret.length < 32 || sessionID.length == 0 || clientKey.length == 0 ||
        agentID.length == 0 || registration.length == 0) return NO;
    NSData *supplied = [ASCrypto base64URLDecode:proof];
    NSString *digest = [ASCrypto sha256Hex:registration];
    NSString *canonical = [NSString stringWithFormat:@"AIRSIM-PAIR-ACK1\n%@\n%@\n%@\n%@",
                           sessionID, clientKey, agentID, digest];
    NSData *expected = [ASCrypto hmacSHA256:[canonical dataUsingEncoding:NSUTF8StringEncoding] key:secret];
    return [ASCrypto constantTimeEqual:supplied to:expected];
}

@end
