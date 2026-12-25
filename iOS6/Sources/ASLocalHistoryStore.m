#import "ASLocalHistoryStore.h"

static NSString *const kASModeKey           = @"airsim.ios6.connection_mode";
static NSString *const kASSelectedAgentKey  = @"airsim.ios6.selected_agent_id";
static NSString *const kASRelayURLKey       = @"airsim.ios6.relay_url";
static NSString *const kASKeepAliveKey      = @"airsim.ios6.voip_keepalive";

@interface ASLocalHistoryStore () {
    NSMutableArray *_devices;
    NSMutableArray *_smsMessages;
    NSMutableSet *_deletedSMSKeys;
    NSMutableArray *_callHistory;
    dispatch_queue_t _ioQueue;
}
@end

@implementation ASLocalHistoryStore

+ (instancetype)sharedStore {
    static ASLocalHistoryStore *s = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s = [[ASLocalHistoryStore alloc] init];
    });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _ioQueue = dispatch_queue_create("com.airsim.ios6.store", DISPATCH_QUEUE_SERIAL);
        _devices = [self loadArchiveNamed:@"paired_devices.dat" defaultClass:[NSMutableArray class]];
        _smsMessages = [self loadArchiveNamed:@"sms_history.dat" defaultClass:[NSMutableArray class]];
        _deletedSMSKeys = [self loadArchiveNamed:@"sms_deleted.dat" defaultClass:[NSMutableSet class]];
        _callHistory = [self loadArchiveNamed:@"call_history.dat" defaultClass:[NSMutableArray class]];
    }
    return self;
}

- (NSString *)storeDirectory {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *dir = [paths.count > 0 ? paths[0] : NSTemporaryDirectory() stringByAppendingPathComponent:@"AirSIM"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

- (id)loadArchiveNamed:(NSString *)filename defaultClass:(Class)cls {
    NSString *path = [[self storeDirectory] stringByAppendingPathComponent:filename];
    id obj = nil;
    @try {
        obj = [NSKeyedUnarchiver unarchiveObjectWithFile:path];
    } @catch (NSException *ex) {
        obj = nil;
    }
    if ([obj isKindOfClass:cls]) return obj;
    if ([obj isKindOfClass:[NSArray class]] && cls == [NSMutableArray class]) return [obj mutableCopy];
    if ([obj isKindOfClass:[NSSet class]] && cls == [NSMutableSet class]) return [obj mutableCopy];
    return [[cls alloc] init];
}

- (void)saveArchive:(id)obj named:(NSString *)filename {
    id snapshot = [obj copy];
    NSString *path = [[self storeDirectory] stringByAppendingPathComponent:filename];
    dispatch_async(_ioQueue, ^{
        [NSKeyedArchiver archiveRootObject:snapshot toFile:path];
    });
}

#pragma mark - Settings

- (ASConnectionMode)connectionMode {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kASModeKey] == nil) return ASConnectionModeAutomatic;
    return (ASConnectionMode)[ud integerForKey:kASModeKey];
}

- (void)setConnectionMode:(ASConnectionMode)connectionMode {
    [[NSUserDefaults standardUserDefaults] setInteger:connectionMode forKey:kASModeKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (NSString *)selectedAgentID {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kASSelectedAgentKey];
}

- (void)setSelectedAgentID:(NSString *)selectedAgentID {
    if (selectedAgentID.length > 0) {
        [[NSUserDefaults standardUserDefaults] setObject:selectedAgentID forKey:kASSelectedAgentKey];
    } else {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kASSelectedAgentKey];
    }
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (NSString *)relayURL {
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:kASRelayURLKey];
    return v ?: @"";
}

- (void)setRelayURL:(NSString *)relayURL {
    NSString *trimmed = [relayURL stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length > 0) {
        [[NSUserDefaults standardUserDefaults] setObject:trimmed forKey:kASRelayURLKey];
    } else {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kASRelayURLKey];
    }
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (BOOL)backgroundVoIPKeepAlive {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kASKeepAliveKey] == nil) return YES;
    return [ud boolForKey:kASKeepAliveKey];
}

