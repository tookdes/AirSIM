#import "ASVoBLEProtocol.h"
#import "ASCrypto.h"

NSString * const ASVoBLEServiceUUID       = @"7E57A000-7A17-4D9F-9A3C-41A17B1E0001";
NSString * const ASVoBLECapabilityUUID    = @"7E57A001-7A17-4D9F-9A3C-41A17B1E0001";
NSString * const ASVoBLEPairingUUID       = @"7E57A002-7A17-4D9F-9A3C-41A17B1E0001";
NSString * const ASVoBLEControlRXUUID     = @"7E57A003-7A17-4D9F-9A3C-41A17B1E0001";
NSString * const ASVoBLEControlTXUUID     = @"7E57A004-7A17-4D9F-9A3C-41A17B1E0001";
NSString * const ASVoBLEAudioUplinkUUID   = @"7E57A005-7A17-4D9F-9A3C-41A17B1E0001";
NSString * const ASVoBLEAudioDownlinkUUID = @"7E57A006-7A17-4D9F-9A3C-41A17B1E0001";
NSString * const ASVoBLEDiagnosticsUUID   = @"7E57A007-7A17-4D9F-9A3C-41A17B1E0001";

static void ASAppendU16BE(NSMutableData *buf, uint16_t v) {
    uint8_t b[2] = { (uint8_t)(v >> 8), (uint8_t)(v & 0xFF) };
    [buf appendBytes:b length:2];
}

static void ASAppendU32BE(NSMutableData *buf, uint32_t v) {
    uint8_t b[4] = {
        (uint8_t)(v >> 24), (uint8_t)((v >> 16) & 0xFF),
        (uint8_t)((v >> 8) & 0xFF), (uint8_t)(v & 0xFF)
    };
    [buf appendBytes:b length:4];
}

static void ASAppendU64BE(NSMutableData *buf, uint64_t v) {
    uint8_t b[8] = {
        (uint8_t)(v >> 56), (uint8_t)((v >> 48) & 0xFF),
        (uint8_t)((v >> 40) & 0xFF), (uint8_t)((v >> 32) & 0xFF),
        (uint8_t)((v >> 24) & 0xFF), (uint8_t)((v >> 16) & 0xFF),
        (uint8_t)((v >> 8) & 0xFF),  (uint8_t)(v & 0xFF)
    };
    [buf appendBytes:b length:8];
}

static void ASAppendLenPrefixed(NSMutableData *buf, NSData *data) {
    ASAppendU16BE(buf, (uint16_t)data.length);
    if (data.length > 0) [buf appendData:data];
}

