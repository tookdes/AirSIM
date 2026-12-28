// Offline regression tests. Never instantiate the microphone or the real store.
#import "ASLocalHistoryStore.h"
#import "ASVoWLANClient.h"
#import "ASSamsungPairingClient.h"
#import "ASCallPCM.h"
#import "ASAudioEngine.h"
#import "ASPrivateFile.h"
#import <stdio.h>

@interface ASTLSHTTPClient (TestParsing)
+ (ASHTTPResponse *)parseResponse:(NSData *)data readError:(NSError *)failure error:(NSError **)error;
@end
@interface ASWebSocketClient (TestParsing)
+ (BOOL)validUpgrade:(NSString *)header key:(NSString *)key;
@end
@interface ASVoWLANClient (TestSnapshots)
- (void)consumeSnapshot:(NSDictionary *)snapshot;
@end

// Test targets deliberately do not link the real audio implementations.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wobjc-property-implementation"
@implementation ASAudioEngine
+ (instancetype)sharedEngine { return nil; }
@end
@implementation ASCallPCM
- (instancetype)initWithRoute:(ASVoWLANRoute *)route call:(ASCallRecord *)call { abort(); }
@end
#pragma clang diagnostic pop

static NSString *root;
@interface ASOfflineStore : ASLocalHistoryStore
@property (nonatomic) BOOL failWrite;
@end
@implementation ASOfflineStore
- (NSString *)storeDirectory {
    return self.failWrite ? [root stringByAppendingPathComponent:@"missing"] : root;
}
@end

@interface ASOfflineObserver : NSObject <ASVoWLANClientDelegate>
@property (nonatomic, strong) ASCallRecord *lastCall;
@end
@implementation ASOfflineObserver
- (void)vowlanClient:(ASVoWLANClient *)client didReceiveCallStatus:(ASCallRecord *)call history:(NSArray *)history {
    self.lastCall = call;
}
@end

static ASHTTPResponse *ASParse(NSString *wire) {
    return [ASTLSHTTPClient parseResponse:[wire dataUsingEncoding:NSUTF8StringEncoding] readError:nil error:NULL];
}

static int failures;
static void check(BOOL ok, const char *name) {
    if (!ok) failures++;
    printf("%s %s\n", ok ? "PASS" : "FAIL", name);
}

