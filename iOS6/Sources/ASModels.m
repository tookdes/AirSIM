#import "ASModels.h"
#import "ASCrypto.h"

NSString *ASConnectionModeTitle(ASConnectionMode mode) {
    switch (mode) {
        case ASConnectionModeAutomatic: return @"自动 (VoWLAN→VoBLE→云端)";
        case ASConnectionModeLocalDual: return @"本地双通道 (VoWLAN+VoBLE)";
        case ASConnectionModeVoWLAN:    return @"仅 VoWLAN";
        case ASConnectionModeVoBLE:     return @"仅 VoBLE 蓝牙";
        case ASConnectionModeCloud:     return @"仅云端 Relay";
    }
    return @"自动";
}

NSString *ASActiveTransportTitle(ASActiveTransport transport) {
    switch (transport) {
        case ASActiveTransportVoWLAN: return @"VoWLAN";
        case ASActiveTransportVoBLE:  return @"VoBLE";
        case ASActiveTransportCloud:  return @"云端 Relay";
        default:                      return @"离线";
    }
}

@implementation ASVoWLANEndpoint

- (void)encodeWithCoder:(NSCoder *)aCoder {
    [aCoder encodeObject:self.host forKey:@"host"];
    [aCoder encodeInt:self.controlPort forKey:@"controlPort"];
    [aCoder encodeInt:self.pcmPort forKey:@"pcmPort"];
    [aCoder encodeBool:self.usesTLS forKey:@"usesTLS"];
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
    self = [super init];
    if (self) {
        _host = [aDecoder decodeObjectForKey:@"host"];
        _controlPort = (uint16_t)[aDecoder decodeIntForKey:@"controlPort"];
        _pcmPort = (uint16_t)[aDecoder decodeIntForKey:@"pcmPort"];
        _usesTLS = [aDecoder decodeBoolForKey:@"usesTLS"];
    }
    return self;
}

- (NSString *)controlBaseURLString {
    return [NSString stringWithFormat:@"%@://%@:%u",
            self.usesTLS ? @"https" : @"http", self.host ?: @"", (unsigned)self.controlPort];
}

- (BOOL)isEqualToEndpoint:(ASVoWLANEndpoint *)other {
    if (!other) return NO;
    return [self.host isEqualToString:other.host] &&
           self.controlPort == other.controlPort &&
           self.pcmPort == other.pcmPort &&
           self.usesTLS == other.usesTLS;
}

@end

@implementation ASVoWLANCredential

- (NSString *)encodedSecret {
    return [ASCrypto base64URLEncode:self.secret];
}

@end

static BOOL ASIntNumber(id value, NSInteger minVal, NSInteger maxVal, NSInteger *outVal) {
    if (![value isKindOfClass:[NSNumber class]]) return NO;
    CFNumberRef ref = (__bridge CFNumberRef)value;
    if (CFGetTypeID(ref) != CFNumberGetTypeID() || CFNumberIsFloatType(ref)) return NO;
    long long v = [value longLongValue];
    if (v < minVal || v > maxVal) return NO;
    if (outVal) *outVal = (NSInteger)v;
    return YES;
}

@implementation ASSIMSlot

- (instancetype)init {
    self = [super init];
    if (self) {
        _slotIndex = -1;
        _subID = -1;
    }
    return self;
}

- (NSString *)canonicalSlotTitle {
    if (self.slotIndex >= 0 && self.slotIndex < 8) {
        return [NSString stringWithFormat:@"SIM %ld", (long)(self.slotIndex + 1)];
    }
    return nil;
}

- (NSString *)displayName {
    if (self.number.length > 0) {
        return [NSString stringWithFormat:@"%@ · %@", self.label ?: @"SIM", self.number];
    }
    return self.label ?: @"SIM";
}

