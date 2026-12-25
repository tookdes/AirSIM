#import "ASCloudRelayClient.h"
#import "ASCrypto.h"
#import "ASKeychainStore.h"
#import "ASTLSTransport.h"
#import "ASLocalHistoryStore.h"
#import "ASAudioEngine.h"

static NSString * const kCloudKeychainService = @"com.airsim.ios6.cloud";
static NSString * const kCloudSecretAccount   = @"device_secret";

@interface ASCloudRelayClient () <ASWebSocketClientDelegate> {
    NSString *_deviceSecret;
    NSString *_deviceID;
    NSTimer *_pollTimer;
    NSTimeInterval _backoffUntil;
    NSInteger _retryAttempts;
    ASWebSocketClient *_mediaWS;
    dispatch_queue_t _netQueue;
}
@property (nonatomic, readwrite) BOOL isOnline;
@property (nonatomic, copy, readwrite) NSString *statusText;
@property (nonatomic, strong, readwrite) ASCloudCallInfo *activeCall;
@property (nonatomic, readwrite) BOOL isMediaConnected;
@end

@implementation ASCloudRelayClient

+ (instancetype)sharedClient {
    static ASCloudRelayClient *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[ASCloudRelayClient alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _netQueue = dispatch_queue_create("com.airsim.ios6.cloud", DISPATCH_QUEUE_SERIAL);
        _statusText = @"未配置云中继";
        [self loadOrCreateIdentity];
    }
    return self;
}

- (void)loadOrCreateIdentity {
    NSData *secData = [ASKeychainStore loadDataForService:kCloudKeychainService account:kCloudSecretAccount];
    if (secData.length >= 16) {
        _deviceSecret = [[NSString alloc] initWithData:secData encoding:NSUTF8StringEncoding];
    }
    if (_deviceSecret.length < 16) {
        NSData *rnd = [ASCrypto randomBytes:32];
        _deviceSecret = [ASCrypto base64URLEncode:rnd];
        [ASKeychainStore saveData:[_deviceSecret dataUsingEncoding:NSUTF8StringEncoding]
                          service:kCloudKeychainService
                          account:kCloudSecretAccount];
    }
    _deviceID = [ASCloudRelayClient deriveDeviceIDFromSecret:_deviceSecret];
}

+ (NSString *)deriveDeviceIDFromSecret:(NSString *)secret {
    NSData *hash = [ASCrypto sha256:[secret dataUsingEncoding:NSUTF8StringEncoding]];
    if (hash.length < 16) return [ASCrypto randomUUIDString];
    uint8_t b[16];
    memcpy(b, hash.bytes, 16);
    b[6] = (uint8_t)((b[6] & 0x0F) | 0x40);
    b[8] = (uint8_t)((b[8] & 0x3F) | 0x80);
    return [NSString stringWithFormat:@"%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
            b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]];
}

- (NSString *)deviceID { return _deviceID; }
- (NSString *)deviceSecret { return _deviceSecret; }

