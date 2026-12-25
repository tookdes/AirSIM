#import "ASAudioEngine.h"
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <libkern/OSAtomic.h>
#import <math.h>

// Simple thread-safe ring buffer for 8kHz mono 16-bit LE PCM (20ms = 320 bytes).
#define AS_RING_CAPACITY (320 * 24) // 480ms max buffer

typedef struct {
    uint8_t buffer[AS_RING_CAPACITY];
    volatile int32_t readPos;
    volatile int32_t writePos;
    volatile int32_t count;
} ASPCMRingBuffer;

@interface ASAudioEngine () {
@public
    AudioUnit _voiceUnit;
    BOOL _running;
    BOOL _muted;
    BOOL _speakerEnabled;
    ASAudioUplinkBlock _uplinkHandler;
    ASPCMRingBuffer _downlinkRing;
    NSMutableData *_uplinkAccum;
    dispatch_queue_t _uplinkQueue;
    uint64_t _uplinkBytes;
    uint64_t _downlinkBytes;
    AVAudioPlayer *_tonePlayer;
}
@end

static void ASRingReset(ASPCMRingBuffer *r) {
    r->readPos = 0;
    r->writePos = 0;
    r->count = 0;
}

static void ASRingWrite(ASPCMRingBuffer *r, const uint8_t *data, int32_t len) {
    if (len <= 0) return;
    // If overflow, drop oldest frames to keep latency low
    if (len >= AS_RING_CAPACITY) {
        data += (len - AS_RING_CAPACITY);
        len = AS_RING_CAPACITY;
        r->readPos = 0;
        r->writePos = 0;
        r->count = 0;
    }
    int32_t freeSpace = AS_RING_CAPACITY - r->count;
    if (len > freeSpace) {
        int32_t drop = len - freeSpace;
        r->readPos = (r->readPos + drop) % AS_RING_CAPACITY;
        OSAtomicAdd32(-drop, &r->count);
    }
    int32_t first = AS_RING_CAPACITY - r->writePos;
    if (first > len) first = len;
    memcpy(r->buffer + r->writePos, data, (size_t)first);
    if (len > first) {
        memcpy(r->buffer, data + first, (size_t)(len - first));
    }
    r->writePos = (r->writePos + len) % AS_RING_CAPACITY;
    OSAtomicAdd32(len, &r->count);
}

static int32_t ASRingRead(ASPCMRingBuffer *r, uint8_t *outBuf, int32_t len) {
    int32_t avail = r->count;
    if (avail <= 0) return 0;
    int32_t toRead = len < avail ? len : avail;
    int32_t first = AS_RING_CAPACITY - r->readPos;
    if (first > toRead) first = toRead;
    memcpy(outBuf, r->buffer + r->readPos, (size_t)first);
    if (toRead > first) {
        memcpy(outBuf + first, r->buffer, (size_t)(toRead - first));
    }
    r->readPos = (r->readPos + toRead) % AS_RING_CAPACITY;
    OSAtomicAdd32(-toRead, &r->count);
    return toRead;
}

static OSStatus ASPlaybackCallback(void *inRefCon,
                                   AudioUnitRenderActionFlags *ioActionFlags,
                                   const AudioTimeStamp *inTimeStamp,
                                   UInt32 inBusNumber,
                                   UInt32 inNumberFrames,
                                   AudioBufferList *ioData) {
    (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber; (void)inNumberFrames;
    ASAudioEngine *engine = (__bridge ASAudioEngine *)inRefCon;
    for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
        AudioBuffer *ab = &ioData->mBuffers[i];
        int32_t got = ASRingRead(&engine->_downlinkRing, (uint8_t *)ab->mData, (int32_t)ab->mDataByteSize);
        if (got < (int32_t)ab->mDataByteSize) {
            memset((uint8_t *)ab->mData + got, 0, (size_t)((int32_t)ab->mDataByteSize - got));
        }
    }
    return noErr;
}

