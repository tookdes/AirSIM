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
    BOOL _answeredHere;
    BOOL _answering;
    BOOL _ending;
    NSString *_pendingNumber;
    NSString *_localDialID;
    void (^_cancelCompletion)(NSError *);
    NSUInteger _callEpoch;
    BOOL _awaitingDial;
    BOOL _smsBusy;
    BOOL _probeAfterCall;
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
    return _dialing || _awaitingDial || _backendID.length > 0;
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
    if (_online) [self publishOnline:NO];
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
    NSDictionary *txt = service.TXTRecordData ? [NSNetService dictionaryFromTXTRecordData:service.TXTRecordData] : nil;
    if ([txt[@"agent_id"] isKindOfClass:[NSData class]]) {
        NSString *aid = [[NSString alloc] initWithData:txt[@"agent_id"] encoding:NSUTF8StringEncoding];
        if (aid.length) [_bonjourEndpoints removeObjectForKey:aid];
    }
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    if (![_services containsObject:sender] || !sender.TXTRecordData) return;
    NSDictionary *txt = [NSNetService dictionaryFromTXTRecordData:sender.TXTRecordData];
    if (![txt[@"agent_id"] isKindOfClass:[NSData class]]) return;
    NSString *agent = [[NSString alloc] initWithData:txt[@"agent_id"] encoding:NSUTF8StringEncoding];
    if (agent.length == 0 || agent.length > 128) return;
    BOOL paired = [[ASLocalHistoryStore sharedStore] deviceForAgentID:agent] != nil;
    if (!paired && _bonjourEndpoints.count >= 32) return;
    NSArray *routes = [ASVoWLANRoute endpointsFromTXT:txt];
    if (routes.count == 0) return;
    _bonjourEndpoints[agent] = routes;
    if (paired) [self probeNow];
}

- (void)publishOnline:(BOOL)online {
    if (_route) [[ASLocalHistoryStore sharedStore] deviceForAgentID:_route.agentID].vowlanOnline = online;
    _online = online;
    if ([self.delegate respondsToSelector:@selector(vowlanClient:didUpdateOnline:agentID:)]) {
        [self.delegate vowlanClient:self didUpdateOnline:online agentID:_route.agentID];
    }
}

- (void)applySlots:(id)values toDevice:(ASPairedDevice *)device {
    if (!device || ![values isKindOfClass:[NSArray class]]) return;
    NSArray *slots = [ASSIMSlot slotsFromJSONArray:values];
    BOOL changed = !device.simSlots || ![device.simSlots isEqualToArray:slots];
    device.simSlots = slots;
    if (changed && _online && [self.delegate respondsToSelector:@selector(vowlanClient:didUpdateOnline:agentID:)]) {
        [self.delegate vowlanClient:self didUpdateOnline:_online agentID:_route.agentID];
    }
}

