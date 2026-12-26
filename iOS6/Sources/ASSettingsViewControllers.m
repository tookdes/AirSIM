#import "ASSettingsViewControllers.h"
#import "ASLocalHistoryStore.h"
#import "ASAppController.h"
#import "ASSamsungPairingClient.h"
#import "ASVoBLEController.h"
#import "ASCloudRelayClient.h"
#import "ASVoWLANAuth.h"

static void ASPrepareInput(UITextField *field) {
    field.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    UIToolbar *bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    bar.items = @[[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:NULL],
                  [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:field action:@selector(resignFirstResponder)]];
    field.inputAccessoryView = bar;
    [field addTarget:field action:@selector(resignFirstResponder) forControlEvents:UIControlEventEditingDidEndOnExit];
}

static BOOL ASParsePort(NSString *text, uint16_t fallback, uint16_t *port) {
    NSString *s = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!s.length) { *port = fallback; return YES; }
    NSInteger n = s.integerValue;
    if (n < 1 || n > 65535 || ![s isEqual:@(n).stringValue]) return NO;
    *port = (uint16_t)n;
    return YES;
}

#pragma mark - ASSettingsViewController

@interface ASSettingsViewController () <UIActionSheetDelegate> {
    UISwitch *_bgSwitch;
}
@end

@implementation ASSettingsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        self.title = @"设置";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // Q9: Avoid iOS 6 dark pinstripe grouped background
    self.tableView.backgroundView = nil;
    self.tableView.backgroundColor = [UIColor colorWithWhite:0.94 alpha:1.0];

    // Q10: UISwitch with CGRectZero -> native 79x27 on iOS 6
    _bgSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    _bgSwitch.on = [[ASLocalHistoryStore sharedStore] backgroundVoIPKeepAlive];
    [_bgSwitch addTarget:self action:@selector(onToggleKeepAlive:) forControlEvents:UIControlEventValueChanged];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadTable) name:ASAppStateDidChangeNotification object:nil];
    [self reloadTable];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:ASAppStateDidChangeNotification object:nil];
}

- (void)reloadTable {
    [self.tableView reloadData];
}

- (void)onToggleKeepAlive:(UISwitch *)sw {
    [[ASLocalHistoryStore sharedStore] setBackgroundVoIPKeepAlive:sw.isOn];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return 4;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case 0: return @"当前连接状态与模式";
        case 1: return @"通道配置与配对";
        case 2: return @"已配对的安卓设备";
        case 3: return @"后台与版本";
        default: return nil;
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case 0: return 2;
        case 1: return 3;
        case 2: return MAX(1, (NSInteger)[[ASLocalHistoryStore sharedStore] pairedDevices].count);
        case 3: return 2;
        default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"SettingsCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:cid];
    }
    // Q13: Unconditionally reset all properties on reuse
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleBlue;
    cell.textLabel.textColor = [UIColor blackColor];
    cell.detailTextLabel.text = @"";

    ASLocalHistoryStore *store = [ASLocalHistoryStore sharedStore];
    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"连接状态";
            cell.detailTextLabel.text = [ASAppController sharedController].statusSummary;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else {
            cell.textLabel.text = @"连接模式";
            cell.detailTextLabel.text = ASConnectionModeTitle(store.connectionMode);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
    } else if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"VoWLAN / 自建 TLS 配对";
            cell.detailTextLabel.text = @"局域网与域名直连";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"VoBLE 近场蓝牙配对";
            cell.detailTextLabel.text = [ASVoBLEController sharedController].isReady ? @"已就绪" : @"未连接";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            cell.textLabel.text = @"云中继设置与 6 步自检";
            cell.detailTextLabel.text = [ASCloudRelayClient sharedClient].isOnline ? @"在线" : @"配置";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
    } else if (indexPath.section == 2) {
        NSArray *devs = [store pairedDevices];
        if (devs.count == 0) {
            cell.textLabel.text = @"暂无已配对设备";
            cell.textLabel.textColor = [UIColor grayColor];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else {
            ASPairedDevice *d = devs[(NSUInteger)indexPath.row];
            cell.textLabel.text = d.deviceName.length > 0 ? d.deviceName : d.agentID;
            cell.detailTextLabel.text = d.vowlanOnline ? @"VoWLAN 在线" : (d.cloudOnline ? @"云端在线" : @"离线");
            BOOL isSelected = [d.agentID isEqualToString:store.selectedAgentID];
            cell.accessoryType = isSelected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        }
    } else if (indexPath.section == 3) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"后台 VoIP 保活";
            cell.accessoryView = _bgSwitch;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else {
            cell.textLabel.text = @"AirSIM iOS 6 (ARMv7)";
            NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
            cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ · mbedTLS 2.28.9", version];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 1) {
        UIActionSheet *sheet = [[UIActionSheet alloc] initWithTitle:@"选择连接模式"
                                                           delegate:self
                                                  cancelButtonTitle:@"取消"
                                             destructiveButtonTitle:nil
                                                  otherButtonTitles:@"自动切换", @"本地双通道", @"仅 VoWLAN", @"仅 VoBLE", @"仅云中继", nil];
        [sheet showFromTabBar:self.tabBarController.tabBar];
    } else if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            [self.navigationController pushViewController:[[ASPairingViewController alloc] init] animated:YES];
        } else if (indexPath.row == 1) {
            [self.navigationController pushViewController:[[ASVoBLEPairingViewController alloc] init] animated:YES];
        } else {
            [self.navigationController pushViewController:[[ASCloudSettingsViewController alloc] init] animated:YES];
        }
    } else if (indexPath.section == 2) {
        NSArray *devs = [[ASLocalHistoryStore sharedStore] pairedDevices];
        if (devs.count > 0 && (NSUInteger)indexPath.row < devs.count) {
            ASPairedDevice *d = devs[(NSUInteger)indexPath.row];
            [[ASLocalHistoryStore sharedStore] setSelectedAgentID:d.agentID];
            [[ASAppController sharedController] refreshNow];
            [self reloadTable];
        }
    }
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    return (indexPath.section == 2 && [[ASLocalHistoryStore sharedStore] pairedDevices].count > 0);
}

