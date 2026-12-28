#import "ASLocalHistoryStore.h"
#import "ASPrivateFile.h"

static NSString *const kASModeKey           = @"airsim.ios6.connection_mode";
static NSString *const kASSelectedAgentKey  = @"airsim.ios6.selected_agent_id";
static NSString *const kASRelayURLKey       = @"airsim.ios6.relay_url";
static NSString *const kASKeepAliveKey      = @"airsim.ios6.voip_keepalive";

@interface ASLocalHistoryStore () {
    NSMutableArray *_devices;
    NSMutableArray *_smsMessages;
    NSMutableSet *_deletedSMSKeys;
    NSMutableArray *_callHistory;
    NSMutableSet *_unreadable;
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
        _unreadable = [NSMutableSet set];
        _devices = [self loadArchiveNamed:@"paired_devices.dat" defaultClass:[NSMutableArray class]];
        _smsMessages = [self loadArchiveNamed:@"sms_history.dat" defaultClass:[NSMutableArray class]];
        _deletedSMSKeys = [self loadArchiveNamed:@"sms_deleted.dat" defaultClass:[NSMutableSet class]];
        // Tombstones are committed first. An interruption before history is
        // compacted must never bring a deliberately deleted message back.
        if (_deletedSMSKeys.count) {
            [_smsMessages filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(ASSMSMessage *item, NSDictionary *bindings) {
                (void)bindings;
                return ![_deletedSMSKeys containsObject:item.uniqueKey];
            }]];
        }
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
    BOOL valid = (cls == [NSMutableArray class] && [obj isKindOfClass:[NSArray class]]) ||
                 (cls == [NSMutableSet class] && [obj isKindOfClass:[NSSet class]]);
    if (valid) {
        Class itemClass = [filename isEqual:@"paired_devices.dat"] ? [ASPairedDevice class] :
            ([filename isEqual:@"sms_history.dat"] ? [ASSMSMessage class] :
            ([filename isEqual:@"call_history.dat"] ? [ASCallRecord class] : [NSString class]));
        for (id item in obj) if (![item isKindOfClass:itemClass]) { valid = NO; break; }
    }
    if (valid) return [obj mutableCopy];
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) [_unreadable addObject:filename];
    return [[cls alloc] init];
}

