#import "ASVoBLEController.h"
#import "ASVoBLEProtocol.h"
#import "ASCrypto.h"
#import "ASKeychainStore.h"
#import "ASAudioEngine.h"

static NSString * const kVoBLEKeychainService = @"com.airsim.ios6.voble";
typedef void (^ASBLECompletion)(NSError *error);
typedef void (^ASBLEReply)(NSError *error, NSString *detail);

static NSString *ASString(id value) { return [value isKindOfClass:[NSString class]] ? value : @""; }
static uint64_t ASNowMS(void) { return (uint64_t)([NSDate date].timeIntervalSince1970 * 1000); }
static NSError *ASBLEError(NSString *message) {
    return [NSError errorWithDomain:kVoBLEKeychainService code:-1 userInfo:@{NSLocalizedDescriptionKey:message}];
}
static NSDictionary *ASObject(NSData *data) {
    id value = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

@implementation ASVoBLEPeripheralItem
@end

// CoreBluetooth, UI callbacks and call ownership share one serial (main) queue.
// Capture callbacks are the only cross-queue entry and carry a media revision.
@interface ASVoBLEController () <CBCentralManagerDelegate, CBPeripheralDelegate> {
    CBCentralManager *_central;
    NSMutableDictionary *_discoveredMap;
    NSMutableSet *_retiring;
    BOOL _scanning;
    NSUInteger _revision;
    CBPeripheral *_peer;
    CBService *_service;
    CBCharacteristic *_pairing, *_rx, *_tx, *_up, *_down;
    NSMutableArray *_writes;
    NSUInteger _observedLimit;
    uint16_t _messageID;
    ASVoBLEMessageReassembler *_messages;
    ASVoBLEAudioReassembler *_audio;
    NSString *_phase, *_identity, *_challenge, *_sas, *_session;
    uint64_t _expires;
    NSData *_publicKey, *_nonce, *_pairingKey;
    NSMutableDictionary *_pending, *_seen;
    BOOL _unpairing;
    uint64_t _floor, _generation;
    ASCallRecord *_call, *_deferredRing;
    __weak id<ASVoBLEControllerDelegate> _callDelegate;
    uint64_t _lastCallTime;
    BOOL _provisional, _owned, _answerPending, _ending, _mediaRequested;
    NSUInteger _mediaRevision, _captureRevision;
    NSData *_mediaKey;
    uint32_t _sequence;
}
@property (nonatomic, readwrite) BOOL bluetoothPoweredOn;
@property (nonatomic, readwrite) BOOL isReady;
@property (nonatomic, readwrite) BOOL isAudioActive;
@property (nonatomic, copy, readwrite) NSString *statusText;
@property (nonatomic, copy, readwrite) NSString *pendingSASCode;
@property (nonatomic, copy, readwrite) NSString *connectedPeripheralID;
@property (nonatomic, copy, readwrite) NSString *authenticatedIdentity;
@end

@implementation ASVoBLEController

+ (instancetype)sharedController {
    static ASVoBLEController *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[self alloc] init]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _discoveredMap = [NSMutableDictionary dictionary];
        _retiring = [NSMutableSet set];
        _messages = [ASVoBLEMessageReassembler new];
        _audio = [ASVoBLEAudioReassembler new];
        _statusText = @"蓝牙未连接";
        _pending = [NSMutableDictionary dictionary];
        _seen = [NSMutableDictionary dictionary];
        _writes = [NSMutableArray array];
        _central = [[CBCentralManager alloc] initWithDelegate:self queue:dispatch_get_main_queue()];
    }
    return self;
}

+ (NSString *)identifierForPeripheral:(CBPeripheral *)peripheral {
    if ([peripheral respondsToSelector:@selector(identifier)]) return peripheral.identifier.UUIDString;
    // The old getter returns a CFUUIDRef, not an Objective-C +0 object.
    SEL selector = NSSelectorFromString(@"UUID");
    if ([peripheral respondsToSelector:selector]) {
        CFUUIDRef (*getUUID)(id, SEL) = (CFUUIDRef (*)(id, SEL))[peripheral methodForSelector:selector];
        CFUUIDRef uuid = getUUID(peripheral, selector);
        if (uuid) return CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
    }
    return nil;
}

- (NSArray *)discoveredPeripherals { return _discoveredMap.allValues; }

- (void)status:(NSString *)text ready:(BOOL)ready {
    self.statusText = text;
    self.isReady = ready;
    if ([self.delegate respondsToSelector:@selector(vobleController:didUpdateStatusText:ready:)])
        [self.delegate vobleController:self didUpdateStatusText:text ready:ready];
    if (self.pairingDelegate != self.delegate && [self.pairingDelegate respondsToSelector:@selector(vobleController:didUpdateStatusText:ready:)])
        [self.pairingDelegate vobleController:self didUpdateStatusText:text ready:ready];
}