static OSStatus ASCaptureCallback(void *inRefCon,
                                  AudioUnitRenderActionFlags *ioActionFlags,
                                  const AudioTimeStamp *inTimeStamp,
                                  UInt32 inBusNumber,
                                  UInt32 inNumberFrames,
                                  AudioBufferList *ioData) {
    (void)ioData;
    ASAudioEngine *engine = (__bridge ASAudioEngine *)inRefCon;
    if (!engine->_running || !engine->_voiceUnit) return noErr;

    UInt32 byteSize = inNumberFrames * 2; // 8kHz mono int16
    uint8_t stackBuf[2048];
    uint8_t *buf = byteSize <= sizeof(stackBuf) ? stackBuf : (uint8_t *)malloc(byteSize);
    if (!buf) return noErr;

    AudioBufferList abl;
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = 1;
    abl.mBuffers[0].mDataByteSize = byteSize;
    abl.mBuffers[0].mData = buf;

    OSStatus status = AudioUnitRender(engine->_voiceUnit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl);
    if (status == noErr && abl.mBuffers[0].mDataByteSize > 0) {
        if (engine->_muted) {
            memset(buf, 0, abl.mBuffers[0].mDataByteSize);
        }
        NSData *captured = [NSData dataWithBytes:buf length:abl.mBuffers[0].mDataByteSize];
        dispatch_async(engine->_uplinkQueue, ^{
            if (!engine->_running) return;
            [engine->_uplinkAccum appendData:captured];
            while (engine->_uplinkAccum.length >= 320) {
                NSData *frame = [engine->_uplinkAccum subdataWithRange:NSMakeRange(0, 320)];
                [engine->_uplinkAccum replaceBytesInRange:NSMakeRange(0, 320) withBytes:NULL length:0];
                engine->_uplinkBytes += 320;
                if (engine->_uplinkHandler) {
                    engine->_uplinkHandler(frame);
                }
            }
        });
    }

    if (buf != stackBuf) free(buf);
    return noErr;
}

@implementation ASAudioEngine

+ (instancetype)sharedEngine {
    static ASAudioEngine *s = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s = [[ASAudioEngine alloc] init];
    });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _uplinkQueue = dispatch_queue_create("com.airsim.ios6.audio.uplink", DISPATCH_QUEUE_SERIAL);
        _uplinkAccum = [NSMutableData data];
        ASRingReset(&_downlinkRing);
    }
    return self;
}

- (BOOL)isRunning { return _running; }
- (uint64_t)uplinkBytes { return _uplinkBytes; }
- (uint64_t)downlinkBytes { return _downlinkBytes; }

- (void)setMuted:(BOOL)muted {
    _muted = muted;
}

- (BOOL)muted { return _muted; }

- (void)setSpeakerEnabled:(BOOL)speakerEnabled {
    _speakerEnabled = speakerEnabled;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionPortOverride port = speakerEnabled ? AVAudioSessionPortOverrideSpeaker : AVAudioSessionPortOverrideNone;
    [session overrideOutputAudioPort:port error:nil];
}

- (BOOL)speakerEnabled { return _speakerEnabled; }

- (BOOL)startWithUplinkHandler:(ASAudioUplinkBlock)uplinkHandler error:(NSError **)error {
    [self stopTone];
    if (_running) {
        _uplinkHandler = [uplinkHandler copy];
        return YES;
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *sessionErr = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord
                  withOptions:AVAudioSessionCategoryOptionAllowBluetooth
                        error:&sessionErr]) {
        if (error) *error = sessionErr;
        return NO;
    }
    [session setMode:AVAudioSessionModeVoiceChat error:nil];
    [session setPreferredSampleRate:8000.0 error:nil];
    [session setPreferredIOBufferDuration:0.02 error:nil];
    if (![session setActive:YES error:&sessionErr]) {
        if (error) *error = sessionErr;
        return NO;
    }
    [session overrideOutputAudioPort:_speakerEnabled ? AVAudioSessionPortOverrideSpeaker : AVAudioSessionPortOverrideNone error:nil];

    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_VoiceProcessingIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) {
        if (error) *error = [NSError errorWithDomain:@"com.airsim.ios6.audio" code:-1
                                            userInfo:@{NSLocalizedDescriptionKey: @"无法找到 VoiceProcessingIO 音频组件"}];
        return NO;
    }

    OSStatus st = AudioComponentInstanceNew(comp, &_voiceUnit);
    if (st != noErr) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:st userInfo:nil];
        return NO;
    }

    UInt32 one = 1;
    AudioUnitSetProperty(_voiceUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, sizeof(one));
    AudioUnitSetProperty(_voiceUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, sizeof(one));

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = 8000.0;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    fmt.mFramesPerPacket = 1;
    fmt.mChannelsPerFrame = 1;
    fmt.mBitsPerChannel = 16;
    fmt.mBytesPerFrame = 2;
    fmt.mBytesPerPacket = 2;

    // Input bus 1 output scope (captured from mic) & output bus 0 input scope (played to speaker)
    AudioUnitSetProperty(_voiceUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, sizeof(fmt));
    AudioUnitSetProperty(_voiceUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));

    AURenderCallbackStruct playCB;
    playCB.inputProc = ASPlaybackCallback;
    playCB.inputProcRefCon = (__bridge void *)self;
    AudioUnitSetProperty(_voiceUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &playCB, sizeof(playCB));

    AURenderCallbackStruct capCB;
    capCB.inputProc = ASCaptureCallback;
    capCB.inputProcRefCon = (__bridge void *)self;
    AudioUnitSetProperty(_voiceUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &capCB, sizeof(capCB));

    _uplinkHandler = [uplinkHandler copy];
    _uplinkBytes = 0;
    _downlinkBytes = 0;
    [_uplinkAccum setLength:0];
    ASRingReset(&_downlinkRing);

    st = AudioUnitInitialize(_voiceUnit);
    if (st == noErr) st = AudioOutputUnitStart(_voiceUnit);
    if (st != noErr) {
        AudioComponentInstanceDispose(_voiceUnit);
        _voiceUnit = NULL;
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:st
                                            userInfo:@{NSLocalizedDescriptionKey: @"启动 VoiceProcessingIO 失败"}];
        return NO;
    }

    _running = YES;
    return YES;
}

