#import "ASVoWLANClient.h"
#import "ASVoWLANAuth.h"
#import "ASVoWLANRoute.h"
#import "ASCallPCM.h"
#import "ASLocalHistoryStore.h"
#import "ASAudioEngine.h"
#import "ASCrypto.h"

static NSError *ASVoWLANError(NSString *text) {
    return [NSError errorWithDomain:@"com.airsim.ios6.vowlan" code:-1
                           userInfo:@{NSLocalizedDescriptionKey: text}];
}

static id ASJSONObject(ASHTTPResponse *response) {
    return response.body.length ? [NSJSONSerialization JSONObjectWithData:response.body options:0 error:nil] : nil;
}

static dispatch_queue_t ASNetworkQueue(void) {
    return dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
}

@interface ASVoWLANClient () <NSNetServiceBrowserDelegate, NSNetServiceDelegate> {
    NSNetServiceBrowser *_browser;
    NSMutableArray *_services;
    NSMutableDictionary *_bonjourEndpoints;
    BOOL _started;
    BOOL _online;
    BOOL _dialing;
    BOOL _cancelDial;
    BOOL _awaitingDial;
    BOOL _smsBusy;
    NSUInteger _probeEpoch;
    NSUInteger _pollEpoch;
    uint64_t _revision;
    uint64_t _smsRevision;
    ASVoWLANRoute *_route;
    NSString *_backendID;
    NSString *_androidID;
    NSString *_blockedID;
    ASCallPCM *_pcm;
    dispatch_queue_t _workQueue;
    dispatch_queue_t _pcmQueue;
    dispatch_queue_t _digits;
}
@end

@implementation ASVoWLANClient

+ (instancetype)sharedClient {
    static ASVoWLANClient *client;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ client = [[self alloc] init]; });
    return client;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _services = [NSMutableArray array];
        _bonjourEndpoints = [NSMutableDictionary dictionary];
        _workQueue = dispatch_queue_create("com.airsim.ios6.probe", DISPATCH_QUEUE_SERIAL);
        _pcmQueue = dispatch_queue_create("com.airsim.ios6.pcm", DISPATCH_QUEUE_SERIAL);
        _digits = dispatch_queue_create("com.airsim.ios6.digits", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (BOOL)isOnline { return _online; }
- (NSString *)activeAgentID { return _route.agentID; }
- (ASVoWLANEndpoint *)activeEndpoint { return _route.endpoint; }
- (BOOL)isPCMConnected { return _pcm.connected; }

- (BOOL)pinned {
    return _dialing || _backendID.length > 0;
}

- (void)start {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self start]; });
        return;
    }
    if (_started) return;
    _started = YES;
    _browser = [[NSNetServiceBrowser alloc] init];
    _browser.delegate = self;
    [_browser searchForServicesOfType:@"_airsim-vowlan._tcp." inDomain:@"local."];
    [self probeNow];
}

