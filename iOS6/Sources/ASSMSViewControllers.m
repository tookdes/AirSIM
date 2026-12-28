#import "ASSMSViewControllers.h"
#import "ASLocalHistoryStore.h"
#import "ASContactStore.h"
#import "ASAppController.h"
#import "ASVoWLANClient.h"

static void ASShowDeleteWarning(void) {
    [[[UIAlertView alloc] initWithTitle:@"本机短信记录未完全更新" message:@"请检查存储空间后重新打开短信列表。"
        delegate:nil cancelButtonTitle:@"确定" otherButtonTitles:nil] show];
}

#pragma mark - ASSMSListViewController

@interface ASSMSListViewController () <UIAlertViewDelegate> {
    NSArray *_threads;
}
@end

@implementation ASSMSListViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStylePlain];
    if (self) {
        self.title = @"短信";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor whiteColor];
    self.tableView.backgroundColor = [UIColor whiteColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"同步"
                                                                             style:UIBarButtonItemStylePlain
                                                                            target:self
                                                                            action:@selector(onSyncSMS)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCompose
                                                                                           target:self
                                                                                           action:@selector(onNewSMS)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadData) name:ASAppSMSDidUpdateNotification object:nil];
    [self reloadData];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:ASAppSMSDidUpdateNotification object:nil];
}

- (void)reloadData {
    _threads = [[ASLocalHistoryStore sharedStore] smsThreads];
    [self.tableView reloadData];
}

- (void)onSyncSMS {
    [[ASVoWLANClient sharedClient] fetchSMSWithCompletion:^(NSArray *messages, NSError *error) {
        (void)error;
        if (messages.count > 0) {
            [[ASLocalHistoryStore sharedStore] mergeIncomingSMSMessages:messages];
            [self reloadData];
        }
    }];
}

- (void)onNewSMS {
    UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"新建短信"
                                                 message:@"请输入收件人手机号："
                                                delegate:self
                                       cancelButtonTitle:@"取消"
                                       otherButtonTitles:@"打开对话", nil];
    av.alertViewStyle = UIAlertViewStylePlainTextInput;
    [av textFieldAtIndex:0].keyboardType = UIKeyboardTypePhonePad;
    [av show];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == alertView.cancelButtonIndex) return;
    NSString *num = [[[alertView textFieldAtIndex:0] text] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (num.length == 0) return;
    ASSMSChatViewController *chat = [[ASSMSChatViewController alloc] initWithSender:num];
    [self.navigationController pushViewController:chat animated:YES];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)_threads.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"SMSThreadCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    }
    NSDictionary *t = _threads[(NSUInteger)indexPath.row];
    NSString *sender = t[@"sender"] ?: @"";
    ASSMSMessage *latest = t[@"latest"];

    cell.textLabel.text = [[ASContactStore sharedStore] displayNameForNumber:sender];
    NSString *timeStr = [ASDateParser shortTimeString:latest.timestamp];
    NSString *line = [latest simLineLabel];
    cell.detailTextLabel.text = line.length > 0
        ? [NSString stringWithFormat:@"%@ · %@ · %@", timeStr, line, latest.content ?: @""]
        : [NSString stringWithFormat:@"%@ · %@", timeStr, latest.content ?: @""];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *t = _threads[(NSUInteger)indexPath.row];
    NSString *sender = t[@"sender"];
    if (sender.length == 0) return;
    ASSMSChatViewController *chat = [[ASSMSChatViewController alloc] initWithSender:sender];
    [self.navigationController pushViewController:chat animated:YES];
}

// Q14: Chinese delete button title
- (NSString *)tableView:(UITableView *)tableView titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    return @"删除";
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        NSDictionary *t = _threads[(NSUInteger)indexPath.row];
        NSString *sender = t[@"sender"];
        if (sender.length > 0) {
            if (![[ASLocalHistoryStore sharedStore] deleteSMSThreadForSender:sender]) ASShowDeleteWarning();
            [self reloadData];
        }
    }
}

@end

#pragma mark - ASSMSChatViewController

