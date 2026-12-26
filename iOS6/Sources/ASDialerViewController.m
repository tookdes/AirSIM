#import "ASDialerViewController.h"
#import "ASAppController.h"
#import "ASLocalHistoryStore.h"

// Pixel boundaries in the two 640 x 773 keypad sheets, including the action row.
static const CGFloat ASKeyX[] = {0, 213, 427, 640};
static const CGFloat ASKeyY[] = {0, 154, 308, 462, 617, 773};
static NSString *const ASDigits = @"123456789*0#";

static UIImage *ASKeyImage(UIImage *sheet, NSUInteger index) {
    NSUInteger col = index % 3, row = index / 3;
    CGRect rect = CGRectMake(ASKeyX[col], ASKeyY[row], ASKeyX[col + 1] - ASKeyX[col],
                             ASKeyY[row + 1] - ASKeyY[row]);
    CGImageRef crop = CGImageCreateWithImageInRect(sheet.CGImage, rect);
    if (!crop) return nil;
    UIImage *image = [UIImage imageWithCGImage:crop scale:2.0 orientation:UIImageOrientationUp];
    CGImageRelease(crop);
    return image;
}

@interface ASSIMKey : UIButton
@end

@implementation ASSIMKey
- (CGRect)imageRectForContentRect:(CGRect)rect {
    return CGRectMake(round(CGRectGetMidX(rect) - 10), round(CGRectGetMidY(rect) - 22), 20, 25);
}
- (CGRect)titleRectForContentRect:(CGRect)rect {
    return CGRectMake(6, round(CGRectGetMidY(rect) + 6), CGRectGetWidth(rect) - 12, 18);
}
@end

@interface ASDialerViewController () <UIActionSheetDelegate> {
    UIImageView *_display;
    UILabel *_statusBanner;
    UILabel *_numberLabel;
    UIButton *_refreshButton;
    NSArray *_keys;
    UIButton *_simButton;
    NSMutableString *_dialedNumber;
    NSString *_selectedSIMSlotID;
    NSString *_simAgentID;
    NSArray *_displayedSlots;
}
@end

@implementation ASDialerViewController

