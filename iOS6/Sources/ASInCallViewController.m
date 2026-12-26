#import "ASInCallViewController.h"
#import "ASAppController.h"
#import "ASAudioEngine.h"
#import "ASContactStore.h"

// Pixel boundaries in the original 568 x 476 TelephonyUI sheets. The bottom
// shadow belongs to the last row; shared edges must not be rounded per tile.
static const NSUInteger ASColumns[] = {0, 192, 374, 568};
static const NSUInteger ASRows[] = {0, 116, 228, 340, 476};
static NSString *const ASInCallDigits = @"123456789*0#";

static UIImage *ASCallImage(NSString *name) {
    UIImage *image = [UIImage imageNamed:name];
    return [UIImage imageWithCGImage:image.CGImage scale:2 orientation:UIImageOrientationUp];
}

static UIImage *ASTile(UIImage *sheet, CGRect pixels) {
    CGImageRef crop = CGImageCreateWithImageInRect(sheet.CGImage, pixels);
    UIImage *image = [UIImage imageWithCGImage:crop scale:2 orientation:UIImageOrientationUp];
    CGImageRelease(crop);
    return image;
}

static void ASSetTile(UIButton *button, UIImage *normal, UIImage *pressed, CGRect pixels) {
    UIImage *up = ASTile(normal, pixels);
    UIImage *down = ASTile(pressed, pixels);
    button.adjustsImageWhenHighlighted = NO;
    [button setBackgroundImage:up forState:UIControlStateNormal];
    [button setBackgroundImage:down forState:UIControlStateHighlighted];
    [button setBackgroundImage:down forState:UIControlStateSelected];
    [button setBackgroundImage:down forState:UIControlStateSelected | UIControlStateHighlighted];
}

// Keep a fast tap visible for a few frames, independent of network latency.
// A repeat tap restarts just this key's timer; touch cancellation sends nothing.
@interface ASInCallDigitButton : UIButton
@end

@implementation ASInCallDigitButton
- (void)clearFlash {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(clearFlash) object:nil];
    self.selected = NO;
}
- (void)flash {
    [self clearFlash];
    self.selected = YES;
    [self performSelector:@selector(clearFlash) withObject:nil afterDelay:0.10];
}
@end

@interface ASInCallToolButton : UIButton
@end

@implementation ASInCallToolButton
- (CGRect)imageRectForContentRect:(CGRect)rect {
    if (CGRectGetHeight(rect) < 100) return CGRectZero;
    return CGRectMake(round(CGRectGetMidX(rect)) - 35, 7, 70, 68);
}
- (CGRect)titleRectForContentRect:(CGRect)rect {
    CGFloat y = CGRectGetHeight(rect) < 100 ? round(CGRectGetMidY(rect)) - 13 : 72;
    return CGRectMake(0, y, CGRectGetWidth(rect), 24);
}
@end

@interface ASInCallViewController () {
    UIImageView *_header, *_footer;
    UILabel *_nameLabel, *_statusLabel, *_statsLabel;
    UIButton *_answerBtn, *_rejectBtn, *_hangupBtn;
    UIButton *_muteBtn, *_speakerBtn, *_keypadBtn;
    UIView *_dtmfOverlay;
    NSTimer *_statsTimer;
}
@end

@implementation ASInCallViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.16 green:0.20 blue:0.26 alpha:1];
    _header = [[UIImageView alloc] initWithImage:ASCallImage(@"InCallBar")];
    _footer = [[UIImageView alloc] initWithImage:ASCallImage(@"InCallFooter")];
    [self.view addSubview:_header];
    [self.view addSubview:_footer];

    _nameLabel = [[UILabel alloc] init];
    _statusLabel = [[UILabel alloc] init];
    _statsLabel = [[UILabel alloc] init];
    for (UILabel *label in @[_nameLabel, _statusLabel, _statsLabel]) {
        label.backgroundColor = [UIColor clearColor];
        label.textColor = [UIColor whiteColor];
        label.textAlignment = NSTextAlignmentCenter;
        label.shadowColor = [UIColor blackColor];
        label.shadowOffset = CGSizeMake(0, -1);
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.65;
        [_header addSubview:label];
    }
    _nameLabel.font = [UIFont boldSystemFontOfSize:26];
    _statusLabel.font = [UIFont systemFontOfSize:15];
    _statsLabel.textColor = [UIColor colorWithWhite:0.73 alpha:1];
    _statsLabel.font = [UIFont systemFontOfSize:12];

    _muteBtn = [self tool:@"静音" image:@"InCallMute" action:@selector(onToggleMute)];
    _keypadBtn = [self tool:@"拨号盘" image:@"InCallDial" action:@selector(onToggleDTMF)];
    _speakerBtn = [self tool:@"免提" image:@"InCallSpeaker" action:@selector(onToggleSpeaker)];
    UIImage *tools = ASCallImage(@"InCallTools");
    UIImage *toolsDown = ASCallImage(@"InCallToolsDown");
    NSArray *buttons = @[_muteBtn, _keypadBtn, _speakerBtn];
    for (NSUInteger i = 0; i < buttons.count; i++) {
        ASSetTile(buttons[i], tools, toolsDown, CGRectMake(ASColumns[i], 0, ASColumns[i+1] - ASColumns[i], 232));
    }
    _rejectBtn = [self actionButton:@"拒接" image:@"InCallEnd" action:@selector(onReject)];
    _answerBtn = [self actionButton:@"接听" image:@"InCallAnswer" action:@selector(onAnswer)];
    _hangupBtn = [self actionButton:@"挂断" image:@"InCallEnd" action:@selector(onHangup)];
    [self buildDTMFOverlay];
    [self refreshUI];
}