- (void)stop {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self stop]; });
        return;
    }
    _started = NO;
    _online = NO;
    _dialing = NO;
    _awaitingDial = NO;
    _probeEpoch++;
    _pollEpoch++;
    [self releaseCall];
    _route = nil;
    [_browser stop];
    _browser.delegate = nil;
    _browser = nil;
    for (NSNetService *service in _services) {
        service.delegate = nil;
        [service stop];
    }
    [_services removeAllObjects];
    [_bonjourEndpoints removeAllObjects];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser
           didFindService:(NSNetService *)service
               moreComing:(BOOL)moreComing {
    (void)moreComing;
    if (_browser != browser) return;
    service.delegate = self;
    [_services addObject:service];
    [service resolveWithTimeout:6];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser
         didRemoveService:(NSNetService *)service
               moreComing:(BOOL)moreComing {
    (void)moreComing;
    if (_browser != browser) return;
    [_services removeObject:service];
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    if (![_services containsObject:sender] || !sender.TXTRecordData) return;
    NSDictionary *txt = [NSNetService dictionaryFromTXTRecordData:sender.TXTRecordData];
    if (![txt[@"agent_id"] isKindOfClass:[NSData class]]) return;
    NSString *agent = [[NSString alloc] initWithData:txt[@"agent_id"] encoding:NSUTF8StringEncoding];
    if (agent.length == 0) return;
    NSArray *routes = [ASVoWLANRoute endpointsFromTXT:txt];
    if (routes.count == 0) return;
    _bonjourEndpoints[agent] = routes;
    [self probeNow];
}

- (void)publishOnline:(BOOL)online {
    _online = online;
    if ([self.delegate respondsToSelector:@selector(vowlanClient:didUpdateOnline:agentID:)]) {
        [self.delegate vowlanClient:self didUpdateOnline:online agentID:_route.agentID];
    }
}

- (void)applySlots:(id)values toDevice:(ASPairedDevice *)device {
    if (!device || ![values isKindOfClass:[NSArray class]]) return;
    NSMutableArray *slots = [NSMutableArray array];
    for (id item in values) {
        ASSIMSlot *slot = [ASSIMSlot fromJSON:item];
        if (slot) [slots addObject:slot];
    }
    device.simSlots = slots;
}

- (void)probeNow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self probeNow]; });
        return;
    }
    if (!_started) return;
    ASLocalHistoryStore *store = [ASLocalHistoryStore sharedStore];
    if (_route && ![store deviceForAgentID:_route.agentID]) {
        _dialing = NO;
        _awaitingDial = NO;
        [self releaseCall];
        _pollEpoch++;
        [self publishOnline:NO];
        _route = nil;
        if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
            [self.delegate vowlanClient:self didReceiveCallStatus:nil history:@[]];
        }
    }
    if (self.pinned) return;

    NSUInteger epoch = ++_probeEpoch;
    NSDictionary *discovery = [_bonjourEndpoints copy];
    NSMutableArray *devices = [NSMutableArray array];
    NSString *preferred = store.selectedAgentID;
    for (ASPairedDevice *device in store.pairedDevices) {
        if (preferred.length > 0 && [device.agentID isEqualToString:preferred]) {
            [devices insertObject:device atIndex:0];
        } else {
            [devices addObject:device];
        }
    }
    if (preferred.length > 0 && _route && ![_route.agentID isEqualToString:preferred]) {
        _pollEpoch++;
        [self publishOnline:NO];
        _route = nil;
    }

    dispatch_async(_workQueue, ^{
        ASVoWLANRoute *result = nil;
        NSString *ownerID = nil;
        for (ASPairedDevice *device in devices) {
            ASVoWLANCredential *cred = [ASVoWLANAuth loadCredentialForAgentID:device.agentID];
            if (!cred) continue;
            NSMutableArray *candidates = [NSMutableArray arrayWithArray:discovery[device.agentID] ?: @[]];
            if (device.localEndpoint) [candidates addObject:device.localEndpoint];
            if (device.remoteEndpoint) [candidates addObject:device.remoteEndpoint];
            for (ASVoWLANEndpoint *endpoint in candidates) {
                result = [ASVoWLANRoute probeEndpoint:endpoint agentID:device.agentID credential:cred];
                if (result) {
                    ownerID = device.agentID;
                    break;
                }
            }
            if (result) break;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (epoch != self->_probeEpoch || self.pinned || !self->_started) return;
            ASPairedDevice *live = ownerID ? [store deviceForAgentID:ownerID] : nil;
            if (!result || !live) {
                self->_pollEpoch++;
                [self publishOnline:NO];
                self->_route = nil;
                return;
            }
            NSDictionary *json = result.health;
            if ([json[@"device_name"] isKindOfClass:[NSString class]] && [json[@"device_name"] length] > 0) {
                live.deviceName = json[@"device_name"];
            }
            if ([json[@"phone_number"] isKindOfClass:[NSString class]]) live.phoneNumber = json[@"phone_number"];
            if ([json[@"agent_kind"] isKindOfClass:[NSString class]]) live.agentKind = json[@"agent_kind"];
            [self applySlots:json[@"sim_slots"] toDevice:live];
            live.vowlanOnline = YES;
            [store upsertPairedDevice:live];
            BOOL same = self->_online && [result matchesRoute:self->_route];
            if (!same) {
                self->_route = result;
                self->_smsRevision = 0;
                [self restartEvents];
                [self fetchSMSWithCompletion:nil];
            }
            [self publishOnline:YES];
        });
    });
}