- (void)publishScan {
    id<ASVoBLEControllerDelegate> target = self.pairingDelegate ?: self.delegate;
    if ([target respondsToSelector:@selector(vobleController:didUpdatePeripherals:)])
        [target vobleController:self didUpdatePeripherals:self.discoveredPeripherals];
}

- (void)startScanning {
    if (!self.bluetoothPoweredOn) { [self status:@"请先开启蓝牙" ready:NO]; return; }
    _scanning = YES;
    [_discoveredMap removeAllObjects];
    [self publishScan];
    [_central scanForPeripheralsWithServices:@[[CBUUID UUIDWithString:ASVoBLEServiceUUID]] options:nil];
    if (!_peer) [self status:@"正在扫描附近的 AirSIM VoBLE 设备…" ready:NO];
}

- (void)stopScanning {
    _scanning = NO;
    if (self.bluetoothPoweredOn) [_central stopScan];
}

- (void)connectToPeripheral:(CBPeripheral *)peripheral {
    NSString *pid = [ASVoBLEController identifierForPeripheral:peripheral];
    if (!pid.length || !self.bluetoothPoweredOn || _peer == peripheral || [_retiring containsObject:pid]) return;
    [self stopScanning];
    if (_peer) [self disconnect];
    if ([_retiring containsObject:pid]) return;
    NSUInteger revision = ++_revision;
    _peer = peripheral;
    _peer.delegate = self;
    _phase = @"connecting";
    _observedLimit = 20;
    self.connectedPeripheralID = pid;
    [_central connectPeripheral:peripheral options:nil];
    [self status:@"正在连接 VoBLE 设备…" ready:NO];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (revision == self->_revision && !self->_challenge && !self->_session) [self close:@"蓝牙连接超时" cancel:YES];
    });
}

- (void)disconnect { [self close:@"蓝牙已断开" cancel:YES]; }

- (void)close:(NSString *)reason cancel:(BOOL)cancel {
    ++_revision;
    _peer.delegate = nil;
    if (cancel && _peer && self.bluetoothPoweredOn) {
        [_retiring addObject:self.connectedPeripheralID];
        [_central cancelPeripheralConnection:_peer];
    }
    _peer = nil; _service = nil;
    _pairing = _rx = _tx = _up = _down = nil;
    _phase = _challenge = _session = _sas = nil;
    _nonce = _publicKey = _pairingKey = nil;
    _expires = _floor = 0;
    _unpairing = NO;
    self.connectedPeripheralID = self.pendingSASCode = nil;
    self.isReady = NO;
    NSArray *pending = _pending.allValues;
    [_pending removeAllObjects]; [_seen removeAllObjects]; [_writes removeAllObjects]; [_messages reset];
    [self finishCall];
    _identity = self.authenticatedIdentity = nil;
    [self status:reason ready:NO];
    for (NSDictionary *request in pending) {
        ASBLEReply reply = request[@"reply"];
        reply(ASBLEError(reason), nil);
    }
}