- (instancetype)init {
    self = [super init];
    if (self) {
        self.title = @"拨号";
        _dialedNumber = [NSMutableString string];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    _display = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"DialDisplay"]];
    [self.view addSubview:_display];
    _statusBanner = [[UILabel alloc] init];
    _numberLabel = [[UILabel alloc] init];
    for (UILabel *label in @[_statusBanner, _numberLabel]) {
        label.backgroundColor = [UIColor clearColor];
        label.textColor = [UIColor whiteColor];
        label.textAlignment = NSTextAlignmentCenter;
        label.adjustsFontSizeToFitWidth = YES;
        label.shadowColor = [UIColor colorWithWhite:0 alpha:0.45];
        label.shadowOffset = CGSizeMake(0, -1);
        [_display addSubview:label];
    }
    _statusBanner.font = [UIFont boldSystemFontOfSize:13];
    _statusBanner.minimumScaleFactor = 0.8;
    _numberLabel.font = [UIFont systemFontOfSize:35];
    _numberLabel.minimumScaleFactor = 0.36;
    _numberLabel.lineBreakMode = NSLineBreakByTruncatingHead;
    _refreshButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _refreshButton.accessibilityLabel = @"刷新连接";
    [_refreshButton setImage:[UIImage imageNamed:@"DialRefresh"] forState:UIControlStateNormal];
    [_refreshButton addTarget:self action:@selector(onRefresh) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_refreshButton];

    UIImage *normal = [UIImage imageNamed:@"DialKeys"];
    UIImage *pressed = [UIImage imageNamed:@"DialKeysDown"];
    NSMutableArray *keys = [NSMutableArray arrayWithCapacity:15];
    for (NSUInteger i = 0; i < 15; i++) {
        UIButton *key = i == 12 ? [[ASSIMKey alloc] initWithFrame:CGRectZero] : [UIButton buttonWithType:UIButtonTypeCustom];
        key.adjustsImageWhenHighlighted = NO;
        [key setBackgroundImage:ASKeyImage(normal, i) forState:UIControlStateNormal];
        [key setBackgroundImage:ASKeyImage(pressed, i) forState:UIControlStateHighlighted];
        if (i < ASDigits.length) {
            key.tag = i;
            key.accessibilityLabel = [ASDigits substringWithRange:NSMakeRange(i, 1)];
            [key addTarget:self action:@selector(onKeyTap:) forControlEvents:UIControlEventTouchUpInside];
        }
        [self.view addSubview:key];
        [keys addObject:key];
    }
    _keys = [keys copy];
    UIButton *zero = _keys[10];
    zero.accessibilityHint = @"长按输入加号";
    [zero addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onPlus:)]];

    _simButton = _keys[12];
    [_simButton setImage:[UIImage imageNamed:@"DialSIM"] forState:UIControlStateNormal];
    [_simButton setTitle:@"默认 SIM 卡" forState:UIControlStateNormal];
    [_simButton setTitleColor:[UIColor colorWithWhite:0.32 alpha:1] forState:UIControlStateNormal];
    [_simButton setTitleShadowColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _simButton.titleLabel.shadowOffset = CGSizeMake(0, 1);
    _simButton.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    _simButton.titleLabel.textAlignment = NSTextAlignmentCenter;
    _simButton.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [_simButton addTarget:self action:@selector(onSelectSIM) forControlEvents:UIControlEventTouchUpInside];

    UIButton *call = _keys[13];
    [call setImage:[UIImage imageNamed:@"DialHandset"] forState:UIControlStateNormal];
    [call setTitle:@"呼叫" forState:UIControlStateNormal];
    [call setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [call setTitleShadowColor:[UIColor colorWithWhite:0 alpha:0.4] forState:UIControlStateNormal];
    call.titleLabel.shadowOffset = CGSizeMake(0, -1);
    call.titleLabel.font = [UIFont boldSystemFontOfSize:21];
    call.imageEdgeInsets = UIEdgeInsetsMake(0, -5, 0, 5);
    call.titleEdgeInsets = UIEdgeInsetsMake(0, 5, 0, -5);
    [call addTarget:self action:@selector(onCall) forControlEvents:UIControlEventTouchUpInside];

    UIButton *delete = _keys[14];
    delete.accessibilityLabel = @"退格";
    delete.accessibilityHint = @"长按清空号码";
    [delete addTarget:self action:@selector(onBackspace) forControlEvents:UIControlEventTouchUpInside];
    [delete addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onClearAll:)]];
    [self updateStatusBanner];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = CGRectGetWidth(self.view.bounds), h = CGRectGetHeight(self.view.bounds);
    CGFloat scale = [UIScreen mainScreen].scale;
    // Use shared, pixel-aligned edges: on iPhone 5 the original 640 x 998 artwork fits exactly.
    CGFloat top = round(h * 225.0 / 998.0 * scale) / scale;
    _display.frame = CGRectMake(0, 0, w, top);
    _statusBanner.frame = CGRectMake(40, 0, w - 80, 40);
    _refreshButton.frame = CGRectMake(w - 44, 0, 44, 44);
    _numberLabel.frame = CGRectMake(8, 36, w - 16, top - 40);
    for (NSUInteger i = 0; i < _keys.count; i++) {
        NSUInteger col = i % 3, row = i / 3;
        CGFloat x = round(w * ASKeyX[col] / 640 * scale) / scale;
        CGFloat right = round(w * ASKeyX[col + 1] / 640 * scale) / scale;
        CGFloat y = top + round((h - top) * ASKeyY[row] / 773 * scale) / scale;
        CGFloat bottom = top + round((h - top) * ASKeyY[row + 1] / 773 * scale) / scale;
        UIButton *key = _keys[i];
        key.frame = CGRectMake(x, y, right - x, bottom - y);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(updateStatusBanner) name:ASAppStateDidChangeNotification object:nil];
    [self updateStatusBanner];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:ASAppStateDidChangeNotification object:nil];
}

