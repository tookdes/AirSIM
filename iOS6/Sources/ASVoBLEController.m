#import "ASVoBLEController.h"
#import "ASVoBLEProtocol.h"
#import "ASCrypto.h"
#import "ASKeychainStore.h"
#import "ASAudioEngine.h"

static NSString * const kVoBLEKeychainService = @"com.airsim.ios6.voble";

@implementation ASVoBLEPeripheralItem
@end

@interface ASVoBLEController () <CBCentralManagerDelegate, CBPeripheralDelegate> {
    CBCentralManager *_central;
    dispatch_queue_t _bleQueue;
    NSMutableDictionary *_discoveredMap; // id -> ASVoBLEPeripheralItem
    CBPeripheral *_connectedPeripheral;

    CBCharacteristic *_charPairing;
    CBCharacteristic *_charControlRX;
    CBCharacteristic *_charControlTX;
    CBCharacteristic *_charAudioUp;
    CBCharacteristic *_charAudioDown;

    ASVoBLEMessageReassembler *_msgReassembler;
    ASVoBLEAudioReassembler *_audioReassembler;
    uint16_t _msgSeq;

    // Pairing handshake state
    NSString *_challengeID;
    NSString *_androidIdentity;
    NSData *_iphonePub;
    NSData *_iphonePriv;
    NSData *_iphoneNonce;
    NSData *_pairingKey;
    NSData *_transcript;
    NSString *_sessionID;
    uint64_t _generation;
    ASVoBLESessionKeys *_sessionKeys;

    // Audio streaming state
    uint32_t _audioSeq;
    uint32_t _audioTS;
    BOOL _audioActive;
    NSString *_activeCallID;
    NSMutableDictionary *_pendingControl;
}
@property (nonatomic, readwrite) BOOL bluetoothPoweredOn;
@property (nonatomic, readwrite) BOOL isReady;
@property (nonatomic, readwrite) BOOL isAudioActive;
@property (nonatomic, copy, readwrite) NSString *statusText;
@property (nonatomic, copy, readwrite) NSString *pendingSASCode;
@property (nonatomic, copy, readwrite) NSString *connectedPeripheralID;
@end

@implementation ASVoBLEController

+ (instancetype)sharedController {
    static ASVoBLEController *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[ASVoBLEController alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _bleQueue = dispatch_queue_create("com.airsim.ios6.voble", DISPATCH_QUEUE_SERIAL);
        _discoveredMap = [NSMutableDictionary dictionary];
        _msgReassembler = [[ASVoBLEMessageReassembler alloc] init];
        _audioReassembler = [[ASVoBLEAudioReassembler alloc] init];
        _statusText = @"蓝牙未连接";
        _pendingControl = [NSMutableDictionary dictionary];
        _central = [[CBCentralManager alloc] initWithDelegate:self queue:_bleQueue];
    }
    return self;
}

// Q6: iOS 6 CBPeripheral uses [peripheral UUID] (CFUUIDRef); iOS 7+ uses [peripheral identifier] (NSUUID).
+ (NSString *)identifierForPeripheral:(CBPeripheral *)peripheral {
    if (!peripheral) return @"";
    if ([peripheral respondsToSelector:@selector(identifier)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id uuidObj = [peripheral performSelector:@selector(identifier)];
        if (uuidObj && [uuidObj respondsToSelector:@selector(UUIDString)]) {
            return [uuidObj performSelector:@selector(UUIDString)];
        }
#pragma clang diagnostic pop
    }
    if ([peripheral respondsToSelector:@selector(UUID)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        CFUUIDRef uuid = (__bridge CFUUIDRef)[peripheral performSelector:@selector(UUID)];
#pragma clang diagnostic pop
        if (uuid) {
            return CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
        }
    }
    return peripheral.name ?: @"unknown-ble";
}

- (NSArray *)discoveredPeripherals {
    __block NSArray *list = nil;
    dispatch_sync(_bleQueue, ^{
        list = [[_discoveredMap allValues] copy];
    });
    return list;
}

- (void)updateStatus:(NSString *)text ready:(BOOL)ready {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusText = text;
        self.isReady = ready;
        if ([self.delegate respondsToSelector:@selector(vobleController:didUpdateStatusText:ready:)]) {
            [self.delegate vobleController:self didUpdateStatusText:text ready:ready];
        }
    });
}