#pragma mark - CoreBluetooth

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    BOOL on = (NSInteger)central.state == (NSInteger)CBCentralManagerStatePoweredOn;
    self.bluetoothPoweredOn = on;
    if (!on) {
        _scanning = NO;
        [_retiring removeAllObjects]; [_discoveredMap removeAllObjects];
        [self publishScan];
        [self close:@"蓝牙未开启" cancel:NO];
    } else if (!_peer) [self status:@"蓝牙未连接" ready:NO];
    if ([self.delegate respondsToSelector:@selector(vobleController:didUpdateBluetoothPoweredOn:)])
        [self.delegate vobleController:self didUpdateBluetoothPoweredOn:on];
    if (self.pairingDelegate != self.delegate && [self.pairingDelegate respondsToSelector:@selector(vobleController:didUpdateBluetoothPoweredOn:)])
        [self.pairingDelegate vobleController:self didUpdateBluetoothPoweredOn:on];
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary *)advertisementData RSSI:(NSNumber *)RSSI {
    NSString *pid = [ASVoBLEController identifierForPeripheral:peripheral];
    if (!_scanning || !pid.length) return;
    ASVoBLEPeripheralItem *item = [ASVoBLEPeripheralItem new];
    item.peripheral = peripheral;
    item.identifier = pid;
    item.name = advertisementData[CBAdvertisementDataLocalNameKey] ?: peripheral.name ?: @"AirSIM VoBLE";
    item.rssi = RSSI.integerValue;
    _discoveredMap[pid] = item;
    [self publishScan];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    if (peripheral != _peer || ![_phase isEqual:@"connecting"]) return;
    _phase = @"services";
    [peripheral discoverServices:@[[CBUUID UUIDWithString:ASVoBLEServiceUUID]]];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    [_retiring removeObject:[ASVoBLEController identifierForPeripheral:peripheral] ?: @""];
    if (peripheral == _peer && [_phase isEqual:@"connecting"]) [self close:@"蓝牙连接失败" cancel:NO];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    [_retiring removeObject:[ASVoBLEController identifierForPeripheral:peripheral] ?: @""];
    if (peripheral == _peer) [self close:@"蓝牙连接已断开" cancel:NO];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (peripheral != _peer || ![_phase isEqual:@"services"]) return;
    for (CBService *svc in peripheral.services) {
        if (!error && [svc.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEServiceUUID]]) {
            _service = svc;
            _phase = @"characteristics";
            [peripheral discoverCharacteristics:nil forService:svc];
            return;
        }
    }
    [self close:@"发现 VoBLE 服务失败" cancel:YES];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    if (peripheral != _peer || service != _service || ![_phase isEqual:@"characteristics"]) return;
    for (CBCharacteristic *ch in service.characteristics) {
        if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEPairingUUID]]) _pairing = ch;
        else if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEControlRXUUID]]) _rx = ch;
        else if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEControlTXUUID]]) _tx = ch;
        else if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEAudioUplinkUUID]]) _up = ch;
        else if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEAudioDownlinkUUID]]) _down = ch;
    }
    if (error || !_pairing || !_rx || !_tx || !_up || !_down) { [self close:@"VoBLE 特征不完整" cancel:YES]; return; }
    _phase = @"subscribe";
    for (CBCharacteristic *ch in @[_pairing, _tx, _down]) [peripheral setNotifyValue:YES forCharacteristic:ch];
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateNotificationStateForCharacteristic:(CBCharacteristic *)ch error:(NSError *)error {
    if (peripheral != _peer || (ch != _pairing && ch != _tx && ch != _down)) return;
    if (error || !ch.isNotifying) { [self close:@"VoBLE 通知订阅失败" cancel:YES]; return; }
    if ([_phase isEqual:@"subscribe"] && _pairing.isNotifying && _tx.isNotifying && _down.isNotifying) {
        [self sendPairing:@{@"op":@"begin"}];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)ch error:(NSError *)error {
    if (peripheral != _peer || error || !ch.value.length) return;
    if (ch == _down) {
        if (self.isAudioActive && [self canStream]) {
            NSData *pcm = [_audio ingestAudioFragment:ch.value mediaKey:_mediaKey];
            if (pcm) [[ASAudioEngine sharedEngine] enqueueDownlinkPCM:pcm];
        }
        return;
    }
    if ((ch != _tx && ch != _pairing) || ch.value.length < 8) return;
    ASVoBLEMessageType expected = ch == _tx ? ASVoBLEMessageTypeControl : ASVoBLEMessageTypePairing;
    if (((const uint8_t *)ch.value.bytes)[3] != expected) return;
    NSData *message = [_messages ingestFragment:ch.value outType:NULL];
    // iOS 6 has no maximumWriteValueLengthForType:. A received ATT indication
    // establishes a lower bound for the negotiated MTU on this connection.
    if (ch.value.length <= 512) _observedLimit = MAX(_observedLimit, ch.value.length);
    if (!message.length) return;
    if (ch == _tx) [self receiveControl:message];
    else if (!_session && ![self receivePairing:ASObject(message)]) [self close:@"VoBLE 配对验证失败" cancel:YES];
}

- (NSUInteger)limitForWriteType:(CBCharacteristicWriteType)type {
    if ([_peer respondsToSelector:@selector(maximumWriteValueLengthForType:)])
        return MIN(512U, [_peer maximumWriteValueLengthForType:type]);
    return _observedLimit;
}

- (void)writeNext {
    if (!_writes.count) return;
    NSDictionary *item = _writes[0];
    [_peer writeValue:item[@"data"] forCharacteristic:item[@"ch"] type:CBCharacteristicWriteWithResponse];
}

- (BOOL)enqueue:(NSData *)data characteristic:(CBCharacteristic *)ch {
    if (!_peer || !ch || !data.length) return NO;
    NSArray *parts = [ASVoBLEProtocol fragmentMessage:data type:ch == _pairing ? ASVoBLEMessageTypePairing : ASVoBLEMessageTypeControl
                                           messageID:++_messageID chunkLimit:[self limitForWriteType:CBCharacteristicWriteWithResponse]];
    if (!parts.count || _writes.count + parts.count > 128) return NO;
    BOOL idle = !_writes.count;
    for (NSData *part in parts) [_writes addObject:@{@"ch":ch, @"data":part}];
    if (idle) [self writeNext];
    return YES;
}

- (void)peripheral:(CBPeripheral *)peripheral didWriteValueForCharacteristic:(CBCharacteristic *)ch error:(NSError *)error {
    if (peripheral != _peer || !_writes.count || _writes[0][@"ch"] != ch) return;
    if (error) { [self close:@"VoBLE 写入失败" cancel:YES]; return; }
    [_writes removeObjectAtIndex:0];
    [self writeNext];
}

#pragma mark - Pairing

- (void)sendPairing:(NSDictionary *)body {
    _phase = body[@"op"];
    if (![self enqueue:[NSJSONSerialization dataWithJSONObject:body options:0 error:NULL] characteristic:_pairing])
        [self close:@"配对数据发送失败" cancel:YES];
}

- (void)sendProof:(NSData *)reconnect {
    NSMutableDictionary *body = [@{@"op":@"confirm",
        @"challenge_id":_challenge, @"iphone_public":[ASCrypto base64URLEncode:_publicKey],
        @"iphone_nonce":[ASCrypto base64URLEncode:_nonce]} mutableCopy];
    if (reconnect) body[@"reconnect_tag"] = [ASCrypto base64URLEncode:reconnect];
    else body[@"sas"] = _sas;
    [self sendPairing:body];
}

- (BOOL)receivePairing:(NSDictionary *)body {
    if (![body[@"version"] isEqual:@1] || ![_phase isEqual:body[@"op"]]) return NO;
    if ([_phase isEqual:@"begin"]) {
        _identity = ASString(body[@"android_identity"]);
        _challenge = ASString(body[@"challenge_id"]);
        if (!_identity.length || !_challenge.length || ![body[@"expires_at_ms"] isKindOfClass:[NSNumber class]]) return NO;
        _expires = [body[@"expires_at_ms"] unsignedLongLongValue];
        uint64_t now = ASNowMS();
        if (_expires <= now || _expires > now + 150000) return NO;
        NSUInteger revision = _revision;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_expires - now) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (revision == self->_revision && !self->_session) [self close:@"配对已过期" cancel:YES];
        });
        NSData *remote = [ASCrypto base64URLDecode:ASString(body[@"android_public"])];
        NSData *nonce = [ASCrypto base64URLDecode:ASString(body[@"android_nonce"])];
        NSData *pub = nil, *priv = nil;
        if (remote.length != 32 || nonce.length != 32 || ![ASCrypto generateX25519KeyPairPublicKey:&pub privateKey:&priv]) return NO;
        _publicKey = pub;
        _nonce = [ASCrypto randomBytes:32];
        NSData *shared = [ASCrypto x25519SharedSecretWithPrivateKey:priv peerPublicKey:remote];
        NSData *transcript = [ASVoBLEProtocol pairingTranscriptWithAndroidIdentity:_identity androidPublic:remote
            iphonePublic:pub androidNonce:nonce iphoneNonce:_nonce];
        _pairingKey = [ASVoBLEProtocol derivePairingKeyWithSharedSecret:shared transcript:transcript];
        _sas = [ASVoBLEProtocol deriveSASWithPairingKey:_pairingKey transcript:transcript];
        if (_sas.length != 6) return NO;
        // The saved key authenticates reconnect only. Android rotates to fresh X25519 material.
        NSData *stored = [ASKeychainStore loadDataForService:kVoBLEKeychainService account:_identity];
        if (stored) {
            NSData *tag = [ASVoBLEProtocol deriveReconnectTagWithPairingKey:stored transcript:transcript];
            if (tag.length != 16) return NO;
            [self sendProof:tag];
        } else {
            [self sendPairing:@{@"op":@"prepare", @"challenge_id":_challenge,
                @"iphone_public":[ASCrypto base64URLEncode:pub], @"iphone_nonce":[ASCrypto base64URLEncode:_nonce]}];
        }
        return YES;
    }
    if (_expires <= ASNowMS() || ![_sas isEqual:body[@"sas"]]) return NO;
    if ([_phase isEqual:@"prepare"]) {
        _phase = @"user";
        self.pendingSASCode = _sas;
        [self status:@"请核对两端的 6 位蓝牙安全码" ready:NO];
        id<ASVoBLEControllerDelegate> target = self.pairingDelegate ?: self.delegate;
        if (![target respondsToSelector:@selector(vobleController:didPresentSASCode:)]) return NO;
        [target vobleController:self didPresentSASCode:self.pendingSASCode];
        return YES;
    }
    if (![_phase isEqual:@"confirm"] || !ASJSONTrue(body[@"ready"])) return NO;
    NSData *tag = [ASCrypto base64URLDecode:ASString(body[@"confirmation_tag"])];
    NSData *expected = [ASVoBLEProtocol deriveConfirmationTagWithPairingKey:_pairingKey challengeID:_challenge];
    if (tag.length != 16 || ![ASCrypto constantTimeEqual:tag to:expected] ||
        ![ASKeychainStore saveData:_pairingKey service:kVoBLEKeychainService account:_identity]) return NO;
    _phase = @"authenticated";
    _session = [ASCrypto randomUUIDString];
    _publicKey = _nonce = nil; _challenge = _sas = nil;
    self.authenticatedIdentity = _identity;
    NSUInteger revision = _revision;
    [self send:@"device_info" call:@"" generation:0 fields:@{} reply:^(NSError *error, NSString *detail) {
        if (revision != self->_revision) return;
        NSDictionary *info = ASObject([detail dataUsingEncoding:NSUTF8StringEncoding]);
        NSNumber *floor = info[@"call_generation"];
        if (error || ![self->_identity isEqual:info[@"agent_id"]] || ![floor isKindOfClass:[NSNumber class]] || floor.longLongValue < 0) {
            [self close:@"蓝牙设备身份或通话序号同步失败" cancel:YES]; return;
        }
        self->_floor = MAX(self->_floor, floor.unsignedLongLongValue);
        if ([info[@"sim_slots"] isKindOfClass:[NSArray class]] &&
            [self.delegate respondsToSelector:@selector(vobleController:didUpdateSIMSlots:forAgentID:)]) {
            [self.delegate vobleController:self
                         didUpdateSIMSlots:[ASSIMSlot slotsFromJSONArray:info[@"sim_slots"]]
                                forAgentID:self->_identity];
        }
        [self status:@"VoBLE 已就绪" ready:YES];
        if (self->_deferredRing) [self publishCall:self->_deferredRing];
        self->_deferredRing = nil;
    }];
    return YES;
}