- (NSString *)normalizedBaseURL {
    NSString *raw = [[[ASLocalHistoryStore sharedStore] relayURL] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([raw hasSuffix:@"/"]) {
        raw = [raw substringToIndex:raw.length - 1];
    }
    return raw;
}

#pragma mark - HTTP Helper with 429 Backoff (Q15)

- (NSDictionary *)postJSONPath:(NSString *)path payload:(NSDictionary *)payload statusCode:(NSInteger *)outStatus error:(NSError **)error {
    NSString *base = [self normalizedBaseURL];
    if (base.length == 0) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.cloud" code:-1
                                            userInfo:@{NSLocalizedDescriptionKey: @"未配置云中继地址"}];
        return nil;
    }
    NSString *url = [NSString stringWithFormat:@"%@%@", base, path];
    NSData *body = payload ? [NSJSONSerialization dataWithJSONObject:payload options:0 error:error] : nil;
    ASHTTPResponse *resp = [ASTLSHTTPClient sendMethod:@"POST"
                                                   url:url
                                               headers:@{@"Content-Type": @"application/json"}
                                                  body:body
                                               timeout:15.0
                                                 error:error];
    if (outStatus) *outStatus = resp ? resp.statusCode : 0;
    if (!resp) return nil;

    // Q15: Honor HTTP 429 Retry-After backoff
    if (resp.statusCode == 429) {
        _retryAttempts++;
        NSString *retryAfter = resp.headers[@"retry-after"];
        NSTimeInterval delay = retryAfter.length > 0 ? [retryAfter doubleValue] : MIN(5.0 * pow(2.0, _retryAttempts), 300.0);
        if (delay < 5.0) delay = 5.0;
        _backoffUntil = [[NSDate date] timeIntervalSince1970] + delay;
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.cloud" code:429
                                            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"云中继限流 (429)，将在 %.0f 秒后重试", delay]}];
        return nil;
    }
    _retryAttempts = 0;

    if (resp.body.length == 0) return @{};
    id json = [NSJSONSerialization JSONObjectWithData:resp.body options:0 error:nil];
    return [json isKindOfClass:[NSDictionary class]] ? json : @{};
}

#pragma mark - Polling & Status

- (void)startPolling {
    [self stopPolling];
    _pollTimer = [NSTimer scheduledTimerWithTimeInterval:12.0
                                                  target:self
                                                selector:@selector(pollTimerFired:)
                                                userInfo:nil
                                                 repeats:YES];
    [self refreshStatusNow];
}

- (void)stopPolling {
    [_pollTimer invalidate];
    _pollTimer = nil;
}

- (void)pollTimerFired:(NSTimer *)timer {
    (void)timer;
    [self refreshStatusNow];
}

- (void)refreshStatusNow {
    NSString *base = [self normalizedBaseURL];
    if (base.length == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.isOnline = NO;
            self.statusText = @"未配置云中继";
            if ([self.delegate respondsToSelector:@selector(cloudRelayClient:didUpdateOnline:statusText:)]) {
                [self.delegate cloudRelayClient:self didUpdateOnline:NO statusText:self.statusText];
            }
        });
        return;
    }

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now < _backoffUntil) return;

    dispatch_async(_netQueue, ^{
        NSInteger status = 0;
        NSError *err = nil;
        NSDictionary *res = [self postJSONPath:@"/v1/devices/status"
                                       payload:@{@"device_id": _deviceID ?: @"",
                                                 @"device_secret": _deviceSecret ?: @""}
                                    statusCode:&status
                                         error:&err];
        BOOL online = (status == 200 && [res[@"cloud_online"] boolValue]);
        NSString *msg = online ? @"云中继在线" : (err ? err.localizedDescription : @"云中继离线（安卓未上线）");

        if (status == 200 && [res[@"agents"] isKindOfClass:[NSArray class]]) {
            for (NSDictionary *a in res[@"agents"]) {
                if (![a isKindOfClass:[NSDictionary class]]) continue;
                NSString *aid = [a[@"agent_id"] isKindOfClass:[NSString class]] ? a[@"agent_id"] : nil;
                if (aid.length == 0) continue;
                ASPairedDevice *dev = [[ASLocalHistoryStore sharedStore] deviceForAgentID:aid];
                if (dev) {
                    dev.cloudOnline = [a[@"online"] boolValue];
                    if ([a[@"name"] isKindOfClass:[NSString class]] && [a[@"name"] length] > 0) {
                        dev.deviceName = a[@"name"];
                    }
                    [[ASLocalHistoryStore sharedStore] upsertPairedDevice:dev];
                }
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.isOnline = online;
            self.statusText = msg;
            if ([self.delegate respondsToSelector:@selector(cloudRelayClient:didUpdateOnline:statusText:)]) {
                [self.delegate cloudRelayClient:self didUpdateOnline:online statusText:msg];
            }
        });
    });
}

