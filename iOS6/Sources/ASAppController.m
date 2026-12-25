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
    [[ASVoWLANClient sharedClient] start];
    [[ASCloudRelayClient sharedClient] startPolling];
    [self recomputeTransport];
}

- (void)stopAllServices {
    [[ASVoWLANClient sharedClient] stop];
    [[ASCloudRelayClient sharedClient] stopPolling];
}

- (void)refreshNow {
    [[ASVoWLANClient sharedClient] probeNow];
    [[ASCloudRelayClient sharedClient] refreshStatusNow];
    [self recomputeTransport];
}

- (void)performBackgroundKeepAliveTick {
    [[ASVoWLANClient sharedClient] probeNow];
    [[ASCloudRelayClient sharedClient] refreshStatusNow];
}

#pragma mark - Transport Routing

- (void)recomputeTransport {
    ASConnectionMode mode = [[ASLocalHistoryStore sharedStore] connectionMode];
    BOOL vowlan = [ASVoWLANClient sharedClient].isOnline;
    BOOL voble  = [ASVoBLEController sharedController].isReady;
    BOOL cloud  = [ASCloudRelayClient sharedClient].isOnline;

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

- (void)handleIncomingOrUpdatedCall:(ASCallRecord *)call fromTransport:(ASActiveTransport)transport {
    if (!call) {
        if (self.activeCall && self.activeCallTransport == transport) {
            [[ASAudioEngine sharedEngine] stopTone];
            [[ASAudioEngine sharedEngine] stop];
            self.activeCall = nil;
            self.activeCallTransport = ASActiveTransportNone;
            [[NSNotificationCenter defaultCenter] postNotificationName:ASAppCallDidChangeNotification object:self];
        }
        return;
    }

    BOOL isNewIncoming = ([call.state isEqualToString:@"incoming"] && ![self.activeCall.callID isEqualToString:call.callID]);
    if ([call isTerminal]) {
        [[ASAudioEngine sharedEngine] stopTone];
        [[ASAudioEngine sharedEngine] stop];
        [[ASLocalHistoryStore sharedStore] appendCallRecord:call];
        self.activeCall = nil;
        self.activeCallTransport = ASActiveTransportNone;
    } else {
        self.activeCall = call;
        self.activeCallTransport = transport;
        if ([call.state isEqualToString:@"incoming"]) {
            [[ASAudioEngine sharedEngine] playIncomingRingtone];
            if (isNewIncoming) {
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

    ASActiveTransport tr = self.activeTransport;
    if (tr == ASActiveTransportNone) {
        if (completion) completion([NSError errorWithDomain:@"com.airsim.ios6" code:-2
                                                   userInfo:@{NSLocalizedDescriptionKey: @"当前无可用通道，请检查配对或网络"}]);
        return;
    }

    ASCallRecord *localCall = [[ASCallRecord alloc] init];
    localCall.callID = [NSString stringWithFormat:@"out-%lld", (long long)[[NSDate date] timeIntervalSince1970]];
    localCall.direction = @"outgoing";
    localCall.state = @"dialing";
    localCall.number = clean;
    localCall.startedAt = [NSDate date];
    localCall.sourceAgentID = [[ASLocalHistoryStore sharedStore] selectedAgentID];

    if (tr == ASActiveTransportVoWLAN) {
        [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportVoWLAN];
        [[ASVoWLANClient sharedClient] dialNumber:clean simAccount:simAccount completion:^(NSError *error) {
            if (error) {
                localCall.state = @"ended";
                [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportVoWLAN];
            } else {
                [[ASVoWLANClient sharedClient] startPCMForCall:localCall];
            }
            if (completion) completion(error);
        }];
    } else if (tr == ASActiveTransportVoBLE) {
        [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportVoBLE];
        [[ASVoBLEController sharedController] dialNumber:clean completion:^(NSError *error) {
            if (error) {
                localCall.state = @"ended";
                [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportVoBLE];
            }
            if (completion) completion(error);
        }];
    } else if (tr == ASActiveTransportCloud) {
        [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportCloud];
        NSString *aid = [[ASLocalHistoryStore sharedStore] selectedAgentID];
        [[ASCloudRelayClient sharedClient] dialNumber:clean targetAgentID:aid simAccount:simAccount completion:^(ASCloudCallInfo *callInfo, NSError *error) {
            if (error) {
                localCall.state = @"ended";
                [self handleIncomingOrUpdatedCall:localCall fromTransport:ASActiveTransportCloud];
            } else if (callInfo) {
                localCall.callID = callInfo.callID;
                localCall.state = @"active";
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

    if (tr == ASActiveTransportVoWLAN) {
        [[ASVoWLANClient sharedClient] answerCall:cid completion:^(NSError *error) {
            if (!error) [[ASVoWLANClient sharedClient] startPCMForCall:self.activeCall];
            if (completion) completion(error);
        }];
    } else if (tr == ASActiveTransportVoBLE) {
        [[ASVoBLEController sharedController] answerCall:cid completion:completion];
    } else if (tr == ASActiveTransportCloud) {
        ASCloudCallInfo *ci = [ASCloudRelayClient sharedClient].activeCall;
        [[ASCloudRelayClient sharedClient] performCallAction:@"answer" callInfo:ci completion:completion];
    }
}

- (void)rejectActiveCallWithCompletion:(void (^)(NSError *error))completion {
    if (!self.activeCall) { if (completion) completion(nil); return; }
    [[ASAudioEngine sharedEngine] stopTone];
    NSString *cid = self.activeCall.callID;
    ASActiveTransport tr = self.activeCallTransport;
    self.activeCall.state = @"ended";
    [self handleIncomingOrUpdatedCall:self.activeCall fromTransport:tr];

    if (tr == ASActiveTransportVoWLAN) {
        [[ASVoWLANClient sharedClient] rejectCall:cid completion:completion];
    } else if (tr == ASActiveTransportVoBLE) {
        [[ASVoBLEController sharedController] rejectCall:cid completion:completion];
    } else if (tr == ASActiveTransportCloud) {
        ASCloudCallInfo *ci = [ASCloudRelayClient sharedClient].activeCall;
        [[ASCloudRelayClient sharedClient] performCallAction:@"reject" callInfo:ci completion:completion];
    }
}

- (void)hangupActiveCallWithCompletion:(void (^)(NSError *error))completion {
    if (!self.activeCall) { if (completion) completion(nil); return; }
    [[ASAudioEngine sharedEngine] stopTone];
    NSString *cid = self.activeCall.callID;
    ASActiveTransport tr = self.activeCallTransport;
    self.activeCall.state = @"ended";
    [self handleIncomingOrUpdatedCall:self.activeCall fromTransport:tr];

    if (tr == ASActiveTransportVoWLAN) {
        [[ASVoWLANClient sharedClient] hangupCall:cid completion:completion];
    } else if (tr == ASActiveTransportVoBLE) {
        [[ASVoBLEController sharedController] hangupCall:cid completion:completion];
    } else if (tr == ASActiveTransportCloud) {
        ASCloudCallInfo *ci = [ASCloudRelayClient sharedClient].activeCall;
        [[ASCloudRelayClient sharedClient] performCallAction:@"end" callInfo:ci completion:completion];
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
    NSString *aid = [[ASLocalHistoryStore sharedStore] selectedAgentID];
    void (^done)(NSError *) = ^(NSError *err) {
        if (!err) {
            [[ASLocalHistoryStore sharedStore] appendOutgoingSMSTo:cleanNum content:cleanMsg agentID:aid simSlot:simAccount];
            [[NSNotificationCenter defaultCenter] postNotificationName:ASAppSMSDidUpdateNotification object:self];
        }
        if (completion) completion(err);
    };

    if (tr == ASActiveTransportVoWLAN) {
        [[ASVoWLANClient sharedClient] sendSMSTo:cleanNum message:cleanMsg simAccount:simAccount completion:done];
    } else if (tr == ASActiveTransportVoBLE) {
        [[ASVoBLEController sharedController] sendSMSTo:cleanNum text:cleanMsg completion:done];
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
    if (sms) {
        [[ASLocalHistoryStore sharedStore] mergeIncomingSMSMessages:@[sms]];
        NSString *name = [[ASContactStore sharedStore] displayNameForNumber:sms.sender];
        [self postLocalNotificationTitle:[NSString stringWithFormat:@"%@: %@", name, sms.content ?: @""]];
        [[NSNotificationCenter defaultCenter] postNotificationName:ASAppSMSDidUpdateNotification object:self];
    }
}

- (void)cloudRelayClient:(ASCloudRelayClient *)client didUpdateOnline:(BOOL)online statusText:(NSString *)statusText {
    (void)client; (void)online; (void)statusText;
    [self recomputeTransport];
}

- (void)cloudRelayClient:(ASCloudRelayClient *)client didUpdateCallState:(NSString *)state callInfo:(ASCloudCallInfo *)callInfo {
    (void)client;
    if (!callInfo) return;
    ASCallRecord *rec = self.activeCall ?: [[ASCallRecord alloc] init];
    rec.callID = callInfo.callID;
    rec.number = callInfo.number;
    rec.direction = callInfo.isOutgoing ? @"outgoing" : @"incoming";
    rec.state = state;
    [self handleIncomingOrUpdatedCall:rec fromTransport:ASActiveTransportCloud];
}

- (void)cloudRelayClient:(ASCloudRelayClient *)client didEndCloudCall:(ASCloudCallInfo *)callInfo error:(NSError *)error {
    (void)client; (void)callInfo; (void)error;
    if (self.activeCall && self.activeCallTransport == ASActiveTransportCloud) {
        self.activeCall.state = @"ended";
        [self handleIncomingOrUpdatedCall:self.activeCall fromTransport:ASActiveTransportCloud];
    }
}

@end
