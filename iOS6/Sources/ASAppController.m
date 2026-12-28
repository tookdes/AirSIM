#import "ASAppController.h"
#import "ASVoWLANClient.h"
#import "ASVoBLEController.h"
#import "ASCloudRelayClient.h"
#import "ASLocalHistoryStore.h"
#import "ASAudioEngine.h"
#import "ASContactStore.h"
#import <UIKit/UIKit.h>

NSString * const ASAppStateDidChangeNotification = @"ASAppStateDidChangeNotification";
NSString * const ASAppCallDidChangeNotification  = @"ASAppCallDidChangeNotification";
NSString * const ASAppSMSDidUpdateNotification   = @"ASAppSMSDidUpdateNotification";

@interface ASAppController () <ASVoWLANClientDelegate, ASVoBLEControllerDelegate, ASCloudRelayClientDelegate>
@property (nonatomic, readwrite) ASActiveTransport activeTransport;
@property (nonatomic, strong, readwrite) ASCallRecord *activeCall;
@property (nonatomic, readwrite) ASActiveTransport activeCallTransport;
@property (nonatomic, copy, readwrite) NSString *statusSummary;
@property (nonatomic) BOOL lanStarted;
@property (nonatomic) BOOL relayStarted;
@end

@implementation ASAppController

+ (instancetype)sharedController {
    static ASAppController *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[ASAppController alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _statusSummary = @"正在初始化…";
        [ASVoWLANClient sharedClient].delegate = self;
        [ASVoBLEController sharedController].delegate = self;
        [ASCloudRelayClient sharedClient].delegate = self;
    }
    return self;
}

- (void)startAllServices {
    [[ASContactStore sharedStore] refreshContactsWithCompletion:nil];
    [self refreshNow];
}

- (void)stopAllServices {
    self.lanStarted = self.relayStarted = NO;
    [[ASVoWLANClient sharedClient] stop];
    [[ASCloudRelayClient sharedClient] stopPolling];
    [[ASCloudRelayClient sharedClient] stopMediaSession];
    [[ASVoBLEController sharedController] disconnect];
    [self handleIncomingOrUpdatedCall:nil fromTransport:self.activeCallTransport];
}

- (void)refreshNow {
    ASConnectionMode mode = [ASLocalHistoryStore sharedStore].connectionMode;
    BOOL wantLAN = (mode != ASConnectionModeCloud && mode != ASConnectionModeVoBLE) || self.activeCallTransport == ASActiveTransportVoWLAN;
    BOOL wantRelay = mode == ASConnectionModeCloud || mode == ASConnectionModeAutomatic || self.activeCallTransport == ASActiveTransportCloud;
    if (wantLAN != self.lanStarted) {
        self.lanStarted = wantLAN;
        if (wantLAN) [[ASVoWLANClient sharedClient] start];
        else [[ASVoWLANClient sharedClient] stop];
    } else if (wantLAN) [[ASVoWLANClient sharedClient] probeNow];
    if (wantRelay != self.relayStarted) {
        self.relayStarted = wantRelay;
        if (wantRelay) [[ASCloudRelayClient sharedClient] startPolling];
        else [[ASCloudRelayClient sharedClient] stopPolling];
    } else if (wantRelay) [[ASCloudRelayClient sharedClient] refreshStatusNow];
    [self recomputeTransport];
}

- (void)performBackgroundKeepAliveTick {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self performBackgroundKeepAliveTick]; });
        return;
    }
    if (![ASLocalHistoryStore sharedStore].backgroundVoIPKeepAlive) return;
    if (self.lanStarted) [[ASVoWLANClient sharedClient] probeNow];
    if (self.relayStarted) [[ASCloudRelayClient sharedClient] refreshStatusNow];
}

#pragma mark - Transport Routing

- (NSString *)activeAgentID {
    NSString *selected = [ASLocalHistoryStore sharedStore].selectedAgentID;
    if (selected.length > 0) return selected;
    switch (self.activeTransport) {
        case ASActiveTransportVoWLAN: return [ASVoWLANClient sharedClient].activeAgentID;
        case ASActiveTransportVoBLE: return [ASVoBLEController sharedController].authenticatedIdentity;
        case ASActiveTransportCloud: return [[ASCloudRelayClient sharedClient] resolvedAgentID:nil];
        default: return nil;
    }
}