- (void)probeNow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self probeNow]; });
        return;
    }
    if (!_started) return;
    ASLocalHistoryStore *store = [ASLocalHistoryStore sharedStore];
    ASVoWLANCredential *current = _route ? [ASVoWLANAuth loadCredentialForAgentID:_route.agentID] : nil;
    if (_route && (![store deviceForAgentID:_route.agentID] || ![current.secret isEqual:_route.credential.secret])) {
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
    if (self.pinned) {
        if (store.selectedAgentID.length && ![store.selectedAgentID isEqual:_route.agentID]) _probeAfterCall = YES;
        return;
    }
    _probeAfterCall = NO;

    NSUInteger epoch = ++_probeEpoch;
    NSDictionary *discovery = [_bonjourEndpoints copy];
    NSMutableArray *devices = [NSMutableArray array];
    NSString *preferred = store.selectedAgentID;
    for (ASPairedDevice *device in store.pairedDevices) {
        if (!preferred.length || [device.agentID isEqualToString:preferred]) [devices addObject:device];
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
            if (!result || !live || ![[ASVoWLANAuth loadCredentialForAgentID:ownerID].secret isEqual:result.credential.secret]) {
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
                if (![result.agentID isEqual:self->_route.agentID]) self->_blockedID = nil;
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
    NSString *path = [NSString stringWithFormat:@"/api/events?after=%llu&timeout_ms=%d", _revision, _awaitingDial ? 1000 : 15000];
    dispatch_async(ASNetworkQueue(), ^{
        NSDictionary *json = ASJSONObject([route request:@"GET" path:path payload:nil timeout:21 nonce:nil error:nil]);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_pollEpoch != epoch || route != self->_route) return;
            if (![json isKindOfClass:[NSDictionary class]] || ![json[@"revision"] isKindOfClass:[NSNumber class]]) {
                if (failures >= 3) {
                    [self publishOnline:NO];
                    if (!self->_answeredHere && !self->_answering && !self->_ending) self->_backendID = nil;
                    [self releaseCall];
                    if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
                        [self.delegate vowlanClient:self didReceiveCallStatus:nil history:@[]];
                    }
                    [self probeNow];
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
    if (!raw) return;
    ASCallRecord *call = nil;
    if ([raw isKindOfClass:[NSDictionary class]]) {
        if (![raw[@"id"] isKindOfClass:[NSString class]] || [raw[@"id"] length] == 0 ||
            ![raw[@"state"] isKindOfClass:[NSString class]] || [raw[@"state"] length] == 0) {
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

    BOOL ended = NO;
    for (ASCallRecord *record in history) {
        if (record.isTerminal && [_backendID isEqual:record.callID]) ended = YES;
    }
    if (_backendID.length && (ended || (call && (![_backendID isEqual:call.callID] ||
        (_androidID.length && ![_androidID isEqual:call.androidID]))))) {
        [self releaseCall];
        if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
            [self.delegate vowlanClient:self didReceiveCallStatus:nil history:history];
        }
    }
    if (call && [_blockedID isEqualToString:call.callID]) call = nil;
    if (_awaitingDial && !call) {
        if (history.count && [self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
            // Keep the optimistic dial visible while waiting for Telecom.
            [[ASLocalHistoryStore sharedStore] mergeCallRecords:history];
        }
        return;
    }
    if (_awaitingDial && !_backendID.length && call &&
        (![@"outgoing" isEqual:call.direction] || ![_pendingNumber isEqual:call.number])) {
        [self releaseCall];
        if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
            [self.delegate vowlanClient:self didReceiveCallStatus:nil history:history];
        }
    }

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

    BOOL ringing = [call.state isEqual:@"incoming"] && [call.direction isEqual:@"incoming"];
    if (!ringing && !_answeredHere && !_answering) {
        // Another phone answered, or this was dialled on Android itself.
        [self releaseCall];
        if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
            [self.delegate vowlanClient:self didReceiveCallStatus:nil history:history];
        }
        return;
    }
    if (_answering && !ringing) return;
    if (_answeredHere && ringing) return;
    if (!_backendID.length) _probeEpoch++;
    _backendID = call.callID;
    _androidID = call.androidID;
    _awaitingDial = NO;
    _blockedID = nil;
    if (_cancelCompletion) {
        void (^done)(NSError *) = _cancelCompletion;
        _cancelCompletion = nil;
        [self hangupCall:call.callID completion:done];
        return;
    }
    if ([call.state isEqual:@"held"]) [self stopPCMAudio];
    if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
        [self.delegate vowlanClient:self didReceiveCallStatus:call history:history];
    }
}

- (void)dialNumber:(NSString *)number localID:(NSString *)localID simAccount:(NSString *)sim completion:(void (^)(NSError *error))completion {
    if (!_online || self.pinned || !localID.length) {
        if (completion) completion(ASVoWLANError(@"网关离线或已有通话"));
        return;
    }
    ASVoWLANRoute *route = _route;
    _dialing = YES;
    _pendingNumber = [number copy];
    _localDialID = [localID copy];
    _awaitingDial = YES;
    NSUInteger dialEpoch = ++_callEpoch;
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
        if (!error && !ASPositiveReceipt(receipt, @"dialing")) error = ASVoWLANError(@"未收到有效拨号回执，请在安卓端检查");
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
            if (error) [self releaseCall];
            else self->_answeredHere = YES;
            if (!error && route.ownedDial) {
                self->_backendID = receipt[@"backend_id"];
                self->_androidID = receipt[@"android_id"];
                self->_blockedID = nil;
                self->_awaitingDial = NO;
                if (self->_cancelCompletion) {
                    void (^done)(NSError *) = self->_cancelCompletion;
                    self->_cancelCompletion = nil;
                    [self hangupCall:self->_backendID completion:done];
                }
            } else if (!error) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    if (dialEpoch != self->_callEpoch || !self->_awaitingDial) return;
                    [self releaseCall];
                    if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
                        [self.delegate vowlanClient:self didReceiveCallStatus:nil history:@[]];
                    }
                });
            }
            if (completion) completion(error);
            [self restartEvents];
        });
    });
}