+ (instancetype)fromJSON:(NSDictionary *)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    ASSIMSlot *slot = [[ASSIMSlot alloc] init];
    slot.slotID = [json[@"id"] isKindOfClass:[NSString class]] ? json[@"id"] : @"";
    slot.label = [json[@"label"] isKindOfClass:[NSString class]] ? json[@"label"] : @"SIM";
    slot.number = [json[@"number"] isKindOfClass:[NSString class]] ? json[@"number"] : nil;
    NSInteger idx = -1;
    slot.slotIndex = ASIntNumber(json[@"slot_index"], 0, 7, &idx) ? idx : -1;
    NSInteger sub = -1;
    slot.subID = ASIntNumber(json[@"sub_id"], 0, INT32_MAX - 1, &sub) ? sub : -1;
    if ([json[@"carrier_name"] isKindOfClass:[NSString class]]) {
        NSString *carrier = [json[@"carrier_name"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (carrier.length > 0 && carrier.length <= 256 &&
            [carrier rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location == NSNotFound) {
            slot.carrierName = carrier;
        }
    }
    slot.isEmbedded = ASJSONTrue(json[@"is_embedded"]);
    slot.isDefault = [json[@"default"] isEqual:@YES];
    slot.isDefaultVoice = [json[@"is_default_voice"] isEqual:@YES];
    slot.isDefaultSMS = [json[@"is_default_sms"] isEqual:@YES];
    return slot.slotID.length > 0 ? slot : nil;
}

+ (NSArray *)slotsFromJSONArray:(id)values {
    if (![values isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *slots = [NSMutableArray array];
    for (id item in values) {
        ASSIMSlot *slot = [self fromJSON:item];
        if (slot) [slots addObject:slot];
    }
    return slots;
}

- (BOOL)isEqual:(id)object {
    if (self == object) return YES;
    if (![object isKindOfClass:[ASSIMSlot class]]) return NO;
    ASSIMSlot *other = (ASSIMSlot *)object;
    return [self.slotID ?: @"" isEqualToString:other.slotID ?: @""] &&
           [self.label ?: @"" isEqualToString:other.label ?: @""] &&
           [self.number ?: @"" isEqualToString:other.number ?: @""] &&
           [self.carrierName ?: @"" isEqualToString:other.carrierName ?: @""] &&
           self.slotIndex == other.slotIndex &&
           self.subID == other.subID &&
           self.isEmbedded == other.isEmbedded &&
           self.isDefault == other.isDefault &&
           self.isDefaultVoice == other.isDefaultVoice &&
           self.isDefaultSMS == other.isDefaultSMS;
}

@end

@implementation ASPairedDevice

- (void)encodeWithCoder:(NSCoder *)aCoder {
    [aCoder encodeObject:self.agentID forKey:@"agentID"];
    [aCoder encodeObject:self.deviceName forKey:@"deviceName"];
    [aCoder encodeObject:self.phoneNumber forKey:@"phoneNumber"];
    [aCoder encodeObject:self.agentKind forKey:@"agentKind"];
    [aCoder encodeObject:self.localEndpoint forKey:@"localEndpoint"];
    [aCoder encodeObject:self.remoteEndpoint forKey:@"remoteEndpoint"];
    [aCoder encodeObject:self.blePeripheralUUID forKey:@"blePeripheralUUID"];
    [aCoder encodeInteger:self.commandRoutingVersion forKey:@"commandRoutingVersion"];
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
    self = [super init];
    if (self) {
        _agentID = [aDecoder decodeObjectForKey:@"agentID"];
        _deviceName = [aDecoder decodeObjectForKey:@"deviceName"];
        _phoneNumber = [aDecoder decodeObjectForKey:@"phoneNumber"];
        _agentKind = [aDecoder decodeObjectForKey:@"agentKind"];
        _localEndpoint = [aDecoder decodeObjectForKey:@"localEndpoint"];
        _remoteEndpoint = [aDecoder decodeObjectForKey:@"remoteEndpoint"];
        _blePeripheralUUID = [aDecoder decodeObjectForKey:@"blePeripheralUUID"];
        _commandRoutingVersion = [aDecoder decodeIntegerForKey:@"commandRoutingVersion"];
    }
    return self;
}

@end

@implementation ASCallRecord

- (BOOL)isTerminal {
    return self.endedAt != nil ||
           [self.state isEqualToString:@"ended"] ||
           [self.state isEqualToString:@"end"] || [self.state isEqualToString:@"rejected"] ||
           [self.state isEqualToString:@"failed"];
}

- (void)encodeWithCoder:(NSCoder *)aCoder {
    [aCoder encodeObject:self.callID forKey:@"callID"];
    [aCoder encodeObject:self.androidID forKey:@"androidID"];
    [aCoder encodeObject:self.direction forKey:@"direction"];
    [aCoder encodeObject:self.state forKey:@"state"];
    [aCoder encodeObject:self.number forKey:@"number"];
    [aCoder encodeObject:self.startedAt forKey:@"startedAt"];
    [aCoder encodeObject:self.endedAt forKey:@"endedAt"];
    [aCoder encodeBool:self.missed forKey:@"missed"];
    [aCoder encodeObject:self.sourceAgentID forKey:@"sourceAgentID"];
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
    self = [super init];
    if (self) {
        _callID = [aDecoder decodeObjectForKey:@"callID"];
        _androidID = [aDecoder decodeObjectForKey:@"androidID"];
        _direction = [aDecoder decodeObjectForKey:@"direction"];
        _state = [aDecoder decodeObjectForKey:@"state"];
        _number = [aDecoder decodeObjectForKey:@"number"];
        _startedAt = [aDecoder decodeObjectForKey:@"startedAt"];
        _endedAt = [aDecoder decodeObjectForKey:@"endedAt"];
        _missed = [aDecoder decodeBoolForKey:@"missed"];
        _sourceAgentID = [aDecoder decodeObjectForKey:@"sourceAgentID"];
    }
    return self;
}

+ (instancetype)fromJSON:(NSDictionary *)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    ASCallRecord *r = [[ASCallRecord alloc] init];
    if ([json[@"id"] isKindOfClass:[NSString class]] && [json[@"id"] length] > 0) {
        r.callID = json[@"id"];
    } else if ([json[@"call_id"] isKindOfClass:[NSString class]] && [json[@"call_id"] length] > 0) {
        r.callID = json[@"call_id"];
    }
    r.androidID = [json[@"android_id"] isKindOfClass:[NSString class]] ? json[@"android_id"] : nil;
    r.direction = [json[@"direction"] isKindOfClass:[NSString class]] ? json[@"direction"] : @"incoming";
    r.state = [json[@"state"] isKindOfClass:[NSString class]] ? json[@"state"] : @"ended";
    r.number = [json[@"number"] isKindOfClass:[NSString class]] ? json[@"number"] : @"未知号码";
    if ([r.state isEqual:@"ringing"] && [r.direction isEqual:@"incoming"]) r.state = @"incoming";
    r.missed = [json[@"missed"] isEqual:@YES];
    r.startedAt = [ASDateParser dateFromISO8601:json[@"started_at"]] ?: [NSDate date];
    if ([json[@"ended_at"] isKindOfClass:[NSString class]]) {
        r.endedAt = [ASDateParser dateFromISO8601:json[@"ended_at"]];
    }
    r.sourceAgentID = [json[@"source_agent_id"] isKindOfClass:[NSString class]] ? json[@"source_agent_id"] : nil;
    return r;
}

@end

@implementation ASSMSMessage

+ (NSString *)lineNumberKey:(NSString *)number {
    if (![number isKindOfClass:[NSString class]]) return nil;
    NSString *raw = [number stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (raw.length == 0 || [raw lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 64) return nil;
    NSMutableString *digits = [NSMutableString stringWithCapacity:raw.length];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar ch = [raw characterAtIndex:i];
        if (ch == ' ' || ch == '(' || ch == ')' || ch == '-' || ch == '.') continue;
        [digits appendFormat:@"%C", ch];
    }
    BOOL hasPlus = [digits hasPrefix:@"+"];
    NSString *unsignedDigits = hasPlus ? [digits substringFromIndex:1] : digits;
    if (unsignedDigits.length < 7 || unsignedDigits.length > 20) return nil;
    for (NSUInteger i = 0; i < unsignedDigits.length; i++) {
        unichar c = [unsignedDigits characterAtIndex:i];
        if (c < '0' || c > '9') return nil;
    }
    NSString *cn = nil;
    if ([unsignedDigits hasPrefix:@"86"]) cn = [unsignedDigits substringFromIndex:2];
    else if ([unsignedDigits hasPrefix:@"0086"]) cn = [unsignedDigits substringFromIndex:4];
    if (cn.length == 11 && [cn characterAtIndex:0] == '1') {
        unichar second = [cn characterAtIndex:1];
        if (second >= '3' && second <= '9') return cn;
    }
    return digits;
}

+ (NSString *)canonicalSIMSlot:(NSString *)slot {
    if (![slot isKindOfClass:[NSString class]]) return nil;
    NSString *trimmed = [slot stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (![trimmed hasPrefix:@"SIM "] || trimmed.length < 5 || trimmed.length > 6) return nil;
    NSString *rest = [trimmed substringFromIndex:4];
    unichar first = [rest characterAtIndex:0];
    if (first < '1' || first > '9') return nil;
    if (rest.length == 2) {
        unichar second = [rest characterAtIndex:1];
        if (second < '0' || second > '9') return nil;
    }
    return trimmed;
}

- (NSString *)simLineLabel {
    NSString *slot = [self.simSlot stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *carrier = [self.simCarrier stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (slot.length > 0 && carrier.length > 0) {
        return [slot rangeOfString:carrier].location != NSNotFound ? slot
            : [NSString stringWithFormat:@"%@ · %@", slot, carrier];
    }
    if (slot.length > 0) return slot;
    if (carrier.length > 0) return carrier;
    return nil;
}

- (NSString *)uniqueKey {
    if (self.deliveryID.length > 0) {
        return [NSString stringWithFormat:@"delivery:%@:%@", self.sourceAgentID ?: @"", self.deliveryID];
    }
    return [NSString stringWithFormat:@"legacy:%@:%@:%lld:%@:%d",
            self.sourceAgentID ?: @"",
            self.sender ?: @"",
            (long long)[self.timestamp timeIntervalSince1970],
            self.content ?: @"",
            self.isOutgoing ? 1 : 0];
}

- (void)encodeWithCoder:(NSCoder *)aCoder {
    [aCoder encodeObject:self.deliveryID forKey:@"deliveryID"];
    [aCoder encodeObject:self.sender forKey:@"sender"];
    [aCoder encodeObject:self.content forKey:@"content"];
    [aCoder encodeObject:self.code forKey:@"code"];
    [aCoder encodeObject:self.timestamp forKey:@"timestamp"];
    [aCoder encodeBool:self.isOutgoing forKey:@"isOutgoing"];
    [aCoder encodeObject:self.sourceAgentID forKey:@"sourceAgentID"];
    [aCoder encodeObject:self.simSlot forKey:@"simSlot"];
    [aCoder encodeObject:self.simSubID forKey:@"simSubID"];
    [aCoder encodeObject:self.simNumber forKey:@"simNumber"];
    [aCoder encodeObject:self.simCarrier forKey:@"simCarrier"];
}

- (instancetype)initWithCoder:(NSCoder *)aDecoder {
    self = [super init];
    if (self) {
        _deliveryID = [aDecoder decodeObjectForKey:@"deliveryID"];
        _sender = [aDecoder decodeObjectForKey:@"sender"];
        _content = [aDecoder decodeObjectForKey:@"content"];
        _code = [aDecoder decodeObjectForKey:@"code"];
        _timestamp = [aDecoder decodeObjectForKey:@"timestamp"];
        _isOutgoing = [aDecoder decodeBoolForKey:@"isOutgoing"];
        _sourceAgentID = [aDecoder decodeObjectForKey:@"sourceAgentID"];
        _simSlot = [aDecoder decodeObjectForKey:@"simSlot"];
        id rawSub = [aDecoder decodeObjectForKey:@"simSubID"];
        NSInteger subVal = -1;
        if (ASIntNumber(rawSub, 0, INT32_MAX - 1, &subVal)) _simSubID = @(subVal);
        id rawNum = [aDecoder decodeObjectForKey:@"simNumber"];
        if ([rawNum isKindOfClass:[NSString class]]) _simNumber = rawNum;
        id rawCarrier = [aDecoder decodeObjectForKey:@"simCarrier"];
        if ([rawCarrier isKindOfClass:[NSString class]]) _simCarrier = rawCarrier;
    }
    return self;
}

+ (instancetype)fromJSON:(NSDictionary *)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    ASSMSMessage *m = [[ASSMSMessage alloc] init];
    NSString *sender = [json[@"sender"] isKindOfClass:[NSString class]] ? json[@"sender"] : nil;
    if (sender.length == 0 && [json[@"sms_address"] isKindOfClass:[NSString class]]) sender = json[@"sms_address"];
    m.sender = sender.length > 0 ? sender : @"未知号码";
    NSString *content = [json[@"content"] isKindOfClass:[NSString class]] ? json[@"content"] : nil;
    if (content.length == 0 && [json[@"message"] isKindOfClass:[NSString class]]) content = json[@"message"];
    m.content = content ?: @"";
    m.code = [json[@"code"] isKindOfClass:[NSString class]] ? json[@"code"] : nil;
    m.deliveryID = [json[@"delivery_id"] isKindOfClass:[NSString class]] ? json[@"delivery_id"] : nil;
    m.timestamp = [ASDateParser dateFromISO8601:json[@"timestamp"]];
    if (!m.timestamp && [json[@"received_at_ms"] respondsToSelector:@selector(doubleValue)]) {
        double ms = [json[@"received_at_ms"] doubleValue];
        if (ms > 0) m.timestamp = [NSDate dateWithTimeIntervalSince1970:ms / 1000.0];
    }
    if (!m.timestamp) m.timestamp = [NSDate date];
    m.isOutgoing = [[json[@"direction"] description] isEqualToString:@"outgoing"];
    m.sourceAgentID = [json[@"source_agent_id"] isKindOfClass:[NSString class]] ? json[@"source_agent_id"] : nil;
    if ([json[@"sim_slot"] isKindOfClass:[NSString class]]) {
        m.simSlot = json[@"sim_slot"];
    } else if ([json[@"sim_slot"] isKindOfClass:[NSNumber class]]) {
        m.simSlot = [json[@"sim_slot"] stringValue];
    }
    NSInteger subVal = -1;
    if (ASIntNumber(json[@"sim_sub_id"], 0, INT32_MAX - 1, &subVal)) {
        m.simSubID = @(subVal);
    }
    if ([json[@"sim_number"] isKindOfClass:[NSString class]]) {
        NSString *num = [json[@"sim_number"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([self lineNumberKey:num]) m.simNumber = num;
    }
    if ([json[@"sim_carrier"] isKindOfClass:[NSString class]]) {
        NSString *carrier = [json[@"sim_carrier"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (carrier.length > 0 && [carrier lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 256 &&
            [carrier rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location == NSNotFound) {
            m.simCarrier = carrier;
        }
    }
    return m.content.length > 0 ? m : nil;
}

@end

@implementation ASCloudCallInfo

- (NSString *)authenticatedMediaURLString {
    if (self.mediaURL.length == 0 || self.callSecret.length < 24) return nil;
    NSString *sep = [self.mediaURL rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&";
    return [NSString stringWithFormat:@"%@%@role=iphone&token=%@", self.mediaURL, sep, self.callSecret];
}

@end

@implementation ASDateParser

+ (NSDate *)dateFromISO8601:(NSString *)string {
    if (![string isKindOfClass:[NSString class]] || string.length == 0) return nil;
    static NSDateFormatter *fmtFrac = nil;
    static NSDateFormatter *fmtWhole = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSLocale *posix = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
        fmtFrac = [[NSDateFormatter alloc] init];
        fmtFrac.locale = posix;
        fmtFrac.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        fmtFrac.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";

        fmtWhole = [[NSDateFormatter alloc] init];
        fmtWhole.locale = posix;
        fmtWhole.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        fmtWhole.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    });

    NSString *cleaned = string;
    // Strip sub-millisecond nanoseconds (e.g. .123456789Z -> .123Z)
    NSRange dotRange = [cleaned rangeOfString:@"."];
    if (dotRange.location != NSNotFound) {
        NSRange zRange = [cleaned rangeOfString:@"Z" options:0 range:NSMakeRange(dotRange.location, cleaned.length - dotRange.location)];
        if (zRange.location != NSNotFound && (zRange.location - dotRange.location) > 4) {
            cleaned = [NSString stringWithFormat:@"%@%@Z",
                       [cleaned substringToIndex:dotRange.location],
                       [cleaned substringWithRange:NSMakeRange(dotRange.location, 4)]];
        }
    }
    @synchronized(self) {
        NSDate *d = [fmtFrac dateFromString:cleaned];
        if (!d) d = [fmtWhole dateFromString:cleaned];
        return d;
    }
}

+ (NSString *)shortTimeString:(NSDate *)date {
    if (!date) return @"";
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"MM-dd HH:mm";
    });
    @synchronized(self) {
        return [fmt stringFromDate:date];
    }
}

+ (NSString *)fullDateTimeString:(NSDate *)date {
    if (!date) return @"";
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    });
    @synchronized(self) {
        return [fmt stringFromDate:date];
    }
}

@end