@interface ASSMSChatViewController () <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate, UIActionSheetDelegate> {
    NSString *_sender;
    NSArray *_messages;
    UITableView *_tableView;
    UIButton *_simButton;
    UIView *_inputBar;
    UITextField *_textField;
    UIButton *_sendButton;
    NSString *_selectedSIMSlotID;
    NSString *_simAgentID;
    NSArray *_displayedSlots;
    BOOL _simUserSelected;
    CGFloat _keyboardHeight;
}
@end

@implementation ASSMSChatViewController

- (instancetype)initWithSender:(NSString *)sender {
    self = [super init];
    if (self) {
        _sender = [sender copy];
        self.title = [[ASContactStore sharedStore] displayNameForNumber:sender];
        self.hidesBottomBarWhenPushed = YES;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor whiteColor];

    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    CGFloat barH = 44.0f;

    _tableView = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, w, h - barH) style:UITableViewStylePlain];
    _tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _tableView.backgroundColor = [UIColor whiteColor];
    _tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    _tableView.dataSource = self;
    _tableView.delegate = self;
    [self.view addSubview:_tableView];

    _simButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _simButton.frame = CGRectMake(0, h - barH - 28.0f, w, 28.0f);
    _simButton.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    _simButton.backgroundColor = [UIColor colorWithWhite:0.97 alpha:1.0];
    _simButton.titleLabel.font = [UIFont systemFontOfSize:12];
    _simButton.titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    _simButton.contentEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 10);
    [_simButton setTitleColor:[UIColor colorWithRed:0.15 green:0.45 blue:0.85 alpha:1.0] forState:UIControlStateNormal];
    [_simButton setTitle:@"发送线路：默认 SIM 卡 ▾" forState:UIControlStateNormal];
    [_simButton addTarget:self action:@selector(onSelectSIM) forControlEvents:UIControlEventTouchUpInside];
    UIView *simBorder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 1.0f)];
    simBorder.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleBottomMargin;
    simBorder.backgroundColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    [_simButton addSubview:simBorder];
    _simButton.hidden = YES;
    [self.view addSubview:_simButton];

    _inputBar = [[UIView alloc] initWithFrame:CGRectMake(0, h - barH, w, barH)];
    _inputBar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    _inputBar.backgroundColor = [UIColor colorWithWhite:0.95 alpha:1.0];

    _textField = [[UITextField alloc] initWithFrame:CGRectMake(8, 7, w - 82, 30)];
    _textField.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _textField.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    _textField.borderStyle = UITextBorderStyleRoundedRect;
    _textField.placeholder = @"输入短信内容…";
    _textField.returnKeyType = UIReturnKeySend;
    _textField.delegate = self;
    [_inputBar addSubview:_textField];

    _sendButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    _sendButton.frame = CGRectMake(w - 66, 7, 58, 30);
    _sendButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [_sendButton setTitle:@"发送" forState:UIControlStateNormal];
    [_sendButton addTarget:self action:@selector(onSend) forControlEvents:UIControlEventTouchUpInside];
    [_inputBar addSubview:_sendButton];

    [self.view addSubview:_inputBar];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"呼叫"
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:@selector(onCallSender)];
    [self reloadMessages];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadMessages) name:ASAppSMSDidUpdateNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(syncSIMSelection) name:ASAppStateDidChangeNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onKeyboardWillShow:) name:UIKeyboardWillShowNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onKeyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
    [self syncSIMSelection];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)layoutBars {
    CGFloat barH = 44.0f;
    CGFloat simH = _simButton.hidden ? 0.0f : 28.0f;
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    _tableView.frame = CGRectMake(0, 0, w, MAX(0.0f, h - barH - simH - _keyboardHeight));
    _simButton.frame = CGRectMake(0, h - barH - simH - _keyboardHeight, w, simH);
    _inputBar.frame = CGRectMake(0, h - barH - _keyboardHeight, w, barH);
}