// Q14: Chinese delete button title
- (NSString *)tableView:(UITableView *)tableView titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    return @"删除";
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (editingStyle == UITableViewCellEditingStyleDelete && indexPath.section == 2) {
        NSArray *devs = [[ASLocalHistoryStore sharedStore] pairedDevices];
        if ((NSUInteger)indexPath.row < devs.count) {
            ASPairedDevice *d = devs[(NSUInteger)indexPath.row];
            if ([ASAppController sharedController].activeCall || ![[ASLocalHistoryStore sharedStore] removePairedDevice:d.agentID]) {
                [[[UIAlertView alloc] initWithTitle:@"未移除设备" message:@"请先结束通话，并确认本机存储可写。"
                    delegate:nil cancelButtonTitle:@"确定" otherButtonTitles:nil] show];
                [self reloadTable];
                return;
            }
            [ASVoWLANAuth removeCredentialForAgentID:d.agentID];
            [[ASAppController sharedController] refreshNow];
            [self reloadTable];
        }
    }
}

- (void)actionSheet:(UIActionSheet *)actionSheet clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == actionSheet.cancelButtonIndex) return;
    [[ASLocalHistoryStore sharedStore] setConnectionMode:(ASConnectionMode)buttonIndex];
    [[ASAppController sharedController] refreshNow];
    [self reloadTable];
}

@end

#pragma mark - ASPairingViewController (Bonjour + Manual IP + Self-Hosted TLS)

@interface ASPairingViewController () <ASSamsungPairingClientDelegate, UITableViewDataSource, UITableViewDelegate, UIAlertViewDelegate> {
    ASSamsungPairingClient *_client;
    NSArray *_candidates;
    ASSamsungPairingCandidate *_selectedCandidate;
    UIScrollView *_scrollView;
    UITableView *_bonjourTable;
    UITextField *_hostField;
    UITextField *_portField;
    UITextField *_codeField;
    UITextField *_ctrlPortField;
    UITextField *_pcmPortField;
    UISwitch *_tlsSwitch;
    UISwitch *_localOnlySwitch;
    UILabel *_logLabel;
    BOOL _pairing;
}
@end