- (void)control:(NSString *)action call:(NSString *)callID digit:(NSString *)digit completion:(void (^)(NSError *error))completion {
    if ((_dialing || _awaitingDial) && [action isEqual:@"hangup"] && [_localDialID isEqual:callID]) {
        if (!_cancelCompletion) _cancelCompletion = completion ?: ^(NSError *e) { (void)e; };
        else if (completion) completion(ASVoWLANError(@"正在等待原拨号回执"));
        return;
    }
    if ([_localDialID isEqual:callID] && _backendID.length > 0) callID = _backendID;
    if (!_route || _backendID.length == 0 || ![_backendID isEqualToString:callID]) {
        if (completion) completion(ASVoWLANError(@"通话身份已过期或尚未确认"));
        return;
    }
    ASVoWLANRoute *route = _route;
    NSString *path = [@"/api/calls/" stringByAppendingString:action];
    NSDictionary *body = digit ? @{ @"call_id": callID, @"digit": digit } : @{ @"call_id": callID };
    BOOL ends = [action isEqualToString:@"hangup"] || [action isEqualToString:@"reject"];
    BOOL answer = [action isEqual:@"answer"];
    if (_ending || _answering || (answer && _answeredHere) || (digit && !_answeredHere)) {
        if (completion) completion(ASVoWLANError(@"通话状态正在更新"));
        return;
    }
    _ending = ends;
    _answering = answer;
    NSUInteger callEpoch = _callEpoch;
    dispatch_async(digit ? _digits : ASNetworkQueue(), ^{
        NSError *error = nil;
        __block BOOL live = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            live = self->_route == route && callEpoch == self->_callEpoch && [self->_backendID isEqual:callID] && (!digit || !self->_ending);
        });
        if (!live) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ASVoWLANError(@"原通话已结束")); });
            return;
        }
        NSDictionary *response = ASJSONObject([route request:@"POST" path:path payload:body timeout:8 nonce:nil error:&error]);
        NSString *key = @{@"answer":@"answered", @"reject":@"rejected", @"hangup":@"hung_up", @"dtmf":@"sent"}[action];
        if (!error && !ASPositiveReceipt(response, key)) {
            error = ASVoWLANError(@"安卓端未确认通话指令，请检查通话状态");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_route != route || callEpoch != self->_callEpoch || ![self->_backendID isEqual:callID]) {
                if (completion) completion(ASVoWLANError(@"原通话已结束"));
                return;
            }
            if (ends) self->_ending = NO;
            if (answer) self->_answering = NO;
            if (!error && ends) {
                [self releaseCall];
                if ([self.delegate respondsToSelector:@selector(vowlanClient:didReceiveCallStatus:history:)]) {
                    [self.delegate vowlanClient:self didReceiveCallStatus:nil history:@[]];
                }
            }
            if (!error && answer) self->_answeredHere = YES;
            if (answer || ends) [self restartEvents];
            if (completion) completion(error);
        });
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
        NSArray *ids = nil;
        if (![items isKindOfClass:[NSArray class]]) {
            error = error ?: ASVoWLANError(@"短信响应无效");
        } else {
            for (NSDictionary *item in items) {
                ASSMSMessage *message = [ASSMSMessage fromJSON:item];
                if (!message || message.content.length == 0) continue;
                message.sourceAgentID = route.agentID;
                [messages addObject:message];
            }
        }
        NSArray *added = nil;
        ASLocalHistoryStore *store = [ASLocalHistoryStore sharedStore];
        if (!error && [store deviceForAgentID:route.agentID] && [[ASVoWLANAuth loadCredentialForAgentID:route.agentID].secret isEqual:route.credential.secret]) {
            added = [store commitInbox:messages acknowledgedIDs:&ids];
            if (!added) error = ASVoWLANError(@"保存短信失败，未确认收件");
            for (NSUInteger i = 0; i < ids.count && !error; i += 64) {
                if (![[ASVoWLANAuth loadCredentialForAgentID:route.agentID].secret isEqual:route.credential.secret]) {
                    error = ASVoWLANError(@"配对信息已变更，未确认收件");
                    break;
                }
                NSArray *batch = [ids subarrayWithRange:NSMakeRange(i, MIN(64U, ids.count - i))];
                NSDictionary *ack = ASJSONObject([route request:@"POST" path:@"/api/sms/ack" payload:@{ @"ids":batch } timeout:5 nonce:nil error:&error]);
                if (!error && !ASSMSAckReceipt(ack)) {
                    error = ASVoWLANError(@"未收到有效的短信确认回执");
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_smsBusy = NO;
            if (self->_route != route) {
                if (completion) completion(nil, ASVoWLANError(@"原连接已结束"));
                if (self->_route) [self fetchSMSWithCompletion:nil];
                return;
            }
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
        if (!error && !ASPositiveReceipt(reply, @"sent")) {
            error = ASVoWLANError(@"安卓端未确认已发送");
        }
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(error); });
    });
}

- (void)startPCMForCall:(ASCallRecord *)call {
    if (!call || !_route || _ending || !_answeredHere || ![call.state isEqual:@"active"] || ![_backendID isEqual:call.callID]) return;
    if (call.sourceAgentID.length == 0) call.sourceAgentID = _route.agentID;
    if (_pcm) return; // The session owns its bounded reconnect budget.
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
    _callEpoch++;
    _awaitingDial = _answeredHere = _answering = _ending = NO;
    _pendingNumber = nil;
    _localDialID = nil;
    void (^cancel)(NSError *) = _cancelCompletion;
    _cancelCompletion = nil;
    if (cancel) cancel(ASVoWLANError(@"原拨号未确认，请在安卓端检查"));
    [self stopPCMAudio];
    if (_backendID.length > 0) _blockedID = _backendID;
    _backendID = nil;
    _androidID = nil;
    if (_started && _route && _probeAfterCall) {
        _probeAfterCall = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ [self probeNow]; });
    }
}

@end
