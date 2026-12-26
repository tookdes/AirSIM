#import "ASCloudRelayClient.h"
#import "ASCrypto.h"
#import "ASKeychainStore.h"
#import "ASTLSTransport.h"
#import "ASLocalHistoryStore.h"
#import "ASAudioEngine.h"

static NSString * const kCloudKeychainService = @"com.airsim.ios6.cloud";
static NSString * const kCloudSecretAccount = @"device_secret";
static NSString * const kRegistrationLimit = @"此客户端没有真实 APNs token，无法向标准 Worker 注册；本地配对不代表云端绑定";

typedef void (^ASRelayReply)(NSDictionary *, NSError *);
typedef void (^ASRelayDone)(NSError *);

static NSError *RelayError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:kCloudKeychainService code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}
static NSDictionary *Object(id value) { return [value isKindOfClass:[NSDictionary class]] ? value : nil; }
static NSString *String(id value) { return [value isKindOfClass:[NSString class]] ? value : nil; }
static BOOL True(id value) { return value == (__bridge id)kCFBooleanTrue; }
static BOOL VersionOne(id value) {
    return [value isKindOfClass:[NSNumber class]] && !True(value) && [value isEqual:@1];
}
static BOOL ValidAgent(NSString *agent) {
    return agent.length && [agent lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 128 &&
        [agent isEqual:[agent stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]] &&
        [agent rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location == NSNotFound;
}
static NSString *RelayBase(void) {
    NSString *raw = [[[ASLocalHistoryStore sharedStore] relayURL] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([raw hasSuffix:@"/"]) raw = [raw substringToIndex:raw.length - 1];
    NSURL *url = [NSURL URLWithString:raw];
    if (![url.scheme.lowercaseString isEqual:@"https"] || !url.host.length || url.user || url.password ||
        url.query || url.fragment || url.parameterString || (url.port && (url.port.integerValue <= 0 || url.port.integerValue > 65535)) ||
        [raw rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound ||
        [raw rangeOfString:@"%"].location != NSNotFound || [raw rangeOfString:@"\\"].location != NSNotFound) return @"";
    NSString *path = url.path ?: @"";
    if (![raw hasSuffix:path] && path.length) return @"";
    NSString *origin = [raw substringToIndex:raw.length - path.length].lowercaseString;
    if ([origin hasSuffix:@":443"]) origin = [origin substringToIndex:origin.length - 4];
    return [origin stringByAppendingString:path];
}
static NSString *Origin(NSString *base) {
    return [base substringToIndex:base.length - [NSURL URLWithString:base].path.length];
}
static BOOL ValidMedia(ASCloudCallInfo *call, NSString *base) {
    if (!base.length || !ValidAgent(call.agentID) || !call.callID.length || !call.generation ||
        !call.callUUID.length || ![[NSUUID alloc] initWithUUIDString:call.callUUID] ||
        call.callSecret.length < 24 || call.callSecret.length > 256) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"];
    NSString *root = [@"wss" stringByAppendingString:[base substringFromIndex:5]];
    NSString *origin = Origin(root);
    NSString *path = [NSString stringWithFormat:@"/v1/calls/%@/connect", call.callUUID];
    return ([call.mediaURL isEqual:[root stringByAppendingString:path]] || [call.mediaURL isEqual:[origin stringByAppendingString:path]]) &&
        [call.callSecret rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}
static NSDictionary *Control(NSString *action, ASCloudCallInfo *call) {
    return @{@"action":action, @"call_id":call.callID, @"call_uuid":call.callUUID, @"generation":@(call.generation),
             @"owner":@"iphone", @"command_id":[ASCrypto randomUUIDString], @"trace_id":[ASCrypto randomUUIDString]};
}

@interface ASCloudRelayClient () <ASWebSocketClientDelegate> {
    NSString *_deviceSecret, *_deviceID, *_base;
    NSTimer *_pollTimer;
    NSUInteger _pollEpoch, _callEpoch;
    BOOL _refreshing, _dialing, _ambiguous;
    NSSet *_onlineAgents;
    NSTimeInterval _statusDeadline;
    ASRelayDone _pendingEnd;
    ASWebSocketClient *_mediaWS;
    NSDictionary *_answer;
    dispatch_queue_t _netQueue, _socketQueue;
    // Accessed only on the serial HTTP queue.
    NSString *_backoffBase;
    NSTimeInterval _backoffUntil;
    NSInteger _retryAttempts;
}
@property (atomic) NSUInteger configurationEpoch;
@property (atomic) NSUInteger mediaEpoch;
@property (nonatomic, readwrite) BOOL isOnline;
@property (nonatomic, copy, readwrite) NSString *statusText;
@property (nonatomic, strong, readwrite) ASCloudCallInfo *activeCall;
@property (nonatomic, readwrite) BOOL isMediaConnected;
@end

@implementation ASCloudRelayClient

+ (instancetype)sharedClient {
    static ASCloudRelayClient *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ shared = [[ASCloudRelayClient alloc] init]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _netQueue = dispatch_queue_create("com.airsim.ios6.cloud", DISPATCH_QUEUE_SERIAL);
        _socketQueue = dispatch_queue_create("com.airsim.ios6.media", DISPATCH_QUEUE_SERIAL);
        _statusText = @"未配置云中继";
        _base = RelayBase();
        // Pin the pre-upgrade, unscoped account only to the existing startup
        // configuration. A blank startup must never adopt it on the next edit.
        NSData *legacy = [ASKeychainStore loadDataForService:kCloudKeychainService account:kCloudSecretAccount];
        if (legacy && ![ASKeychainStore loadDataForService:kCloudKeychainService account:@"legacy_origin"]) {
            NSData *pin = [(_base.length ? Origin(_base) : @"unassigned") dataUsingEncoding:NSUTF8StringEncoding];
            if (![ASKeychainStore saveData:pin service:kCloudKeychainService account:@"legacy_origin"]) return self;
        }
        [self loadOrCreateIdentity];
    }
    return self;
}

- (void)loadOrCreateIdentity {
    _deviceID = nil;
    _deviceSecret = nil;
    if (!_base.length) return;
    NSString *origin = Origin(_base);
    NSString *account = [@"device_secret:" stringByAppendingString:origin];
    NSData *data = [ASKeychainStore loadDataForService:kCloudKeychainService account:account];
    if (!data) {
        NSData *pin = [ASKeychainStore loadDataForService:kCloudKeychainService account:@"legacy_origin"];
        if ([pin isEqual:[origin dataUsingEncoding:NSUTF8StringEncoding]]) {
            data = [ASKeychainStore loadDataForService:kCloudKeychainService account:kCloudSecretAccount];
            if (!data) return;
        } else {
            NSString *secret = [ASCrypto base64URLEncode:[ASCrypto randomBytes:32]];
            data = [secret dataUsingEncoding:NSUTF8StringEncoding];
        }
        if (data.length < 16 || ![ASKeychainStore saveData:data service:kCloudKeychainService account:account]) return;
    }
    NSString *secret = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (secret.length < 16 || secret.length > 512 || [secret rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) return;
    _deviceID = [ASCloudRelayClient deriveDeviceIDFromSecret:secret];
    if (_deviceID) _deviceSecret = secret;
}

+ (NSString *)deriveDeviceIDFromSecret:(NSString *)secret {
    NSData *hash = [ASCrypto sha256:[secret dataUsingEncoding:NSUTF8StringEncoding]];
    if (hash.length < 16) return nil;
    uint8_t b[16];
    memcpy(b, hash.bytes, 16);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    return [[[NSUUID alloc] initWithUUIDBytes:b] UUIDString].lowercaseString;
}
- (NSString *)deviceID { return [_base isEqual:RelayBase()] ? _deviceID : nil; }
- (NSString *)deviceSecret { return [_base isEqual:RelayBase()] ? _deviceSecret : nil; }

// Public operations and state transitions are main-thread only. Never re-read a
// different destination when sending a queued request or following a receipt.
- (void)syncConfiguration {
    NSString *base = RelayBase();
    if ([_base isEqual:base]) return;
    _base = base;
    self.configurationEpoch++;
    [self loadOrCreateIdentity];
    _pollEpoch++;
    _refreshing = NO;
    [self publishAgents:nil message:@"云中继配置已更改，等待认证"];
    [self finishCall:RelayError(-1, @"云中继配置已更改，原通话状态未知")];
}

- (void)request:(NSString *)path body:(NSDictionary *)payload reply:(ASRelayReply)reply {
    NSString *base = _base;
    // Snapshot destination and credentials together before crossing queues.
    NSString *deviceID = _deviceID, *secret = _deviceSecret;
    NSUInteger epoch = self.configurationEpoch;
    BOOL health = [path isEqual:@"/healthz"];
    BOOL forCall = payload[@"call_uuid"] || [payload[@"type"] isEqual:@"dial"];
    NSUInteger mediaEpoch = self.mediaEpoch;
    if (!base.length || (!health && !deviceID)) {
        reply(nil, RelayError(-1, !base.length ? @"请配置有效的 HTTPS 云中继地址" : @"云端身份读取或保存失败"));
        return;
    }
    dispatch_async(_netQueue, ^{
        NSError *error = nil;
        NSDictionary *json = nil;
        if (![base isEqual:_backoffBase]) {
            _backoffBase = base;
            _retryAttempts = 0;
            _backoffUntil = 0;
        }
        if (forCall && mediaEpoch != self.mediaEpoch) {
            error = RelayError(-1, @"云端通话已更换");
        } else if (epoch != self.configurationEpoch || ![base isEqual:RelayBase()]) {
            error = RelayError(-1, @"云中继配置已更改");
        } else if (_backoffUntil > [NSDate timeIntervalSinceReferenceDate]) {
            error = RelayError(429, @"云中继限流 (429)，请稍后再试");
        } else {
            NSDictionary *headers = nil;
            NSData *body = nil;
            if (payload) {
                NSMutableDictionary *fields = [payload mutableCopy];
                fields[@"device_id"] = deviceID;
                fields[@"device_secret"] = secret;
                headers = @{@"Content-Type":@"application/json"};
                body = [NSJSONSerialization dataWithJSONObject:fields options:0 error:&error];
            } else if (!health) {
                headers = @{@"Authorization":[@"Bearer " stringByAppendingString:secret], @"X-AirSIM-Device-ID":deviceID};
            }
            ASHTTPResponse *resp = error ? nil : [ASTLSHTTPClient sendMethod:payload ? @"POST" : @"GET"
                url:[base stringByAppendingString:path] headers:headers body:body timeout:8 error:&error];
            NSInteger code = resp.statusCode;
            if (code == 429) {
                NSTimeInterval delay = [resp.headers[@"retry-after"] doubleValue];
                if (!(delay > 0)) delay = 5 * (1 << MIN(_retryAttempts, 5));
                _retryAttempts++;
                _backoffUntil = [NSDate timeIntervalSinceReferenceDate] + MAX(5, delay);
                error = RelayError(429, @"云中继限流 (429)，请稍后再试");
            } else if (resp) {
                _retryAttempts = 0;
                if (code == 401 || code == 403) {
                    error = RelayError(code, [NSString stringWithFormat:@"云中继拒绝认证或目标 (HTTP %ld)。%@", (long)code, kRegistrationLimit]);
                } else if (code != 200 && !((payload[@"type"] || payload[@"action"]) && (code == 201 || code == 202))) {
                    error = RelayError(code, [NSString stringWithFormat:@"云中继请求失败 (HTTP %ld)", (long)code]);
                } else {
                    if (resp.body.length) json = Object([NSJSONSerialization JSONObjectWithData:resp.body options:0 error:nil]);
                    if (!json || (json[@"error"] && !json[@"status"])) error = RelayError(-1, @"云中继返回无效响应");
                }
            } else if (!error) error = RelayError(-1, @"云中继连接失败");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (epoch != self.configurationEpoch || ![base isEqual:RelayBase()]) {
                reply(nil, RelayError(-1, @"云中继配置已更改，操作结果未知"));
            } else {
                if (error.code == 401 && _onlineAgents.count) [self publishAgents:nil message:error.localizedDescription];
                reply(error ? nil : json, error);
            }
        });
    });
}

#pragma mark - Authenticated status and routing

- (void)publishAgents:(NSSet *)agents message:(NSString *)message {
    _onlineAgents = agents;
    _statusDeadline = [NSDate timeIntervalSinceReferenceDate] + 35;
    for (ASPairedDevice *device in [[ASLocalHistoryStore sharedStore] pairedDevices]) {
        device.cloudOnline = device.agentID.length && [agents containsObject:device.agentID];
    }
    self.isOnline = agents.count > 0;
    self.statusText = message;
    if ([self.delegate respondsToSelector:@selector(cloudRelayClient:didUpdateOnline:statusText:)]) {
        [self.delegate cloudRelayClient:self didUpdateOnline:self.isOnline statusText:message];
    }
}

- (NSString *)resolvedAgentID:(NSString *)agentID {
    if (![_base isEqual:RelayBase()] || [NSDate timeIntervalSinceReferenceDate] >= _statusDeadline) return nil;
    if (agentID.length) return [_onlineAgents containsObject:agentID] ? agentID : nil;
    return !_ambiguous && _onlineAgents.count == 1 ? _onlineAgents.anyObject : nil;
}

- (void)startPolling {
    [self stopPolling];
    _pollTimer = [NSTimer scheduledTimerWithTimeInterval:12 target:self selector:@selector(pollTimerFired:) userInfo:nil repeats:YES];
    [self refreshStatusNow];
}
- (void)stopPolling {
    [_pollTimer invalidate];
    _pollTimer = nil;
    _pollEpoch++;
    _refreshing = NO;
}
- (void)pollTimerFired:(NSTimer *)timer { if (timer == _pollTimer) [self refreshStatusNow]; }

- (void)refreshStatusNow {
    [self syncConfiguration];
    if (_refreshing) return;
    _refreshing = YES;
    NSUInteger epoch = ++_pollEpoch;
    [self request:@"/v1/devices/status" body:@{} reply:^(NSDictionary *res, NSError *error) {
        if (epoch != _pollEpoch) return;
        _refreshing = NO;
        NSMutableSet *agents = [NSMutableSet set];
        BOOL routing = VersionOne(Object(res[@"capabilities"])[@"agent_command_routing"]);
        NSArray *rows = [res[@"agents"] isKindOfClass:[NSArray class]] ? res[@"agents"] : nil;
        NSUInteger onlineCount = 0;
        if (routing && True(res[@"cloud_online"])) {
            for (id row in rows) {
                NSDictionary *a = Object(row);
                NSString *aid = String(a[@"agent_id"]);
                if (!ValidAgent(aid) || !True(a[@"cloud_online"])) continue;
                onlineCount++;
                if (VersionOne(a[@"command_routing_version"])) [agents addObject:aid];
            }
        }
        _ambiguous = onlineCount > 1;
        NSString *msg = error.localizedDescription ?: (!routing || !rows ? @"云中继不支持定向路由或状态无效" :
            (agents.count ? @"云中继在线" : @"无支持定向路由的在线安卓设备"));
        [self publishAgents:agents message:msg];
    }];
}

- (void)registerDeviceWithCompletion:(void (^)(BOOL, NSError *))completion {
    // Registration replaces APNs fields. Never submit blank or synthetic tokens.
    if (completion) completion(NO, RelayError(-1, kRegistrationLimit));
}

#pragma mark - Command receipts

- (void)pollCommand:(NSString *)command target:(NSString *)agent actionPath:(NSString *)path
              kind:(NSString *)kind deadline:(NSTimeInterval)deadline attempt:(NSUInteger)attempt
             epoch:(NSUInteger)epoch callEpoch:(NSUInteger)callEpoch done:(ASRelayDone)done {
    if (epoch != self.configurationEpoch || (callEpoch && callEpoch != _callEpoch)) {
        done(RelayError(-1, @"操作已过期"));
        return;
    }
    if ([NSDate timeIntervalSinceReferenceDate] >= deadline) {
        done(RelayError(-2, @"云端指令回执超时，执行结果未知，请勿重复发送"));
        return;
    }
    NSDictionary *body = path ? nil : @{@"command_id":command, @"target_agent_id":agent};
    [self request:path ?: @"/v2/commands/result" body:body reply:^(NSDictionary *res, NSError *error) {
        if (callEpoch && callEpoch != _callEpoch) { done(RelayError(-1, @"通话已更换")); return; }
        if (error) { done(error); return; }
        NSString *state = String(res[@"status"]);
        if (![command isEqual:res[@"command_id"]]) { done(RelayError(-1, @"云端回执身份不符")); return; }
        if ([state isEqual:@"pending"] || [state isEqual:@"delivered"]) {
            NSTimeInterval delay = attempt == 0 ? 0.5 : (attempt == 1 ? 1 : 2);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self pollCommand:command target:agent actionPath:path kind:kind deadline:deadline attempt:attempt+1 epoch:epoch callEpoch:callEpoch done:done];
            });
            return;
        }
        if (![state isEqual:@"completed"]) {
            done(RelayError(-3, [state isEqual:@"expired"] ? @"云端指令已过期" : @"云端指令失败或回执无效"));
            return;
        }
        NSDictionary *result = Object(res[@"result"]);
        BOOL ok;
        if ([kind isEqual:@"dial"]) ok = True(result[@"dialing"]);
        else if ([kind isEqual:@"answer"]) ok = True(result[@"answered"]);
        else if (path) ok = True(result[@"ended"]) && (True(result[@"android_confirmed"]) || True(result[@"modem_confirmed"]));
        else ok = True(result[@"sent"]);
        done(ok ? nil : RelayError(-3, @"安卓未确认执行云端指令"));
    }];
}

- (void)submit:(NSDictionary *)fields path:(NSString *)path agent:(NSString *)agent callEpoch:(NSUInteger)callEpoch
       accepted:(void (^)(NSDictionary *))accepted done:(ASRelayDone)done {
    NSString *command = fields[@"command_id"];
    NSString *kind = fields[@"action"] ?: fields[@"type"];
    NSUInteger epoch = self.configurationEpoch;
    [self request:path ?: @"/v2/commands/enqueue" body:fields reply:^(NSDictionary *reply, NSError *error) {
        if (callEpoch && callEpoch != _callEpoch) { done(RelayError(-1, @"通话已更换")); return; }
        if (error || !True(reply[@"accepted"]) || ![command isEqual:reply[@"command_id"]]) {
            done(error ?: RelayError(-1, @"云端未确认指令入队")); return;
        }
        if (accepted) accepted(reply);
        // The Worker can issue a rescue hangup after eight seconds.
        NSTimeInterval timeout = [kind isEqual:@"send_sms"] ? 300 : (path ? 30 : ([kind isEqual:@"dtmf"] ? 15 : 8));
        [self pollCommand:command target:agent actionPath:[path stringByAppendingPathComponent:command] kind:kind
                 deadline:[NSDate timeIntervalSinceReferenceDate]+timeout attempt:0 epoch:epoch callEpoch:callEpoch done:done];
    }];
}

- (void)dialNumber:(NSString *)number targetAgentID:(NSString *)agentID simAccount:(NSString *)simAccount
        completion:(void (^)(ASCloudCallInfo *, NSError *))completion {
    [self syncConfiguration];
    NSString *agent = [self resolvedAgentID:agentID];
    if (!agent || _dialing || self.activeCall) {
        if (completion) completion(nil, RelayError(-1, !agent ? @"请确认唯一在线的云端目标" : @"已有云端通话"));
        return;
    }
    _dialing = YES;
    NSUInteger epoch = ++_callEpoch;
    NSMutableDictionary *fields = [@{@"command_id":[ASCrypto randomUUIDString], @"type":@"dial", @"number":number ?: @"",
                                     @"media_transport":@"legacy_pcm", @"target_agent_id":agent} mutableCopy];
    if (simAccount.length) fields[@"sim_account"] = simAccount;
    __block ASCloudCallInfo *info = nil;
    [self submit:fields path:nil agent:agent callEpoch:epoch accepted:^(NSDictionary *reply) {
        NSDictionary *call = Object(reply[@"call"]);
        ASCloudCallInfo *candidate = [[ASCloudCallInfo alloc] init];
        candidate.agentID = String(call[@"agent_id"]);
        candidate.callID = String(call[@"call_id"]);
        candidate.callUUID = String(call[@"call_uuid"]);
        candidate.callSecret = String(call[@"call_secret"]);
        candidate.mediaURL = String(call[@"media_url"]);
        candidate.number = number;
        candidate.isOutgoing = YES;
        NSNumber *generation = call[@"generation"];
        if ([generation isKindOfClass:[NSNumber class]] && !True(generation) && generation.doubleValue > 0 &&
            generation.doubleValue <= 9007199254740991.0 && generation.doubleValue == generation.unsignedLongLongValue) {
            candidate.generation = generation.unsignedLongLongValue;
        }
        if (![agent isEqual:candidate.agentID] || !ValidMedia(candidate, _base) ||
            (call[@"media_transport"] && ![call[@"media_transport"] isEqual:@"legacy_pcm"])) return;
        // The authenticated enqueue receipt is enough to control this call.
        // Do not make hangup wait for a second, eventually consistent write.
        info = candidate;
        _dialing = NO;
        self.activeCall = info;
        ASRelayDone end = _pendingEnd;
        _pendingEnd = nil;
        if (!end) [self startMediaSessionForCall:info];
        if (completion) completion(info, nil);
        if (end) {
            [self performCallAction:@"end" callInfo:info completion:^(NSError *endError) {
                if (endError && epoch == _callEpoch && self.activeCall == info) [self startMediaSessionForCall:info];
                end(endError);
            }];
        }
    } done:^(NSError *error) {
        if (!info) {
            ASRelayDone end = nil;
            if (epoch == _callEpoch) { _dialing = NO; end = _pendingEnd; _pendingEnd = nil; }
            NSError *failure = error ?: RelayError(-1, @"拨号身份或媒体地址无效，请核实安卓通话状态");
            if (completion) completion(nil, failure);
            if (end) end(failure);
        } else if (epoch == _callEpoch && self.activeCall == info && error.code == -3) {
            [self finishCall:error];
        }
    }];
}

- (void)sendSMSTo:(NSString *)number message:(NSString *)message targetAgentID:(NSString *)agentID
       simAccount:(NSString *)simAccount completion:(ASRelayDone)completion {
    [self syncConfiguration];
    NSString *agent = [self resolvedAgentID:agentID];
    if (!agent) { if (completion) completion(RelayError(-1, @"请确认唯一在线的云端目标")); return; }
    NSMutableDictionary *fields = [@{@"command_id":[ASCrypto randomUUIDString], @"type":@"send_sms", @"number":number ?: @"",
                                     @"message":message ?: @"", @"target_agent_id":agent} mutableCopy];
    if (simAccount.length) fields[@"sim_account"] = simAccount;
    [self submit:fields path:nil agent:agent callEpoch:0 accepted:nil done:^(NSError *error) { if (completion) completion(error); }];
}

- (void)sendDTMF:(NSString *)digit targetAgentID:(NSString *)agentID completion:(ASRelayDone)completion {
    [self syncConfiguration];
    ASCloudCallInfo *call = self.activeCall;
    if (digit.length != 1 || [@"0123456789*#" rangeOfString:digit].location == NSNotFound || !call ||
        (agentID.length && ![agentID isEqual:call.agentID])) {
        if (completion) completion(RelayError(-1, @"无效按键或云端通话身份不符")); return;
    }
    NSDictionary *fields = @{@"command_id":[ASCrypto randomUUIDString], @"type":@"dtmf", @"number":digit,
        @"target_agent_id":call.agentID, @"call_uuid":call.callUUID, @"generation":@(call.generation)};
    [self submit:fields path:nil agent:call.agentID callEpoch:_callEpoch accepted:nil done:^(NSError *error) { if (completion) completion(error); }];
}

- (void)performCallAction:(NSString *)action callInfo:(ASCloudCallInfo *)call completion:(ASRelayDone)completion {
    [self syncConfiguration];
    if (!call && _dialing && [action isEqual:@"end"] && !_pendingEnd) {
        _pendingEnd = [^(NSError *error) { if (completion) completion(error); } copy];
        return;
    }
    if (!call || call != self.activeCall || ![@[@"answer", @"end", @"reject"] containsObject:action ?: @""]) {
        if (completion) completion(RelayError(-1, @"云端通话身份或操作无效")); return;
    }
    BOOL answer = [action isEqual:@"answer"];
    NSDictionary *fields = answer ? _answer : Control(action, call);
    if (!fields) { if (completion) completion(RelayError(-1, @"云端媒体未就绪")); return; }
    NSString *path = [NSString stringWithFormat:@"/v2/calls/%@/actions", call.callUUID];
    [self submit:fields path:path agent:call.agentID callEpoch:_callEpoch accepted:nil done:^(NSError *error) {
        // A provisional UI call may have acquired its real ID while end waited.
        if (!error && !answer && self.activeCall == call) [self finishCall:nil];
        if (completion) completion(error);
    }];
}

#pragma mark - WSS media

- (void)startMediaSessionForCall:(ASCloudCallInfo *)call {
    [self syncConfiguration];
    if (!ValidMedia(call, _base) || (self.activeCall && self.activeCall != call) || _dialing || _mediaWS) return;
    if (!self.activeCall) { _callEpoch++; self.activeCall = call; }
    _answer = Control(@"answer", call);
    NSString *url = [call authenticatedMediaURLString];
    ASWebSocketClient *ws = [[ASWebSocketClient alloc] init];
    _mediaWS = ws; // connectToURL invokes webSocketDidOpen synchronously.
    ws.delegate = self;
    NSUInteger epoch = self.mediaEpoch;
    dispatch_async(_socketQueue, ^{
        if (epoch != self.mediaEpoch) return;
        NSError *error = nil;
        if (![ws connectToURL:url timeout:10 error:&error]) {
            [self webSocket:ws didCloseWithError:error ?: RelayError(-1, @"云端媒体连接失败")];
        }
    });
}

- (void)stopMediaSession {
    _callEpoch++;
    self.mediaEpoch++;
    _dialing = NO;
    ASRelayDone end = _pendingEnd;
    _pendingEnd = nil;
    ASWebSocketClient *ws = _mediaWS;
    _mediaWS = nil;
    _answer = nil;
    self.activeCall = nil;
    if (self.isMediaConnected) [[ASAudioEngine sharedEngine] stop];
    self.isMediaConnected = NO;
    if (ws) dispatch_async(_socketQueue, ^{ [ws close]; });
    if (end) end(RelayError(-1, @"通话已更换，挂断结果未知"));
}

- (void)finishCall:(NSError *)error {
    ASCloudCallInfo *call = self.activeCall;
    [self stopMediaSession];
    if (call && [self.delegate respondsToSelector:@selector(cloudRelayClient:didEndCloudCall:error:)]) {
        [self.delegate cloudRelayClient:self didEndCloudCall:call error:error];
    }
}

- (void)sendMediaAnswer:(ASWebSocketClient *)client {
    NSData *body = [NSJSONSerialization dataWithJSONObject:_answer options:0 error:nil];
    NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    NSUInteger epoch = self.mediaEpoch;
    dispatch_async(_socketQueue, ^{
        if (epoch != self.mediaEpoch) return;
        if (![client sendText:text]) [self webSocket:client didCloseWithError:RelayError(-1, @"云端媒体绑定失败")];
    });
}

- (void)webSocketDidOpen:(ASWebSocketClient *)client {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (client != _mediaWS || !client.isConnected) return;
        [self sendMediaAnswer:client];
    });
}