- (void)startScanning {
    dispatch_async(_bleQueue, ^{
        // Q5: Cast state to NSInteger for iOS 6 CBCentralManagerState compatibility
        if ((NSInteger)_central.state != (NSInteger)CBCentralManagerStatePoweredOn) {
            [self updateStatus:@"请先开启蓝牙" ready:NO];
            return;
        }
        [_discoveredMap removeAllObjects];
        CBUUID *svcUUID = [CBUUID UUIDWithString:ASVoBLEServiceUUID];
        [_central scanForPeripheralsWithServices:@[svcUUID] options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
        [self updateStatus:@"正在扫描附近的 AirSIM VoBLE 设备…" ready:NO];
    });
}

- (void)stopScanning {
    dispatch_async(_bleQueue, ^{
        [_central stopScan];
    });
}

- (void)connectToPeripheral:(CBPeripheral *)peripheral {
    if (!peripheral) return;
    dispatch_async(_bleQueue, ^{
        [_central stopScan];
        _connectedPeripheral = peripheral;
        _connectedPeripheral.delegate = self;
        NSString *pid = [ASVoBLEController identifierForPeripheral:peripheral];
        dispatch_async(dispatch_get_main_queue(), ^{ self.connectedPeripheralID = pid; });
        [_central connectPeripheral:peripheral options:nil];
        [self updateStatus:@"正在连接 VoBLE 设备…" ready:NO];
    });
}

- (void)disconnect {
    dispatch_async(_bleQueue, ^{
        [self stopAudioLocked];
        if (_connectedPeripheral) {
            [_central cancelPeripheralConnection:_connectedPeripheral];
            _connectedPeripheral = nil;
        }
        _charPairing = nil;
        _charControlRX = nil;
        _charControlTX = nil;
        _charAudioUp = nil;
        _charAudioDown = nil;
        _sessionKeys = nil;
        [self failPendingLocked:[NSError errorWithDomain:@"com.airsim.ios6.voble" code:-2
                                               userInfo:@{NSLocalizedDescriptionKey: @"蓝牙已断开"}]];
        [_msgReassembler reset];
        [_audioReassembler reset];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.pendingSASCode = nil;
            self.connectedPeripheralID = nil;
        });
        [self updateStatus:@"蓝牙已断开" ready:NO];
    });
}

#pragma mark - CBCentralManagerDelegate

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    // Q5 guard
    BOOL on = ((NSInteger)central.state == (NSInteger)CBCentralManagerStatePoweredOn);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.bluetoothPoweredOn = on;
        if ([self.delegate respondsToSelector:@selector(vobleController:didUpdateBluetoothPoweredOn:)]) {
            [self.delegate vobleController:self didUpdateBluetoothPoweredOn:on];
        }
    });
    if (!on) {
        [self updateStatus:@"蓝牙未开启" ready:NO];
    }
}