- (BOOL)saveArchive:(id)obj named:(NSString *)filename {
    NSString *path = [[self storeDirectory] stringByAppendingPathComponent:filename];
    if ([_unreadable containsObject:filename]) return NO;
    __block BOOL saved = NO;
    dispatch_sync(_ioQueue, ^{
        @try {
            NSData *data = [NSKeyedArchiver archivedDataWithRootObject:obj];
            saved = ASWritePrivateFile(data, path);
        } @catch (NSException *exception) { saved = NO; }
    });
    return saved;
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

- (BOOL)upsertPairedDevice:(ASPairedDevice *)device {
    if (device.agentID.length == 0) return NO;
    @synchronized(_devices) {
        NSUInteger idx = NSNotFound;
        for (NSUInteger i = 0; i < _devices.count; i++) {
            ASPairedDevice *existing = _devices[i];
            if ([existing.agentID isEqualToString:device.agentID]) {
                idx = i;
                break;
            }
        }
        NSMutableArray *updated = [_devices mutableCopy];
        if (idx != NSNotFound) updated[idx] = device;
        else [updated addObject:device];
        if (![self saveArchive:updated named:@"paired_devices.dat"]) return NO;
        [_devices setArray:updated];
        return YES;
    }
}

- (BOOL)removePairedDevice:(NSString *)agentID {
    if (agentID.length == 0) return NO;
    @synchronized(_devices) {
        NSMutableArray *updated = [_devices mutableCopy];
        for (ASPairedDevice *d in _devices) {
            if ([d.agentID isEqualToString:agentID]) [updated removeObject:d];
        }
        if (![self saveArchive:updated named:@"paired_devices.dat"]) return NO;
        [_devices setArray:updated];
    }
    if ([self.selectedAgentID isEqualToString:agentID]) self.selectedAgentID = nil;
    return YES;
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
    return [self commitInbox:messages acknowledgedIDs:NULL];
}

static BOOL ASSMSLinesConflict(ASSMSMessage *a, ASSMSMessage *b) {
    if (a.simSubID && b.simSubID && ![a.simSubID isEqual:b.simSubID]) return YES;
    NSString *numA = [ASSMSMessage lineNumberKey:a.simNumber];
    NSString *numB = [ASSMSMessage lineNumberKey:b.simNumber];
    if (numA && numB && ![numA isEqualToString:numB]) return YES;
    NSString *slotA = [ASSMSMessage canonicalSIMSlot:a.simSlot];
    NSString *slotB = [ASSMSMessage canonicalSIMSlot:b.simSlot];
    if (slotA && slotB && ![slotA isEqualToString:slotB]) return YES;
    return NO;
}

- (NSArray *)commitInbox:(NSArray *)messages acknowledgedIDs:(NSArray **)ids {
    if (ids) *ids = @[];
    if (messages.count == 0) return @[];
    if ([_unreadable containsObject:@"sms_history.dat"] || [_unreadable containsObject:@"sms_deleted.dat"]) return nil;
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
                if (!ASSMSLinesConflict(existing, m)) {
                    if (existing.simSlot.length == 0 && m.simSlot.length > 0) {
                        existing.simSlot = m.simSlot;
                        changed = YES;
                    }
                    if (!existing.simSubID && m.simSubID) {
                        existing.simSubID = m.simSubID;
                        changed = YES;
                    }
                    if (existing.simNumber.length == 0 && m.simNumber.length > 0) {
                        existing.simNumber = m.simNumber;
                        changed = YES;
                    }
                    if (existing.simCarrier.length == 0 && m.simCarrier.length > 0) {
                        existing.simCarrier = m.simCarrier;
                        changed = YES;
                    }
                }
                if ((existing.sender.length == 0 || [existing.sender isEqual:@"未知号码"]) && m.sender.length > 0 && ![existing.sender isEqual:m.sender]) {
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
            if (![self saveArchive:sorted named:@"sms_history.dat"]) return nil;
            [_smsMessages setArray:sorted];
            [added filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id item, NSDictionary *bindings) {
                (void)bindings;
                return [sorted containsObject:item];
            }]];
        }
        if (ids) {
            // Recheck disk even for duplicates: a previous save or deletion may have failed.
            if (!changed && ![self saveArchive:_smsMessages named:@"sms_history.dat"]) return nil;
            if (_deletedSMSKeys.count && ![self saveArchive:_deletedSMSKeys named:@"sms_deleted.dat"]) return nil;
            NSMutableSet *retained = [NSMutableSet setWithSet:_deletedSMSKeys];
            for (ASSMSMessage *item in _smsMessages) [retained addObject:item.uniqueKey];
            NSMutableSet *ack = [NSMutableSet set];
            for (ASSMSMessage *item in messages) {
                if (item.deliveryID.length && [retained containsObject:item.uniqueKey]) [ack addObject:item.deliveryID];
            }
            *ids = [ack allObjects];
        }
    }
    return added;
}

- (BOOL)appendOutgoingSMSTo:(NSString *)recipient content:(NSString *)content agentID:(NSString *)agentID simSlot:(NSString *)simSlot {
    ASSMSMessage *m = [[ASSMSMessage alloc] init];
    m.deliveryID = [@"local-" stringByAppendingString:[[NSUUID UUID] UUIDString]];
    m.sender = recipient ?: @"";
    m.content = content ?: @"";
    m.timestamp = [NSDate date];
    m.isOutgoing = YES;
    m.sourceAgentID = agentID;
    m.simSlot = simSlot;
    return [self commitInbox:@[m]].count == 1;
}