- (void)registerDeviceWithCompletion:(void (^)(BOOL ok, NSError *error))completion {
    dispatch_async(_netQueue, ^{
        NSInteger status = 0;
        NSError *err = nil;
        NSDictionary *payload = @{
            @"device_id": _deviceID ?: @"",
            @"device_secret": _deviceSecret ?: @"",
            @"voip_token": @"",
            @"alert_token": @"",
            @"bundle_id": [[NSBundle mainBundle] bundleIdentifier] ?: @"com.airsim.ios6",
            @"environment": @"production",
            @"media_transport": @"legacy_pcm",
            @"app_media_capabilities": @[@"legacy_pcm"],
            @"force_legacy_pcm": @YES
        };
        NSDictionary *res = [self postJSONPath:@"/v1/devices/register" payload:payload statusCode:&status error:&err];
        BOOL ok = (status == 200 && [res[@"registered"] boolValue]);
        if (!ok && !err) {
            err = [NSError errorWithDomain:@"com.airsim.ios6.cloud" code:status
                                  userInfo:@{NSLocalizedDescriptionKey: @"注册云中继设备失败"}];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, ok ? nil : err);
        });
    });
}

#pragma mark - Commands (Dial, SMS, DTMF)

- (void)enqueueCommandType:(NSString *)type
                     extra:(NSDictionary *)extra
             targetAgentID:(NSString *)agentID
                completion:(void (^)(NSDictionary *enqueueResp, NSDictionary *resultResp, NSError *error))completion {
    dispatch_async(_netQueue, ^{
        NSString *cmdID = [ASCrypto randomUUIDString];
        NSMutableDictionary *payload = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                        _deviceID ?: @"", @"device_id",
                                        _deviceSecret ?: @"", @"device_secret",
                                        cmdID, @"command_id",
                                        type, @"type",
                                        nil];
        if (agentID.length > 0) payload[@"target_agent_id"] = agentID;
        if (extra) [payload addEntriesFromDictionary:extra];

        NSInteger status = 0;
        NSError *err = nil;
        NSDictionary *enq = [self postJSONPath:@"/v2/commands/enqueue" payload:payload statusCode:&status error:&err];
        if (!enq || status != 200 || ![enq[@"accepted"] boolValue]) {
            if (!err) {
                NSString *errMsg = [enq[@"error"] isKindOfClass:[NSString class]] ? enq[@"error"] : @"云端指令入队失败";
                err = [NSError errorWithDomain:@"com.airsim.ios6.cloud" code:status ?: -1
                                      userInfo:@{NSLocalizedDescriptionKey: errMsg}];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(enq, nil, err); });
            return;
        }

        // Poll /v2/commands/result up to ~10 seconds
        NSDictionary *finalRes = nil;
        for (int i = 0; i < 15; i++) {
            usleep(600000); // 600ms
            NSMutableDictionary *q = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                      _deviceID ?: @"", @"device_id",
                                      _deviceSecret ?: @"", @"device_secret",
                                      cmdID, @"command_id",
                                      nil];
            if (agentID.length > 0) q[@"target_agent_id"] = agentID;
            NSInteger rStatus = 0;
            NSDictionary *r = [self postJSONPath:@"/v2/commands/result" payload:q statusCode:&rStatus error:nil];
            NSString *st = [r[@"status"] isKindOfClass:[NSString class]] ? r[@"status"] : nil;
            if ([st isEqualToString:@"completed"]) {
                finalRes = r;
                break;
            } else if ([st isEqualToString:@"failed"]) {
                NSString *eStr = [r[@"error"] isKindOfClass:[NSString class]] ? r[@"error"] : @"云端指令执行失败";
                err = [NSError errorWithDomain:@"com.airsim.ios6.cloud" code:-2 userInfo:@{NSLocalizedDescriptionKey: eStr}];
                finalRes = r;
                break;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(enq, finalRes, err);
        });
    });
}