- (void)confirmPairingSAS { [self confirmPairingSASCode:self.pendingSASCode]; }
- (void)confirmPairingSASCode:(NSString *)code {
    if (!code || code != self.pendingSASCode || ![_phase isEqual:@"user"]) return;
    if (_expires <= ASNowMS()) { [self close:@"配对已过期" cancel:YES]; return; }
    self.pendingSASCode = nil;
    [self sendProof:nil];
}

- (void)unpairCurrentDevice {
    if (!self.isReady || _unpairing || _call) return;
    _unpairing = YES;
    NSString *identity = self.authenticatedIdentity;
    NSUInteger revision = _revision;
    [self send:@"unpair" call:@"" generation:0 fields:@{} reply:^(NSError *error, NSString *detail) {
        if (revision != self->_revision) return;
        if (!error) [ASKeychainStore deleteForService:kVoBLEKeychainService account:identity];
        [self close:error ? @"解除配对未确认" : @"已解除配对" cancel:YES];
    }];
}

#pragma mark - Authenticated control

- (void)send:(NSString *)command call:(NSString *)callID generation:(uint64_t)generation fields:(NSDictionary *)fields reply:(ASBLEReply)reply {
    if (!_session || (_unpairing && ![command isEqual:@"unpair"])) { reply(ASBLEError(@"VoBLE 未就绪"), nil); return; }
    NSString *request = [ASCrypto randomUUIDString];
    uint64_t time = ASNowMS();
    NSMutableDictionary *body = [fields mutableCopy];
    body[@"timestamp_ms"] = @(time); body[@"request_id"] = request;
    ASVoBLESessionKeys *keys = [ASVoBLEProtocol deriveSessionKeysWithPairingKey:_pairingKey sessionID:_session callID:callID generation:generation];
    NSData *data = [ASVoBLEProtocol encodeControlEnvelopeWithCommand:command payload:body sessionID:_session
        callID:callID generation:generation controlKey:keys.controlKey timestampMs:time];
    if (![self enqueue:data characteristic:_rx]) { reply(ASBLEError(@"蓝牙消息过长或发送队列已满"), nil); return; }
    _pending[request] = @{@"call":callID, @"generation":@(generation), @"reply":[reply copy]};
    NSUInteger revision = _revision;
    int seconds = [command isEqual:@"sms_send"] ? 30 : 10;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)seconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (revision != self->_revision || !self->_pending[request]) return;
        // Do not leave partially queued commands to execute after their caller timed out.
        if (self->_writes.count) { [self close:@"蓝牙写入超时" cancel:YES]; return; }
        ASBLEReply callback = self->_pending[request][@"reply"];
        [self->_pending removeObjectForKey:request];
        callback(ASBLEError(@"蓝牙指令超时"), nil);
    });
}