- (void)syncSIMSelection {
    NSString *aid = [[ASAppController sharedController] activeAgentID];
    ASPairedDevice *dev = [[ASLocalHistoryStore sharedStore] deviceForAgentID:aid];
    if (![_simAgentID ?: @"" isEqualToString:aid ?: @""]) {
        _simAgentID = [aid copy];
        _selectedSIMSlotID = nil;
        _simUserSelected = NO;
    }
    ASSIMSlot *current = nil;
    for (ASSIMSlot *slot in dev.simSlots) {
        if ([slot.slotID isEqualToString:_selectedSIMSlotID]) {
            current = slot;
            break;
        }
    }
    if (_selectedSIMSlotID.length > 0 && !current) {
        _selectedSIMSlotID = nil;
        _simUserSelected = NO;
    }
    if (!_simUserSelected && dev.simSlots.count > 1) {
        ASSIMSlot *suggested = [[ASLocalHistoryStore sharedStore] suggestedSIMSlotForSender:_sender agentID:aid candidates:dev.simSlots];
        _selectedSIMSlotID = [suggested.slotID copy];
        current = suggested;
    }
    _simButton.hidden = (dev.simSlots.count <= 1);
    NSString *label = current ? [current displayName] : @"默认 SIM 卡";
    [_simButton setTitle:[NSString stringWithFormat:@"发送线路：%@ ▾", label] forState:UIControlStateNormal];
    [self layoutBars];
}

- (void)reloadMessages {
    _messages = [[ASLocalHistoryStore sharedStore] messagesForSender:_sender];
    [self syncSIMSelection];
    [_tableView reloadData];
    if (_messages.count > 0) {
        NSIndexPath *last = [NSIndexPath indexPathForRow:(NSInteger)_messages.count - 1 inSection:0];
        [_tableView scrollToRowAtIndexPath:last atScrollPosition:UITableViewScrollPositionBottom animated:NO];
    }
}

- (void)onKeyboardWillShow:(NSNotification *)n {
    CGRect kb = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect localKB = [self.view convertRect:kb fromView:nil];
    CGFloat kh = self.view.bounds.size.height - localKB.origin.y;
    if (kh < 0) kh = 0;
    _keyboardHeight = kh;
    [UIView animateWithDuration:0.25 animations:^{
        [self layoutBars];
    }];
}

- (void)onKeyboardWillHide:(NSNotification *)n {
    (void)n;
    _keyboardHeight = 0.0f;
    [UIView animateWithDuration:0.25 animations:^{
        [self layoutBars];
    }];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    (void)textField;
    [self onSend];
    return YES;
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView == _tableView) [_textField resignFirstResponder];
}

- (void)onSelectSIM {
    [_textField resignFirstResponder];
    NSString *aid = [[ASAppController sharedController] activeAgentID];
    ASPairedDevice *dev = [[ASLocalHistoryStore sharedStore] deviceForAgentID:aid];
    if (dev.simSlots.count <= 1) return;
    UIActionSheet *sheet = [[UIActionSheet alloc] initWithTitle:@"选择发送 SMS 的 SIM 卡"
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
    [sheet showInView:self.view];
}

- (void)actionSheet:(UIActionSheet *)actionSheet clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == actionSheet.cancelButtonIndex) return;
    if (buttonIndex == 0) {
        _selectedSIMSlotID = nil;
        _simUserSelected = YES;
        [self syncSIMSelection];
        return;
    }
    NSString *aid = [[ASAppController sharedController] activeAgentID];
    ASPairedDevice *dev = [[ASLocalHistoryStore sharedStore] deviceForAgentID:aid];
    NSUInteger idx = (NSUInteger)(buttonIndex - 1);
    if (idx < _displayedSlots.count && [_simAgentID isEqual:aid]) {
        ASSIMSlot *slot = _displayedSlots[idx];
        if (![[dev.simSlots valueForKey:@"slotID"] containsObject:slot.slotID]) return;
        _selectedSIMSlotID = [slot.slotID copy];
        _simUserSelected = YES;
        [self syncSIMSelection];
    }
}

- (void)onSend {
    if (!_sendButton.enabled) return;
    NSString *draft = [_textField.text copy];
    NSString *text = [draft stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) return;
    _sendButton.enabled = NO;
    [[ASAppController sharedController] sendSMSTo:_sender message:text simAccount:_selectedSIMSlotID completion:^(NSError *error) {
        _sendButton.enabled = YES;
        if (error) {
            UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"发送失败"
                                                         message:error.localizedDescription
                                                        delegate:nil
                                               cancelButtonTitle:@"确定"
                                               otherButtonTitles:nil];
            [av show];
        } else {
            if ([_textField.text isEqual:draft]) _textField.text = @"";
            [self reloadMessages];
        }
    }];
}