- (void)webSocket:(ASWebSocketClient *)client didReceiveBinary:(NSData *)data {
    if (data.length != 320) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (client == _mediaWS && self.isMediaConnected) [[ASAudioEngine sharedEngine] enqueueDownlinkPCM:data];
    });
}

- (void)webSocket:(ASWebSocketClient *)client didReceiveText:(NSString *)text {
    if (!text.length) return;
    NSDictionary *json = Object([NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil]);
    NSString *state = String(json[@"status"]);
    if (!state) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (_mediaWS != client) return;
        ASCloudCallInfo *call = self.activeCall;
        if ([state isEqual:@"ownership_lost"]) { [self finishCall:RelayError(-1, @"其他设备已接听")]; return; }
        // AVF emits socket-scoped active/remote_ended without identity fields.
        // Never accept partial or conflicting identities, including on retries.
        BOOL scoped = !json[@"call_id"] && !json[@"call_uuid"] && !json[@"generation"];
        if (scoped) {
            if (![@[@"active", @"remote_ended", @"agent_ready"] containsObject:state]) return;
        } else if (![call.callID isEqual:json[@"call_id"]] || ![call.callUUID isEqual:json[@"call_uuid"]] ||
                   True(json[@"generation"]) || ![@(call.generation) isEqual:json[@"generation"]]) return;
        if ([state isEqual:@"agent_ready"]) { if (!self.isMediaConnected) [self sendMediaAnswer:client]; return; }
        if ([@[@"ended", @"end", @"rejected", @"remote_ended"] containsObject:state]) { [self finishCall:nil]; return; }
        if ([state isEqual:@"answer_unavailable"] || ([state isEqual:@"action_error"] && !self.isMediaConnected &&
            (!json[@"action"] || [json[@"action"] isEqual:@"answer"]) &&
            (!json[@"command_id"] || [json[@"command_id"] isEqual:_answer[@"command_id"]]))) {
            [self finishCall:RelayError(-1, @"安卓拒绝媒体绑定")]; return;
        }
        if ([state isEqual:@"active"] && !self.isMediaConnected) {
            NSError *error = nil;
            if (![[ASAudioEngine sharedEngine] startWithUplinkHandler:^(NSData *pcm) {
                if (pcm.length == 320 && client.isConnected) [client sendBinary:pcm];
            } error:&error]) { [self finishCall:error ?: RelayError(-1, @"音频启动失败")]; return; }
            self.isMediaConnected = YES;
        }
        if ([@[@"dialing", @"connecting", @"ringing", @"active", @"held"] containsObject:state] &&
            [self.delegate respondsToSelector:@selector(cloudRelayClient:didUpdateCallState:callInfo:)]) {
            [self.delegate cloudRelayClient:self didUpdateCallState:state callInfo:call];
        }
    });
}

