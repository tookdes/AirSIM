// Offline regression tests. Never instantiate the microphone or the real store.
#import "ASLocalHistoryStore.h"
#import "ASVoWLANClient.h"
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