@implementation ASPairingViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"VoWLAN / TLS 配对";
    self.view.backgroundColor = [UIColor whiteColor];

    _scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    _scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _scrollView.backgroundColor = [UIColor whiteColor];
    [self.view addSubview:_scrollView];

    CGFloat w = self.view.bounds.size.width;
    CGFloat y = 10;

    UILabel *t1 = [self makeSectionLabel:@"1. 局域网自动发现 (Bonjour)" y:y width:w];
    [_scrollView addSubview:t1];
    y += 24;

    _bonjourTable = [[UITableView alloc] initWithFrame:CGRectMake(12, y, w - 24, 110) style:UITableViewStylePlain];
    _bonjourTable.layer.borderColor = [UIColor lightGrayColor].CGColor;
    _bonjourTable.layer.borderWidth = 1.0f;
    _bonjourTable.backgroundColor = [UIColor whiteColor];
    _bonjourTable.dataSource = self;
    _bonjourTable.delegate = self;
    [_scrollView addSubview:_bonjourTable];
    y += 120;

    UILabel *t2 = [self makeSectionLabel:@"2. 手动 IP / 自建 TLS 域名配对" y:y width:w];
    [_scrollView addSubview:t2];
    y += 26;

    _hostField = [self makeTextField:@"IP 或自建域名" y:y width:w];
    [_scrollView addSubview:_hostField];
    y += 38;

    _portField = [self makeTextField:@"配对端口 (默认 443 或安卓配对端口)" y:y width:w];
    _portField.keyboardType = UIKeyboardTypeNumberPad;
    [_scrollView addSubview:_portField];
    y += 38;

    _codeField = [self makeTextField:@"安卓屏幕显示的 6 位验证码" y:y width:w];
    _codeField.keyboardType = UIKeyboardTypeNumberPad;
    [_scrollView addSubview:_codeField];
    y += 38;

    _ctrlPortField = [self makeTextField:@"自建 TLS 控制端口 (可选，如 8443)" y:y width:w];
    _ctrlPortField.keyboardType = UIKeyboardTypeNumberPad;
    [_scrollView addSubview:_ctrlPortField];
    y += 38;

    _pcmPortField = [self makeTextField:@"自建 TLS 语音端口 (可选，如 8444)" y:y width:w];
    _pcmPortField.keyboardType = UIKeyboardTypeNumberPad;
    [_scrollView addSubview:_pcmPortField];
    y += 40;

    // Q10: UISwitch with CGRectZero
    UILabel *tlsLbl = [[UILabel alloc] initWithFrame:CGRectMake(12, y, 180, 27)];
    tlsLbl.backgroundColor = [UIColor whiteColor];
    tlsLbl.font = [UIFont systemFontOfSize:14];
    tlsLbl.text = @"启用自建 TLS 1.2 (HTTPS)";
    [_scrollView addSubview:tlsLbl];
    _tlsSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    _tlsSwitch.frame = CGRectMake(w - 12 - _tlsSwitch.bounds.size.width, y, _tlsSwitch.bounds.size.width, _tlsSwitch.bounds.size.height);
    [_scrollView addSubview:_tlsSwitch];
    y += 36;

    UILabel *locLbl = [[UILabel alloc] initWithFrame:CGRectMake(12, y, 180, 27)];
    locLbl.backgroundColor = [UIColor whiteColor];
    locLbl.font = [UIFont systemFontOfSize:14];
    locLbl.text = @"仅本地（无 APNs 注册）";
    [_scrollView addSubview:locLbl];
    _localOnlySwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    _localOnlySwitch.on = YES;
    _localOnlySwitch.enabled = NO;
    _localOnlySwitch.frame = CGRectMake(w - 12 - _localOnlySwitch.bounds.size.width, y, _localOnlySwitch.bounds.size.width, _localOnlySwitch.bounds.size.height);
    [_scrollView addSubview:_localOnlySwitch];
    y += 40;

    UIButton *pairBtn = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    pairBtn.frame = CGRectMake(12, y, w - 24, 40);
    [pairBtn setTitle:@"开始加密配对" forState:UIControlStateNormal];
    [pairBtn addTarget:self action:@selector(onManualPair) forControlEvents:UIControlEventTouchUpInside];
    [_scrollView addSubview:pairBtn];
    y += 48;

    _logLabel = [[UILabel alloc] initWithFrame:CGRectMake(12, y, w - 24, 60)];
    _logLabel.backgroundColor = [UIColor whiteColor];
    _logLabel.numberOfLines = 0;
    _logLabel.font = [UIFont systemFontOfSize:12];
    _logLabel.textColor = [UIColor darkGrayColor];
    _logLabel.text = @"在安卓端打开配对窗口，选择发现的设备或手动输入地址。仅本地配对会更新安卓端的配对配置。";
    [_scrollView addSubview:_logLabel];
    y += 72;

    _scrollView.contentSize = CGSizeMake(w, y);

    _client = [[ASSamsungPairingClient alloc] init];
    _client.delegate = self;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _candidates = @[];
    [_bonjourTable reloadData];
    [_client startBonjourDiscovery];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardChanged:) name:UIKeyboardWillShowNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardChanged:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)keyboardChanged:(NSNotification *)note {
    CGRect keyboard = [self.view convertRect:[note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue] fromView:nil];
    CGFloat height = [note.name isEqual:UIKeyboardWillHideNotification] ? 0 : CGRectGetHeight(CGRectIntersection(self.view.bounds, keyboard));
    _scrollView.contentInset = _scrollView.scrollIndicatorInsets = UIEdgeInsetsMake(0, 0, height, 0);
    for (UIView *field in _scrollView.subviews) {
        if (field.isFirstResponder) [_scrollView scrollRectToVisible:CGRectInset(field.frame, 0, -6) animated:YES];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.view endEditing:YES];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_client stopBonjourDiscovery];
}