- (void)recomputeTransport {
    ASConnectionMode mode = [[ASLocalHistoryStore sharedStore] connectionMode];
    NSString *selected = [ASLocalHistoryStore sharedStore].selectedAgentID;
    ASVoWLANClient *lan = [ASVoWLANClient sharedClient];
    ASVoBLEController *ble = [ASVoBLEController sharedController];
    BOOL vowlan = lan.isOnline && (!selected.length || [selected isEqual:lan.activeAgentID]);
    BOOL voble = ble.isReady && ble.authenticatedIdentity.length && (!selected.length || [selected isEqual:ble.authenticatedIdentity]);
    BOOL cloud = [[ASCloudRelayClient sharedClient] resolvedAgentID:selected].length > 0;

    ASActiveTransport chosen = ASActiveTransportNone;
    switch (mode) {
        case ASConnectionModeVoWLAN:
            chosen = vowlan ? ASActiveTransportVoWLAN : ASActiveTransportNone;
            break;
        case ASConnectionModeVoBLE:
            chosen = voble ? ASActiveTransportVoBLE : ASActiveTransportNone;
            break;
        case ASConnectionModeCloud:
            chosen = cloud ? ASActiveTransportCloud : ASActiveTransportNone;
            break;
        case ASConnectionModeLocalDual:
            if (vowlan) chosen = ASActiveTransportVoWLAN;
            else if (voble) chosen = ASActiveTransportVoBLE;
            break;
        case ASConnectionModeAutomatic:
        default:
            if (vowlan) chosen = ASActiveTransportVoWLAN;
            else if (voble) chosen = ASActiveTransportVoBLE;
            else if (cloud) chosen = ASActiveTransportCloud;
            break;
    }

    self.activeTransport = chosen;
    if (chosen == ASActiveTransportVoWLAN) {
        ASVoWLANEndpoint *ep = [ASVoWLANClient sharedClient].activeEndpoint;
        self.statusSummary = [NSString stringWithFormat:@"已连接 VoWLAN%@ (%@)",
                              ep.usesTLS ? @" TLS" : @"", ep.host ?: @""];
    } else if (chosen == ASActiveTransportVoBLE) {
        self.statusSummary = @"已连接 VoBLE 近场蓝牙";
    } else if (chosen == ASActiveTransportCloud) {
        self.statusSummary = @"已连接云中继 (HTTPS + WSS)";
    } else {
        NSArray *devs = [[ASLocalHistoryStore sharedStore] pairedDevices];
        if (devs.count == 0) {
            self.statusSummary = @"未配对设备，请前往设置配对安卓机";
        } else {
            self.statusSummary = [NSString stringWithFormat:@"等待连接 (%@ 模式)", ASConnectionModeTitle(mode)];
        }
    }

    [[NSNotificationCenter defaultCenter] postNotificationName:ASAppStateDidChangeNotification object:self];
}

#pragma mark - Local Notifications (iOS 6 UILocalNotification)

- (void)postLocalNotificationTitle:(NSString *)body {
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) return;
    UILocalNotification *notif = [[UILocalNotification alloc] init];
    notif.alertBody = body;
    notif.soundName = UILocalNotificationDefaultSoundName;
    [[UIApplication sharedApplication] presentLocalNotificationNow:notif];
}

#pragma mark - Unified Call Handling

- (void)stopUnusedCallServices {
    ASConnectionMode mode = [ASLocalHistoryStore sharedStore].connectionMode;
    if (self.lanStarted && (mode == ASConnectionModeCloud || mode == ASConnectionModeVoBLE)) {
        self.lanStarted = NO;
        [[ASVoWLANClient sharedClient] stop];
    }
    if (self.relayStarted && mode != ASConnectionModeCloud && mode != ASConnectionModeAutomatic) {
        self.relayStarted = NO;
        [[ASCloudRelayClient sharedClient] stopPolling];
    }
}

