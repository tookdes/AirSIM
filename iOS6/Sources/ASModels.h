#import <Foundation/Foundation.h>

// NSNumber equality considers JSON 1 and true equal. Only an actual boolean
// is a positive capability or command receipt on the Android wire.
static inline BOOL ASJSONTrue(id value) {
    return value == (__bridge id)kCFBooleanTrue;
}
static inline BOOL ASPositiveReceipt(NSDictionary *reply, NSString *key) {
    if (![reply isKindOfClass:[NSDictionary class]] || reply[@"error"] ||
        (reply[@"success"] && !ASJSONTrue(reply[@"success"]))) return NO;
    if ([key isEqual:@"dialing"] && reply[@"deduplicated"] &&
        reply[@"deduplicated"] != (__bridge id)kCFBooleanFalse) return NO;
    return ASJSONTrue(reply[key]);
}
static inline BOOL ASSMSAckReceipt(NSDictionary *reply) {
    if (![reply isKindOfClass:[NSDictionary class]]) return NO;
    if (reply[@"accepted"]) return ASPositiveReceipt(reply, @"accepted");
    NSNumber *count = reply[@"acknowledged"];
    return !reply[@"error"] && (!reply[@"success"] || ASJSONTrue(reply[@"success"])) &&
        [count isKindOfClass:[NSNumber class]] && CFGetTypeID((__bridge CFTypeRef)count) == CFNumberGetTypeID() &&
        !CFNumberIsFloatType((__bridge CFNumberRef)count) && count.longLongValue >= 0;
}

typedef NS_ENUM(NSInteger, ASConnectionMode) {
    ASConnectionModeAutomatic = 0,
    ASConnectionModeLocalDual = 1,
    ASConnectionModeVoWLAN    = 2,
    ASConnectionModeVoBLE     = 3,
    ASConnectionModeCloud     = 4
};

typedef NS_ENUM(NSInteger, ASActiveTransport) {
    ASActiveTransportNone = 0,
    ASActiveTransportVoWLAN,
    ASActiveTransportVoBLE,
    ASActiveTransportCloud
};

@interface ASVoWLANEndpoint : NSObject <NSCoding>
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) uint16_t controlPort;
@property (nonatomic, assign) uint16_t pcmPort;
@property (nonatomic, assign) BOOL usesTLS;
- (NSString *)controlBaseURLString;
- (BOOL)isEqualToEndpoint:(ASVoWLANEndpoint *)other;
@end

@interface ASVoWLANCredential : NSObject
@property (nonatomic, strong) NSData *secret;
@property (nonatomic, assign) NSTimeInterval clockOffset;
- (NSString *)encodedSecret;
@end

@interface ASSIMSlot : NSObject
@property (nonatomic, copy) NSString *slotID;
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *number;
@property (nonatomic, assign) NSInteger slotIndex;
@property (nonatomic, assign) NSInteger subID;
@property (nonatomic, copy) NSString *carrierName;
@property (nonatomic, assign) BOOL isEmbedded;
@property (nonatomic, assign) BOOL isDefault;
@property (nonatomic, assign) BOOL isDefaultVoice;
@property (nonatomic, assign) BOOL isDefaultSMS;
- (NSString *)canonicalSlotTitle;
- (NSString *)displayName;
+ (instancetype)fromJSON:(NSDictionary *)json;
+ (NSArray *)slotsFromJSONArray:(id)values;
@end

@interface ASPairedDevice : NSObject <NSCoding>
@property (nonatomic, copy) NSString *agentID;
@property (nonatomic, copy) NSString *deviceName;
@property (nonatomic, copy) NSString *phoneNumber;
@property (nonatomic, copy) NSString *agentKind;
@property (nonatomic, strong) ASVoWLANEndpoint *localEndpoint;
@property (nonatomic, strong) ASVoWLANEndpoint *remoteEndpoint;
@property (nonatomic, copy) NSString *blePeripheralUUID;
@property (nonatomic, assign) BOOL vowlanOnline;
@property (nonatomic, assign) BOOL bleOnline;
@property (nonatomic, assign) BOOL cloudOnline;
@property (nonatomic, assign) NSInteger commandRoutingVersion;
@property (nonatomic, strong) NSArray *simSlots;
@end

@interface ASCallRecord : NSObject <NSCoding>
@property (nonatomic, copy) NSString *callID;
@property (nonatomic, copy) NSString *androidID;
@property (nonatomic, copy) NSString *direction; // "incoming" / "outgoing"
@property (nonatomic, copy) NSString *state;     // "incoming" / "dialing" / "alerting" / "active" / "ended"
@property (nonatomic, copy) NSString *number;
@property (nonatomic, strong) NSDate *startedAt;
@property (nonatomic, strong) NSDate *endedAt;
@property (nonatomic, assign) BOOL missed;
@property (nonatomic, copy) NSString *sourceAgentID;
- (BOOL)isTerminal;
+ (instancetype)fromJSON:(NSDictionary *)json;
@end

@interface ASSMSMessage : NSObject <NSCoding>
@property (nonatomic, copy) NSString *deliveryID;
@property (nonatomic, copy) NSString *sender;
@property (nonatomic, copy) NSString *content;
@property (nonatomic, copy) NSString *code;
@property (nonatomic, strong) NSDate *timestamp;
@property (nonatomic, assign) BOOL isOutgoing;
@property (nonatomic, copy) NSString *sourceAgentID;
@property (nonatomic, copy) NSString *simSlot;
@property (nonatomic, strong) NSNumber *simSubID;
@property (nonatomic, copy) NSString *simNumber;
@property (nonatomic, copy) NSString *simCarrier;
- (NSString *)uniqueKey;
- (NSString *)simLineLabel;
+ (NSString *)lineNumberKey:(NSString *)number;
+ (NSString *)canonicalSIMSlot:(NSString *)slot;
+ (instancetype)fromJSON:(NSDictionary *)json;
@end

@interface ASCloudCallInfo : NSObject
@property (nonatomic, copy) NSString *agentID;
@property (nonatomic, copy) NSString *callID;
@property (nonatomic, copy) NSString *callUUID;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, copy) NSString *number;
@property (nonatomic, copy) NSString *callSecret;
@property (nonatomic, copy) NSString *mediaURL;
@property (nonatomic, assign) BOOL isOutgoing;
- (NSString *)authenticatedMediaURLString;
@end

@interface ASDateParser : NSObject
+ (NSDate *)dateFromISO8601:(NSString *)string;
+ (NSString *)shortTimeString:(NSDate *)date;
+ (NSString *)fullDateTimeString:(NSDate *)date;
@end

NSString *ASConnectionModeTitle(ASConnectionMode mode);
NSString *ASActiveTransportTitle(ASActiveTransport transport);