- (void)centralManager:(CBCentralManager *)central
 didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary *)advertisementData
                  RSSI:(NSNumber *)RSSI {
    (void)central;
    NSString *pid = [ASVoBLEController identifierForPeripheral:peripheral];
    ASVoBLEPeripheralItem *item = _discoveredMap[pid] ?: [[ASVoBLEPeripheralItem alloc] init];
    item.peripheral = peripheral;
    item.identifier = pid;
    NSString *localName = advertisementData[CBAdvertisementDataLocalNameKey];
    item.name = localName.length > 0 ? localName : (peripheral.name.length > 0 ? peripheral.name : @"AirSIM VoBLE");
    item.rssi = [RSSI integerValue];
    _discoveredMap[pid] = item;

    NSArray *snapshot = [[_discoveredMap allValues] copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(vobleController:didUpdatePeripherals:)]) {
            [self.delegate vobleController:self didUpdatePeripherals:snapshot];
        }
    });
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    (void)central;
    [self updateStatus:@"已连接，正在发现 VoBLE 服务…" ready:NO];
    [peripheral discoverServices:@[[CBUUID UUIDWithString:ASVoBLEServiceUUID]]];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    (void)central; (void)peripheral;
    [self updateStatus:[NSString stringWithFormat:@"蓝牙连接失败: %@", error.localizedDescription ?: @"未知错误"] ready:NO];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    (void)central; (void)peripheral; (void)error;
    [self stopAudioLocked];
    _sessionKeys = nil;
    [self updateStatus:@"蓝牙连接已断开" ready:NO];
}

#pragma mark - CBPeripheralDelegate

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (error) {
        [self updateStatus:@"发现 VoBLE 服务失败" ready:NO];
        return;
    }
    for (CBService *svc in peripheral.services) {
        if ([svc.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEServiceUUID]]) {
            [peripheral discoverCharacteristics:nil forService:svc];
            return;
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    if (error) {
        [self updateStatus:@"发现 VoBLE 特征失败" ready:NO];
        return;
    }
    for (CBCharacteristic *ch in service.characteristics) {
        if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEPairingUUID]]) {
            _charPairing = ch;
            [peripheral setNotifyValue:YES forCharacteristic:ch];
        } else if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEControlRXUUID]]) {
            _charControlRX = ch;
        } else if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEControlTXUUID]]) {
            _charControlTX = ch;
            [peripheral setNotifyValue:YES forCharacteristic:ch];
        } else if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEAudioUplinkUUID]]) {
            _charAudioUp = ch;
        } else if ([ch.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEAudioDownlinkUUID]]) {
            _charAudioDown = ch;
            [peripheral setNotifyValue:YES forCharacteristic:ch];
        }
    }
    if (_charPairing && _charControlRX && _charControlTX) {
        [self beginPairingHandshakeLocked];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    (void)peripheral;
    if (error || characteristic.value.length == 0) return;

    if ([characteristic.UUID isEqual:[CBUUID UUIDWithString:ASVoBLEAudioDownlinkUUID]]) {
        if (_audioActive && _sessionKeys.mediaKey.length == 32) {
            NSData *pcm = [_audioReassembler ingestAudioFragment:characteristic.value mediaKey:_sessionKeys.mediaKey];
            if (pcm.length > 0) {
                [[ASAudioEngine sharedEngine] enqueueDownlinkPCM:pcm];
            }
        }
        return;
    }

    ASVoBLEMessageType type = ASVoBLEMessageTypePairing;
    NSData *assembled = [_msgReassembler ingestFragment:characteristic.value outType:&type];
    if (!assembled) return;

    if (type == ASVoBLEMessageTypePairing) {
        [self handlePairingPayloadLocked:assembled];
    } else if (type == ASVoBLEMessageTypeControl) {
        [self handleControlPayloadLocked:assembled];
    }
}

#pragma mark - Pairing Handshake

- (NSUInteger)safeChunkLimit {
    return 20; // iOS 6 CoreBluetooth default ATT_MTU = 23 -> 20B safe write payload
}

- (void)writeFragmentedData:(NSData *)payload type:(ASVoBLEMessageType)type toCharacteristic:(CBCharacteristic *)ch {
    if (!_connectedPeripheral || !ch) return;
    _msgSeq++;
    NSArray *frags = [ASVoBLEProtocol fragmentMessage:payload type:type messageID:_msgSeq chunkLimit:[self safeChunkLimit]];
    for (NSData *f in frags) {
        [_connectedPeripheral writeValue:f forCharacteristic:ch type:CBCharacteristicWriteWithResponse];
    }
}