- (void)handleIncomingOrUpdatedCall:(ASCallRecord *)call fromTransport:(ASActiveTransport)transport {
    if (!call) {
        if (self.activeCall && self.activeCallTransport == transport) {
            [[ASAudioEngine sharedEngine] stopTone];
            [[ASAudioEngine sharedEngine] stop];
            self.activeCall = nil;
            self.activeCallTransport = ASActiveTransportNone;
            [self stopUnusedCallServices];
            [[NSNotificationCenter defaultCenter] postNotificationName:ASAppCallDidChangeNotification object:self];
        }
        return;
    }

    if (self.activeCall && self.activeCallTransport != transport) return;
    if (self.activeCall.sourceAgentID.length && ![self.activeCall.sourceAgentID isEqual:call.sourceAgentID]) return;
    if (!self.activeCall && (transport != self.activeTransport || call.isTerminal)) return;
    if (self.activeCall && ![self.activeCall.callID isEqual:call.callID] &&
        (![self.activeCall.callID hasPrefix:@"out-"] || ![call.direction isEqual:@"outgoing"])) return;
    BOOL isNewIncoming = ([call.state isEqualToString:@"incoming"] && ![self.activeCall.callID isEqualToString:call.callID]);
    if ([call isTerminal]) {
        [[ASAudioEngine sharedEngine] stopTone];
        [[ASAudioEngine sharedEngine] stop];
        [[ASLocalHistoryStore sharedStore] appendCallRecord:call];
        self.activeCall = nil;
        self.activeCallTransport = ASActiveTransportNone;
        [self stopUnusedCallServices];
    } else {
        self.activeCall = call;
        self.activeCallTransport = transport;
        if ([call.state isEqualToString:@"incoming"]) {
            if (isNewIncoming) {
                [[ASAudioEngine sharedEngine] playIncomingRingtone];
                NSString *name = [[ASContactStore sharedStore] displayNameForNumber:call.number];
                [self postLocalNotificationTitle:[NSString stringWithFormat:@"AirSIM 来电: %@", name]];
            }
        } else if ([call.state isEqualToString:@"dialing"] || [call.state isEqualToString:@"alerting"]) {
            [[ASAudioEngine sharedEngine] playOutgoingWaitingTone];
        } else if ([call.state isEqualToString:@"active"]) {
            [[ASAudioEngine sharedEngine] stopTone];
            if (transport == ASActiveTransportVoWLAN) {
                [[ASVoWLANClient sharedClient] startPCMForCall:call];
            }
        }
    }

    [[NSNotificationCenter defaultCenter] postNotificationName:ASAppCallDidChangeNotification object:self];
}

