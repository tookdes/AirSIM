#import "ASVoWLANRoute.h"
#import "ASVoWLANAuth.h"
#import <arpa/inet.h>

@interface ASVoWLANRoute ()
@property (nonatomic, strong, readwrite) ASVoWLANEndpoint *endpoint;
@property (nonatomic, strong, readwrite) ASVoWLANCredential *credential;
@property (nonatomic, copy, readwrite) NSString *agentID;
@property (nonatomic, copy, readwrite) NSDictionary *health;
@end

static NSString *ASTxt(NSDictionary *txt, NSString *name) {
    NSData *value = txt[name];
    return [value isKindOfClass:[NSData class]] ? [[NSString alloc] initWithData:value encoding:NSUTF8StringEncoding] : nil;
}

static uint16_t ASPort(NSString *s) {
    NSInteger n = s.integerValue;
    return n > 0 && n <= 65535 && [s isEqualToString:@(n).stringValue] ? (uint16_t)n : 0;
}

@implementation ASVoWLANRoute

+ (NSArray *)endpointsFromTXT:(NSDictionary *)txt {
    if (![ASTxt(txt, @"v") isEqualToString:@"1"]) return @[];
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *prefix in @[ @"", @"lan_", @"alt_" ]) {
        ASVoWLANEndpoint *ep = [[ASVoWLANEndpoint alloc] init];
        ep.host = ASTxt(txt, [prefix stringByAppendingString:@"host"]);
        ep.controlPort = ASPort(ASTxt(txt, [prefix stringByAppendingString:@"control_port"]));
        ep.pcmPort = ASPort(ASTxt(txt, [prefix stringByAppendingString:@"pcm_port"]));
        struct in_addr addr;
        if (!ep.controlPort || !ep.pcmPort || ep.host.length == 0 ||
            inet_pton(AF_INET, ep.host.UTF8String, &addr) != 1) {
            continue;
        }
        uint32_t h = ntohl(addr.s_addr);
        BOOL privateNet = (h >> 24) == 10 || (h >> 20) == 0xac1 || (h >> 16) == 0xc0a8
            || (h >> 22) == 0x191 || (h >> 16) == 0xa9fe;
        if (!privateNet) continue;
        BOOL found = NO;
        for (ASVoWLANEndpoint *prior in result) {
            if ([prior isEqualToEndpoint:ep]) found = YES;
        }
        if (!found) [result addObject:ep];
    }
    return result;
}

+ (instancetype)probeEndpoint:(ASVoWLANEndpoint *)endpoint
                      agentID:(NSString *)agentID
                   credential:(ASVoWLANCredential *)credential {
    if (agentID.length == 0 || endpoint.host.length == 0 || endpoint.controlPort == 0 ||
        endpoint.pcmPort == 0 || credential.secret.length < 32) {
        return nil;
    }
    ASVoWLANRoute *route = [[self alloc] init];
    route.agentID = agentID;
    route.endpoint = endpoint;
    route.credential = credential;
    NSString *nonce = nil;
    ASHTTPResponse *response = [route request:@"GET" path:@"/v1/health" payload:nil timeout:5 nonce:&nonce error:nil];
    NSDictionary *json = response.body.length ? [NSJSONSerialization JSONObjectWithData:response.body options:0 error:nil] : nil;
    if (response.statusCode != 200 || ![json isKindOfClass:[NSDictionary class]] || ![json[@"ok"] boolValue]) {
        return nil;
    }
    NSString *reported = [json[@"agent_id"] isKindOfClass:[NSString class]] ? json[@"agent_id"] : nil;
    if (reported.length > 0 && ![reported isEqualToString:agentID]) return nil;
    BOOL modern = [json[@"call_scoped_pcm_version"] integerValue] == 2 || [json[@"canonical_call_ids"] boolValue];
    NSString *proof = [json[@"identity_proof"] isKindOfClass:[NSString class]] ? json[@"identity_proof"] : nil;
    if (proof.length > 0) {
        if (![ASVoWLANAuth verifyHealthProof:proof nonce:nonce agentID:agentID credential:credential]) return nil;
    } else if (modern) {
        return nil;
    }
    if (modern && reported.length == 0) return nil;
    route.health = json;
    return route;
}

- (BOOL)scopedPCM {
    return [_health[@"call_scoped_pcm_version"] integerValue] == 2;
}

- (BOOL)ownedDial {
    return [_health[@"canonical_call_ids"] boolValue];
}

- (BOOL)matchesRoute:(ASVoWLANRoute *)other {
    return other && [_agentID isEqualToString:other.agentID] &&
        [_endpoint isEqualToEndpoint:other.endpoint] &&
        [_credential.secret isEqualToData:other.credential.secret] &&
        _credential.clockOffset == other.credential.clockOffset &&
        self.scopedPCM == other.scopedPCM && self.ownedDial == other.ownedDial;
}

- (ASHTTPResponse *)request:(NSString *)method
                       path:(NSString *)path
                    payload:(NSDictionary *)payload
                    timeout:(NSTimeInterval)timeout
                      nonce:(NSString **)nonce
                      error:(NSError **)error {
    NSData *body = nil;
    if (payload) {
        body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:error];
        if (!body) return nil;
    }
    NSMutableDictionary *headers = [[ASVoWLANAuth signedHeadersForMethod:method
                                                                    path:path
                                                                    body:body
                                                              credential:_credential
                                                                outNonce:nonce] mutableCopy];
    if (headers.count == 0) return nil;
    if (body) headers[@"Content-Type"] = @"application/json";
    ASHTTPResponse *response = [ASTLSHTTPClient sendMethod:method
                                                      host:_endpoint.host
                                                      port:_endpoint.controlPort
                                                    useTLS:_endpoint.usesTLS
                                                      path:path
                                                   headers:headers
                                                      body:body
                                                   timeout:timeout
                                                     error:error];
    if (response && (response.statusCode < 200 || response.statusCode >= 300)) {
        if (error) {
            *error = [NSError errorWithDomain:@"com.airsim.ios6.vowlan"
                                         code:response.statusCode
                                     userInfo:@{NSLocalizedDescriptionKey:
                                         [NSString stringWithFormat:@"安卓网关拒绝请求 (HTTP %ld)", (long)response.statusCode]}];
        }
        return nil;
    }
    return response;
}

- (BOOL)confirmActiveBackend:(NSString *)backendID androidID:(NSString *)androidID {
    ASHTTPResponse *response = [self request:@"GET" path:@"/api/calls/status" payload:nil timeout:2 nonce:nil error:nil];
    NSDictionary *json = response.body.length ? [NSJSONSerialization JSONObjectWithData:response.body options:0 error:nil] : nil;
    NSDictionary *call = [json isKindOfClass:[NSDictionary class]] ? json[@"active"] : nil;
    return [call isKindOfClass:[NSDictionary class]] &&
        [backendID isEqual:call[@"id"]] &&
        [androidID isEqual:call[@"android_id"]] &&
        [call[@"state"] isEqual:@"active"] &&
        (!call[@"ended_at"] || call[@"ended_at"] == [NSNull null]);
}

@end