- (UIButton *)tool:(NSString *)title image:(NSString *)image action:(SEL)action {
    UIButton *button = [[ASInCallToolButton alloc] initWithFrame:CGRectZero];
    [button setTitle:title forState:UIControlStateNormal];
    [button setImage:ASCallImage(image) forState:UIControlStateNormal];
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [button setTitleShadowColor:[UIColor blackColor] forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    return button;
}

- (UIButton *)actionButton:(NSString *)title image:(NSString *)image action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    UIEdgeInsets caps = UIEdgeInsetsMake(0, 14, 0, 14);
    [button setBackgroundImage:[ASCallImage(image) resizableImageWithCapInsets:caps] forState:UIControlStateNormal];
    [button setBackgroundImage:[ASCallImage([image stringByAppendingString:@"Down"]) resizableImageWithCapInsets:caps]
                      forState:UIControlStateHighlighted];
    button.adjustsImageWhenHighlighted = NO;
    button.titleLabel.font = [UIFont boldSystemFontOfSize:21];
    button.titleEdgeInsets = UIEdgeInsetsMake(0, 0, 3, 0);
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleShadowColor:[UIColor colorWithWhite:0 alpha:0.6] forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    return button;
}

- (void)buildDTMFOverlay {
    _dtmfOverlay = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 284, 238)];
    _dtmfOverlay.hidden = YES;
    UIImage *normal = ASCallImage(@"InCallPad");
    UIImage *pressed = ASCallImage(@"InCallPadDown");
    for (NSUInteger i = 0; i < ASInCallDigits.length; i++) {
        NSUInteger col = i % 3, row = i / 3;
        CGRect pixels = CGRectMake(ASColumns[col], ASRows[row], ASColumns[col+1] - ASColumns[col], ASRows[row+1] - ASRows[row]);
        CGRect frame = CGRectMake(pixels.origin.x / 2, pixels.origin.y / 2, pixels.size.width / 2, pixels.size.height / 2);
        ASInCallDigitButton *key = [[ASInCallDigitButton alloc] initWithFrame:frame];
        ASSetTile(key, normal, pressed, pixels);
        key.tag = i;
        key.accessibilityLabel = [ASInCallDigits substringWithRange:NSMakeRange(i, 1)];
        [key addTarget:self action:@selector(onDTMFKey:) forControlEvents:UIControlEventTouchUpInside];
        [_dtmfOverlay addSubview:key];
    }
    [self.view addSubview:_dtmfOverlay];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = CGRectGetWidth(self.view.bounds), h = CGRectGetHeight(self.view.bounds);
    CGFloat bar = MIN(96, floor((h - 300) / 2));
    _header.frame = CGRectMake(0, 0, w, bar);
    _footer.frame = CGRectMake(0, h - bar, w, bar);
    _nameLabel.frame = CGRectMake(10, floor((bar - 74) / 2), w - 20, 34);
    _statusLabel.frame = CGRectMake(10, CGRectGetMaxY(_nameLabel.frame), w - 20, 21);
    _statsLabel.frame = CGRectMake(10, CGRectGetMaxY(_statusLabel.frame), w - 20, 19);

    CGFloat left = floor((w - 284) / 2);
    CGFloat mid = floor(h / 2);
    BOOL expanded = !_dtmfOverlay.hidden;
    CGFloat toolHeight = expanded ? 50 : 116;
    CGFloat toolY = expanded ? mid + 96 : mid - 58;
    _dtmfOverlay.frame = CGRectMake(left, mid - 146, 284, 238);
    NSArray *tools = @[_muteBtn, _keypadBtn, _speakerBtn];
    for (NSUInteger i = 0; i < tools.count; i++) {
        UIButton *tool = tools[i];
        tool.frame = CGRectMake(left + ASColumns[i] / 2, toolY, (ASColumns[i+1] - ASColumns[i]) / 2, toolHeight);
    }
    CGFloat y = h - floor((bar + 47) / 2);
    _hangupBtn.frame = CGRectMake(left, y, 284, 47);
    _rejectBtn.frame = CGRectMake(left, y, 136, 47);
    _answerBtn.frame = CGRectMake(left + 148, y, 136, 47);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    _statsTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(updateStats) userInfo:nil repeats:YES];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshUI) name:ASAppCallDidChangeNotification object:nil];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_statsTimer invalidate];
    _statsTimer = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self name:ASAppCallDidChangeNotification object:nil];
    [self setKeypadVisible:NO];
}