- (void)beginPairingHandshakeLocked {
    [self updateStatus:@"正在发起 VoBLE 密钥协商…" ready:NO];
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"op": @"begin"} options:0 error:nil];
    [self writeFragmentedData:json type:ASVoBLEMessageTypePairing toCharacteristic:_charPairing];
}

- (void)handlePairingPayloadLocked:(NSData *)data {
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:[NSDictionary class]]) return;

    NSString *op = json[@"op"];
    if ([op isEqualToString:@"begin"]) {
        _challengeID = [json[@"challenge_id"] isKindOfClass:[NSString class]] ? json[@"challenge_id"] : @"";
        _androidIdentity = [json[@"android_identity"] isKindOfClass:[NSString class]] ? json[@"android_identity"] : @"";
        NSData *androidPub = [ASCrypto base64Decode:json[@"android_public"]];
        NSData *androidNonce = [ASCrypto base64Decode:json[@"android_nonce"]];
        if (androidPub.length != 32 || androidNonce.length != 32) return;

        NSData *pub = nil, *priv = nil;
        if (![ASCrypto generateX25519KeyPairPublicKey:&pub privateKey:&priv]) return;
        _iphonePub = pub;
        _iphonePriv = priv;
        _iphoneNonce = [ASCrypto randomBytes:32];

        NSData *shared = [ASCrypto x25519SharedSecretWithPrivateKey:_iphonePriv peerPublicKey:androidPub];
        _transcript = [ASVoBLEProtocol pairingTranscriptWithAndroidIdentity:_androidIdentity
                                                              androidPublic:androidPub
                                                               iphonePublic:_iphonePub
                                                               androidNonce:androidNonce
                                                                iphoneNonce:_iphoneNonce];
        _pairingKey = [ASVoBLEProtocol derivePairingKeyWithSharedSecret:shared transcript:_transcript];

        // Check if we already have a stored pairing key for fast reconnect
        NSData *storedKey = [ASKeychainStore loadDataForService:kVoBLEKeychainService account:_androidIdentity];
        if (storedKey.length == 32) {
            _pairingKey = storedKey;
            NSData *reconnTag = [ASVoBLEProtocol deriveReconnectTagWithPairingKey:storedKey transcript:_transcript];
            NSDictionary *req = @{
                @"op": @"confirm",
                @"challenge_id": _challengeID,
                @"iphone_public": [ASCrypto base64Encode:_iphonePub],
                @"iphone_nonce": [ASCrypto base64Encode:_iphoneNonce],
                @"reconnect_tag": [ASCrypto base64Encode:reconnTag]
            };
            NSData *body = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
            [self writeFragmentedData:body type:ASVoBLEMessageTypePairing toCharacteristic:_charPairing];
            [self updateStatus:@"正在快速恢复 VoBLE 加密会话…" ready:NO];
        } else {
            NSDictionary *req = @{
                @"op": @"prepare",
                @"challenge_id": _challengeID,
                @"iphone_public": [ASCrypto base64Encode:_iphonePub],
                @"iphone_nonce": [ASCrypto base64Encode:_iphoneNonce]
            };
            NSData *body = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
            [self writeFragmentedData:body type:ASVoBLEMessageTypePairing toCharacteristic:_charPairing];
        }
    } else if ([op isEqualToString:@"prepare"]) {
        NSString *localSAS = [ASVoBLEProtocol deriveSASWithPairingKey:_pairingKey transcript:_transcript];
        NSString *remoteSAS = [json[@"sas"] isKindOfClass:[NSString class]] ? json[@"sas"] : localSAS;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.pendingSASCode = remoteSAS;
            if ([self.delegate respondsToSelector:@selector(vobleController:didPresentSASCode:)]) {
                [self.delegate vobleController:self didPresentSASCode:remoteSAS];
            }
        });
        [self updateStatus:[NSString stringWithFormat:@"请核对 6 位蓝牙安全码: %@", remoteSAS] ready:NO];
    } else if ([json[@"ready"] boolValue]) {
        NSData *remoteTag = [ASCrypto base64Decode:json[@"confirmation_tag"]];
        NSData *expectedTag = [ASVoBLEProtocol deriveConfirmationTagWithPairingKey:_pairingKey challengeID:_challengeID];
        if (!remoteTag || ![ASCrypto constantTimeEqual:remoteTag to:expectedTag]) {
            [self updateStatus:@"VoBLE 会话确认签名校验失败" ready:NO];
            return;
        }
        if (_androidIdentity.length > 0 && _pairingKey.length == 32) {
            [ASKeychainStore saveData:_pairingKey service:kVoBLEKeychainService account:_androidIdentity];
        }
        _sessionID = _challengeID.length > 0 ? _challengeID : [ASCrypto randomUUIDString];
        _generation = 1;
        _sessionKeys = [ASVoBLEProtocol deriveSessionKeysWithPairingKey:_pairingKey
                                                              sessionID:_sessionID
                                                                 callID:@""
                                                             generation:_generation];
        dispatch_async(dispatch_get_main_queue(), ^{ self.pendingSASCode = nil; });
        [self updateStatus:@"VoBLE 已就绪（近场蓝牙通话与短信可用）" ready:YES];
    }
}