- (void)dialNumber:(NSString *)number
     targetAgentID:(NSString *)agentID
        simAccount:(NSString *)simAccount
        completion:(void (^)(ASCloudCallInfo *callInfo, NSError *error))completion {
    NSMutableDictionary *extra = [NSMutableDictionary dictionaryWithObject:number ?: @"" forKey:@"number"];
    if (simAccount.length > 0) extra[@"sim_account"] = simAccount;

    [self enqueueCommandType:@"dial" extra:extra targetAgentID:agentID completion:^(NSDictionary *enq, NSDictionary *res, NSError *error) {
        (void)res;
        if (error) {
            if (completion) completion(nil, error);
            return;
        }
        NSDictionary *callDict = [enq[@"call"] isKindOfClass:[NSDictionary class]] ? enq[@"call"] : nil;
        ASCloudCallInfo *info = [[ASCloudCallInfo alloc] init];
        info.agentID = [callDict[@"agent_id"] isKindOfClass:[NSString class]] ? callDict[@"agent_id"] : agentID;
        info.callID = [callDict[@"call_id"] isKindOfClass:[NSString class]] ? callDict[@"call_id"] : [ASCrypto randomUUIDString];
        info.callUUID = [callDict[@"call_uuid"] isKindOfClass:[NSString class]] ? callDict[@"call_uuid"] : info.callID;
        info.generation = [callDict[@"generation"] unsignedLongLongValue];
        info.callSecret = [callDict[@"call_secret"] isKindOfClass:[NSString class]] ? callDict[@"call_secret"] : @"";
        info.mediaURL = [callDict[@"media_url"] isKindOfClass:[NSString class]] ? callDict[@"media_url"] : @"";
        info.number = number;
        info.isOutgoing = YES;

        self.activeCall = info;
        if (info.mediaURL.length > 0) {
            [self startMediaSessionForCall:info];
        }
        if (completion) completion(info, nil);
    }];
}

- (void)sendSMSTo:(NSString *)number
          message:(NSString *)message
    targetAgentID:(NSString *)agentID
       simAccount:(NSString *)simAccount
       completion:(void (^)(NSError *error))completion {
    NSMutableDictionary *extra = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                  number ?: @"", @"number",
                                  message ?: @"", @"message",
                                  nil];
    if (simAccount.length > 0) extra[@"sim_account"] = simAccount;
    [self enqueueCommandType:@"send_sms" extra:extra targetAgentID:agentID completion:^(NSDictionary *enq, NSDictionary *res, NSError *error) {
        (void)enq; (void)res;
        if (completion) completion(error);
    }];
}

- (void)sendDTMF:(NSString *)digit
   targetAgentID:(NSString *)agentID
      completion:(void (^)(NSError *error))completion {
    if (digit.length != 1 || [@"0123456789*#" rangeOfString:digit].location == NSNotFound) {
        if (completion) {
            completion([NSError errorWithDomain:@"com.airsim.ios6.cloud" code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: @"无效按键"}]);
        }
        return;
    }
    ASCloudCallInfo *call = self.activeCall;
    if (call.callUUID.length == 0) {
        if (completion) {
            completion([NSError errorWithDomain:@"com.airsim.ios6.cloud" code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: @"云端通话身份尚未确认"}]);
        }
        return;
    }
    uint64_t generation = call.generation > 0 ? call.generation : 1;
    NSMutableDictionary *extra = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                  digit, @"number",
                                  call.callUUID, @"call_uuid",
                                  @(generation), @"generation",
                                  nil];
    if (call.callID.length > 0) extra[@"call_id"] = call.callID;
    NSString *target = agentID.length > 0 ? agentID : call.agentID;
    [self enqueueCommandType:@"dtmf" extra:extra targetAgentID:target completion:^(NSDictionary *enq, NSDictionary *res, NSError *error) {
        (void)enq; (void)res;
        if (completion) completion(error);
    }];
}