- (void)restartEvents {
    _revision = 0;
    [self poll:++_pollEpoch failures:0];
}

- (void)poll:(NSUInteger)epoch failures:(NSUInteger)failures {
    if (!_started || !_route || _pollEpoch != epoch) return;
    ASVoWLANRoute *route = _route;
    NSString *path = [NSString stringWithFormat:@"/api/events?after=%llu&timeout_ms=15000", _revision];
    dispatch_async(ASNetworkQueue(), ^{
        NSDictionary *json = ASJSONObject([route request:@"GET" path:path payload:nil timeout:21 nonce:nil error:nil]);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_pollEpoch != epoch || route != self->_route) return;
            if (![json isKindOfClass:[NSDictionary class]] || ![json[@"revision"] isKindOfClass:[NSNumber class]]) {
                if (failures >= 3) {
                    [self publishOnline:NO];
                    if (!self.pinned) [self probeNow];
                    return;
                }
                int64_t delay = (1 << failures) * (int64_t)NSEC_PER_SEC;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(), ^{
                    [self poll:epoch failures:failures + 1];
                });
                return;
            }
            self->_revision = [json[@"revision"] unsignedLongLongValue];
            [self applySlots:json[@"sim_slots"] toDevice:[[ASLocalHistoryStore sharedStore] deviceForAgentID:route.agentID]];
            [self consumeSnapshot:json[@"call"]];
            uint64_t sms = [json[@"sms_revision"] isKindOfClass:[NSNumber class]] ? [json[@"sms_revision"] unsignedLongLongValue] : 0;
            BOOL pending = [json[@"sms_pending"] isKindOfClass:[NSNumber class]] && [json[@"sms_pending"] integerValue] > 0;
            if (!self->_smsBusy && (sms != self->_smsRevision || pending)) {
                [self fetchSMSWithCompletion:^(NSArray *messages, NSError *error) {
                    (void)messages;
                    if (!error && self->_route == route) self->_smsRevision = sms;
                }];
            }
            [self poll:epoch failures:0];
        });
    });
}

- (void)consumeSnapshot:(NSDictionary *)snapshot {
    if (![snapshot isKindOfClass:[NSDictionary class]] || _dialing) return;
    id raw = snapshot[@"active"];
    ASCallRecord *call = nil;
    if ([raw isKindOfClass:[NSDictionary class]]) {
        if (![raw[@"id"] isKindOfClass:[NSString class]] || [raw[@"id"] length] == 0 ||
            ![raw[@"state"] isKindOfClass:[NSString class]]) {
            return;
        }
        call = [ASCallRecord fromJSON:raw];
        call.sourceAgentID = _route.agentID;
    } else if (raw != nil && raw != [NSNull null]) {
        return;
    }

    NSMutableArray *history = [NSMutableArray array];
    if ([snapshot[@"history"] isKindOfClass:[NSArray class]]) {
        for (NSDictionary *item in snapshot[@"history"]) {
            ASCallRecord *record = [ASCallRecord fromJSON:item];
            if (record) {
                record.sourceAgentID = _route.agentID;
                [history addObject:record];
            }
        }
    }

    if (_backendID.length > 0 && call &&
        (![_backendID isEqualToString:call.callID] ||
         (_androidID.length > 0 && call.androidID.length > 0 && ![_androidID isEqualToString:call.androidID]))) {
        return;
    }
    if (call && [_blockedID isEqualToString:call.callID]) call = nil;

    if (!call || call.isTerminal) {
        BOOL ours = _backendID.length == 0 || !call || [_backendID isEqualToString:call.callID];
        if (ours) {
            [self releaseCall];
            _awaitingDial = NO;
            if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
                [self.delegate vowlanClient:self didReceiveCallStatus:call history:history];
            }
        }
        return;
    }

    BOOL ringing = [call.state isEqualToString:@"incoming"] ||
        [call.state isEqualToString:@"dialing"] ||
        [call.state isEqualToString:@"alerting"];
    if (!ringing && _backendID.length == 0 && !_awaitingDial) return;

    _backendID = call.callID;
    _androidID = call.androidID;
    _awaitingDial = NO;
    _blockedID = nil;
    if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
        [self.delegate vowlanClient:self didReceiveCallStatus:call history:history];
    }
}