- (void)onCallSender {
    [self syncSIMSelection];
    [[ASAppController sharedController] dialNumber:_sender simAccount:_selectedSIMSlotID completion:^(NSError *error) {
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

#pragma mark - Table DataSource & Bubble Layout (Q13 Clean Reuse)

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)_messages.count;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    ASSMSMessage *m = _messages[(NSUInteger)indexPath.row];
    NSString *txt = m.content ?: @"";
    CGFloat maxW = tableView.bounds.size.width * 0.72f - 20.0f;
    CGSize sz = [txt sizeWithFont:[UIFont systemFontOfSize:15]
                constrainedToSize:CGSizeMake(maxW, 2000.0f)
                    lineBreakMode:NSLineBreakByWordWrapping];
    return MAX(46.0f, sz.height + 34.0f);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"BubbleCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    // Q13: Remove dynamically added subviews cleanly before configuring
    for (UIView *sub in [cell.contentView.subviews copy]) {
        [sub removeFromSuperview];
    }

    ASSMSMessage *m = _messages[(NSUInteger)indexPath.row];
    NSString *txt = m.content ?: @"";
    CGFloat maxW = tableView.bounds.size.width * 0.72f;
    CGSize sz = [txt sizeWithFont:[UIFont systemFontOfSize:15]
                constrainedToSize:CGSizeMake(maxW - 20.0f, 2000.0f)
                    lineBreakMode:NSLineBreakByWordWrapping];

    CGFloat bubbleW = MAX(60.0f, sz.width + 20.0f);
    CGFloat bubbleH = sz.height + 16.0f;
    CGFloat x = m.isOutgoing ? (tableView.bounds.size.width - bubbleW - 12.0f) : 12.0f;

    UIView *bubble = [[UIView alloc] initWithFrame:CGRectMake(x, 4.0f, bubbleW, bubbleH)];
    bubble.layer.cornerRadius = 10.0f;
    bubble.backgroundColor = m.isOutgoing
        ? [UIColor colorWithRed:0.18 green:0.56 blue:0.92 alpha:1.0]
        : [UIColor colorWithWhite:0.92 alpha:1.0];

    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(10.0f, 8.0f, bubbleW - 20.0f, sz.height)];
    lbl.backgroundColor = [UIColor clearColor];
    lbl.numberOfLines = 0;
    lbl.font = [UIFont systemFontOfSize:15];
    lbl.textColor = m.isOutgoing ? [UIColor whiteColor] : [UIColor blackColor];
    lbl.text = txt;
    [bubble addSubview:lbl];
    [cell.contentView addSubview:bubble];

    CGFloat metaW = MAX(bubbleW, MIN(tableView.bounds.size.width - 24.0f, 180.0f));
    CGFloat metaX = m.isOutgoing ? (tableView.bounds.size.width - metaW - 12.0f) : 12.0f;
    UILabel *ts = [[UILabel alloc] initWithFrame:CGRectMake(metaX, bubbleH + 6.0f, metaW, 12.0f)];
    ts.backgroundColor = [UIColor clearColor];
    ts.font = [UIFont systemFontOfSize:10];
    ts.textColor = [UIColor grayColor];
    ts.textAlignment = m.isOutgoing ? NSTextAlignmentRight : NSTextAlignmentLeft;
    NSString *timeStr = [ASDateParser shortTimeString:m.timestamp];
    NSString *line = [m simLineLabel];
    ts.text = line.length > 0 ? [NSString stringWithFormat:@"%@ · %@", line, timeStr] : timeStr;
    [cell.contentView addSubview:ts];

    return cell;
}

- (NSString *)tableView:(UITableView *)tableView titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    return @"删除";
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        ASSMSMessage *m = _messages[(NSUInteger)indexPath.row];
        if (![[ASLocalHistoryStore sharedStore] deleteSMSMessage:m]) ASShowDeleteWarning();
        [self reloadMessages];
    }
}

@end