- (void)receiveControl:(NSData *)data {
    ASVoBLEControlEnvelope *env = [ASVoBLEProtocol decodeControlEnvelope:data pairingKey:_pairingKey sessionID:_session];
    if (!env) return;
    NSDictionary *body = ASObject(env.payload);
    NSNumber *timestamp = body[@"timestamp_ms"];
    if (![timestamp isKindOfClass:[NSNumber class]] || timestamp.longLongValue <= 0) return;
    uint64_t time = timestamp.unsignedLongLongValue, now = ASNowMS();
    if (time < now - 30000 || time > now + 30000 || _seen[env.nonce]) return;
    for (NSData *nonce in _seen.allKeys) if ([_seen[nonce] unsignedLongLongValue] + 30000 < now) [_seen removeObjectForKey:nonce];
    if (_seen.count >= 512) return;
    _seen[env.nonce] = @(time);
    if ([env.command isEqual:@"response"]) {
        NSString *request = ASString(body[@"request_id"]);
        NSDictionary *pending = _pending[request];
        if (![pending[@"call"] isEqual:env.callID] || ![pending[@"generation"] isEqual:@(env.generation)]) return;
        ASBLEReply reply = pending[@"reply"];
        [_pending removeObjectForKey:request];
        NSString *detail = ASString(body[@"detail"]);
        NSString *code = ASString(body[@"code"]);
        reply(ASJSONTrue(body[@"ok"]) ? nil : ASBLEError(code.length ? code : @"蓝牙指令被拒绝"), detail);
    } else if ([env.command isEqual:@"call_state"] && !_unpairing) {
        [self receiveCall:env body:body];
    } else if ([env.command isEqual:@"sms_event"] && !env.generation && !env.callID.length && ASString(body[@"content"]).length) {
        ASSMSMessage *sms = [ASSMSMessage fromJSON:body];
        sms.sourceAgentID = _identity;
        if (sms && [self.delegate respondsToSelector:@selector(vobleController:didReceiveSMS:)])
            [self.delegate vobleController:self didReceiveSMS:sms];
    }
}