- (void)enqueueDownlinkPCM:(NSData *)pcm16LE {
    if (!_running || pcm16LE.length == 0) return;
    _downlinkBytes += pcm16LE.length;
    ASRingWrite(&_downlinkRing, (const uint8_t *)pcm16LE.bytes, (int32_t)pcm16LE.length);
}

- (void)stop {
    _running = NO;
    _uplinkHandler = nil;
    if (_voiceUnit) {
        AudioOutputUnitStop(_voiceUnit);
        AudioUnitUninitialize(_voiceUnit);
        AudioComponentInstanceDispose(_voiceUnit);
        _voiceUnit = NULL;
    }
    _speakerEnabled = NO;
    _muted = NO;
    ASRingReset(&_downlinkRing);
    [[AVAudioSession sharedInstance] overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:nil];
    [[AVAudioSession sharedInstance] setActive:NO error:nil];
}

#pragma mark - Synthesized Tones

- (NSData *)synthesizeToneWithFreq1:(double)f1 freq2:(double)f2 onDuration:(double)onSec offDuration:(double)offSec {
    int sampleRate = 16000;
    int onSamples = (int)(onSec * sampleRate);
    int offSamples = (int)(offSec * sampleRate);
    int total = onSamples + offSamples;
    uint32_t pcmBytes = (uint32_t)(total * 2);

    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + pcmBytes];
    uint32_t chunkSize = 36 + pcmBytes;
    uint32_t subchunk1 = 16;
    uint16_t audioFmt = 1, channels = 1, blockAlign = 2, bitsPerSample = 16;
    uint32_t sr = (uint32_t)sampleRate, byteRate = (uint32_t)(sampleRate * 2);

    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&chunkSize length:4];
    [wav appendBytes:"WAVEfmt " length:8];
    [wav appendBytes:&subchunk1 length:4];
    [wav appendBytes:&audioFmt length:2];
    [wav appendBytes:&channels length:2];
    [wav appendBytes:&sr length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&blockAlign length:2];
    [wav appendBytes:&bitsPerSample length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&pcmBytes length:4];

    for (int i = 0; i < total; i++) {
        int16_t s = 0;
        if (i < onSamples) {
            double t = (double)i / (double)sampleRate;
            double v = sin(2.0 * M_PI * f1 * t);
            if (f2 > 0) v = 0.5 * (v + sin(2.0 * M_PI * f2 * t));
            s = (int16_t)(v * 0.35 * 32767.0);
        }
        [wav appendBytes:&s length:2];
    }
    return wav;
}

- (void)playIncomingRingtone {
    if (_running) return;
    [self stopTone];
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    NSData *wav = [self synthesizeToneWithFreq1:523.0 freq2:659.0 onDuration:0.6 offDuration:1.4];
    _tonePlayer = [[AVAudioPlayer alloc] initWithData:wav error:nil];
    _tonePlayer.numberOfLoops = -1;
    _tonePlayer.volume = 0.85f;
    [_tonePlayer play];
}

- (void)playOutgoingWaitingTone {
    if (_running) return;
    [self stopTone];
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    NSData *wav = [self synthesizeToneWithFreq1:425.0 freq2:0.0 onDuration:1.0 offDuration:3.5];
    _tonePlayer = [[AVAudioPlayer alloc] initWithData:wav error:nil];
    _tonePlayer.numberOfLoops = -1;
    _tonePlayer.volume = 0.55f;
    [_tonePlayer play];
}

- (void)stopTone {
    if (_tonePlayer) {
        [_tonePlayer stop];
        _tonePlayer = nil;
    }
}

@end