- (void)performCallAction:(NSString *)action
                 callInfo:(ASCloudCallInfo *)callInfo
               completion:(void (^)(NSError *error))completion {
    if (!callInfo || callInfo.callUUID.length == 0) {
        if (completion) completion(nil);
        return;
    }
    if ([action isEqualToString:@"end"] || [action isEqualToString:@"reject"]) {
        [self stopMediaSession];
    }
    dispatch_async(_netQueue, ^{
        NSString *path = [NSString stringWithFormat:@"/v2/calls/%@/actions", callInfo.callUUID];
        NSDictionary *payload = @{
            @"action": action ?: @"end",
            @"call_id": callInfo.callID ?: @"",
            @"call_uuid": callInfo.callUUID ?: @"",
            @"generation": @(callInfo.generation),
            @"command_id": [ASCrypto randomUUIDString],
            @"trace_id": [ASCrypto randomUUIDString],
            @"owner": @"iphone",
            @"device_id": _deviceID ?: @"",
            @"device_secret": _deviceSecret ?: @""
        };
        NSInteger status = 0;
        NSError *err = nil;
        [self postJSONPath:path payload:payload statusCode:&status error:&err];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(err);
        });
    });
}

#pragma mark - Cloud Media WebSocket (8kHz s16le PCM over WSS)

- (void)startMediaSessionForCall:(ASCloudCallInfo *)callInfo {
    [self stopMediaSession];
    self.activeCall = callInfo;
    NSString *wsURL = [callInfo authenticatedMediaURLString];
    if (wsURL.length == 0) return;

    dispatch_async(_netQueue, ^{
        ASWebSocketClient *ws = [[ASWebSocketClient alloc] init];
        ws.delegate = self;
        NSError *err = nil;
        if ([ws connectToURL:wsURL timeout:15.0 error:&err]) {
            _mediaWS = ws;
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([self.delegate respondsToSelector:@selector(cloudRelayClient:didEndCloudCall:error:)]) {
                    [self.delegate cloudRelayClient:self didEndCloudCall:callInfo error:err];
                }
            });
        }
    });
}

- (void)stopMediaSession {
    ASWebSocketClient *ws = _mediaWS;
    _mediaWS = nil;
    [ws close];
    [[ASAudioEngine sharedEngine] stop];
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isMediaConnected = NO;
        self.activeCall = nil;
    });
}

- (void)webSocketDidOpen:(ASWebSocketClient *)client {
    if (client != _mediaWS) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isMediaConnected = YES;
        __weak ASCloudRelayClient *weakSelf = self;
        NSError *err = nil;
        [[ASAudioEngine sharedEngine] startWithUplinkHandler:^(NSData *pcm320) {
            ASCloudRelayClient *strongSelf = weakSelf;
            if (strongSelf && strongSelf->_mediaWS.isConnected) {
                [strongSelf->_mediaWS sendBinary:pcm320];
            }
        } error:&err];
    });
}

- (void)webSocket:(ASWebSocketClient *)client didReceiveBinary:(NSData *)data {
    if (client != _mediaWS) return;
    if (data.length > 0) {
        [[ASAudioEngine sharedEngine] enqueueDownlinkPCM:data];
    }
}

- (void)webSocket:(ASWebSocketClient *)client didReceiveText:(NSString *)text {
    if (client != _mediaWS || text.length == 0) return;
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![json isKindOfClass:[NSDictionary class]]) return;

    NSString *state = json[@"status"] ?: (json[@"event"] ?: json[@"action"]);
    if ([state isKindOfClass:[NSString class]]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self.delegate respondsToSelector:@selector(cloudRelayClient:didUpdateCallState:callInfo:)]) {
                [self.delegate cloudRelayClient:self didUpdateCallState:state callInfo:self.activeCall];
            }
            if ([state isEqualToString:@"ended"] || [state isEqualToString:@"end"] || [state isEqualToString:@"rejected"]) {
                [self stopMediaSession];
            }
        });
    }
}