- (void)dialNumber:(NSString *)number simAccount:(NSString *)sim completion:(void (^)(NSError *error))completion {
    if (!_online || self.pinned) {
        if (completion) completion(ASVoWLANError(@"网关离线或已有通话"));
        return;
    }
    ASVoWLANRoute *route = _route;
    _dialing = YES;
    _cancelDial = NO;
    _awaitingDial = YES;
    NSUInteger epoch = ++_pollEpoch;
    _probeEpoch++;
    NSMutableDictionary *body = [@{ @"number": number ?: @"" } mutableCopy];
    if (route.ownedDial) body[@"operation_id"] = [ASCrypto randomUUIDString];
    if (sim.length > 0) body[@"sim_account"] = sim;
    dispatch_async(ASNetworkQueue(), ^{
        NSError *error = nil;
        NSString *nonce = nil;
        NSDictionary *receipt = ASJSONObject([route request:@"POST" path:@"/api/calls/dial"
                                                    payload:body timeout:15 nonce:&nonce error:&error]);
        if (!error && route.ownedDial &&
            ![ASVoWLANAuth verifyDialReceipt:receipt nonce:nonce operationID:body[@"operation_id"] credential:route.credential]) {
            error = ASVoWLANError(@"无法确认拨号归属，请在安卓端检查，勿重复拨号");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_route != route || epoch != self->_pollEpoch) {
                if (completion) completion(ASVoWLANError(@"原连接已结束"));
                return;
            }
            self->_dialing = NO;
            if (error) self->_awaitingDial = NO;
            if (!error && route.ownedDial) {
                self->_backendID = receipt[@"backend_id"];
                self->_androidID = receipt[@"android_id"];
                self->_blockedID = nil;
                if (self->_cancelDial) [self hangupCall:self->_backendID completion:nil];
            } else if (!error && self->_cancelDial) {
                self->_cancelDial = YES;
            }
            if (completion) completion(error);
            [self restartEvents];
        });
    });
}

- (void)control:(NSString *)action call:(NSString *)callID digit:(NSString *)digit completion:(void (^)(NSError *error))completion {
    if (_dialing && ([action isEqualToString:@"hangup"] || [action isEqualToString:@"reject"])) {
        _cancelDial = YES;
        if (completion) completion(nil);
        return;
    }
    if ([callID hasPrefix:@"out-"] && _backendID.length > 0) callID = _backendID;
    if (!_route || _backendID.length == 0 || ![_backendID isEqualToString:callID]) {
        if (completion) completion(ASVoWLANError(@"通话身份已过期或尚未确认"));
        return;
    }
    ASVoWLANRoute *route = _route;
    NSString *path = [@"/api/calls/" stringByAppendingString:action];
    NSDictionary *body = digit ? @{ @"call_id": callID, @"digit": digit } : @{ @"call_id": callID };
    BOOL ends = [action isEqualToString:@"hangup"] || [action isEqualToString:@"reject"];
    if (ends) [self releaseCall];
    dispatch_async(digit ? _digits : ASNetworkQueue(), ^{
        NSError *error = nil;
        ASHTTPResponse *response = [route request:@"POST" path:path payload:body timeout:8 nonce:nil error:&error];
        if (!response && !error) error = ASVoWLANError(@"通话指令未确认");
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(error); });
    });
}

- (void)answerCall:(NSString *)callID completion:(void (^)(NSError *error))completion {
    [self control:@"answer" call:callID digit:nil completion:completion];
}

- (void)rejectCall:(NSString *)callID completion:(void (^)(NSError *error))completion {
    [self control:@"reject" call:callID digit:nil completion:completion];
}

- (void)hangupCall:(NSString *)callID completion:(void (^)(NSError *error))completion {
    [self control:@"hangup" call:callID digit:nil completion:completion];
}

