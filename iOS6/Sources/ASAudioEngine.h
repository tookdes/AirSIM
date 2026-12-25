#import <Foundation/Foundation.h>

typedef void (^ASAudioUplinkBlock)(NSData *pcm320);

/// Full-duplex 8 kHz mono 16-bit LE PCM audio engine built on iOS 6 native
/// AudioToolbox VoiceProcessingIO (hardware AEC) + AVAudioSession.
@interface ASAudioEngine : NSObject

+ (instancetype)sharedEngine;

@property (nonatomic, readonly) BOOL isRunning;
@property (nonatomic, assign) BOOL muted;
@property (nonatomic, assign) BOOL speakerEnabled;
@property (nonatomic, readonly) uint64_t uplinkBytes;
@property (nonatomic, readonly) uint64_t downlinkBytes;

- (BOOL)startWithUplinkHandler:(ASAudioUplinkBlock)uplinkHandler error:(NSError **)error;
- (void)enqueueDownlinkPCM:(NSData *)pcm16LE;
- (void)stop;

// Synthesized ringtone / waiting tone
- (void)playIncomingRingtone;
- (void)playOutgoingWaitingTone;
- (void)stopTone;

@end