- (void)dialNumber:(NSString *)number simAccount:(NSString *)simAccount completion:(void (^)(NSError *error))completion {
    NSString *clean = [number stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (clean.length == 0) {
        if (completion) completion([NSError errorWithDomain:@"com.airsim.ios6" code:-1
                                                   userInfo:@{NSLocalizedDescriptionKey: @"请输入电话号码"}]);
        return;
    }

    if (self.activeCall) {
        if (completion) completion([NSError errorWithDomain:@"com.airsim.ios6" code:-3 userInfo:@{NSLocalizedDescriptionKey:@"已有通话正在进行"}]);
        return;
    }
    ASActiveTransport tr = self.activeTransport;
    if (tr == ASActiveTransportNone) {
        if (completion) completion([NSError errorWithDomain:@"com.airsim.ios6" code:-2
                                                   userInfo:@{NSLocalizedDescriptionKey: @"当前无可用通道，请检查配对或网络"}]);
        return;
    }

    ASCallRecord *localCall = [[ASCallRecord alloc] init];
    localCall.callID = [@"out-" stringByAppendingString:[[NSUUID UUID] UUIDString]];
    localCall.direction = @"outgoing";
    localCall.state = @"dialing";
    localCall.number = clean;
    localCall.startedAt = [NSDate date];
    localCall.sourceAgentID = tr == ASActiveTransportVoWLAN ? [ASVoWLANClient sharedClient].activeAgentID :
        (tr == ASActiveTransportVoBLE ? [ASVoBLEController sharedController].authenticatedIdentity :
         [[ASCloudRelayClient sharedClient] resolvedAgentID:[ASLocalHistoryStore sharedStore].selectedAgentID]);

    if (tr == ASActiveTransportVoWLAN) {
        [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportVoWLAN];
        [[ASVoWLANClient sharedClient] dialNumber:clean localID:localCall.callID simAccount:simAccount completion:^(NSError *error) {
            if (error && self.activeCall == localCall) {
                localCall.state = @"ended";
                [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportVoWLAN];
            }
            if (completion) completion(error);
        }];
    } else if (tr == ASActiveTransportVoBLE) {
        [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportVoBLE];
        [[ASVoBLEController sharedController] dialNumber:clean localID:localCall.callID simAccount:simAccount completion:^(NSError *error) {
            if (error && self.activeCall == localCall) {
                localCall.state = @"ended";
                [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportVoBLE];
            }
            if (completion) completion(error);
        }];
    } else if (tr == ASActiveTransportCloud) {
        [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportCloud];
        NSString *aid = localCall.sourceAgentID;
        [[ASCloudRelayClient sharedClient] dialNumber:clean targetAgentID:aid simAccount:simAccount completion:^(ASCloudCallInfo *callInfo, NSError *error) {
            if (error && self.activeCall == localCall) {
                localCall.state = @"ended";
                [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportCloud];
            } else if (callInfo && self.activeCall == localCall) {
                localCall.callID = callInfo.callID;
                localCall.state = @"dialing";
                [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportCloud];
            }
            if (completion) completion(error);
        }];
    }
}

- (void)answerActiveCallWithCompletion:(void (^)(NSError *error))completion {
    if (!self.activeCall) { if (completion) completion(nil); return; }
    [[ASAudioEngine sharedEngine] stopTone];
    NSString *cid = self.activeCall.callID;
    ASActiveTransport tr = self.activeCallTransport;

    void (^done)(NSError *) = ^(NSError *error) {
        if (error && self.activeCallTransport == tr && [self.activeCall.callID isEqual:cid] && [self.activeCall.state isEqual:@"incoming"]) {
            [[ASAudioEngine sharedEngine] playIncomingRingtone];
        }
        if (completion) completion(error);
    };
    if (tr == ASActiveTransportVoWLAN) {
        [[ASVoWLANClient sharedClient] answerCall:cid completion:done];
    } else if (tr == ASActiveTransportVoBLE) {
        [[ASVoBLEController sharedController] answerCall:cid completion:done];
    } else if (tr == ASActiveTransportCloud) {
        ASCloudCallInfo *ci = [ASCloudRelayClient sharedClient].activeCall;
        [[ASCloudRelayClient sharedClient] performCallAction:@"answer" callInfo:ci completion:done];
    }
}

- (void)rejectActiveCallWithCompletion:(void (^)(NSError *error))completion {
    [self finishActiveCallRejecting:YES completion:completion];
}

- (void)hangupActiveCallWithCompletion:(void (^)(NSError *error))completion {
    [self finishActiveCallRejecting:NO completion:completion];
}

- (void)finishActiveCallRejecting:(BOOL)reject completion:(void (^)(NSError *error))completion {
    ASCallRecord *original = self.activeCall;
    if (!original) { if (completion) completion(nil); return; }
    NSString *cid = original.callID;
    ASActiveTransport tr = self.activeCallTransport;
    void (^done)(NSError *) = ^(NSError *error) {
        if (!error && self.activeCallTransport == tr && [self.activeCall.callID isEqual:cid]) {
            self.activeCall.state = @"ended";
            [self handleIncomingOrUpdatedCall:self.activeCall fromTransport:tr];
        }
        if (completion) completion(error);
    };
    if (tr == ASActiveTransportVoWLAN) {
        if (reject) [[ASVoWLANClient sharedClient] rejectCall:cid completion:done];
        else [[ASVoWLANClient sharedClient] hangupCall:cid completion:done];
    } else if (tr == ASActiveTransportVoBLE) {
        if (reject) [[ASVoBLEController sharedController] rejectCall:cid completion:done];
        else [[ASVoBLEController sharedController] hangupCall:cid completion:done];
    } else if (tr == ASActiveTransportCloud) {
        ASCloudCallInfo *ci = [ASCloudRelayClient sharedClient].activeCall;
        [[ASCloudRelayClient sharedClient] performCallAction:reject ? @"reject" : @"end" callInfo:ci completion:done];
    }
}

- (void)sendDTMF:(NSString *)digit completion:(void (^)(NSError *error))completion {
    if (!self.activeCall) { if (completion) completion(nil); return; }
    NSString *cid = self.activeCall.callID;
    ASActiveTransport tr = self.activeCallTransport;
    if (tr == ASActiveTransportVoWLAN) {
        [[ASVoWLANClient sharedClient] sendDTMF:digit callID:cid completion:completion];
    } else if (tr == ASActiveTransportVoBLE) {
        [[ASVoBLEController sharedController] sendDTMF:digit callID:cid completion:completion];
    } else if (tr == ASActiveTransportCloud) {
        [[ASCloudRelayClient sharedClient] sendDTMF:digit targetAgentID:self.activeCall.sourceAgentID completion:completion];
    }
}

#pragma mark - Unified SMS

- (void)sendSMSTo:(NSString *)number message:(NSString *)message simAccount:(NSString *)simAccount completion:(void (^)(NSError *error))completion {
    NSString *cleanNum = [number stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *cleanMsg = [message stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (cleanNum.length == 0 || cleanMsg.length == 0) {
        if (completion) completion([NSError errorWithDomain:@"com.airsim.ios6" code:-1
                                                   userInfo:@{NSLocalizedDescriptionKey: @"收件人和短信内容不能为空"}]);
        return;
    }

    ASActiveTransport tr = self.activeTransport;
    NSString *aid = tr == ASActiveTransportVoWLAN ? [ASVoWLANClient sharedClient].activeAgentID :
        (tr == ASActiveTransportVoBLE ? [ASVoBLEController sharedController].authenticatedIdentity :
         [[ASCloudRelayClient sharedClient] resolvedAgentID:[ASLocalHistoryStore sharedStore].selectedAgentID]);
    ASPairedDevice *device = [[ASLocalHistoryStore sharedStore] deviceForAgentID:aid];
    ASSIMSlot *chosenSlot = nil;
    if (simAccount.length > 0) {
        NSUInteger matchCount = 0;
        for (ASSIMSlot *slot in device.simSlots) {
            if ([slot.slotID isEqualToString:simAccount]) {
                chosenSlot = slot;
                matchCount++;
            }
        }
        if (matchCount != 1) {
            if (completion) completion([NSError errorWithDomain:@"com.airsim.ios6" code:-3
                                                       userInfo:@{NSLocalizedDescriptionKey: @"发送卡已变化，请重新选择"}]);
            return;
        }
    }
    void (^done)(NSError *) = ^(NSError *err) {
        if (!err) {
            BOOL saved = [[ASLocalHistoryStore sharedStore] appendOutgoingSMSTo:cleanNum content:cleanMsg agentID:aid slot:chosenSlot];
            if (!saved) {
                // The network send succeeded. Do not leave the UI offering a retry.
                [[[UIAlertView alloc] initWithTitle:@"短信已发送" message:@"本机副本未能保存，请检查存储空间，勿重复发送。"
                    delegate:nil cancelButtonTitle:@"确定" otherButtonTitles:nil] show];
            }
            [[NSNotificationCenter defaultCenter] postNotificationName:ASAppSMSDidUpdateNotification object:self];
        }
        if (completion) completion(err);
    };

    if (tr == ASActiveTransportVoWLAN) {
        [[ASVoWLANClient sharedClient] sendSMSTo:cleanNum message:cleanMsg simAccount:simAccount completion:done];
    } else if (tr == ASActiveTransportVoBLE) {
        [[ASVoBLEController sharedController] sendSMSTo:cleanNum text:cleanMsg simAccount:simAccount completion:done];
    } else if (tr == ASActiveTransportCloud) {
        [[ASCloudRelayClient sharedClient] sendSMSTo:cleanNum message:cleanMsg targetAgentID:aid simAccount:simAccount completion:done];
    } else {
        done([NSError errorWithDomain:@"com.airsim.ios6" code:-2
                             userInfo:@{NSLocalizedDescriptionKey: @"当前无可用通道发送短信"}]);
    }
}

#pragma mark - Delegate Callbacks

- (void)vowlanClient:(ASVoWLANClient *)client didUpdateOnline:(BOOL)online agentID:(NSString *)agentID {
    (void)client; (void)online; (void)agentID;
    [self recomputeTransport];
}

- (void)vowlanClient:(ASVoWLANClient *)client didReceiveCallStatus:(ASCallRecord *)activeCall history:(NSArray *)history {
    (void)client;
    if (history.count > 0) {
        [[ASLocalHistoryStore sharedStore] mergeCallRecords:history];
    }
    [self handleIncomingOrUpdatedCall:activeCall fromTransport:ASActiveTransportVoWLAN];
}

- (void)vowlanClient:(ASVoWLANClient *)client didReceiveSMSMessages:(NSArray *)messages {
    (void)client;
    if (messages.count == 0) return;
    ASSMSMessage *latest = [messages lastObject];
    NSString *name = [[ASContactStore sharedStore] displayNameForNumber:latest.sender];
    [self postLocalNotificationTitle:[NSString stringWithFormat:@"%@: %@", name, latest.content ?: @""]];
    [[NSNotificationCenter defaultCenter] postNotificationName:ASAppSMSDidUpdateNotification object:self];
}

- (void)vobleController:(ASVoBLEController *)controller didUpdateStatusText:(NSString *)statusText ready:(BOOL)ready {
    (void)controller; (void)statusText; (void)ready;
    [self recomputeTransport];
}

- (void)vobleController:(ASVoBLEController *)controller didReceiveCallStatus:(ASCallRecord *)call {
    (void)controller;
    [self handleIncomingOrUpdatedCall:call fromTransport:ASActiveTransportVoBLE];
}

- (void)vobleController:(ASVoBLEController *)controller didReceiveSMS:(ASSMSMessage *)sms {
    (void)controller;
    ASConnectionMode mode = [ASLocalHistoryStore sharedStore].connectionMode;
    NSString *selected = [ASLocalHistoryStore sharedStore].selectedAgentID;
    if (mode == ASConnectionModeCloud || mode == ASConnectionModeVoWLAN || (selected.length && ![selected isEqual:sms.sourceAgentID])) return;
    if (sms && [[[ASLocalHistoryStore sharedStore] commitInbox:@[sms]] count]) {
        NSString *name = [[ASContactStore sharedStore] displayNameForNumber:sms.sender];
        [self postLocalNotificationTitle:[NSString stringWithFormat:@"%@: %@", name, sms.content ?: @""]];
        [[NSNotificationCenter defaultCenter] postNotificationName:ASAppSMSDidUpdateNotification object:self];
    }
}

- (void)vobleController:(ASVoBLEController *)controller didUpdateSIMSlots:(NSArray *)slots forAgentID:(NSString *)agentID {
    (void)controller;
    ASPairedDevice *device = [[ASLocalHistoryStore sharedStore] deviceForAgentID:agentID];
    if (!device) return;
    device.simSlots = slots;
    [[NSNotificationCenter defaultCenter] postNotificationName:ASAppStateDidChangeNotification object:self];
}

- (void)cloudRelayClient:(ASCloudRelayClient *)client didUpdateOnline:(BOOL)online statusText:(NSString *)statusText {
    (void)client; (void)online; (void)statusText;
    [self recomputeTransport];
}

- (void)cloudRelayClient:(ASCloudRelayClient *)client didUpdateCallState:(NSString *)state callInfo:(ASCloudCallInfo *)callInfo {
    if (!callInfo || client.activeCall != callInfo) return;
    ASCallRecord *rec = [[ASCallRecord alloc] init];
    rec.sourceAgentID = callInfo.agentID;
    rec.startedAt = self.activeCall.startedAt ?: [NSDate date];
    rec.callID = callInfo.callID;
    rec.number = callInfo.number;
    rec.direction = callInfo.isOutgoing ? @"outgoing" : @"incoming";
    rec.state = state;
    [self handleIncomingOrUpdatedCall:rec fromTransport:ASActiveTransportCloud];
}

- (void)cloudRelayClient:(ASCloudRelayClient *)client didEndCloudCall:(ASCloudCallInfo *)callInfo error:(NSError *)error {
    (void)client; (void)callInfo; (void)error;
    if (self.activeCallTransport == ASActiveTransportCloud && [self.activeCall.callID isEqual:callInfo.callID] &&
        (!client.activeCall || client.activeCall == callInfo)) {
        self.activeCall.state = @"ended";
        [self handleIncomingOrUpdatedCall:self.activeCall fromTransport:ASActiveTransportCloud];
    }
}

@end