- (void)confirmPairingSAS {
    dispatch_async(_bleQueue, ^{
        if (!_pairingKey || _challengeID.length == 0) return;
        NSString *sas = [ASVoBLEProtocol deriveSASWithPairingKey:_pairingKey transcript:_transcript];
        NSDictionary *req = @{
            @"op": @"confirm",
            @"challenge_id": _challengeID,
            @"iphone_public": [ASCrypto base64Encode:_iphonePub],
            @"iphone_nonce": [ASCrypto base64Encode:_iphoneNonce],
            @"sas": sas
        };
        NSData *body = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
        [self writeFragmentedData:body type:ASVoBLEMessageTypePairing toCharacteristic:_charPairing];
    });
}

- (void)unpairCurrentDevice {
    dispatch_async(_bleQueue, ^{
        if (_androidIdentity.length > 0) {
            [ASKeychainStore deleteForService:kVoBLEKeychainService account:_androidIdentity];
        }
        [self sendControlCommandLocked:@"unpair" callID:@"" payload:@{} completion:nil];
        [self disconnect];
    });
}

#pragma mark - Control Commands

- (void)failPendingLocked:(NSError *)error {
    NSArray *blocks = [_pendingControl allValues];
    [_pendingControl removeAllObjects];
    dispatch_async(dispatch_get_main_queue(), ^{
        for (void (^done)(NSError *) in blocks) done(error);
    });
}

- (void)sendControlCommandLocked:(NSString *)cmd
                          callID:(NSString *)callID
                         payload:(NSDictionary *)payload
                      completion:(void (^)(NSError *error))completion {
    if (!_sessionKeys.controlKey || !_charControlRX) {
        if (completion) {
            NSError *e = [NSError errorWithDomain:@"com.airsim.ios6.voble" code:-1
                                         userInfo:@{NSLocalizedDescriptionKey: @"VoBLE 未就绪"}];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(e); });
        }
        return;
    }
    NSMutableDictionary *body = payload.count > 0 ? [payload mutableCopy] : [NSMutableDictionary dictionary];
    uint64_t tsMs = (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000.0);
    NSString *requestID = [ASCrypto randomUUIDString];
    body[@"timestamp_ms"] = @(tsMs);
    body[@"request_id"] = requestID;
    if ([cmd isEqualToString:@"dtmf"] && !body[@"number"]) body[@"number"] = body[@"digit"] ?: @"";
    if ([cmd isEqualToString:@"sms_send"] && !body[@"message"]) body[@"message"] = body[@"text"] ?: @"";
    NSData *env = [ASVoBLEProtocol encodeControlEnvelopeWithCommand:cmd
                                                            payload:body
                                                          sessionID:_sessionID ?: @""
                                                             callID:callID ?: @""
                                                         generation:_generation
                                                         controlKey:_sessionKeys.controlKey
                                                        timestampMs:tsMs];
    [self writeFragmentedData:env type:ASVoBLEMessageTypeControl toCharacteristic:_charControlRX];
    if (!completion) return;
    _pendingControl[requestID] = [completion copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), _bleQueue, ^{
        void (^done)(NSError *) = self->_pendingControl[requestID];
        if (!done) return;
        [self->_pendingControl removeObjectForKey:requestID];
        NSError *e = [NSError errorWithDomain:@"com.airsim.ios6.voble" code:-3
                                     userInfo:@{NSLocalizedDescriptionKey: @"蓝牙指令超时"}];
        dispatch_async(dispatch_get_main_queue(), ^{ done(e); });
    });
}

