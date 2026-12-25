#import "ASSamsungPairingClient.h"
#import "ASCrypto.h"
#import "ASTLSTransport.h"
#import "ASVoWLANAuth.h"
#import "ASLocalHistoryStore.h"
#import "ASCloudRelayClient.h"
#import <arpa/inet.h>

@implementation ASSamsungPairingCandidate
@end

@interface ASSamsungPairingClient () <NSNetServiceBrowserDelegate, NSNetServiceDelegate> {
    NSNetServiceBrowser *_browser;
    NSMutableArray *_resolvingServices;
    NSMutableArray *_candidates;
}
@end

@implementation ASSamsungPairingClient

- (instancetype)init {
    self = [super init];
    if (self) {
        _resolvingServices = [NSMutableArray array];
        _candidates = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc {
    [self stopBonjourDiscovery];
}

- (NSArray *)candidates {
    return [_candidates copy];
}

- (void)startBonjourDiscovery {
    [self stopBonjourDiscovery];
    _browser = [[NSNetServiceBrowser alloc] init];
    _browser.delegate = self;
    [_browser searchForServicesOfType:@"_airsim-pair._tcp." inDomain:@"local."];
}

- (void)stopBonjourDiscovery {
    [_browser stop];
    _browser.delegate = nil;
    _browser = nil;
    for (NSNetService *s in _resolvingServices) {
        [s stop];
        s.delegate = nil;
    }
    [_resolvingServices removeAllObjects];
    [_candidates removeAllObjects];
}

#pragma mark - NSNetServiceBrowserDelegate

- (void)netServiceBrowser:(NSNetServiceBrowser *)aNetServiceBrowser
           didFindService:(NSNetService *)aNetService
               moreComing:(BOOL)moreComing {
    (void)aNetServiceBrowser; (void)moreComing;
    aNetService.delegate = self;
    [_resolvingServices addObject:aNetService];
    [aNetService resolveWithTimeout:8.0];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)aNetServiceBrowser
         didRemoveService:(NSNetService *)aNetService
               moreComing:(BOOL)moreComing {
    (void)aNetServiceBrowser; (void)moreComing;
    [_resolvingServices removeObject:aNetService];
    for (NSInteger i = (NSInteger)_candidates.count - 1; i >= 0; i--) {
        ASSamsungPairingCandidate *c = _candidates[(NSUInteger)i];
        if ([c.name isEqualToString:aNetService.name]) {
            [_candidates removeObjectAtIndex:(NSUInteger)i];
        }
    }
    if ([self.delegate respondsToSelector:@selector(pairingClient:didUpdateCandidates:)]) {
        [self.delegate pairingClient:self didUpdateCandidates:self.candidates];
    }
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    NSData *txtData = [sender TXTRecordData];
    NSDictionary *txt = txtData ? [NSNetService dictionaryFromTXTRecordData:txtData] : nil;
    NSString *v = txt[@"v"] ? [[NSString alloc] initWithData:txt[@"v"] encoding:NSUTF8StringEncoding] : nil;
    NSString *session = txt[@"session"] ? [[NSString alloc] initWithData:txt[@"session"] encoding:NSUTF8StringEncoding] : nil;
    NSString *keyStr = txt[@"key"] ? [[NSString alloc] initWithData:txt[@"key"] encoding:NSUTF8StringEncoding] : nil;
    NSString *expStr = txt[@"expires"] ? [[NSString alloc] initWithData:txt[@"expires"] encoding:NSUTF8StringEncoding] : nil;
    NSString *pcid = txt[@"pcid"] ? [[NSString alloc] initWithData:txt[@"pcid"] encoding:NSUTF8StringEncoding] : nil;

    NSData *pubKey = [ASCrypto base64URLDecode:keyStr];
    NSString *ip = [self ipv4FromAddresses:sender.addresses];
    if (![v isEqualToString:@"1"] || session.length == 0 || pubKey.length != 32 || ip.length == 0 || sender.port <= 0) {
        return;
    }

    ASSamsungPairingCandidate *cand = [[ASSamsungPairingCandidate alloc] init];
    cand.name = sender.name ?: @"Android Phone";
    cand.host = ip;
    cand.port = (uint16_t)sender.port;
    cand.sessionID = session;
    cand.serverPublicKey = pubKey;
    cand.expiresAt = [NSDate dateWithTimeIntervalSince1970:[expStr doubleValue] / 1000.0];
    cand.supportsPairingClientID = [pcid isEqualToString:@"1"];

    for (NSInteger i = (NSInteger)_candidates.count - 1; i >= 0; i--) {
        ASSamsungPairingCandidate *existing = _candidates[(NSUInteger)i];
        if ([existing.sessionID isEqualToString:cand.sessionID]) {
            [_candidates removeObjectAtIndex:(NSUInteger)i];
        }
    }
    [_candidates addObject:cand];
    if ([self.delegate respondsToSelector:@selector(pairingClient:didUpdateCandidates:)]) {
        [self.delegate pairingClient:self didUpdateCandidates:self.candidates];
    }
}

- (NSString *)ipv4FromAddresses:(NSArray *)addresses {
    for (NSData *addrData in addresses) {
        const struct sockaddr *sa = (const struct sockaddr *)addrData.bytes;
        if (sa && sa->sa_family == AF_INET) {
            const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
            char ipBuf[INET_ADDRSTRLEN];
            if (inet_ntop(AF_INET, &sin->sin_addr, ipBuf, sizeof(ipBuf))) {
                return [NSString stringWithUTF8String:ipBuf];
            }
        }
    }
    return nil;
}

#pragma mark - Pairing Crypto & Exchange

+ (NSString *)pairingClientID {
    static NSString *const key = @"airsim.ios6.pairing_client_id";
    NSString *value = [[NSUserDefaults standardUserDefaults] stringForKey:key];
    if (value.length == 36) return value;
    value = [ASCrypto randomUUIDString];
    [[NSUserDefaults standardUserDefaults] setObject:value forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
    return value;
}

- (NSDictionary *)registrationPayloadWithSecret:(NSString *)encodedSecret
                                      localOnly:(BOOL)localOnly
                               pairingClientID:(NSString *)pairingClientID {
    NSMutableDictionary *payload;
    ASCloudRelayClient *relay = [ASCloudRelayClient sharedClient];
    NSString *relayURL = [[ASLocalHistoryStore sharedStore] relayURL];
    if (localOnly || relayURL.length == 0) {
        payload = [@{
            @"cloud_enabled": @NO,
            @"local_mode": @YES,
            @"vowlan_secret": encodedSecret
        } mutableCopy];
    } else {
        payload = [@{
            @"cloud_enabled": @YES,
            @"local_mode": @NO,
            @"device_id": relay.deviceID ?: @"",
            @"device_secret": relay.deviceSecret ?: @"",
            @"voip_token": @"",
            @"alert_token": @"",
            @"watch_voip_token": @"",
            @"watch_bundle_id": @"",
            @"live_activity_push_to_start_token": @"",
            @"live_activity_presentation": @"agent_status",
            @"bundle_id": [[NSBundle mainBundle] bundleIdentifier] ?: @"com.airsim.ios6",
            @"environment": @"production",
            @"relay_url": relayURL,
            @"media_transport": @"legacy_pcm",
            @"app_media_capabilities": @[@"legacy_pcm"],
            @"force_legacy_pcm": @YES,
            @"vowlan_secret": encodedSecret
        } mutableCopy];
    }
    if (pairingClientID.length == 36) payload[@"pairing_client_id"] = pairingClientID;
    return payload;
}

- (NSDictionary *)performClaimToHost:(NSString *)host
                                port:(uint16_t)port
                              useTLS:(BOOL)useTLS
                           sessionID:(NSString *)sessionID
                     serverPublicKey:(NSData *)serverPublicKey
                                code:(NSString *)sixDigitCode
                          credential:(ASVoWLANCredential *)credential
                           localOnly:(BOOL)localOnly
                     wantDirectRoute:(BOOL)wantDirect
                    sendClientID:(BOOL)sendClientID
                        outClientKey:(NSString **)outClientKey
                               error:(NSError **)error {
    NSData *clientPub = nil;
    NSData *clientPriv = nil;
    if (![ASCrypto generateX25519KeyPairPublicKey:&clientPub privateKey:&clientPriv]) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-1
                                            userInfo:@{NSLocalizedDescriptionKey: @"无法生成 X25519 密钥对"}];
        return nil;
    }

    NSData *shared = [ASCrypto x25519SharedSecretWithPrivateKey:clientPriv peerPublicKey:serverPublicKey];
    if (shared.length != 32) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-2
                                            userInfo:@{NSLocalizedDescriptionKey: @"X25519 密钥协商失败"}];
        return nil;
    }

    NSData *salt = [sessionID dataUsingEncoding:NSUTF8StringEncoding];
    NSData *info = [[NSString stringWithFormat:@"AirSIMPair/v1:%@", sixDigitCode] dataUsingEncoding:NSUTF8StringEncoding];
    NSData *aesKey = [ASCrypto hkdfSHA256WithIKM:shared salt:salt info:info length:32];
    if (aesKey.length != 32) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-3
                                            userInfo:@{NSLocalizedDescriptionKey: @"HKDF 密钥派生失败"}];
        return nil;
    }

    NSString *clientID = sendClientID ? [[self class] pairingClientID] : nil;
    NSDictionary *regDict = [self registrationPayloadWithSecret:credential.encodedSecret
                                                      localOnly:localOnly
                                               pairingClientID:clientID];
    NSData *regJSON = [NSJSONSerialization dataWithJSONObject:regDict options:0 error:error];
    if (!regJSON) return nil;

    NSData *nonce = [ASCrypto randomBytes:12];
    NSData *tag = nil;
    NSData *ciphertext = [ASCrypto aes256GCMSealPlaintext:regJSON key:aesKey nonce:nonce aad:salt outTag:&tag];
    if (!ciphertext || tag.length != 16) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-4
                                            userInfo:@{NSLocalizedDescriptionKey: @"AES-256-GCM 加密失败"}];
        return nil;
    }

    // CryptoKit AES.GCM.SealedBox.combined = nonce (12) + ciphertext + tag (16)
    NSMutableData *combined = [NSMutableData dataWithCapacity:12 + ciphertext.length + 16];
    [combined appendData:nonce];
    [combined appendData:ciphertext];
    [combined appendData:tag];

    NSString *clientPubB64 = [ASCrypto base64URLEncode:clientPub];
    if (outClientKey) *outClientKey = clientPubB64;

    NSDictionary *claimDict = @{
        @"version": @1,
        @"session_id": sessionID,
        @"client_public_key": clientPubB64,
        @"sealed_registration": [ASCrypto base64URLEncode:combined],
        @"want_direct_route": @(wantDirect)
    };
    NSData *claimBody = [NSJSONSerialization dataWithJSONObject:claimDict options:0 error:error];
    if (!claimBody) return nil;

    ASHTTPResponse *resp = [ASTLSHTTPClient sendMethod:@"POST"
                                                  host:host
                                                  port:port
                                                useTLS:useTLS
                                                  path:@"/pair/v1/claim"
                                               headers:@{@"Content-Type": @"application/json"}
                                                  body:claimBody
                                               timeout:20.0
                                                 error:error];
    if (!resp) return nil;
    if (resp.statusCode == 403) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:403
                                            userInfo:@{NSLocalizedDescriptionKey: @"安卓拒绝当前网络来源，请确认处于同一局域网或 Tailscale"}];
        return nil;
    }
    if (resp.statusCode == 410) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:410
                                            userInfo:@{NSLocalizedDescriptionKey: @"配对窗口已过期，请在安卓端重新打开"}];
        return nil;
    }
    if (resp.statusCode != 200) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:resp.statusCode
                                            userInfo:@{NSLocalizedDescriptionKey: @"配对被拒绝，请核对 6 位验证码"}];
        return nil;
    }

    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:resp.body options:0 error:error];
    if (![json isKindOfClass:[NSDictionary class]] || ![json[@"configured"] boolValue]) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-5
                                            userInfo:@{NSLocalizedDescriptionKey: @"安卓未确认配对成功"}];
        return nil;
    }
    NSString *agentID = [json[@"agent_id"] isKindOfClass:[NSString class]] ? json[@"agent_id"] : nil;
    NSString *ack = [json[@"registration_proof"] isKindOfClass:[NSString class]] ? json[@"registration_proof"] : nil;
    if (ack.length > 0 &&
        ![ASVoWLANAuth verifyPairingAcknowledgement:ack
                                             secret:credential.secret
                                          sessionID:sessionID
                                          clientKey:clientPubB64
                                            agentID:agentID
                                       registration:regJSON]) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-9
                                            userInfo:@{NSLocalizedDescriptionKey: @"配对回执签名无效"}];
        return nil;
    }
    return json;
}

