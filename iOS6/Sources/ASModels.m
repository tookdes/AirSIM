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

@implementation ASSIMSlot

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
    slot.isDefault = [json[@"default"] isEqual:@YES];
    slot.isDefaultVoice = [json[@"is_default_voice"] isEqual:@YES];
    slot.isDefaultSMS = [json[@"is_default_sms"] isEqual:@YES];
    return slot.slotID.length > 0 ? slot : nil;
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