- (void)handleControlPayloadLocked:(NSData *)data {
    if (!_sessionKeys.controlKey) return;
    ASVoBLEControlEnvelope *env = [ASVoBLEProtocol decodeControlEnvelope:data controlKey:_sessionKeys.controlKey];
    if (!env) return;

    NSDictionary *json = env.payload.length > 0 ? [NSJSONSerialization JSONObjectWithData:env.payload options:0 error:nil] : nil;
    if (![json isKindOfClass:[NSDictionary class]]) json = @{};

    if ([env.command isEqualToString:@"response"]) {
        NSString *requestID = [json[@"request_id"] isKindOfClass:[NSString class]] ? json[@"request_id"] : nil;
        void (^done)(NSError *) = requestID ? _pendingControl[requestID] : nil;
        if (requestID) [_pendingControl removeObjectForKey:requestID];
        if (done) {
            NSError *error = nil;
            if (![json[@"ok"] boolValue]) {
                NSString *detail = [json[@"detail"] isKindOfClass:[NSString class]] ? json[@"detail"] : json[@"code"];
                error = [NSError errorWithDomain:@"com.airsim.ios6.voble" code:-4
                                       userInfo:@{NSLocalizedDescriptionKey: detail.length ? detail : @"蓝牙指令被拒绝"}];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ done(error); });
        }
        return;
    }

    if ([env.command isEqualToString:@"call_state"]) {
        if (env.generation > 0) _generation = env.generation;
        ASCallRecord *rec = [ASCallRecord fromJSON:json] ?: [[ASCallRecord alloc] init];
        rec.callID = env.callID.length > 0 ? env.callID : rec.callID;
        rec.androidID = rec.androidID.length > 0 ? rec.androidID : rec.callID;
        rec.state = [json[@"state"] isKindOfClass:[NSString class]] ? json[@"state"] : rec.state;
        rec.direction = [json[@"direction"] isKindOfClass:[NSString class]] ? json[@"direction"] : rec.direction;
        rec.number = [json[@"number"] isKindOfClass:[NSString class]] ? json[@"number"] : rec.number;
        rec.sourceAgentID = _androidIdentity;
        if ([rec.state isEqualToString:@"active"]) {
            [self startAudioLockedForCallID:rec.callID];
        } else if ([rec isTerminal]) {
            [self stopAudioLocked];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self.delegate respondsToSelector:@selector(vobleController:didReceiveCallStatus:)]) {
                [self.delegate vobleController:self didReceiveCallStatus:rec];
            }
        });
    } else if ([env.command isEqualToString:@"sms_event"]) {
        ASSMSMessage *sms = [ASSMSMessage fromJSON:json];
        sms.sourceAgentID = _androidIdentity;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (sms && [self.delegate respondsToSelector:@selector(vobleController:didReceiveSMS:)]) {
                [self.delegate vobleController:self didReceiveSMS:sms];
            }
        });
    }
}

- (void)dialNumber:(NSString *)number completion:(void (^)(NSError *error))completion {
    dispatch_async(_bleQueue, ^{
        [self sendControlCommandLocked:@"dial" callID:@"" payload:@{@"number": number ?: @""} completion:completion];
    });
}