- (void)sendSMSTo:(NSString *)number text:(NSString *)text completion:(ASBLECompletion)completion {
    [self sendSMSTo:number text:text simAccount:nil completion:completion];
}

- (void)sendSMSTo:(NSString *)number text:(NSString *)text simAccount:(NSString *)account completion:(ASBLECompletion)completion {
    if (!self.isReady || !number.length || !text.length) { if (completion) completion(ASBLEError(@"蓝牙未就绪或短信为空")); return; }
    [self send:@"sms_send" call:@"" generation:0 fields:@{@"number":number, @"message":text, @"sim_account":account ?: @""}
         reply:^(NSError *error, NSString *detail) { if (completion) completion(error); }];
}

#pragma mark - One call per session

- (void)publishCall:(ASCallRecord *)call {
    id<ASVoBLEControllerDelegate> target = _callDelegate;
    if (target != self.delegate || ![call.sourceAgentID isEqual:self.authenticatedIdentity] ||
        ![target respondsToSelector:@selector(vobleController:didReceiveCallStatus:)]) return;
    // The coordinator may mutate a delivered record on local hangup. Keep its
    // object separate from the authenticated identity used for media and control.
    ASCallRecord *snapshot = [ASCallRecord new];
    snapshot.callID = call.callID; snapshot.androidID = call.androidID;
    snapshot.state = call.state; snapshot.direction = call.direction;
    snapshot.number = call.number; snapshot.sourceAgentID = call.sourceAgentID;
    snapshot.startedAt = call.startedAt; snapshot.endedAt = call.endedAt;
    [target vobleController:self didReceiveCallStatus:snapshot];
}

- (void)finishCall {
    if (!_call) return;
    [self releaseMedia];
    ASCallRecord *ended = _call;
    BOOL deferred = _deferredRing != nil;
    _call = _deferredRing = nil;
    _lastCallTime = _generation = 0;
    _owned = _provisional = _answerPending = _ending = _mediaRequested = NO;
    if (!deferred && ended.sourceAgentID.length) {
        ended.state = @"ended";
        ended.endedAt = [NSDate date];
        [self publishCall:ended];
    }
}