- (void)refreshUI {
    ASAppController *ctrl = [ASAppController sharedController];
    ASCallRecord *call = ctrl.activeCall;
    if (!call) {
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }

    _nameLabel.text = [[ASContactStore sharedStore] displayNameForNumber:call.number];
    NSString *trName = ASActiveTransportTitle(ctrl.activeCallTransport);
    NSString *stText = call.state ?: @"";
    if ([stText isEqualToString:@"incoming"]) stText = @"来电响铃中…";
    else if ([stText isEqualToString:@"dialing"]) stText = @"正在呼叫…";
    else if ([stText isEqualToString:@"alerting"]) stText = @"对方振铃中…";
    else if ([stText isEqualToString:@"active"]) stText = @"通话中";
    _statusLabel.text = [NSString stringWithFormat:@"%@ · %@", stText, trName];

    BOOL isIncoming = [call.state isEqualToString:@"incoming"];
    if (isIncoming) [self setKeypadVisible:NO];
    _answerBtn.hidden = !isIncoming;
    _rejectBtn.hidden = !isIncoming;
    _hangupBtn.hidden = isIncoming;
    _muteBtn.hidden = isIncoming;
    _speakerBtn.hidden = isIncoming;
    _keypadBtn.hidden = isIncoming;

    ASAudioEngine *audio = [ASAudioEngine sharedEngine];
    _muteBtn.selected = audio.muted;
    _speakerBtn.selected = audio.speakerEnabled;
    [self updateStats];
}

- (void)updateStats {
    ASAudioEngine *audio = [ASAudioEngine sharedEngine];
    if (audio.isRunning) {
        _statsLabel.text = [NSString stringWithFormat:@"8kHz PCM  ↑ %.1f KB  ↓ %.1f KB",
                            audio.uplinkBytes / 1024.0, audio.downlinkBytes / 1024.0];
    } else {
        _statsLabel.text = @"等待语音通道建立…";
    }
}

- (void (^)(NSError *))controlFeedback {
    NSString *callID = [ASAppController sharedController].activeCall.callID;
    return ^(NSError *error) {
        if (!error || ![callID isEqual:[ASAppController sharedController].activeCall.callID]) return;
        [[[UIAlertView alloc] initWithTitle:@"通话操作未确认" message:error.localizedDescription delegate:nil cancelButtonTitle:@"知道了" otherButtonTitles:nil] show];
    };
}

- (void)onAnswer {
    [[ASAppController sharedController] answerActiveCallWithCompletion:[self controlFeedback]];
}

- (void)onReject {
    [[ASAppController sharedController] rejectActiveCallWithCompletion:[self controlFeedback]];
}

- (void)onHangup {
    [[ASAppController sharedController] hangupActiveCallWithCompletion:[self controlFeedback]];
}

- (void)onToggleMute {
    ASAudioEngine *audio = [ASAudioEngine sharedEngine];
    audio.muted = !audio.muted;
    [self refreshUI];
}

- (void)onToggleSpeaker {
    ASAudioEngine *audio = [ASAudioEngine sharedEngine];
    audio.speakerEnabled = !audio.speakerEnabled;
    [self refreshUI];
}

- (void)setKeypadVisible:(BOOL)visible {
    if (_dtmfOverlay.hidden == !visible) return;
    if (!visible) {
        for (ASInCallDigitButton *key in _dtmfOverlay.subviews) {
            [key cancelTrackingWithEvent:nil];
            [key clearFlash];
        }
    }
    _dtmfOverlay.hidden = !visible;
    [_keypadBtn setTitle:visible ? @"隐藏键盘" : @"拨号盘" forState:UIControlStateNormal];
    [self.view setNeedsLayout];
}

- (void)onToggleDTMF {
    [self setKeypadVisible:_dtmfOverlay.hidden];
}

- (void)onDTMFKey:(ASInCallDigitButton *)sender {
    if (_dtmfOverlay.hidden) return;
    [sender flash];
    NSString *digit = [ASInCallDigits substringWithRange:NSMakeRange(sender.tag, 1)];
    [[ASAppController sharedController] sendDTMF:digit completion:nil];
}

@end