- (UILabel *)makeSectionLabel:(NSString *)text y:(CGFloat)y width:(CGFloat)w {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, y, w - 24, 22)];
    l.backgroundColor = [UIColor whiteColor];
    l.font = [UIFont boldSystemFontOfSize:14];
    l.text = text;
    return l;
}

- (UITextField *)makeTextField:(NSString *)placeholder y:(CGFloat)y width:(CGFloat)w {
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(12, y, w - 24, 32)];
    ASPrepareInput(tf);
    tf.borderStyle = UITextBorderStyleRoundedRect;
    tf.placeholder = placeholder;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.font = [UIFont systemFontOfSize:14];
    return tf;
}

- (void)pairingClient:(ASSamsungPairingClient *)client didUpdateCandidates:(NSArray *)candidates {
    (void)client;
    _candidates = candidates;
    [_bonjourTable reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return MAX(1, (NSInteger)_candidates.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"PairCand";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    if (_candidates.count == 0) {
        cell.textLabel.text = @"正在扫描局域网 _airsim-pair._tcp…";
        cell.detailTextLabel.text = @"";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        ASSamsungPairingCandidate *c = _candidates[(NSUInteger)indexPath.row];
        cell.textLabel.text = c.name;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@:%u", c.host, c.port];
        cell.selectionStyle = UITableViewCellSelectionStyleBlue;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_pairing || (NSUInteger)indexPath.row >= _candidates.count) return;
    [self.view endEditing:YES];
    _selectedCandidate = _candidates[(NSUInteger)indexPath.row];
    UIAlertView *av = [[UIAlertView alloc] initWithTitle:_selectedCandidate.name
                                                 message:@"请输入安卓端显示的 6 位配对验证码："
                                                delegate:self
                                       cancelButtonTitle:@"取消"
                                       otherButtonTitles:@"配对", nil];
    av.alertViewStyle = UIAlertViewStylePlainTextInput;
    [av textFieldAtIndex:0].keyboardType = UIKeyboardTypeNumberPad;
    [av show];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (_pairing || buttonIndex == alertView.cancelButtonIndex || !_selectedCandidate) return;
    _pairing = YES;
    NSString *code = [[alertView textFieldAtIndex:0].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    _logLabel.text = @"正在进行 X25519 + AES-GCM 加密配对…";
    [_client pairWithCandidate:_selectedCandidate code:code localOnly:_localOnlySwitch.isOn completion:^(ASPairedDevice *device, NSString *message, NSError *error) {
        _pairing = NO;
        (void)device;
        if (error) {
            _logLabel.text = [NSString stringWithFormat:@"配对失败: %@", error.localizedDescription];
        } else {
            _logLabel.text = message ?: @"配对成功";
            [[ASAppController sharedController] refreshNow];
        }
    }];
}

- (void)onManualPair {
    [self.view endEditing:YES];
    NSString *host = [_hostField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (_pairing) return;
    uint16_t port = 0, control = 0, pcm = 0;
    if (!ASParsePort(_portField.text, _tlsSwitch.isOn ? 443 : 18777, &port) ||
        (_tlsSwitch.isOn && (!ASParsePort(_ctrlPortField.text, 0, &control) || !ASParsePort(_pcmPortField.text, 0, &pcm)))) {
        _logLabel.text = @"端口必须是 1 至 65535 之间的整数。";
        return;
    }
    NSString *code = [_codeField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (host.length == 0 || code.length == 0) {
        _logLabel.text = @"请填写 IP/域名 与 6 位验证码。";
        return;
    }
    _pairing = YES;
    _logLabel.text = @"正在连接并执行加密配对…";
    [_client pairManuallyWithHost:host
                             port:port
                           useTLS:_tlsSwitch.isOn
                remoteControlPort:control
                    remotePCMPort:pcm
                             code:code
                        localOnly:_localOnlySwitch.isOn
                       completion:^(ASPairedDevice *device, NSString *message, NSError *error) {
                           _pairing = NO;
                           (void)device;
                           if (error) {
                               _logLabel.text = [NSString stringWithFormat:@"配对失败: %@", error.localizedDescription];
                           } else {
                               _logLabel.text = message ?: @"配对成功";
                               [[ASAppController sharedController] refreshNow];
                           }
                       }];
}

@end

#pragma mark - ASVoBLEPairingViewController

@interface ASVoBLEPairingViewController () <ASVoBLEControllerDelegate, UIAlertViewDelegate> {
    NSArray *_peripherals;
    UIAlertView *_sasAlert;
    NSString *_displayedCode;
}
@end

@implementation ASVoBLEPairingViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        self.title = @"VoBLE 近场蓝牙";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundView = nil;
    self.tableView.backgroundColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"扫描"
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:@selector(onScan)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [ASVoBLEController sharedController].pairingDelegate = self;
    _peripherals = [ASVoBLEController sharedController].discoveredPeripherals;
    [self.tableView reloadData];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[ASVoBLEController sharedController] stopScanning];
    [ASVoBLEController sharedController].pairingDelegate = nil;
    _sasAlert.delegate = nil;
    [_sasAlert dismissWithClickedButtonIndex:_sasAlert.cancelButtonIndex animated:NO];
    _sasAlert = nil;
    _displayedCode = nil;
}

- (void)onScan {
    [[ASVoBLEController sharedController] startScanning];
    [self.tableView reloadData];
}

- (void)vobleController:(ASVoBLEController *)controller didUpdatePeripherals:(NSArray *)peripherals {
    (void)controller;
    _peripherals = peripherals;
    [self.tableView reloadData];
}

- (void)vobleController:(ASVoBLEController *)controller didUpdateStatusText:(NSString *)statusText ready:(BOOL)ready {
    (void)controller; (void)statusText; (void)ready;
    [self.tableView reloadData];
}

- (void)vobleController:(ASVoBLEController *)controller didPresentSASCode:(NSString *)sasCode {
    (void)controller;
    UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"核对 VoBLE 安全码"
                                                 message:[NSString stringWithFormat:@"请确认安卓端显示相同的 6 位安全码：\n\n%@", sasCode]
                                                delegate:self
                                       cancelButtonTitle:@"取消"
                                       otherButtonTitles:@"一致，确认配对", nil];
    _sasAlert.delegate = nil;
    [_sasAlert dismissWithClickedButtonIndex:_sasAlert.cancelButtonIndex animated:NO];
    _displayedCode = sasCode;
    _sasAlert = av;
    [av show];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (alertView != _sasAlert) return;
    NSString *code = _displayedCode;
    _sasAlert = nil;
    _displayedCode = nil;
    if (!code || [ASVoBLEController sharedController].pendingSASCode != code) return;
    if (buttonIndex == alertView.cancelButtonIndex) {
        [[ASVoBLEController sharedController] disconnect];
    } else {
        [[ASVoBLEController sharedController] confirmPairingSASCode:code];
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { (void)tableView; return 2; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    return section == 0 ? @"蓝牙状态与操作" : @"发现的 AirSIM VoBLE 设备";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    if (section == 0) return 2;
    return MAX(1, (NSInteger)_peripherals.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"BLECell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    cell.textLabel.textColor = [UIColor blackColor];
    cell.detailTextLabel.text = @"";
    cell.accessoryType = UITableViewCellAccessoryNone;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = [ASVoBLEController sharedController].statusText;
            cell.detailTextLabel.text = [ASVoBLEController sharedController].bluetoothPoweredOn ? @"蓝牙已开启" : @"蓝牙未开启";
        } else {
            cell.textLabel.text = @"断开并解除当前 VoBLE 配对";
            cell.textLabel.textColor = [UIColor redColor];
        }
    } else {
        if (_peripherals.count == 0) {
            cell.textLabel.text = @"点击右上角“扫描”查找附近安卓设备";
            cell.textLabel.textColor = [UIColor grayColor];
        } else {
            ASVoBLEPeripheralItem *it = _peripherals[(NSUInteger)indexPath.row];
            cell.textLabel.text = it.name;
            cell.detailTextLabel.text = [NSString stringWithFormat:@"RSSI: %ld dBm", (long)it.rssi];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 1) {
        [[ASVoBLEController sharedController] unpairCurrentDevice];
        [self.tableView reloadData];
    } else if (indexPath.section == 1 && _peripherals.count > 0) {
        ASVoBLEPeripheralItem *it = _peripherals[(NSUInteger)indexPath.row];
        [[ASVoBLEController sharedController] connectToPeripheral:it.peripheral];
    }
}

@end

#pragma mark - ASCloudSettingsViewController

@interface ASCloudSettingsViewController () {
    UITextField *_urlField;
    UITextView *_logView;
}
@end

@implementation ASCloudSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"云中继与自检";
    self.view.backgroundColor = [UIColor whiteColor];

    CGFloat w = self.view.bounds.size.width;
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(12, 12, w - 24, 20)];
    lbl.backgroundColor = [UIColor whiteColor];
    lbl.font = [UIFont boldSystemFontOfSize:14];
    lbl.text = @"云中继地址 (HTTPS，使用内置 mbedTLS 1.2)";
    [self.view addSubview:lbl];

    _urlField = [[UITextField alloc] initWithFrame:CGRectMake(12, 38, w - 24, 34)];
    ASPrepareInput(_urlField);
    _urlField.borderStyle = UITextBorderStyleRoundedRect;
    _urlField.placeholder = @"输入 HTTPS 云中继地址";
    _urlField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _urlField.autocorrectionType = UITextAutocorrectionTypeNo;
    _urlField.text = [[ASLocalHistoryStore sharedStore] relayURL];
    [self.view addSubview:_urlField];

    UIButton *saveBtn = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    saveBtn.frame = CGRectMake(12, 82, (w - 32) / 2.0f, 38);
    [saveBtn setTitle:@"保存地址" forState:UIControlStateNormal];
    [saveBtn addTarget:self action:@selector(onSave) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:saveBtn];

    UIButton *testBtn = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    testBtn.frame = CGRectMake(20 + (w - 32) / 2.0f, 82, (w - 32) / 2.0f, 38);
    [testBtn setTitle:@"运行 6 步自检" forState:UIControlStateNormal];
    [testBtn addTarget:self action:@selector(onSelfTest) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:testBtn];

    // Q9: Explicit whiteColor on log UITextView
    _logView = [[UITextView alloc] initWithFrame:CGRectMake(12, 130, w - 24, self.view.bounds.size.height - 144)];
    _logView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _logView.backgroundColor = [UIColor whiteColor];
    _logView.textColor = [UIColor blackColor];
    _logView.editable = NO;
    _logView.font = [UIFont fontWithName:@"Courier" size:12] ?: [UIFont systemFontOfSize:12];
    _logView.layer.borderColor = [UIColor lightGrayColor].CGColor;
    _logView.layer.borderWidth = 1.0f;
    _logView.text = [NSString stringWithFormat:@"Device ID:\n%@\n\n自检只读取中继状态。iOS 6 客户端没有 APNs token，无法向标准中继新注册设备。",
                     [ASCloudRelayClient sharedClient].deviceID ?: @"未配置"];
    [self.view addSubview:_logView];
}

- (void)onSave {
    [self.view endEditing:YES];
    NSString *url = [_urlField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([url hasSuffix:@"/"]) url = [url substringToIndex:url.length - 1];
    _urlField.text = url;
    NSURL *relay = [NSURL URLWithString:url];
    if (url.length && (![[relay.scheme lowercaseString] isEqual:@"https"] || !relay.host.length || relay.user || relay.password || relay.query || relay.fragment || relay.path.length ||
                       (relay.port && (relay.port.integerValue <= 0 || relay.port.integerValue > 65535)))) {
        _logView.text = @"请输入有效的 HTTPS 中继地址，不要包含用户名、密码或查询参数。";
        return;
    }
    [[ASLocalHistoryStore sharedStore] setRelayURL:url];
    [[ASCloudRelayClient sharedClient] refreshStatusNow];
    _logView.text = [NSString stringWithFormat:@"已保存中继地址:\n%@\n正在刷新云中继状态…", url];
}

- (void)onSelfTest {
    [self onSave];
    if (![[ASLocalHistoryStore sharedStore].relayURL isEqual:[_urlField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]]) return;
    _logView.text = @"正在执行 6 步云中继自检…";
    [[ASCloudRelayClient sharedClient] runSelfTestWithCompletion:^(NSString *report) {
        _logView.text = report ?: @"自检完成";
    }];
}

@end