- (void)receiveCall:(ASVoBLEControlEnvelope *)env body:(NSDictionary *)body {
    NSString *state = ASString(body[@"state"]), *direction = ASString(body[@"direction"]);
    uint64_t time = [body[@"timestamp_ms"] unsignedLongLongValue];
    if (!env.callID.length || !env.generation || env.generation < _floor || time < _lastCallTime) return;
    if ([state isEqual:@"hold"] || [state isEqual:@"holding"]) state = @"held";
    BOOL ring = [state isEqual:@"incoming"] || [state isEqual:@"waiting"];
    BOOL connecting = [state isEqual:@"dialing"] || [state isEqual:@"connecting"];
    if (!_call) {
        // Never acquire a carrier call answered or dialled on another transport.
        if (!ring || ![direction isEqual:@"incoming"] || env.generation <= _floor) return;
        _floor = _generation = env.generation;
        _callDelegate = self.delegate;
    } else {
        if (_generation != env.generation || (direction.length && ![direction isEqual:_call.direction])) return;
        if ([state isEqual:@"ended"]) {
            if ([_call.callID isEqual:env.callID]) [self finishCall];
            return;
        }
        if (![_call.callID isEqual:env.callID] && !(_provisional && [direction isEqual:@"outgoing"] && !ring)) return;
        if (ring && (![_call.state isEqual:@"incoming"] || _owned)) return;
        if (connecting && (![_call.direction isEqual:@"outgoing"] || [_call.state isEqual:@"active"] || [_call.state isEqual:@"held"])) return;
        if (!ring && !connecting && ![state isEqual:@"active"] && ![state isEqual:@"held"]) return;
        if (!ring && !_owned && !_answerPending && [_call.direction isEqual:@"incoming"]) { [self finishCall]; return; }
    }
    ASCallRecord *record = [ASCallRecord new];
    record.callID = record.androidID = env.callID;
    record.state = ring ? @"incoming" : state;
    record.direction = direction.length ? direction : _call.direction;
    record.number = ASString(body[@"number"]).length ? body[@"number"] : (_call.number ?: @"未知号码");
    record.startedAt = _call.startedAt ?: [NSDate date];
    record.sourceAgentID = _identity;
    _call = record; _provisional = NO;
    _lastCallTime = time;
    if ([state isEqual:@"held"]) [self pauseCapture];
    if (!self.isReady) { _deferredRing = record; return; }
    [self publishCall:record];
    [self startAudioForCallID:record.callID];
}

- (void)dialNumber:(NSString *)number completion:(ASBLECompletion)completion {
    [self dialNumber:number localID:[@"out-" stringByAppendingString:[ASCrypto randomUUIDString]] simAccount:nil completion:completion];
}

- (void)dialNumber:(NSString *)number localID:(NSString *)localID simAccount:(NSString *)account completion:(ASBLECompletion)completion {
    if (!self.isReady || _call || !number.length || !localID.length || _floor >= INT64_MAX) {
        if (completion) completion(ASBLEError(@"蓝牙当前无法拨号")); return;
    }
    _callDelegate = self.delegate;
    _call = [ASCallRecord new];
    _call.callID = localID; _call.direction = @"outgoing"; _call.number = number; _call.state = @"dialing";
    _call.startedAt = [NSDate date];
    _provisional = YES;
    uint64_t generation = _generation = ++_floor;
    NSUInteger revision = _revision;
    [self send:@"dial" call:localID generation:generation fields:@{@"number":number, @"sim_account":account ?: @""}
         reply:^(NSError *error, NSString *detail) {
        if (revision == self->_revision && generation == self->_generation) {
            if (error) [self finishCall];
            else {
                self->_owned = YES;
                if (self->_provisional) {
                    self->_call.sourceAgentID = self->_identity;
                    [self publishCall:self->_call];
                }
                [self startAudioForCallID:self->_call.callID];
            }
        } else if (!error) error = ASBLEError(@"通话已结束");
        if (completion) completion(error);
    }];
}

- (void)callCommand:(NSString *)cmd callID:(NSString *)callID fields:(NSDictionary *)fields completion:(ASBLECompletion)completion {
    BOOL answer = [cmd isEqual:@"answer"], dtmf = [cmd isEqual:@"dtmf"];
    BOOL ringing = [_call.state isEqual:@"incoming"] && !_owned && !_answerPending;
    if (!self.isReady || _callDelegate != self.delegate || ![_call.callID isEqual:callID] || _ending ||
        ((answer || [cmd isEqual:@"reject"]) && !ringing) ||
        (dtmf && (!_owned || ![_call.state isEqual:@"active"])) ||
        ([cmd isEqual:@"end"] && !_owned && ![_call.direction isEqual:@"outgoing"] && !_answerPending)) {
        if (completion) completion(ASBLEError(@"蓝牙通话已变化")); return;
    }
    if (answer) _answerPending = YES;
    else if (!dtmf) _ending = YES;
    NSUInteger revision = _revision;
    uint64_t generation = _generation;
    [self send:cmd call:callID generation:generation fields:fields reply:^(NSError *error, NSString *detail) {
        if (revision == self->_revision && generation == self->_generation) {
            if (answer) {
                self->_answerPending = NO;
                self->_owned = !error;
                if (error && ![self->_call.state isEqual:@"incoming"]) [self finishCall];
            } else if (!dtmf) {
                self->_ending = NO;
                if (!error) [self finishCall];
            }
            [self startAudioForCallID:self->_call.callID];
        } else if (!error && (answer || dtmf)) error = ASBLEError(@"通话已结束");
        if (completion) completion(error);
    }];
}