- (void)pairWithCandidate:(ASSamsungPairingCandidate *)candidate
                     code:(NSString *)sixDigitCode
                localOnly:(BOOL)localOnly
               completion:(void (^)(ASPairedDevice *device, NSString *message, NSError *error))completion {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        ASVoWLANCredential *cred = [ASVoWLANAuth generateCredential];
        NSError *err = nil;
        NSDictionary *resp = [self performClaimToHost:candidate.host
                                                 port:candidate.port
                                               useTLS:NO
                                            sessionID:candidate.sessionID
                                      serverPublicKey:candidate.serverPublicKey
                                                 code:sixDigitCode
                                           credential:cred
                                            localOnly:localOnly
                                      wantDirectRoute:NO
                                         sendClientID:candidate.supportsPairingClientID
                                         outClientKey:nil
                                                error:&err];
        if (!resp) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, nil, err);
            });
            return;
        }
        NSString *agentID = [resp[@"agent_id"] isKindOfClass:[NSString class]] ? resp[@"agent_id"] : @"";
        if (agentID.length == 0) {
            NSError *e = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-6
                                         userInfo:@{NSLocalizedDescriptionKey: @"配对成功但未返回 agent_id"}];
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(nil, nil, e); });
            return;
        }
        [ASVoWLANAuth saveCredential:cred forAgentID:agentID];
        ASPairedDevice *dev = [[ASLocalHistoryStore sharedStore] deviceForAgentID:agentID] ?: [[ASPairedDevice alloc] init];
        dev.agentID = agentID;
        if (dev.deviceName.length == 0) dev.deviceName = candidate.name ?: @"Android 手机";
        [[ASLocalHistoryStore sharedStore] upsertPairedDevice:dev];
        [[ASLocalHistoryStore sharedStore] setSelectedAgentID:agentID];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(dev, @"配对成功，正在发现 VoWLAN 网关…", nil);
        });
    });
}