- (void)updateStatusBanner {
    ASAppController *ctrl = [ASAppController sharedController];
    NSString *agentID = [ASLocalHistoryStore sharedStore].selectedAgentID;
    if (_selectedSIMSlotID && (![_simAgentID isEqual:agentID] ||
        ![[[[ASLocalHistoryStore sharedStore] deviceForAgentID:agentID].simSlots valueForKey:@"slotID"] containsObject:_selectedSIMSlotID])) {
        _selectedSIMSlotID = nil;
        [_simButton setTitle:@"默认 SIM 卡" forState:UIControlStateNormal];
    }
    _statusBanner.text = ctrl.statusSummary;
    _statusBanner.textColor = ctrl.activeTransport == ASActiveTransportNone
        ? [UIColor colorWithRed:1 green:0.95 blue:0.83 alpha:1] : [UIColor whiteColor];
}

- (void)onRefresh {
    [[ASAppController sharedController] refreshNow];
}

- (void)onKeyTap:(UIButton *)sender {
    if (_dialedNumber.length >= 32) return;
    [_dialedNumber appendString:[ASDigits substringWithRange:NSMakeRange(sender.tag, 1)]];
    _numberLabel.text = _dialedNumber;
}

- (void)onPlus:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan && !_dialedNumber.length) {
        [_dialedNumber appendString:@"+"];
        _numberLabel.text = _dialedNumber;
    }
}

- (void)onBackspace {
    if (_dialedNumber.length > 0) {
        [_dialedNumber deleteCharactersInRange:NSMakeRange(_dialedNumber.length - 1, 1)];
        _numberLabel.text = _dialedNumber;
    }
}

- (void)onClearAll:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        [_dialedNumber setString:@""];
        _numberLabel.text = @"";
    }
}

- (void)onSelectSIM {
    NSString *aid = [[ASLocalHistoryStore sharedStore] selectedAgentID];
    ASPairedDevice *dev = [[ASLocalHistoryStore sharedStore] deviceForAgentID:aid];
    if (dev.simSlots.count == 0) {
        UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"SIM 卡选择"
                                                     message:@"当前设备未上报多张 SIM 卡，将使用系统默认卡。"
                                                    delegate:nil
                                           cancelButtonTitle:@"确定"
                                           otherButtonTitles:nil];
        [av show];
        return;
    }
    UIActionSheet *sheet = [[UIActionSheet alloc] initWithTitle:@"选择外呼 SIM 卡"
                                                       delegate:self
                                              cancelButtonTitle:nil
                                         destructiveButtonTitle:nil
                                              otherButtonTitles:nil];
    [sheet addButtonWithTitle:@"默认 SIM 卡"];
    _simAgentID = [aid copy];
    _displayedSlots = [dev.simSlots copy];
    for (ASSIMSlot *slot in _displayedSlots) {
        [sheet addButtonWithTitle:[slot displayName]];
    }
    sheet.cancelButtonIndex = [sheet addButtonWithTitle:@"取消"];
    [sheet showFromTabBar:self.tabBarController.tabBar];
}

- (void)actionSheet:(UIActionSheet *)actionSheet clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == actionSheet.cancelButtonIndex) return;
    if (buttonIndex == 0) {
        _selectedSIMSlotID = nil;
        [_simButton setTitle:@"默认 SIM 卡" forState:UIControlStateNormal];
        return;
    }
    NSString *aid = [[ASLocalHistoryStore sharedStore] selectedAgentID];
    ASPairedDevice *dev = [[ASLocalHistoryStore sharedStore] deviceForAgentID:aid];
    NSUInteger idx = (NSUInteger)(buttonIndex - 1);
    if (idx < _displayedSlots.count && [_simAgentID isEqual:aid]) {
        ASSIMSlot *slot = _displayedSlots[idx];
        if (![[dev.simSlots valueForKey:@"slotID"] containsObject:slot.slotID]) return;
        _selectedSIMSlotID = slot.slotID;
        [_simButton setTitle:[slot displayName] forState:UIControlStateNormal];
    }
}

- (void)onCall {
    if (_dialedNumber.length == 0 || [_dialedNumber isEqualToString:@"+"]) return;
    [[ASAppController sharedController] dialNumber:_dialedNumber simAccount:_selectedSIMSlotID completion:^(NSError *error) {
        if (error) {
            UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"呼叫失败"
                                                         message:error.localizedDescription
                                                        delegate:nil
                                               cancelButtonTitle:@"确定"
                                               otherButtonTitles:nil];
            [av show];
        }
    }];
}

@end