- (void)answerCall:(NSString *)callID completion:(ASBLECompletion)completion {
    [self callCommand:@"answer" callID:callID fields:@{} completion:completion];
}
- (void)rejectCall:(NSString *)callID completion:(ASBLECompletion)completion {
    [self callCommand:@"reject" callID:callID fields:@{} completion:completion];
}
- (void)hangupCall:(NSString *)callID completion:(ASBLECompletion)completion {
    [self callCommand:@"end" callID:callID fields:@{} completion:completion];
}
- (void)sendDTMF:(NSString *)digit callID:(NSString *)callID completion:(ASBLECompletion)completion {
    if (digit.length != 1 || [@"0123456789*#" rangeOfString:digit].location == NSNotFound) {
        if (completion) completion(ASBLEError(@"无效按键")); return;
    }
    [self callCommand:@"dtmf" callID:callID fields:@{@"number":digit} completion:completion];
}

#pragma mark - Media

- (BOOL)canStream {
    return self.isReady && _owned && !_ending && _callDelegate == self.delegate &&
        [_call.sourceAgentID isEqual:self.authenticatedIdentity] && [_call.state isEqual:@"active"];
}

- (void)startAudioForCallID:(NSString *)callID {
    if (![self canStream] || ![_call.callID isEqual:callID] || self.isAudioActive) return;
    if (_mediaKey) { [self resumeCapture]; return; }
    if (_mediaRequested) return;
    NSUInteger limit = [self limitForWriteType:CBCharacteristicWriteWithoutResponse];
    // 18 header bytes + ceil((160 mu-law bytes + 16 tag bytes) / 64).
    if (limit < 21 || [ASAudioEngine sharedEngine].isRunning) {
        [self status:limit < 21 ? @"蓝牙 MTU 过小，无法传输语音" : @"语音通道已占用" ready:YES]; return;
    }
    _mediaRequested = YES;
    NSUInteger revision = ++_mediaRevision;
    [self send:@"start_media" call:callID generation:_generation fields:@{} reply:^(NSError *error, NSString *detail) {
        if (revision != self->_mediaRevision || !self->_owned || ![self->_call.callID isEqual:callID]) return;
        if (error) { [self status:@"蓝牙语音启动未确认" ready:YES]; return; }
        self->_mediaKey = [ASVoBLEProtocol deriveSessionKeysWithPairingKey:self->_pairingKey sessionID:self->_session
            callID:callID generation:self->_generation].mediaKey;
        [self resumeCapture];
    }];
}

// A hold suspends only local I/O. The Android session, GCM counters and
// downlink replay floor survive both hold and an in-flight start_media reply.
- (void)pauseCapture {
    ++_captureRevision;
    if (self.isAudioActive) [[ASAudioEngine sharedEngine] stop];
    self.isAudioActive = NO;
}

- (void)resumeCapture {
    if (![self canStream] || self.isAudioActive) return;
    NSUInteger revision = ++_captureRevision;
    NSUInteger limit = [self limitForWriteType:CBCharacteristicWriteWithoutResponse];
    __weak ASVoBLEController *weakSelf = self;
    BOOL started = _mediaKey.length == 32 && ![ASAudioEngine sharedEngine].isRunning &&
        [[ASAudioEngine sharedEngine] startWithUplinkHandler:^(NSData *pcm) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf sendAudio:pcm revision:revision limit:limit];
            });
        } error:NULL];
    self.isAudioActive = started;
    if (!started) { [self stopAudio]; [self status:@"本机语音启动失败" ready:YES]; }
}

- (void)sendAudio:(NSData *)pcm revision:(NSUInteger)revision limit:(NSUInteger)limit {
    if (revision != _captureRevision || !self.isAudioActive || ![self canStream] || !_peer || !_up || _sequence == UINT32_MAX) return;
    uint32_t seq = _sequence++;
    NSArray *parts = [ASVoBLEProtocol encodeAudioFragmentsFromPCM:pcm direction:ASVoBLEAudioDirectionUplink
        streamID:1 sequence:seq timestamp:seq * 160U mediaKey:_mediaKey chunkLimit:limit];
    for (NSData *part in parts) [_peer writeValue:part forCharacteristic:_up type:CBCharacteristicWriteWithoutResponse];
}

- (void)releaseMedia {
    ++_mediaRevision;
    [self pauseCapture];
    _mediaKey = nil;
    _sequence = 0;
    [_audio reset];
}

- (void)stopAudio {
    if (!_owned || !_mediaRequested || !_call.callID.length) return;
    [self releaseMedia];
    // Do not restart the same media key with reset sequence numbers.
    [self send:@"stop_media" call:_call.callID generation:_generation fields:@{} reply:^(NSError *error, NSString *detail) {}];
}

@end