- (void)pairManuallyWithHost:(NSString *)host
                        port:(uint16_t)port
                      useTLS:(BOOL)useTLS
           remoteControlPort:(uint16_t)remoteControlPort
               remotePCMPort:(uint16_t)remotePCMPort
                        code:(NSString *)sixDigitCode
                   localOnly:(BOOL)localOnly
                  completion:(void (^)(ASPairedDevice *device, NSString *message, NSError *error))completion {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *err = nil;
        ASHTTPResponse *infoResp = [ASTLSHTTPClient sendMethod:@"GET"
                                                          host:host
                                                          port:port
                                                        useTLS:useTLS
                                                          path:@"/pair/v1/info"
                                                       headers:nil
                                                          body:nil
                                                       timeout:10.0
                                                         error:&err];
        if (!infoResp || infoResp.statusCode != 200) {
            if (!err) {
                err = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:infoResp.statusCode
                                      userInfo:@{NSLocalizedDescriptionKey: @"无法读取安卓配对信息，请核对 IP/域名与当前配对端口"}];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(nil, nil, err); });
            return;
        }

        NSDictionary *info = [NSJSONSerialization JSONObjectWithData:infoResp.body options:0 error:&err];
        NSString *sessionID = [info[@"session_id"] isKindOfClass:[NSString class]] ? info[@"session_id"] : nil;
        NSData *serverPub = [ASCrypto base64URLDecode:info[@"server_public_key"]];
        if (![info[@"product"] isEqualToString:@"airsim-pair"] || sessionID.length == 0 || serverPub.length != 32) {
            err = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-7
                                  userInfo:@{NSLocalizedDescriptionKey: @"目标地址不是有效的 AirSIM 配对端口"}];
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(nil, nil, err); });
            return;
        }

        ASVoWLANCredential *cred = [ASVoWLANAuth generateCredential];
        if ([info[@"server_time"] isKindOfClass:[NSNumber class]]) {
            double serverSec = [info[@"server_time"] doubleValue] / 1000.0;
            cred.clockOffset = serverSec - [[NSDate date] timeIntervalSince1970];
        }

        BOOL sendClientID = NO;
        id caps = info[@"capabilities"];
        if ([caps isKindOfClass:[NSDictionary class]] && [caps[@"pairing_client_id"] integerValue] == 1) sendClientID = YES;

        NSString *clientKeyB64 = nil;
        NSDictionary *resp = [self performClaimToHost:host
                                                 port:port
                                               useTLS:useTLS
                                            sessionID:sessionID
                                      serverPublicKey:serverPub
                                                 code:sixDigitCode
                                           credential:cred
                                            localOnly:localOnly
                                      wantDirectRoute:YES
                                         sendClientID:sendClientID
                                         outClientKey:&clientKeyB64
                                                error:&err];
        if (!resp) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(nil, nil, err); });
            return;
        }

        NSString *agentID = [resp[@"agent_id"] isKindOfClass:[NSString class]] ? resp[@"agent_id"] : @"";
        if (agentID.length == 0) {
            err = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-6
                                  userInfo:@{NSLocalizedDescriptionKey: @"配对成功但未返回 agent_id"}];
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(nil, nil, err); });
            return;
        }
        uint16_t ctrlPort = (uint16_t)[resp[@"control_port"] unsignedIntValue];
        uint16_t pcmPort = (uint16_t)[resp[@"pcm_port"] unsignedIntValue];
        NSString *proof = [resp[@"route_proof"] isKindOfClass:[NSString class]] ? resp[@"route_proof"] : nil;
        NSString *ack = [resp[@"registration_proof"] isKindOfClass:[NSString class]] ? resp[@"registration_proof"] : nil;

        BOOL proofOK = ctrlPort > 0 && pcmPort > 0 &&
            [ASVoWLANAuth verifyDirectRouteProof:proof
                                          secret:cred.secret
                                       sessionID:sessionID
                                       clientKey:clientKeyB64
                                         agentID:agentID
                                     controlPort:ctrlPort
                                         pcmPort:pcmPort];
        if (!proofOK && !(sendClientID && ack.length > 0)) {
            err = [NSError errorWithDomain:@"com.airsim.ios6.pair" code:-8
                                  userInfo:@{NSLocalizedDescriptionKey: @"直连通话网关签名验证失败"}];
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(nil, nil, err); });
            return;
        }

        [ASVoWLANAuth saveCredential:cred forAgentID:agentID];

        ASPairedDevice *dev = [[ASLocalHistoryStore sharedStore] deviceForAgentID:agentID] ?: [[ASPairedDevice alloc] init];
        dev.agentID = agentID;
        if (dev.deviceName.length == 0) {
            NSString *hint = [resp[@"device_name"] isKindOfClass:[NSString class]] ? resp[@"device_name"] : nil;
            dev.deviceName = hint.length > 0 ? hint : (useTLS ? @"自建 TLS 直连设备" : @"手动直连设备");
        }
        NSString *message = @"加密配对成功，正在连接直连通话网关…";
        if (proofOK) {
            ASVoWLANEndpoint *ep = [[ASVoWLANEndpoint alloc] init];
            ep.host = host;
            ep.controlPort = (useTLS && remoteControlPort > 0) ? remoteControlPort : ctrlPort;
            ep.pcmPort = (useTLS && remotePCMPort > 0) ? remotePCMPort : pcmPort;
            ep.usesTLS = useTLS;
            if (useTLS) dev.remoteEndpoint = ep;
            else dev.localEndpoint = ep;
        } else {
            message = @"密钥已保存。直连网关暂时未就绪，稍后会自动发现。";
        }
        [[ASLocalHistoryStore sharedStore] upsertPairedDevice:dev];
        [[ASLocalHistoryStore sharedStore] setSelectedAgentID:agentID];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(dev, message, nil);
        });
    });
}

@end