int ASRunOfflineTests(void) {
    check(ASPositiveReceipt(@{@"dialing":@YES, @"deduplicated":@NO}, @"dialing"), "accept new dial");
    check(!ASPositiveReceipt(@{@"dialing":@YES, @"deduplicated":@YES}, @"dialing"), "no ownership of duplicate dial");
    check(!ASPositiveReceipt(@{@"dialing":@YES, @"deduplicated":@"false"}, @"dialing"), "reject malformed deduplication flag");
    check(!ASPositiveReceipt(@{@"answered":@1}, @"answered"), "integer is not boolean confirmation");
    check(!ASPositiveReceipt(@{@"sent":@YES, @"success":@NO}, @"sent"), "reject conflicting receipt");
    check(ASSMSAckReceipt(@{@"accepted":@YES}) && ASSMSAckReceipt(@{@"acknowledged":@0}), "standalone and idempotent AVF ACK");
    check(!ASSMSAckReceipt(@{@"acknowledged":@NO}) && !ASSMSAckReceipt(@{@"acknowledged":@(-1)}), "reject invalid ACK counts");
    check(ASParse(@"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}").body.length == 2, "exact length");
    check(!ASParse(@"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n{}"), "reject truncated length");
    check(!ASParse(@"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}"), "reject duplicate lengths");
    NSString *chunks = @"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    check(ASParse([chunks stringByAppendingString:@"2;foo=bar\r\n{}\r\n0\r\n\r\n"]).body.length == 2, "chunk extensions");
    for (NSString *bad in @[@"2\r\n{}\r\n", @"2\r\n{}\r\n0\r\n", @"fffffffffffffffff\r\nx\r\n", @"g\r\n\r\n", @"2\r\n{}xx0\r\n\r\n"]) {
        check(!ASParse([chunks stringByAppendingString:bad]), "reject invalid chunk framing");
    }
    NSString *upgrade = @"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";
    check([ASWebSocketClient validUpgrade:upgrade key:@"dGhlIHNhbXBsZSBub25jZQ=="], "RFC 6455 handshake");
    check(![ASWebSocketClient validUpgrade:upgrade key:@"wrong"], "reject WebSocket response to a different request");

    root = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtPath:root withIntermediateDirectories:NO attributes:nil error:NULL]) return failures + 1;
    ASOfflineStore *store = [ASOfflineStore new];
    ASSMSMessage *a = [ASSMSMessage fromJSON:@{@"delivery_id":@"1", @"message":@"offline", @"sender":@"test"}];
    ASSMSMessage *b = [ASSMSMessage fromJSON:@{@"delivery_id":@"1", @"message":@"offline", @"sender":@"test"}];
    a.sourceAgentID = @"device-a";
    b.sourceAgentID = @"device-b";
    NSArray *ack = nil;
    store.failWrite = YES;
    check(![store commitInbox:@[a] acknowledgedIDs:&ack] && !ack.count && !store.allSMSMessages.count, "write failure cannot ACK");
    store.failWrite = NO;
    check([store commitInbox:@[a, a] acknowledgedIDs:&ack].count == 1 && ack.count == 1, "duplicate delivery persisted once");
    check([store commitInbox:@[b] acknowledgedIDs:&ack].count == 1 && ack.count == 1, "delivery IDs scoped to device");
    NSString *history = [root stringByAppendingPathComponent:@"sms_history.dat"];
    check([fm attributesOfItemAtPath:history error:NULL].filePosixPermissions == 0600, "private SMS permissions");
    store = [ASOfflineStore new];
    check(store.allSMSMessages.count == 2 && ![store commitInbox:@[a] acknowledgedIDs:&ack].count && ack.count == 1, "reload and retry ACK");
    NSData *beforeDelete = [NSData dataWithContentsOfFile:history];
    store.failWrite = YES;
    check(![store deleteSMSMessage:a] && store.allSMSMessages.count == 2, "failed tombstone preserves inbox");
    check(![store appendOutgoingSMSTo:@"test" content:@"offline" agentID:@"device-a" simSlot:nil], "outgoing save failure propagates");
    store.failWrite = NO;
    check([store deleteSMSMessage:a], "durable tombstone");
    check(ASWritePrivateFile(beforeDelete, history), "simulate interruption before history compaction");
    store = [ASOfflineStore new];
    check(![store commitInbox:@[a] acknowledgedIDs:&ack].count && ack.count == 1 && store.allSMSMessages.count == 1, "deleted SMS not resurrected");
    NSData *invalid = [@"unreadable" dataUsingEncoding:NSUTF8StringEncoding];
    check(ASWritePrivateFile(invalid, history), "prepare unreadable archive");
    store = [ASOfflineStore new];
    check(![store commitInbox:@[b] acknowledgedIDs:&ack] && !ack.count && [[NSData dataWithContentsOfFile:history] isEqual:invalid], "unreadable history preserved without ACK");

    // Line-aware SMS metadata, conflict guards, and pairing 409 error
    NSError *pair409 = [ASSamsungPairingClient errorForClaimStatusCode:409];
    check(pair409.code == 409 && [pair409.localizedDescription rangeOfString:@"通话"].location != NSNotFound, "pairing 409 reports call in progress");

    NSArray *slots = [ASSIMSlot slotsFromJSONArray:@[
        @{@"id":@"acct-1", @"label":@"SIM 1 · 移动", @"number":@"+86 13800138000", @"slot_index":@0, @"sub_id":@10, @"carrier_name":@"中国移动"},
        @{@"id":@"acct-2", @"label":@"SIM 2 · 联通", @"number":@"18600186000", @"slot_index":@1, @"sub_id":@20, @"carrier_name":@"中国联通"},
        @{@"id":@"acct-bad", @"label":@"BAD", @"slot_index":@YES, @"sub_id":@YES}
    ]];
    ASSIMSlot *s1 = slots[0], *s2 = slots[1], *sBad = slots[2];
    check(slots.count == 3 && s1.slotIndex == 0 && s1.subID == 10 && [[s1 canonicalSlotTitle] isEqual:@"SIM 1"] &&
          sBad.slotIndex == -1 && sBad.subID == -1, "sim slot metadata and boolean guard");

    ASSMSMessage *rich = [ASSMSMessage fromJSON:@{
        @"delivery_id":@"line-1", @"sender":@"10010", @"content":@"hi",
        @"sim_slot":@"SIM 2", @"sim_sub_id":@20, @"sim_number":@"18600186000", @"sim_carrier":@"中国联通"
    }];
    rich.sourceAgentID = @"agent-1";
    ASSMSMessage *malformedLine = [ASSMSMessage fromJSON:@{
        @"delivery_id":@"line-2", @"sender":@"10086", @"content":@"hey",
        @"sim_slot":@"SIM 1", @"sim_sub_id":@YES, @"sim_number":@"bad", @"sim_carrier":@"\n"
    }];
    malformedLine.sourceAgentID = @"agent-1";
    check([[rich simLineLabel] isEqual:@"SIM 2 · 中国联通"] && [rich.simSubID isEqual:@20] &&
          !malformedLine.simSubID && !malformedLine.simNumber && !malformedLine.simCarrier, "sms line metadata parsing");

    NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:rich];
    ASSMSMessage *unarchived = [NSKeyedUnarchiver unarchiveObjectWithData:archived];
    check([unarchived.simSubID isEqual:@20] && [unarchived.simNumber isEqual:@"18600186000"] &&
          [unarchived.simCarrier isEqual:@"中国联通"], "sms line metadata NSCoding roundtrip");

    [fm removeItemAtPath:history error:NULL];
    store = [ASOfflineStore new];
    ASSMSMessage *sparse = [ASSMSMessage fromJSON:@{@"delivery_id":@"enrich-1", @"sender":@"10010", @"content":@"one", @"sim_slot":@"SIM 2"}];
    sparse.sourceAgentID = @"agent-1";
    check([store commitInbox:@[sparse]].count == 1, "store sparse sms");
    ASSMSMessage *enriched = [ASSMSMessage fromJSON:@{
        @"delivery_id":@"enrich-1", @"sender":@"10010", @"content":@"one",
        @"sim_slot":@"SIM 2", @"sim_sub_id":@20, @"sim_number":@"+8618600186000", @"sim_carrier":@"中国联通"
    }];
    enriched.sourceAgentID = @"agent-1";
    [store commitInbox:@[enriched]];
    ASSMSMessage *storedMsg = [store messagesForSender:@"10010"][0];
    check([storedMsg.simSubID isEqual:@20] && [storedMsg.simCarrier isEqual:@"中国联通"], "enrich line metadata on same delivery");
    check([store suggestedSIMSlotForSender:@"10010" agentID:@"agent-1" candidates:@[s1, s2]] == s2, "suggest reply SIM by line metadata");
    check(![store suggestedSIMSlotForSender:@"10010" agentID:@"other-agent" candidates:@[s1, s2]], "do not suggest SIM across agents");

    ASSMSMessage *legacySlot = [ASSMSMessage fromJSON:@{@"delivery_id":@"legacy-1", @"sender":@"10086", @"content":@"two", @"sim_slot":@"SIM 1"}];
    legacySlot.sourceAgentID = @"agent-1";
    [store commitInbox:@[legacySlot]];
    check([store suggestedSIMSlotForSender:@"10086" agentID:@"agent-1" candidates:@[s1, s2]] == s1, "suggest legacy slot-only reply SIM");

    ASSMSMessage *conflict = [ASSMSMessage fromJSON:@{
        @"delivery_id":@"conflict-1", @"sender":@"95555", @"content":@"three",
        @"sim_slot":@"SIM 1", @"sim_sub_id":@20
    }];
    conflict.sourceAgentID = @"agent-1";
    [store commitInbox:@[conflict]];
    check(![store suggestedSIMSlotForSender:@"95555" agentID:@"agent-1" candidates:@[s1, s2]], "refuse conflicting sub_id vs slot");
    check([store appendOutgoingSMSTo:@"95588" content:@"sent" agentID:@"agent-1" slot:s2] &&
          [[[store messagesForSender:@"95588"][0] simLineLabel] isEqual:@"SIM 2 · 中国联通"], "outgoing SMS stores chosen SIM metadata");

    [fm removeItemAtPath:root error:NULL];
    root = nil;

    ASVoWLANClient *client = [ASVoWLANClient new];
    ASOfflineObserver *observer = [ASOfflineObserver new];
    client.delegate = observer;
    NSDictionary *active = @{@"id":@"1", @"android_id":@"a", @"state":@"active", @"direction":@"incoming"};
    NSDictionary *ring = @{@"id":@"1", @"android_id":@"a", @"state":@"incoming", @"direction":@"incoming"};
    [client consumeSnapshot:@{@"active":active}];
    check(!observer.lastCall, "do not take over Android calls");
    [client consumeSnapshot:@{@"active":ring}];
    check([observer.lastCall.callID isEqual:@"1"], "present ringing call");
    [client consumeSnapshot:@{@"active":active}];
    check(!observer.lastCall, "release when answered elsewhere");
    [client consumeSnapshot:@{@"active":ring}];
    check(!observer.lastCall, "ignore stale ringing call");
    [client consumeSnapshot:@{@"active":@{@"id":@"2", @"state":@"incoming"}}];
    [client consumeSnapshot:@{@"history":@[]}];
    check([observer.lastCall.callID isEqual:@"2"], "missing active field is not a hangup");
    [client consumeSnapshot:@{@"active":[NSNull null]}];
    check(!observer.lastCall, "explicit null ends call");
    return failures;
}