- (BOOL)appendOutgoingSMSTo:(NSString *)recipient content:(NSString *)content agentID:(NSString *)agentID slot:(ASSIMSlot *)slot {
    if (!slot) {
        return [self appendOutgoingSMSTo:recipient content:content agentID:agentID simSlot:nil];
    }
    ASSMSMessage *m = [[ASSMSMessage alloc] init];
    m.deliveryID = [@"local-" stringByAppendingString:[[NSUUID UUID] UUIDString]];
    m.sender = recipient ?: @"";
    m.content = content ?: @"";
    m.timestamp = [NSDate date];
    m.isOutgoing = YES;
    m.sourceAgentID = agentID;
    m.simSlot = [slot canonicalSlotTitle] ?: slot.label;
    if (slot.subID >= 0 && slot.subID < INT32_MAX) m.simSubID = @(slot.subID);
    NSString *num = [slot.number stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([ASSMSMessage lineNumberKey:num]) m.simNumber = num;
    NSString *carrier = [slot.carrierName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (carrier.length > 0) m.simCarrier = carrier;
    return [self commitInbox:@[m]].count == 1;
}

- (ASSIMSlot *)suggestedSIMSlotForSender:(NSString *)sender agentID:(NSString *)agentID candidates:(NSArray *)slots {
    if (sender.length == 0 || agentID.length == 0 || slots.count == 0) return nil;
    ASSMSMessage *latest = nil;
    for (ASSMSMessage *m in [self messagesForSender:sender]) {
        if (![m.sourceAgentID isEqualToString:agentID]) continue;
        if (!latest || [m.timestamp compare:latest.timestamp] != NSOrderedAscending) {
            latest = m;
        }
    }
    if (!latest) return nil;
    NSString *msgNum = [ASSMSMessage lineNumberKey:latest.simNumber];
    NSNumber *msgSub = latest.simSubID;
    NSString *msgSlot = [ASSMSMessage canonicalSIMSlot:latest.simSlot];
    NSMutableArray *validCandidates = [NSMutableArray array];
    for (ASSIMSlot *slot in slots) {
        if ([slot isKindOfClass:[ASSIMSlot class]] && slot.slotID.length > 0) {
            [validCandidates addObject:slot];
        }
    }
    NSMutableArray *matches = [NSMutableArray array];
    for (ASSIMSlot *slot in validCandidates) {
        NSString *liveNum = [ASSMSMessage lineNumberKey:slot.number];
        if (msgNum && liveNum && ![msgNum isEqualToString:liveNum]) continue;
        NSNumber *liveSub = (slot.subID >= 0 && slot.subID < INT32_MAX) ? @(slot.subID) : nil;
        if (msgSub && liveSub && ![msgSub isEqual:liveSub]) continue;
        if (msgSub || msgNum) {
            if ((msgSub && liveSub && [msgSub isEqual:liveSub]) ||
                (msgNum && liveNum && [msgNum isEqualToString:liveNum])) {
                [matches addObject:slot];
            }
        } else if (msgSlot && [msgSlot isEqualToString:[slot canonicalSlotTitle]]) {
            [matches addObject:slot];
        }
    }
    if (matches.count != 1) return nil;
    ASSIMSlot *only = matches[0];
    NSUInteger idCount = 0;
    for (ASSIMSlot *slot in validCandidates) {
        if ([slot.slotID isEqualToString:only.slotID]) idCount++;
    }
    return idCount == 1 ? only : nil;
}

- (BOOL)deleteSMSMatching:(BOOL (^)(ASSMSMessage *))matches {
    @synchronized(_smsMessages) {
        if ([_unreadable containsObject:@"sms_history.dat"]) return NO;
        NSMutableSet *deleted = [_deletedSMSKeys mutableCopy];
        NSMutableArray *kept = [NSMutableArray array];
        for (ASSMSMessage *m in _smsMessages) {
            if (matches(m)) [deleted addObject:m.uniqueKey];
            else [kept addObject:m];
        }
        if (kept.count == _smsMessages.count) return YES;
        if (![self saveArchive:deleted named:@"sms_deleted.dat"]) return NO;
        [_deletedSMSKeys setSet:deleted];
        [_smsMessages setArray:kept];
        return [self saveArchive:kept named:@"sms_history.dat"];
    }
}

- (BOOL)deleteSMSMessage:(ASSMSMessage *)message {
    NSString *key = message.uniqueKey;
    return key.length && [self deleteSMSMatching:^BOOL(ASSMSMessage *m) { return [m.uniqueKey isEqual:key]; }];
}

- (BOOL)deleteSMSThreadForSender:(NSString *)sender {
    return sender.length && [self deleteSMSMatching:^BOOL(ASSMSMessage *m) { return [m.sender isEqual:sender]; }];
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
        for (ASCallRecord *r in [_callHistory arrayByAddingObjectsFromArray:records]) {
            if (r.callID.length > 0) byID[@[r.sourceAgentID ?: @"", r.callID]] = r;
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