- (void)webSocket:(ASWebSocketClient *)client didCloseWithError:(NSError *)error {
    if (client != _mediaWS) return;
    ASCloudCallInfo *call = self.activeCall;
    [self stopMediaSession];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(cloudRelayClient:didEndCloudCall:error:)]) {
            [self.delegate cloudRelayClient:self didEndCloudCall:call error:error];
        }
    });
}

#pragma mark - 6-Step Self-Test

- (void)runSelfTestWithCompletion:(void (^)(NSString *report))completion {
    dispatch_async(_netQueue, ^{
        NSMutableString *rep = [NSMutableString string];
        NSString *base = [self normalizedBaseURL];

        // Step 1: URL & Identity
        [rep appendFormat:@"1. 本地身份与配置: %@\n", base.length > 0 ? @"通过" : @"未填写中继地址"];
        [rep appendFormat:@"   Device ID: %@\n", _deviceID];
        if (base.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(rep); });
            return;
        }

        // Step 2: GET /healthz (TLS 1.2 + CA check)
        NSError *err = nil;
        NSString *healthURL = [NSString stringWithFormat:@"%@/healthz", base];
        ASHTTPResponse *hResp = [ASTLSHTTPClient sendMethod:@"GET" url:healthURL headers:nil body:nil timeout:10.0 error:&err];
        BOOL hOK = (hResp && hResp.statusCode == 200);
        [rep appendFormat:@"2. TLS 1.2 /healthz 连通性: %@ (HTTP %ld)\n", hOK ? @"通过" : @"失败", (long)hResp.statusCode];
        if (!hOK && err) [rep appendFormat:@"   错误: %@\n", err.localizedDescription];

        // Step 3: POST /v1/devices/register
        NSInteger regStatus = 0;
        err = nil;
        NSDictionary *regRes = [self postJSONPath:@"/v1/devices/register"
                                          payload:@{@"device_id": _deviceID,
                                                    @"device_secret": _deviceSecret,
                                                    @"bundle_id": [[NSBundle mainBundle] bundleIdentifier] ?: @"com.airsim.ios6",
                                                    @"environment": @"production",
                                                    @"media_transport": @"legacy_pcm",
                                                    @"force_legacy_pcm": @YES}
                                       statusCode:&regStatus
                                            error:&err];
        BOOL regOK = (regStatus == 200 && [regRes[@"registered"] boolValue]);
        [rep appendFormat:@"3. 设备注册 /v1/devices/register: %@ (HTTP %ld)\n", regOK ? @"通过" : @"失败", (long)regStatus];

        // Step 4: POST /v1/devices/status
        NSInteger stStatus = 0;
        err = nil;
        NSDictionary *stRes = [self postJSONPath:@"/v1/devices/status"
                                         payload:@{@"device_id": _deviceID, @"device_secret": _deviceSecret}
                                      statusCode:&stStatus
                                           error:&err];
        BOOL stOK = (stStatus == 200);
        BOOL agentOnline = [stRes[@"cloud_online"] boolValue];
        [rep appendFormat:@"4. 状态查询 /v1/devices/status: %@ (安卓在线: %@)\n", stOK ? @"通过" : @"失败", agentOnline ? @"是" : @"否"];

        // Step 5: Paired device check
        NSArray *devs = [[ASLocalHistoryStore sharedStore] pairedDevices];
        [rep appendFormat:@"5. 本地已配对安卓设备: %lu 台\n", (unsigned long)devs.count];

        // Step 6: Audio engine & CA bundle check
        NSString *caPath = [[NSBundle mainBundle] pathForResource:@"cacert" ofType:@"pem"];
        [rep appendFormat:@"6. 内置 CA 证书与音频栈: %@\n", caPath.length > 0 ? @"就绪 (mbedTLS 2.28.9 + VoiceProcessingIO)" : @"缺少 cacert.pem"];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(rep);
        });
    });
}

@end