- (void)setBackgroundVoIPKeepAlive:(BOOL)backgroundVoIPKeepAlive {
    [[NSUserDefaults standardUserDefaults] setBool:backgroundVoIPKeepAlive forKey:kASKeepAliveKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

#pragma mark - Paired Devices

- (NSArray *)pairedDevices {
    @synchronized(_devices) {
        return [_devices copy];
    }
}

- (ASPairedDevice *)deviceForAgentID:(NSString *)agentID {
    if (agentID.length == 0) return nil;
    @synchronized(_devices) {
        for (ASPairedDevice *d in _devices) {
            if ([d.agentID isEqualToString:agentID]) return d;
        }
    }
    return nil;
}

- (void)upsertPairedDevice:(ASPairedDevice *)device {
    if (device.agentID.length == 0) return;
    @synchronized(_devices) {
        NSUInteger idx = NSNotFound;
        for (NSUInteger i = 0; i < _devices.count; i++) {
            ASPairedDevice *existing = _devices[i];
            if ([existing.agentID isEqualToString:device.agentID]) {
                idx = i;
                break;
            }
        }
        if (idx != NSNotFound) {
            _devices[idx] = device;
        } else {
            [_devices addObject:device];
        }
        [self saveArchive:_devices named:@"paired_devices.dat"];
    }
}

- (void)removePairedDevice:(NSString *)agentID {
    if (agentID.length == 0) return;
    @synchronized(_devices) {
        for (NSInteger i = (NSInteger)_devices.count - 1; i >= 0; i--) {
            ASPairedDevice *d = _devices[(NSUInteger)i];
            if ([d.agentID isEqualToString:agentID]) {
                [_devices removeObjectAtIndex:(NSUInteger)i];
            }
        }
        [self saveArchive:_devices named:@"paired_devices.dat"];
    }
    if ([self.selectedAgentID isEqualToString:agentID]) {
        self.selectedAgentID = nil;
    }
}

#pragma mark - SMS

- (NSArray *)allSMSMessages {
    @synchronized(_smsMessages) {
        return [_smsMessages copy];
    }
}

- (NSArray *)smsThreads {
    NSArray *all = [self allSMSMessages];
    NSMutableDictionary *grouped = [NSMutableDictionary dictionary];
    for (ASSMSMessage *m in all) {
        NSString *key = m.sender.length > 0 ? m.sender : @"未知号码";
        NSMutableArray *list = grouped[key];
        if (!list) {
            list = [NSMutableArray array];
            grouped[key] = list;
        }
        [list addObject:m];
    }
    NSMutableArray *threads = [NSMutableArray array];
    for (NSString *sender in grouped) {
        NSArray *msgs = [grouped[sender] sortedArrayUsingComparator:^NSComparisonResult(ASSMSMessage *a, ASSMSMessage *b) {
            return [a.timestamp compare:b.timestamp];
        }];
        ASSMSMessage *latest = [msgs lastObject];
        [threads addObject:@{
            @"sender": sender,
            @"messages": msgs,
            @"latest": latest ?: [NSNull null]
        }];
    }
    [threads sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        ASSMSMessage *ma = a[@"latest"];
        ASSMSMessage *mb = b[@"latest"];
        if (![ma isKindOfClass:[ASSMSMessage class]]) return NSOrderedDescending;
        if (![mb isKindOfClass:[ASSMSMessage class]]) return NSOrderedAscending;
        return [mb.timestamp compare:ma.timestamp];
    }];
    return threads;
}

- (NSArray *)messagesForSender:(NSString *)sender {
    if (sender.length == 0) return @[];
    NSArray *all = [self allSMSMessages];
    NSMutableArray *out = [NSMutableArray array];
    for (ASSMSMessage *m in all) {
        if ([m.sender isEqualToString:sender]) [out addObject:m];
    }
    [out sortUsingComparator:^NSComparisonResult(ASSMSMessage *a, ASSMSMessage *b) {
        return [a.timestamp compare:b.timestamp];
    }];
    return out;
}

- (void)mergeIncomingSMSMessages:(NSArray *)messages {
    [self commitInbox:messages];
}

- (NSArray *)commitInbox:(NSArray *)messages {
    if (messages.count == 0) return @[];
    NSMutableArray *added = [NSMutableArray array];
    @synchronized(_smsMessages) {
        NSMutableDictionary *byKey = [NSMutableDictionary dictionary];
        NSMutableDictionary *byDelivery = [NSMutableDictionary dictionary];
        for (ASSMSMessage *m in _smsMessages) {
            byKey[m.uniqueKey] = m;
            if (m.deliveryID.length > 0) {
                byDelivery[[NSString stringWithFormat:@"%@:%@", m.sourceAgentID ?: @"", m.deliveryID]] = m;
            }
        }
        BOOL changed = NO;
        for (ASSMSMessage *m in messages) {
            NSString *key = m.uniqueKey;
            if ([_deletedSMSKeys containsObject:key]) continue;
            ASSMSMessage *existing = byKey[key];
            if (!existing && m.deliveryID.length > 0) {
                existing = byDelivery[[NSString stringWithFormat:@"%@:%@", m.sourceAgentID ?: @"", m.deliveryID]];
            }
            if (existing) {
                if (existing.simSlot.length == 0 && m.simSlot.length > 0) {
                    existing.simSlot = m.simSlot;
                    changed = YES;
                }
                if (existing.sender.length == 0 && m.sender.length > 0) {
                    existing.sender = m.sender;
                    changed = YES;
                }
                continue;
            }
            byKey[key] = m;
            if (m.deliveryID.length > 0) {
                byDelivery[[NSString stringWithFormat:@"%@:%@", m.sourceAgentID ?: @"", m.deliveryID]] = m;
            }
            [added addObject:m];
            changed = YES;
        }
        if (changed) {
            NSArray *sorted = [[byKey allValues] sortedArrayUsingComparator:^NSComparisonResult(ASSMSMessage *a, ASSMSMessage *b) {
                return [b.timestamp compare:a.timestamp];
            }];
            if (sorted.count > 1000) sorted = [sorted subarrayWithRange:NSMakeRange(0, 1000)];
            [_smsMessages setArray:sorted];
            [self saveArchive:_smsMessages named:@"sms_history.dat"];
        }
    }
    return added;
}

- (void)appendOutgoingSMSTo:(NSString *)recipient content:(NSString *)content agentID:(NSString *)agentID simSlot:(NSString *)simSlot {
    ASSMSMessage *m = [[ASSMSMessage alloc] init];
    m.sender = recipient ?: @"";
    m.content = content ?: @"";
    m.timestamp = [NSDate date];
    m.isOutgoing = YES;
    m.sourceAgentID = agentID;
    m.simSlot = simSlot;
    [self mergeIncomingSMSMessages:@[m]];
}

- (void)deleteSMSMessage:(ASSMSMessage *)message {
    if (!message) return;
    @synchronized(_smsMessages) {
        NSString *key = message.uniqueKey;
        [_deletedSMSKeys addObject:key];
        for (NSInteger i = (NSInteger)_smsMessages.count - 1; i >= 0; i--) {
            ASSMSMessage *m = _smsMessages[(NSUInteger)i];
            if ([m.uniqueKey isEqualToString:key]) {
                [_smsMessages removeObjectAtIndex:(NSUInteger)i];
            }
        }
        [self saveArchive:_smsMessages named:@"sms_history.dat"];
        [self saveArchive:_deletedSMSKeys named:@"sms_deleted.dat"];
    }
}

- (void)deleteSMSThreadForSender:(NSString *)sender {
    if (sender.length == 0) return;
    @synchronized(_smsMessages) {
        for (NSInteger i = (NSInteger)_smsMessages.count - 1; i >= 0; i--) {
            ASSMSMessage *m = _smsMessages[(NSUInteger)i];
            if ([m.sender isEqualToString:sender]) {
                [_deletedSMSKeys addObject:m.uniqueKey];
                [_smsMessages removeObjectAtIndex:(NSUInteger)i];
            }
        }
        [self saveArchive:_smsMessages named:@"sms_history.dat"];
        [self saveArchive:_deletedSMSKeys named:@"sms_deleted.dat"];
    }
}

#pragma mark - Call History

- (NSArray *)callHistory {
    @synchronized(_callHistory) {
        return [_callHistory copy];
    }
}

- (void)mergeCallRecords:(NSArray *)records {
    if (records.count == 0) return;
    @synchronized(_callHistory) {
        NSMutableDictionary *byID = [NSMutableDictionary dictionary];
        for (ASCallRecord *r in _callHistory) {
            if (r.callID.length > 0) byID[r.callID] = r;
        }
        for (ASCallRecord *r in records) {
            if (r.callID.length > 0) byID[r.callID] = r;
        }
        NSArray *sorted = [[byID allValues] sortedArrayUsingComparator:^NSComparisonResult(ASCallRecord *a, ASCallRecord *b) {
            return [b.startedAt compare:a.startedAt];
        }];
        if (sorted.count > 300) sorted = [sorted subarrayWithRange:NSMakeRange(0, 300)];
        [_callHistory setArray:sorted];
        [self saveArchive:_callHistory named:@"call_history.dat"];
    }
}

- (void)appendCallRecord:(ASCallRecord *)record {
    if (!record) return;
    [self mergeCallRecords:@[record]];
}

- (void)deleteCallRecordAtIndex:(NSUInteger)index {
    @synchronized(_callHistory) {
        if (index < _callHistory.count) {
            [_callHistory removeObjectAtIndex:index];
            [self saveArchive:_callHistory named:@"call_history.dat"];
        }
    }
}

@end