- (void)answerCall:(NSString *)callID completion:(void (^)(NSError *error))completion {
    dispatch_async(_bleQueue, ^{
        [self sendControlCommandLocked:@"answer" callID:callID payload:@{} completion:completion];
        [self startAudioLockedForCallID:callID];
    });
}

- (void)rejectCall:(NSString *)callID completion:(void (^)(NSError *error))completion {
    dispatch_async(_bleQueue, ^{
        [self sendControlCommandLocked:@"reject" callID:callID payload:@{} completion:completion];
        [self stopAudioLocked];
    });
}

- (void)hangupCall:(NSString *)callID completion:(void (^)(NSError *error))completion {
    dispatch_async(_bleQueue, ^{
        [self sendControlCommandLocked:@"hangup" callID:callID payload:@{} completion:completion];
        [self stopAudioLocked];
    });
}

- (void)sendDTMF:(NSString *)digit callID:(NSString *)callID completion:(void (^)(NSError *error))completion {
    dispatch_async(_bleQueue, ^{
        if (digit.length != 1 || [@"0123456789*#" rangeOfString:digit].location == NSNotFound) {
            NSError *e = [NSError errorWithDomain:@"com.airsim.ios6.voble" code:-1
                                         userInfo:@{NSLocalizedDescriptionKey: @"无效按键"}];
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(e); });
            return;
        }
        [self sendControlCommandLocked:@"dtmf" callID:callID
                               payload:@{@"number": digit, @"digit": digit} completion:completion];
    });
}

- (void)sendSMSTo:(NSString *)number text:(NSString *)text completion:(void (^)(NSError *error))completion {
    dispatch_async(_bleQueue, ^{
        [self sendControlCommandLocked:@"sms_send" callID:@""
                               payload:@{@"number": number ?: @"", @"message": text ?: @"", @"text": text ?: @""}
                            completion:completion];
    });
}

#pragma mark - Audio Bridge

- (void)startAudioForCallID:(NSString *)callID {
    dispatch_async(_bleQueue, ^{
        [self startAudioLockedForCallID:callID];
    });
}

- (void)startAudioLockedForCallID:(NSString *)callID {
    if (_audioActive || !_sessionKeys.mediaKey || !_charAudioUp) return;
    _activeCallID = [callID copy];
    _audioSeq = 0;
    _audioTS = 0;
    _audioActive = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ self.isAudioActive = YES; });

    __weak ASVoBLEController *weakSelf = self;
    NSError *err = nil;
    [[ASAudioEngine sharedEngine] startWithUplinkHandler:^(NSData *pcm320) {
        ASVoBLEController *strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(strongSelf->_bleQueue, ^{
            if (!strongSelf->_audioActive || !strongSelf->_connectedPeripheral || !strongSelf->_charAudioUp) return;
            strongSelf->_audioSeq++;
            strongSelf->_audioTS += 160;
            NSArray *frags = [ASVoBLEProtocol encodeAudioFragmentsFromPCM:pcm320
                                                                direction:ASVoBLEAudioDirectionUplink
                                                                 streamID:1
                                                                 sequence:strongSelf->_audioSeq
                                                                timestamp:strongSelf->_audioTS
                                                                 mediaKey:strongSelf->_sessionKeys.mediaKey
                                                               chunkLimit:[strongSelf safeChunkLimit]];
            for (NSData *f in frags) {
                [strongSelf->_connectedPeripheral writeValue:f
                                           forCharacteristic:strongSelf->_charAudioUp
                                                        type:CBCharacteristicWriteWithoutResponse];
            }
        });
    } error:&err];
}

- (void)stopAudio {
    dispatch_async(_bleQueue, ^{
        [self stopAudioLocked];
    });
}

- (void)stopAudioLocked {
    if (!_audioActive) return;
    _audioActive = NO;
    [_audioReassembler reset];
    [[ASAudioEngine sharedEngine] stop];
    dispatch_async(dispatch_get_main_queue(), ^{ self.isAudioActive = NO; });
}

@end
