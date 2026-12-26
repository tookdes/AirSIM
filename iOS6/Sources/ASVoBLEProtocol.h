#import <Foundation/Foundation.h>

// AirSIM VoBLE GATT UUIDs
extern NSString * const ASVoBLEServiceUUID;
extern NSString * const ASVoBLECapabilityUUID;
extern NSString * const ASVoBLEPairingUUID;
extern NSString * const ASVoBLEControlRXUUID;
extern NSString * const ASVoBLEControlTXUUID;
extern NSString * const ASVoBLEAudioUplinkUUID;
extern NSString * const ASVoBLEAudioDownlinkUUID;
extern NSString * const ASVoBLEDiagnosticsUUID;

typedef NS_ENUM(uint8_t, ASVoBLEMessageType) {
    ASVoBLEMessageTypePairing = 1,
    ASVoBLEMessageTypeControl = 2
};

typedef NS_ENUM(uint8_t, ASVoBLEAudioDirection) {
    ASVoBLEAudioDirectionUplink   = 1,
    ASVoBLEAudioDirectionDownlink = 2
};

@interface ASVoBLESessionKeys : NSObject
@property (nonatomic, strong) NSData *controlKey;
@property (nonatomic, strong) NSData *mediaKey;
@property (nonatomic, strong) NSData *reconnectKey;
@end

@interface ASVoBLEControlEnvelope : NSObject
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, strong) NSData *nonce;
@property (nonatomic, copy) NSString *command;
@property (nonatomic, copy) NSString *callID;
@property (nonatomic, strong) NSData *payload;
@property (nonatomic, strong) NSData *tag;
@end

/// Wire-compatible implementation of AirSIM VoBLE v1 protocol:
/// - Message fragmenter/reassembler (8-byte header [0xd4, 0x6b, ...])
/// - X25519 + HKDF-SHA256 SAS & Session Key derivation
/// - Control Envelope framing & HMAC-SHA256 authentication
/// - G.711 u-law 8kHz codec (320B PCM16LE <-> 160B u-law)
/// - AES-256-GCM encrypted fragmented audio packets (18-byte header [0xa5, 0x5a, ...])
@interface ASVoBLEProtocol : NSObject

// Message Fragmentation
+ (NSArray *)fragmentMessage:(NSData *)payload
                        type:(ASVoBLEMessageType)type
                   messageID:(uint16_t)messageID
                  chunkLimit:(NSUInteger)chunkLimit;

// Pairing Crypto
+ (NSData *)pairingTranscriptWithAndroidIdentity:(NSString *)androidIdentity
                                   androidPublic:(NSData *)androidPublic
                                    iphonePublic:(NSData *)iphonePublic
                                    androidNonce:(NSData *)androidNonce
                                     iphoneNonce:(NSData *)iphoneNonce;

+ (NSData *)derivePairingKeyWithSharedSecret:(NSData *)sharedSecret
                                  transcript:(NSData *)transcript;

+ (NSString *)deriveSASWithPairingKey:(NSData *)pairingKey
                           transcript:(NSData *)transcript;

+ (NSData *)deriveReconnectTagWithPairingKey:(NSData *)pairingKey
                                  transcript:(NSData *)transcript;

+ (NSData *)deriveConfirmationTagWithPairingKey:(NSData *)pairingKey
                                    challengeID:(NSString *)challengeID;

// Session Keys
+ (ASVoBLESessionKeys *)deriveSessionKeysWithPairingKey:(NSData *)pairingKey
                                              sessionID:(NSString *)sessionID
                                                 callID:(NSString *)callID
                                             generation:(uint64_t)generation;

// Control Envelope
+ (NSData *)encodeControlEnvelopeWithCommand:(NSString *)command
                                     payload:(NSDictionary *)payloadDict
                                   sessionID:(NSString *)sessionID
                                      callID:(NSString *)callID
                                  generation:(uint64_t)generation
                                  controlKey:(NSData *)controlKey
                                 timestampMs:(uint64_t)timestampMs;

+ (ASVoBLEControlEnvelope *)decodeControlEnvelope:(NSData *)data
                                       controlKey:(NSData *)controlKey;

// Authenticate with the exact session, call and generation carried by this packet.
+ (ASVoBLEControlEnvelope *)decodeControlEnvelope:(NSData *)data
                                       pairingKey:(NSData *)pairingKey
                                        sessionID:(NSString *)sessionID;

// G.711 u-law Audio Codec
+ (NSData *)encodePCMS16LEToULaw:(NSData *)pcm16LE;
+ (NSData *)decodeULawToPCMS16LE:(NSData *)ulawData;

// Audio Packet Fragmentation + AES-256-GCM
+ (NSArray *)encodeAudioFragmentsFromPCM:(NSData *)pcm320
                               direction:(ASVoBLEAudioDirection)direction
                                streamID:(uint8_t)streamID
                                sequence:(uint32_t)sequence
                               timestamp:(uint32_t)timestamp
                                mediaKey:(NSData *)mediaKey
                              chunkLimit:(NSUInteger)chunkLimit;

@end

/// Stateful reassembler for fragmented pairing/control messages.
@interface ASVoBLEMessageReassembler : NSObject
- (NSData *)ingestFragment:(NSData *)fragment outType:(ASVoBLEMessageType *)outType;
- (void)reset;
@end

/// Stateful reassembler & AES-256-GCM decryptor for fragmented downlink audio packets.
@interface ASVoBLEAudioReassembler : NSObject
- (NSData *)ingestAudioFragment:(NSData *)fragment mediaKey:(NSData *)mediaKey;
- (void)reset;
@end
