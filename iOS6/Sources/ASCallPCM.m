#import "ASCallPCM.h"
#import "ASVoWLANAuth.h"
#import "ASAudioEngine.h"
#import <string.h>

@interface ASCallPCM () {
    ASVoWLANRoute *_route;
    NSString *_backendID;
    NSString *_androidID;
    NSMutableArray *_outbound;
    BOOL _ownsAudio;
}
@property (atomic, readwrite) BOOL connected;
@property (atomic, readwrite) BOOL finished;
@property (atomic) BOOL cancelled;
@end

@implementation ASCallPCM

- (instancetype)initWithRoute:(ASVoWLANRoute *)route call:(ASCallRecord *)call {
    self = [super init];
    if (!self) return nil;
    if (![route.agentID isEqualToString:call.sourceAgentID] || call.callID.length == 0 || call.isTerminal) {
        return nil;
    }
    if (route.scopedPCM) {
        if (![call.state isEqualToString:@"active"] || call.androidID.length == 0) return nil;
    }
    _route = route;
    _backendID = [call.callID copy];
    _androidID = [call.androidID copy];
    _outbound = [NSMutableArray array];
    return self;
}

- (BOOL)matchesCall:(ASCallRecord *)call {
    return [_route.agentID isEqualToString:call.sourceAgentID] &&
        [_backendID isEqualToString:call.callID] &&
        (!_route.scopedPCM || [_androidID isEqualToString:call.androidID]);
}

- (void)cancel {
    @synchronized (_outbound) {
        self.cancelled = YES;
        self.connected = NO;
        [_outbound removeAllObjects];
    }
    // Start and stop the shared hardware on the same thread as call ownership.
    void (^stop)(void) = ^{
        if (self->_ownsAudio) {
            self->_ownsAudio = NO;
            [[ASAudioEngine sharedEngine] stop];
        }
    };
    if ([NSThread isMainThread]) stop();
    else dispatch_sync(dispatch_get_main_queue(), stop);
}

- (BOOL)open:(ASTLSStream *)stream {
    ASVoWLANEndpoint *ep = _route.endpoint;
    if (![stream connectToHost:ep.host port:ep.pcmPort useTLS:ep.usesTLS timeout:8 error:nil] || self.cancelled) {
        return NO;
    }
    NSData *line = _route.scopedPCM
        ? [ASVoWLANAuth callHandshakeWithCredential:_route.credential
                                            agentID:_route.agentID
                                          backendID:_backendID
                                          androidID:_androidID]
        : [ASVoWLANAuth pcmHandshakeDataWithCredential:_route.credential];
    if (line.length == 0 || ![stream writeAllData:line error:nil]) return NO;
    uint8_t ack[11];
    NSTimeInterval until = [NSProcessInfo processInfo].systemUptime + 5;
    for (NSUInteger got = 0; got < sizeof(ack); ) {
        NSTimeInterval left = until - [NSProcessInfo processInfo].systemUptime;
        if (self.cancelled || left <= 0) return NO;
        NSInteger n = [stream readBytes:ack + got maxLength:sizeof(ack) - got timeout:left error:nil];
        if (n <= 0) return NO;
        got += (NSUInteger)n;
    }
    return memcmp(ack, "AIRSIMREADY", sizeof(ack)) == 0;
}

- (void)queueFrame:(NSData *)frame {
    @synchronized (_outbound) {
        if (!self.connected || self.cancelled) return;
        if (_outbound.count >= 5) [_outbound removeObjectAtIndex:0];
        [_outbound addObject:frame];
    }
}

- (void)pump:(ASTLSStream *)stream {
    uint8_t buf[1280];
    NSTimeInterval lastRead = [NSProcessInfo processInfo].systemUptime;
    while (!self.cancelled) @autoreleasepool {
        NSData *frame = nil;
        @synchronized (_outbound) {
            if (_outbound.count > 0) {
                frame = _outbound[0];
                [_outbound removeObjectAtIndex:0];
            }
        }
        if (frame && (self.cancelled || ![stream writeAllData:frame error:nil])) break;
        NSInteger ready = [stream waitForInput:0.01];
        if (ready < 0) break;
        if (ready == 0) {
            if (_route.scopedPCM && [NSProcessInfo processInfo].systemUptime - lastRead > 5) break;
            continue;
        }
        NSInteger n = [stream readBytes:buf maxLength:sizeof(buf) timeout:2 error:nil];
        if (n <= 0 || self.cancelled) break;
        lastRead = [NSProcessInfo processInfo].systemUptime;
        @synchronized (_outbound) {
            if (self.cancelled) break;
            [[ASAudioEngine sharedEngine] enqueueDownlinkPCM:[NSData dataWithBytes:buf length:(NSUInteger)n]];
        }
    }
}

- (void)run {
    NSTimeInterval deadline = 0;
    for (int attempt = 0; attempt <= 3 && !self.cancelled; attempt++) @autoreleasepool {
        if (attempt > 0) {
            if (!_route.scopedPCM) break;
            [NSThread sleepForTimeInterval:0.25 * (1 << (attempt - 1))];
            if (self.cancelled || [NSProcessInfo processInfo].systemUptime >= deadline) break;
            if (![_route confirmActiveBackend:_backendID androidID:_androidID]) continue;
            if (self.cancelled || [NSProcessInfo processInfo].systemUptime >= deadline) break;
        }
        ASTLSStream *stream = [[ASTLSStream alloc] init];
        BOOL opened = [self open:stream] && !self.cancelled &&
            (deadline == 0 || [NSProcessInfo processInfo].systemUptime < deadline);
        if (opened) {
            dispatch_sync(dispatch_get_main_queue(), ^{
                if (self.cancelled) return;
                if (!self->_ownsAudio) {
                    __weak ASCallPCM *weakSession = self;
                    self->_ownsAudio = [[ASAudioEngine sharedEngine] startWithUplinkHandler:^(NSData *frame) {
                        [weakSession queueFrame:frame];
                    } error:nil];
                }
                self.connected = self->_ownsAudio;
            });
            if (self.connected) {
                [self pump:stream];
            } else {
                [stream close];
                break;
            }
        }
        self.connected = NO;
        @synchronized (_outbound) {
            [_outbound removeAllObjects];
        }
        [stream close];
        if (deadline == 0) deadline = [NSProcessInfo processInfo].systemUptime + 12;
    }
    [self cancel];
    self.finished = YES;
}

@end