- (void)sendDTMF:(NSString *)digit callID:(NSString *)callID completion:(void (^)(NSError *error))completion {
    if (digit.length != 1 || [@"0123456789*#" rangeOfString:digit].location == NSNotFound) {
        if (completion) completion(ASVoWLANError(@"无效按键"));
        return;
    }
    [self control:@"dtmf" call:callID digit:digit completion:completion];
}

- (void)setMuted:(BOOL)muted {
    [ASAudioEngine sharedEngine].muted = muted;
}

- (void)fetchSMSWithCompletion:(void (^)(NSArray *messages, NSError *error))completion {
    ASVoWLANRoute *route = _route;
    if (!route || _smsBusy) {
        if (completion) completion(nil, ASVoWLANError(@"离线或正在同步"));
        return;
    }
    _smsBusy = YES;
    dispatch_async(ASNetworkQueue(), ^{
        NSError *error = nil;
        NSArray *items = ASJSONObject([route request:@"GET" path:@"/api/sms" payload:nil timeout:8 nonce:nil error:&error]);
        NSMutableArray *messages = [NSMutableArray array];
        NSMutableArray *ids = [NSMutableArray array];
        if (![items isKindOfClass:[NSArray class]]) {
            error = error ?: ASVoWLANError(@"短信响应无效");
        } else {
            for (NSDictionary *item in items) {
                ASSMSMessage *message = [ASSMSMessage fromJSON:item];
                if (!message || message.content.length == 0) continue;
                message.sourceAgentID = route.agentID;
                [messages addObject:message];
                if (message.deliveryID.length > 0) [ids addObject:message.deliveryID];
            }
        }
        NSArray *added = nil;
        ASLocalHistoryStore *store = [ASLocalHistoryStore sharedStore];
        if (!error && [store deviceForAgentID:route.agentID]) {
            added = [store commitInbox:messages];
            if (ids.count > 0) {
                NSError *ackError = nil;
                [route request:@"POST" path:@"/api/sms/ack" payload:@{ @"ids": ids } timeout:5 nonce:nil error:&ackError];
                if (ackError) error = ackError;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_smsBusy = NO;
            if (added.count > 0 && [self.delegate respondsToSelector:@selector(vowlanClient:didReceiveSMSMessages:)]) {
                [self.delegate vowlanClient:self didReceiveSMSMessages:added];
            }
            if (completion) completion(added, error);
        });
    });
}

- (void)sendSMSTo:(NSString *)phone
          message:(NSString *)message
       simAccount:(NSString *)sim
       completion:(void (^)(NSError *error))completion {
    ASVoWLANRoute *route = _route;
    NSMutableDictionary *body = [@{ @"phone": phone ?: @"", @"message": message ?: @"" } mutableCopy];
    if (sim.length > 0) body[@"sim_account"] = sim;
    dispatch_async(ASNetworkQueue(), ^{
        NSError *error = nil;
        NSDictionary *reply = ASJSONObject([route request:@"POST" path:@"/api/sms/send" payload:body timeout:45 nonce:nil error:&error]);
        if (!error && (![reply isKindOfClass:[NSDictionary class]] || ![reply[@"sent"] boolValue])) {
            error = ASVoWLANError(@"安卓端未确认已发送");
        }
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(error); });
    });
}

- (void)startPCMForCall:(ASCallRecord *)call {
    if (!call || !_route) return;
    if (call.sourceAgentID.length == 0) call.sourceAgentID = _route.agentID;
    if (_pcm && (!_pcm.finished || _route.scopedPCM)) return;
    _pcm = nil;
    if (_route.scopedPCM) {
        if (![_backendID isEqualToString:call.callID]) return;
        if (_androidID.length > 0 && call.androidID.length > 0 && ![_androidID isEqualToString:call.androidID]) return;
    }
    ASCallPCM *session = [[ASCallPCM alloc] initWithRoute:_route call:call];
    if (!session) return;
    _pcm = session;
    dispatch_async(_pcmQueue, ^{ [session run]; });
}

- (void)stopPCMAudio {
    [_pcm cancel];
    _pcm = nil;
}

- (void)releaseCall {
    [self stopPCMAudio];
    if (_backendID.length > 0) _blockedID = _backendID;
    _backendID = nil;
    _androidID = nil;
}

@end
