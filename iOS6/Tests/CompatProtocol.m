#import "ASVoWLANAuth.h"
#import "ASVoWLANRoute.h"
#import "ASVoBLEProtocol.h"
#import "ASModels.h"
#import "ASCrypto.h"
#import <stdio.h>
#import <string.h>

extern int ASRunOfflineTests(void);
static int gFailed;

static void ASExpect(BOOL ok, const char *name) {
    if (ok) {
        printf("PASS %s\n", name);
    } else {
        printf("FAIL %s\n", name);
        gFailed++;
    }
}

static NSDictionary *ASTXT(NSDictionary *strings) {
    NSMutableDictionary *txt = [NSMutableDictionary dictionary];
    [strings enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        (void)stop;
        txt[key] = [value dataUsingEncoding:NSUTF8StringEncoding];
    }];
    return txt;
}

int main(int argc, char **argv) {
    (void)argc; (void)argv;
    @autoreleasepool {
        ASVoWLANCredential *cred = [[ASVoWLANCredential alloc] init];
        cred.secret = [ASCrypto randomBytes:32];

        NSData *v1 = [ASVoWLANAuth pcmHandshakeDataWithCredential:cred];
        NSString *v1Line = [[NSString alloc] initWithData:v1 encoding:NSUTF8StringEncoding];
        NSArray *v1Fields = [[v1Line stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]] componentsSeparatedByString:@" "];
        ASExpect([v1Line hasPrefix:@"AIRSIMVWL1 "] && [v1Line hasSuffix:@"\n"] && v1Fields.count == 4, "v1 handshake");

        NSData *v2 = [ASVoWLANAuth callHandshakeWithCredential:cred
                                                       agentID:@"agent-a"
                                                     backendID:@"backend-b"
                                                     androidID:@"android-c"];
        NSString *v2Line = [[NSString alloc] initWithData:v2 encoding:NSASCIIStringEncoding];
        NSArray *v2Fields = [[v2Line stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]] componentsSeparatedByString:@" "];
        NSData *binding = [ASCrypto base64Decode:v2Fields[4]];
        NSString *bindingText = [[NSString alloc] initWithData:binding encoding:NSUTF8StringEncoding];
        ASExpect([v2Line hasPrefix:@"AIRSIMVWL2 "] && v2Line.length <= 1024 && v2Fields.count == 5 &&
                 [bindingText isEqualToString:@"agent-a\nbackend-b\nandroid-c"], "v2 handshake");
        ASExpect([ASVoWLANAuth callHandshakeWithCredential:cred agentID:@"bad\nid" backendID:@"b" androidID:@"c"] == nil,
                 "v2 rejects control characters");

        NSString *nonce = nil;
        [ASVoWLANAuth signedHeadersForMethod:@"POST" path:@"/api/calls/dial" body:[NSData data] credential:cred outNonce:&nonce];
        NSString *op = @"11111111-1111-4111-8111-111111111111";
        NSString *android = @"telecom-1";
        NSString *backend = @"android-2";
        NSString *msg = [NSString stringWithFormat:@"AIRSIM-DIAL1\n%@\n%@\n%@\n%@", nonce, op, android, backend];
        NSString *proof = [ASCrypto base64URLEncode:[ASCrypto hmacSHA256:[msg dataUsingEncoding:NSUTF8StringEncoding] key:cred.secret]];
        NSDictionary *receipt = @{ @"operation_id": op, @"android_id": android, @"backend_id": backend, @"operation_proof": proof };
        ASExpect([ASVoWLANAuth verifyDialReceipt:receipt nonce:nonce operationID:op credential:cred], "dial receipt");
        NSMutableDictionary *forged = [receipt mutableCopy];
        forged[@"backend_id"] = @"other";
        ASExpect(![ASVoWLANAuth verifyDialReceipt:forged nonce:nonce operationID:op credential:cred], "forged dial receipt");

        NSString *healthMsg = [NSString stringWithFormat:@"AIRSIM-HEALTH1\n%@\n%@", nonce, @"agent-a"];
        NSString *health = [ASCrypto base64URLEncode:[ASCrypto hmacSHA256:[healthMsg dataUsingEncoding:NSUTF8StringEncoding] key:cred.secret]];
        ASExpect([ASVoWLANAuth verifyHealthProof:health nonce:nonce agentID:@"agent-a" credential:cred], "health proof");
        ASExpect(![ASVoWLANAuth verifyHealthProof:health nonce:nonce agentID:@"other" credential:cred], "health proof identity");

        NSData *reg = [@"{\"vowlan_secret\":\"x\"}" dataUsingEncoding:NSUTF8StringEncoding];
        NSString *ackMsg = [NSString stringWithFormat:@"AIRSIM-PAIR-ACK1\n%@\n%@\n%@\n%@",
                            @"sess", @"client", @"agent-a", [ASCrypto sha256Hex:reg]];
        NSString *ack = [ASCrypto base64URLEncode:[ASCrypto hmacSHA256:[ackMsg dataUsingEncoding:NSUTF8StringEncoding] key:cred.secret]];
        ASExpect([ASVoWLANAuth verifyPairingAcknowledgement:ack secret:cred.secret sessionID:@"sess"
                                                  clientKey:@"client" agentID:@"agent-a" registration:reg], "pairing ack");
        ASExpect(![ASVoWLANAuth verifyPairingAcknowledgement:ack secret:cred.secret sessionID:@"sess"
                                                   clientKey:@"client" agentID:@"other" registration:reg], "forged pairing ack");

        ASCallRecord *call = [ASCallRecord fromJSON:@{ @"state": @"active", @"number": @"10086" }];
        ASExpect(call.callID.length == 0, "call json does not invent id");
        call = [ASCallRecord fromJSON:@{ @"id": @"backend-1", @"android_id": @"and-1", @"state": @"active" }];
        ASExpect([call.callID isEqualToString:@"backend-1"] && [call.androidID isEqualToString:@"and-1"], "call json ids");

        ASSMSMessage *sms = [ASSMSMessage fromJSON:@{
            @"delivery_id": @"d1", @"sms_address": @"123", @"message": @"hello",
            @"received_at_ms": @(1700000000000), @"sim_slot": @"1"
        }];
        sms.sourceAgentID = @"agent-a";
        ASExpect([sms.sender isEqualToString:@"123"] && [sms.content isEqualToString:@"hello"] &&
                 [sms.simSlot isEqualToString:@"1"] && [sms.uniqueKey hasPrefix:@"delivery:agent-a:d1"], "sms aliases");

        NSArray *lan = [ASVoWLANRoute endpointsFromTXT:ASTXT(@{
            @"v": @"1", @"host": @"192.168.1.8", @"control_port": @"18775", @"pcm_port": @"18776",
            @"alt_host": @"100.64.1.2", @"alt_control_port": @"18775", @"alt_pcm_port": @"18776"
        })];
        ASExpect(lan.count == 2, "bonjour private endpoints");
        NSArray *publicTXT = [ASVoWLANRoute endpointsFromTXT:ASTXT(@{
            @"v": @"1", @"host": @"8.8.8.8", @"control_port": @"18775", @"pcm_port": @"18776"
        })];
        ASExpect(publicTXT.count == 0, "bonjour ignores public hosts");

        NSDictionary *body = @{ @"timestamp_ms": @(1700000000000ULL), @"request_id": @"req-1", @"number": @"1" };
        NSData *key = [ASCrypto randomBytes:32];
        NSData *packet = [ASVoBLEProtocol encodeControlEnvelopeWithCommand:@"dtmf"
                                                                   payload:body
                                                                 sessionID:@"session"
                                                                    callID:@"call-1"
                                                                generation:4
                                                                controlKey:key
                                                               timestampMs:1700000000000ULL];
        ASVoBLEControlEnvelope *env = [ASVoBLEProtocol decodeControlEnvelope:packet controlKey:key];
        NSDictionary *decoded = [NSJSONSerialization JSONObjectWithData:env.payload options:0 error:nil];
        ASExpect(env && [env.command isEqualToString:@"dtmf"] && [decoded[@"number"] isEqualToString:@"1"], "ble envelope");
        NSMutableData *tampered = [packet mutableCopy];
        uint8_t last = ((uint8_t *)tampered.mutableBytes)[tampered.length - 1] ^= 0xff;
        (void)last;
        ASExpect([ASVoBLEProtocol decodeControlEnvelope:tampered controlKey:key] == nil, "ble rejects bad tag");
        ASVoBLESessionKeys *keys = [ASVoBLEProtocol deriveSessionKeysWithPairingKey:key sessionID:@"session" callID:@"call-1" generation:4];
        NSData *scoped = [ASVoBLEProtocol encodeControlEnvelopeWithCommand:@"dtmf" payload:body sessionID:@"session" callID:@"call-1" generation:4 controlKey:keys.controlKey timestampMs:1700000000000ULL];
        ASExpect([ASVoBLEProtocol decodeControlEnvelope:scoped pairingKey:key sessionID:@"session"].generation == 4, "ble call-scoped session key");
        ASExpect(![ASVoBLEProtocol decodeControlEnvelope:scoped pairingKey:key sessionID:@"other"], "ble rejects wrong session");
        ASExpect(![ASVoBLEProtocol decodeControlEnvelope:packet pairingKey:key sessionID:@"session"], "ble rejects unscoped key");
        ASVoBLEMessageReassembler *reassembler = [ASVoBLEMessageReassembler new];
        NSArray *frags = [ASVoBLEProtocol fragmentMessage:scoped type:ASVoBLEMessageTypeControl messageID:77 chunkLimit:20];
        NSData *assembled = nil;
        ASVoBLEMessageType kind = 0;
        for (NSData *part in frags) assembled = [reassembler ingestFragment:part outType:&kind];
        ASExpect(frags.count > 1 && [assembled isEqual:scoped] && kind == ASVoBLEMessageTypeControl, "ble 20-byte control fragments");
        ASExpect(![ASVoWLANRoute permitsPlainHost:@"192.168.1.2\r\n"] && ![ASVoWLANRoute permitsPlainHost:@"127.0.0.1"] &&
                 [ASVoWLANRoute permitsPlainHost:@"100.127.1.2"], "manual host policy");
        NSData *silence = [NSMutableData dataWithLength:320];
        NSArray *audioFragments = [ASVoBLEProtocol encodeAudioFragmentsFromPCM:silence direction:ASVoBLEAudioDirectionDownlink
            streamID:1 sequence:7 timestamp:1120 mediaKey:keys.mediaKey chunkLimit:48];
        ASVoBLEAudioReassembler *audio = [ASVoBLEAudioReassembler new];
        NSData *decodedAudio = nil;
        for (NSData *fragment in audioFragments) decodedAudio = [audio ingestAudioFragment:fragment mediaKey:keys.mediaKey];
        ASExpect(audioFragments.count > 1 && [decodedAudio isEqual:silence], "ble authenticated downlink fragments");
        for (NSData *fragment in audioFragments) decodedAudio = [audio ingestAudioFragment:fragment mediaKey:keys.mediaKey];
        ASExpect(!decodedAudio, "ble rejects duplicate audio sequence");
        ASExpect(![ASVoBLEProtocol encodeAudioFragmentsFromPCM:silence direction:ASVoBLEAudioDirectionUplink
            streamID:1 sequence:8 timestamp:1280 mediaKey:keys.mediaKey chunkLimit:20], "ble respects fragment limit on small MTU");
        gFailed += ASRunOfflineTests();
    }
    printf(gFailed ? "FAILED %d\n" : "PASS: protocol compatibility\n", gFailed);
    return gFailed ? 1 : 0;
}