static uint16_t ASReadU16BE(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static uint32_t ASReadU32BE(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static uint64_t ASReadU64BE(const uint8_t *p) {
    return ((uint64_t)ASReadU32BE(p) << 32) | (uint64_t)ASReadU32BE(p + 4);
}

@implementation ASVoBLESessionKeys
@end

@implementation ASVoBLEControlEnvelope
@end

#pragma mark - G.711 u-law Helpers

static uint8_t ASLinearToULaw(int sample) {
    const int BIAS = 0x84;
    const int CLIP = 32635;
    int sign = (sample >> 8) & 0x80;
    if (sign != 0) sample = -sample;
    if (sample > CLIP) sample = CLIP;
    sample = (int16_t)(sample + BIAS);

    int exponent = 7;
    for (int expMask = 0x4000; (sample & expMask) == 0 && exponent > 0; exponent--, expMask >>= 1) {}
    int mantissa = (sample >> (exponent + 3)) & 0x0F;
    uint8_t ulaw = (uint8_t)(~(sign | (exponent << 4) | mantissa));
    return ulaw;
}

static int16_t ASULawToLinear(uint8_t ulaw) {
    ulaw = (uint8_t)(~ulaw);
    int sign = ulaw & 0x80;
    int exponent = (ulaw >> 4) & 0x07;
    int mantissa = ulaw & 0x0F;
    int sample = ((mantissa << 3) + 0x84) << exponent;
    sample -= 0x84;
    return (int16_t)(sign != 0 ? -sample : sample);
}

@implementation ASVoBLEProtocol

+ (NSArray *)fragmentMessage:(NSData *)payload
                        type:(ASVoBLEMessageType)type
                   messageID:(uint16_t)messageID
                  chunkLimit:(NSUInteger)chunkLimit {
    if (!payload || payload.length > 4096 || chunkLimit <= 8 ||
        (type != ASVoBLEMessageTypePairing && type != ASVoBLEMessageTypeControl)) return nil;
    chunkLimit = MIN(chunkLimit, 512U);
    NSUInteger maxPayloadPerFrag = chunkLimit - 8;
    NSUInteger totalLen = payload.length;
    NSUInteger fragCount = totalLen == 0 ? 1 : (totalLen + maxPayloadPerFrag - 1) / maxPayloadPerFrag;
    if (fragCount > 64) return nil;

    NSMutableArray *result = [NSMutableArray arrayWithCapacity:fragCount];
    for (NSUInteger i = 0; i < fragCount; i++) {
        NSUInteger offset = i * maxPayloadPerFrag;
        NSUInteger len = MIN(maxPayloadPerFrag, totalLen - offset);
        NSMutableData *pkt = [NSMutableData dataWithCapacity:8 + len];
        uint8_t hdr[8] = {
            0xD4, 0x6B, 1, (uint8_t)type,
            (uint8_t)(messageID >> 8), (uint8_t)(messageID & 0xFF),
            (uint8_t)i, (uint8_t)fragCount
        };
        [pkt appendBytes:hdr length:8];
        if (len > 0) {
            [pkt appendBytes:((const uint8_t *)payload.bytes + offset) length:len];
        }
        [result addObject:pkt];
    }
    return result;
}

+ (NSData *)pairingTranscriptWithAndroidIdentity:(NSString *)androidIdentity
                                   androidPublic:(NSData *)androidPublic
                                    iphonePublic:(NSData *)iphonePublic
                                    androidNonce:(NSData *)androidNonce
                                     iphoneNonce:(NSData *)iphoneNonce {
    if (!androidIdentity.length || [androidIdentity lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > UINT16_MAX ||
        androidPublic.length != 32 || iphonePublic.length != 32 || androidNonce.length != 32 || iphoneNonce.length != 32) return nil;
    NSMutableData *buf = [NSMutableData data];
    uint8_t versionByte = 0x01;
    ASAppendLenPrefixed(buf, [NSData dataWithBytes:&versionByte length:1]);
    ASAppendLenPrefixed(buf, [androidIdentity dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]);
    ASAppendLenPrefixed(buf, androidPublic ?: [NSData data]);
    ASAppendLenPrefixed(buf, iphonePublic ?: [NSData data]);
    ASAppendLenPrefixed(buf, androidNonce ?: [NSData data]);
    ASAppendLenPrefixed(buf, iphoneNonce ?: [NSData data]);
    return buf;
}

+ (NSData *)derivePairingKeyWithSharedSecret:(NSData *)sharedSecret
                                  transcript:(NSData *)transcript {
    if (sharedSecret.length != 32 || !transcript.length) return nil;
    NSData *salt = [ASCrypto sha256:transcript];
    NSData *info = [@"AirSIM/VoBLE/v1/pairing" dataUsingEncoding:NSUTF8StringEncoding];
    return [ASCrypto hkdfSHA256WithIKM:sharedSecret salt:salt info:info length:32];
}

+ (NSString *)deriveSASWithPairingKey:(NSData *)pairingKey
                           transcript:(NSData *)transcript {
    NSMutableData *msg = [NSMutableData data];
    if (pairingKey.length != 32 || !transcript.length) return nil;
    [msg appendData:[@"AirSIM/VoBLE/v1/sas" dataUsingEncoding:NSUTF8StringEncoding]];
    [msg appendData:transcript];
    NSData *digest = [ASCrypto hmacSHA256:msg key:pairingKey];
    if (digest.length < 4) return nil;
    uint32_t v = ASReadU32BE((const uint8_t *)digest.bytes);
    return [NSString stringWithFormat:@"%06u", (unsigned int)(v % 1000000U)];
}

+ (NSData *)deriveReconnectTagWithPairingKey:(NSData *)pairingKey
                                  transcript:(NSData *)transcript {
    NSMutableData *msg = [NSMutableData data];
    if (pairingKey.length != 32 || !transcript.length) return nil;
    [msg appendData:[@"AirSIM/VoBLE/v1/reconnect" dataUsingEncoding:NSUTF8StringEncoding]];
    [msg appendData:transcript];
    NSData *digest = [ASCrypto hmacSHA256:msg key:pairingKey];
    return digest.length >= 16 ? [digest subdataWithRange:NSMakeRange(0, 16)] : nil;
}

+ (NSData *)deriveConfirmationTagWithPairingKey:(NSData *)pairingKey
                                    challengeID:(NSString *)challengeID {
    NSMutableData *msg = [NSMutableData data];
    if (pairingKey.length != 32 || !challengeID.length) return nil;
    [msg appendData:[@"AirSIM/VoBLE/v1/ready" dataUsingEncoding:NSUTF8StringEncoding]];
    [msg appendData:[challengeID dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]];
    NSData *digest = [ASCrypto hmacSHA256:msg key:pairingKey];
    return digest.length >= 16 ? [digest subdataWithRange:NSMakeRange(0, 16)] : nil;
}

+ (ASVoBLESessionKeys *)deriveSessionKeysWithPairingKey:(NSData *)pairingKey
                                              sessionID:(NSString *)sessionID
                                                 callID:(NSString *)callID
                                             generation:(uint64_t)generation {
    if (pairingKey.length != 32 || !sessionID.length || !callID ||
        [sessionID lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > UINT16_MAX ||
        [callID lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > UINT16_MAX) return nil;
    NSMutableData *ctx = [NSMutableData data];
    ASAppendLenPrefixed(ctx, [sessionID dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]);
    ASAppendLenPrefixed(ctx, [callID dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data]);
    ASAppendU64BE(ctx, generation);
    NSData *salt = [ASCrypto sha256:ctx];

    ASVoBLESessionKeys *keys = [[ASVoBLESessionKeys alloc] init];
    keys.controlKey = [ASCrypto hkdfSHA256WithIKM:pairingKey
                                             salt:salt
                                             info:[@"AirSIM/VoBLE/v1/control" dataUsingEncoding:NSUTF8StringEncoding]
                                           length:32];
    keys.mediaKey = [ASCrypto hkdfSHA256WithIKM:pairingKey
                                           salt:salt
                                           info:[@"AirSIM/VoBLE/v1/media" dataUsingEncoding:NSUTF8StringEncoding]
                                         length:32];
    keys.reconnectKey = [ASCrypto hkdfSHA256WithIKM:pairingKey
                                               salt:salt
                                               info:[@"AirSIM/VoBLE/v1/reconnect" dataUsingEncoding:NSUTF8StringEncoding]
                                             length:32];
    return keys;
}

+ (NSData *)encodeControlEnvelopeWithCommand:(NSString *)command
                                     payload:(NSDictionary *)payloadDict
                                   sessionID:(NSString *)sessionID
                                      callID:(NSString *)callID
                                  generation:(uint64_t)generation
                                  controlKey:(NSData *)controlKey
                                 timestampMs:(uint64_t)timestampMs {
    NSData *sessData = [sessionID dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *nonce = [ASCrypto randomBytes:12];
    NSData *cmdData = [command dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *callData = [callID dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *bodyData = payloadDict ? [NSJSONSerialization dataWithJSONObject:payloadDict options:0 error:nil] : [NSData data];
    if (controlKey.length != 32 || !sessData.length || !cmdData.length || nonce.length != 12 ||
        sessData.length > 255 || cmdData.length > 255 || callData.length > 255 || !bodyData ||
        34 + sessData.length + cmdData.length + callData.length + nonce.length + bodyData.length > 4096 ||
        ![payloadDict[@"timestamp_ms"] isEqual:@(timestampMs)] || !timestampMs) return nil;

    NSMutableData *env = [NSMutableData data];
    uint8_t prefix[4] = { 0xC3, 0x7E, 1, 2 };
    [env appendBytes:prefix length:4];
    ASAppendU64BE(env, generation);
    uint8_t lens[4] = {
        (uint8_t)sessData.length,
        (uint8_t)nonce.length,
        (uint8_t)cmdData.length,
        (uint8_t)callData.length
    };
    [env appendBytes:lens length:4];
    ASAppendU16BE(env, (uint16_t)bodyData.length);
    [env appendData:sessData];
    [env appendData:nonce];
    [env appendData:cmdData];
    [env appendData:callData];
    [env appendData:bodyData];

    // Auth message: [len(nonce)_hi, len(nonce)_lo, nonce, BE_u64(timestamp_ms), envelope_without_tag]
    NSMutableData *authMsg = [NSMutableData data];
    ASAppendU16BE(authMsg, (uint16_t)nonce.length);
    [authMsg appendData:nonce];
    ASAppendU64BE(authMsg, timestampMs);
    [authMsg appendData:env];

    NSData *mac = [ASCrypto hmacSHA256:authMsg key:controlKey];
    if (mac.length < 16) return nil;
    NSData *tag = [mac subdataWithRange:NSMakeRange(0, 16)];
    [env appendData:tag];
    return env;
}

+ (ASVoBLEControlEnvelope *)decodeControlEnvelope:(NSData *)data
                                       controlKey:(NSData *)controlKey {
    return [self decodePacket:data controlKey:controlKey pairingKey:nil expectedSession:nil];
}

+ (ASVoBLEControlEnvelope *)decodeControlEnvelope:(NSData *)data pairingKey:(NSData *)pairingKey sessionID:(NSString *)sessionID {
    if (pairingKey.length != 32 || !sessionID.length) return nil;
    return [self decodePacket:data controlKey:nil pairingKey:pairingKey expectedSession:sessionID];
}

+ (ASVoBLEControlEnvelope *)decodePacket:(NSData *)data controlKey:(NSData *)controlKey
                             pairingKey:(NSData *)pairingKey expectedSession:(NSString *)expectedSession {
    if (data.length < 18 + 16 || data.length > 4096) return nil;
    const uint8_t *p = (const uint8_t *)data.bytes;
    if (p[0] != 0xC3 || p[1] != 0x7E || p[2] != 1 || p[3] != 2) return nil;

    uint64_t generation = ASReadU64BE(p + 4);
    NSUInteger sessLen = p[12];
    NSUInteger nonceLen = p[13];
    NSUInteger cmdLen = p[14];
    NSUInteger callLen = p[15];
    NSUInteger bodyLen = ASReadU16BE(p + 16);

    NSUInteger expected = 18 + sessLen + nonceLen + cmdLen + callLen + bodyLen + 16;
    if (data.length != expected || !sessLen || !cmdLen || nonceLen != 12 || !bodyLen || generation > INT64_MAX) return nil;

    NSUInteger offset = 18;
    NSString *sessionID = [[NSString alloc] initWithBytes:p + offset length:sessLen encoding:NSUTF8StringEncoding] ?: @"";
    offset += sessLen;
    NSData *nonce = [NSData dataWithBytes:p + offset length:nonceLen];
    offset += nonceLen;
    NSString *cmd = [[NSString alloc] initWithBytes:p + offset length:cmdLen encoding:NSUTF8StringEncoding] ?: @"";
    offset += cmdLen;
    NSString *callID = [[NSString alloc] initWithBytes:p + offset length:callLen encoding:NSUTF8StringEncoding];
    if (!callID || !sessionID.length || !cmd.length) return nil;
    if (expectedSession) {
        if (![sessionID isEqual:expectedSession]) return nil;
        controlKey = [self deriveSessionKeysWithPairingKey:pairingKey sessionID:sessionID callID:callID generation:generation].controlKey;
    }
    if (controlKey.length != 32) return nil;
    offset += callLen;
    NSData *payload = [NSData dataWithBytes:p + offset length:bodyLen];
    offset += bodyLen;
    NSData *tag = [NSData dataWithBytes:p + offset length:16];

    ASVoBLEControlEnvelope *env = [[ASVoBLEControlEnvelope alloc] init];
    env.generation = generation;
    env.sessionID = sessionID;
    env.nonce = nonce;
    env.command = cmd;
    env.callID = callID;
    env.payload = payload;
    env.tag = tag;

    {
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
        if (![json isKindOfClass:[NSDictionary class]] || ![json[@"timestamp_ms"] isKindOfClass:[NSNumber class]] ||
            [json[@"timestamp_ms"] longLongValue] <= 0) return nil;
        uint64_t timestampMs = [json[@"timestamp_ms"] unsignedLongLongValue];
        NSData *unsignedEnv = [data subdataWithRange:NSMakeRange(0, data.length - 16)];
        NSMutableData *authMsg = [NSMutableData data];
        ASAppendU16BE(authMsg, (uint16_t)nonce.length);
        [authMsg appendData:nonce];
        ASAppendU64BE(authMsg, timestampMs);
        [authMsg appendData:unsignedEnv];
        NSData *mac = [ASCrypto hmacSHA256:authMsg key:controlKey];
        NSData *expected = mac.length >= 16 ? [mac subdataWithRange:NSMakeRange(0, 16)] : nil;
        if (![ASCrypto constantTimeEqual:tag to:expected]) return nil;
    }
    return env;
}

+ (NSData *)encodePCMS16LEToULaw:(NSData *)pcm16LE {
    NSUInteger sampleCount = pcm16LE.length / 2;
    NSMutableData *outData = [NSMutableData dataWithLength:sampleCount];
    const int16_t *src = (const int16_t *)pcm16LE.bytes;
    uint8_t *dst = (uint8_t *)outData.mutableBytes;
    for (NSUInteger i = 0; i < sampleCount; i++) {
        dst[i] = ASLinearToULaw(src[i]);
    }
    return outData;
}

+ (NSData *)decodeULawToPCMS16LE:(NSData *)ulawData {
    NSUInteger sampleCount = ulawData.length;
    NSMutableData *outData = [NSMutableData dataWithLength:sampleCount * 2];
    const uint8_t *src = (const uint8_t *)ulawData.bytes;
    int16_t *dst = (int16_t *)outData.mutableBytes;
    for (NSUInteger i = 0; i < sampleCount; i++) {
        dst[i] = ASULawToLinear(src[i]);
    }
    return outData;
}

+ (NSArray *)encodeAudioFragmentsFromPCM:(NSData *)pcm320
                               direction:(ASVoBLEAudioDirection)direction
                                streamID:(uint8_t)streamID
                                sequence:(uint32_t)sequence
                               timestamp:(uint32_t)timestamp
                                mediaKey:(NSData *)mediaKey
                              chunkLimit:(NSUInteger)chunkLimit {
    if (pcm320.length != 320 || mediaKey.length != 32 || chunkLimit <= 18 ||
        (direction != ASVoBLEAudioDirectionUplink && direction != ASVoBLEAudioDirectionDownlink)) return nil;
    NSData *ulaw = [self encodePCMS16LEToULaw:pcm320];

    // nonce (12B): [direction, streamID, 0, 0, BE_u32(ts), BE_u32(seq)]
    NSMutableData *nonce = [NSMutableData dataWithCapacity:12];
    uint8_t nHead[4] = { (uint8_t)direction, streamID, 0, 0 };
    [nonce appendBytes:nHead length:4];
    ASAppendU32BE(nonce, timestamp);
    ASAppendU32BE(nonce, sequence);

    // aad (11B): [direction, codec=1, streamID, BE_u32(seq), BE_u32(ts)]
    NSMutableData *aad = [NSMutableData dataWithCapacity:11];
    uint8_t aHead[3] = { (uint8_t)direction, 1, streamID };
    [aad appendBytes:aHead length:3];
    ASAppendU32BE(aad, sequence);
    ASAppendU32BE(aad, timestamp);

    NSData *tag = nil;
    NSData *cipher = [ASCrypto aes256GCMSealPlaintext:ulaw key:mediaKey nonce:nonce aad:aad outTag:&tag];
    if (!cipher || tag.length != 16) return nil;

    NSMutableData *body = [NSMutableData dataWithCapacity:cipher.length + 16];
    [body appendData:cipher];
    [body appendData:tag];

    NSUInteger maxChunk = MIN(255U, chunkLimit - 18);
    NSUInteger fragCount = (body.length + maxChunk - 1) / maxChunk;
    if (fragCount > 64) return nil;

    NSMutableArray *frags = [NSMutableArray arrayWithCapacity:fragCount];
    for (NSUInteger i = 0; i < fragCount; i++) {
        NSUInteger off = i * maxChunk;
        NSUInteger len = MIN(maxChunk, body.length - off);
        NSMutableData *pkt = [NSMutableData dataWithCapacity:18 + len];
        uint8_t h[7] = { 0xA5, 0x5A, 1, 1, 0, 1, streamID };
        [pkt appendBytes:h length:7];
        ASAppendU32BE(pkt, sequence);
        ASAppendU32BE(pkt, timestamp);
        uint8_t f[3] = { (uint8_t)i, (uint8_t)fragCount, (uint8_t)len };
        [pkt appendBytes:f length:3];
        [pkt appendBytes:((const uint8_t *)body.bytes + off) length:len];
        [frags addObject:pkt];
    }
    return frags;
}

@end

// A conflicting duplicate invalidates the whole partial message. Keep the first
// deadline even when a peer repeatedly sends the same fragment.
static NSData *ASCollect(NSMutableDictionary *buckets, NSNumber *key, NSNumber *metadata,
                         unsigned index, unsigned count, NSData *chunk, NSUInteger limit, double ttl) {
    if (!count || count > 64 || index >= count || chunk.length > limit) return nil;
    double now = [NSProcessInfo processInfo].systemUptime;
    for (NSNumber *existing in buckets.allKeys) {
        if (now - [buckets[existing][@"time"] doubleValue] > ttl) [buckets removeObjectForKey:existing];
    }
    NSMutableDictionary *bucket = buckets[key];
    if (!bucket) {
        if (buckets.count >= 16) return nil;
        bucket = [@{@"time":@(now), @"meta":metadata, @"count":@(count), @"size":@0,
                    @"parts":[NSMutableDictionary dictionary]} mutableCopy];
        buckets[key] = bucket;
    }
    NSMutableDictionary *parts = bucket[@"parts"];
    NSData *prior = parts[@(index)];
    NSUInteger size = [bucket[@"size"] unsignedIntegerValue] + (prior ? 0 : chunk.length);
    if (size > limit || ![bucket[@"meta"] isEqual:metadata] || [bucket[@"count"] unsignedIntValue] != count ||
        (prior && ![prior isEqual:chunk])) {
        [buckets removeObjectForKey:key];
        return nil;
    }
    parts[@(index)] = chunk;
    bucket[@"size"] = @(size);
    if (parts.count != count) return nil;
    NSMutableData *result = [NSMutableData dataWithCapacity:size];
    for (unsigned i = 0; i < count; ++i) [result appendData:parts[@(i)]];
    [buckets removeObjectForKey:key];
    return result;
}

#pragma mark - ASVoBLEMessageReassembler

@interface ASVoBLEMessageReassembler () {
    NSMutableDictionary *_buckets;
}
@end

@implementation ASVoBLEMessageReassembler

- (instancetype)init {
    self = [super init];
    if (self) {
        _buckets = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)reset {
    [_buckets removeAllObjects];
}

- (NSData *)ingestFragment:(NSData *)fragment outType:(ASVoBLEMessageType *)outType {
    if (fragment.length < 8) return nil;
    const uint8_t *p = (const uint8_t *)fragment.bytes;
    if (p[0] != 0xD4 || p[1] != 0x6B || p[2] != 1) return nil;

    ASVoBLEMessageType type = (ASVoBLEMessageType)p[3];
    uint16_t msgID = ASReadU16BE(p + 4);
    uint8_t fragIdx = p[6];
    uint8_t fragCount = p[7];
    if (fragment.length > 512 || (type != ASVoBLEMessageTypePairing && type != ASVoBLEMessageTypeControl)) return nil;
    NSData *chunk = [fragment subdataWithRange:NSMakeRange(8, fragment.length - 8)];
    NSData *message = ASCollect(_buckets, @((type << 16) | msgID), @(type), fragIdx, fragCount, chunk, 4096, 2.0);
    if (message && outType) *outType = type;
    return message;
}

@end

#pragma mark - ASVoBLEAudioReassembler

@interface ASVoBLEAudioReassembler () {
    NSMutableDictionary *_buckets;
    uint64_t _nextSequence;
}
@end

@implementation ASVoBLEAudioReassembler

- (instancetype)init {
    self = [super init];
    if (self) {
        _buckets = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)reset {
    [_buckets removeAllObjects];
    _nextSequence = 0;
}

- (NSData *)ingestAudioFragment:(NSData *)fragment mediaKey:(NSData *)mediaKey {
    if (fragment.length < 18 || mediaKey.length != 32) return nil;
    const uint8_t *p = (const uint8_t *)fragment.bytes;
    if (p[0] != 0xA5 || p[1] != 0x5A || p[2] != 1) return nil;

    uint8_t codec = p[5];
    uint8_t streamID = p[6];
    uint32_t seq = ASReadU32BE(p + 7);
    uint32_t ts = ASReadU32BE(p + 11);
    uint8_t fragIdx = p[15];
    uint8_t fragCount = p[16];
    uint8_t chunkLen = p[17];
    if (p[3] != 1 || codec != 1 || streamID != 1 || seq < _nextSequence ||
        !chunkLen || fragment.length != (NSUInteger)(18 + chunkLen)) return nil;
    NSData *chunk = [fragment subdataWithRange:NSMakeRange(18, chunkLen)];
    NSData *body = ASCollect(_buckets, @(seq), @(((uint64_t)ts << 8) | p[4]), fragIdx, fragCount, chunk, 176, 0.2);
    if (body.length != 176) return nil;
    NSData *cipher = [body subdataWithRange:NSMakeRange(0, body.length - 16)];
    NSData *tag = [body subdataWithRange:NSMakeRange(body.length - 16, 16)];

    NSMutableData *nonce = [NSMutableData dataWithCapacity:12];
    uint8_t nHead[4] = { (uint8_t)ASVoBLEAudioDirectionDownlink, streamID, 0, 0 };
    [nonce appendBytes:nHead length:4];
    ASAppendU32BE(nonce, ts);
    ASAppendU32BE(nonce, seq);

    NSMutableData *aad = [NSMutableData dataWithCapacity:11];
    uint8_t aHead[3] = { (uint8_t)ASVoBLEAudioDirectionDownlink, codec, streamID };
    [aad appendBytes:aHead length:3];
    ASAppendU32BE(aad, seq);
    ASAppendU32BE(aad, ts);

    NSData *plain = [ASCrypto aes256GCMOpenCiphertext:cipher key:mediaKey nonce:nonce aad:aad tag:tag];
    if (plain.length != 160) return nil;
    _nextSequence = (uint64_t)seq + 1;
    return [ASVoBLEProtocol decodeULawToPCMS16LE:plain];
}

@end