- (void)webSocket:(ASWebSocketClient *)client didCloseWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (client == _mediaWS) [self finishCall:error ?: RelayError(-1, @"云端媒体已断开，安卓通话状态未知")];
    });
}

#pragma mark - Read-only diagnostics

- (void)runSelfTestWithCompletion:(void (^)(NSString *))completion {
    [self syncConfiguration];
    NSUInteger epoch = self.configurationEpoch;
    NSMutableString *report = [NSMutableString stringWithFormat:@"1. HTTPS 配置：%@；本地身份：%@\n", _base.length ? @"有效" : @"无效", _deviceID ?: @"不可用"];
    [self request:@"/healthz" body:nil reply:^(NSDictionary *health, NSError *error) {
        BOOL ok = True(health[@"ok"]) && [health[@"service"] isEqual:@"airsim-push-relay"];
        [report appendFormat:@"2. TLS /healthz：%@\n3. 注册：%@\n", error.localizedDescription ?: (ok ? @"通过" : @"服务不匹配"), kRegistrationLimit];
        if (epoch != self.configurationEpoch) { if (completion) completion(@"配置已更改，请重新自检"); return; }
        [self request:@"/v1/devices/status" body:@{} reply:^(NSDictionary *status, NSError *statusError) {
            if (epoch != self.configurationEpoch) { if (completion) completion(@"配置已更改，请重新自检"); return; }
            BOOL routes = VersionOne(Object(status[@"capabilities"])[@"agent_command_routing"]);
            [report appendFormat:@"4. 身份认证与定向路由：%@\n", statusError.localizedDescription ?: (routes ? @"通过" : @"状态或路由版本无效")];
            [report appendFormat:@"5. 云端安卓在线：%@；本地配对：%lu 台（独立）\n", !routes ? @"未知" : (True(status[@"cloud_online"]) ? @"是" : @"否"), (unsigned long)[[ASLocalHistoryStore sharedStore] pairedDevices].count];
            [report appendFormat:@"6. 内置 CA：%@；未测试实际通话或音频", [[NSBundle mainBundle] pathForResource:@"cacert" ofType:@"pem"] ? @"存在" : @"缺失"];
            if (completion) completion(report);
        }];
    }];
}
@end
