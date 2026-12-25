#import "ASRecentsViewController.h"
#import "ASLocalHistoryStore.h"
#import "ASContactStore.h"
#import "ASAppController.h"

@interface ASRecentsViewController () {
    NSArray *_records;
}
@end

@implementation ASRecentsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStylePlain];
    if (self) {
        self.title = @"通话记录";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor whiteColor];
    self.tableView.backgroundColor = [UIColor whiteColor];
    self.navigationItem.rightBarButtonItem = self.editButtonItem;
    self.editButtonItem.title = @"编辑";
}

- (void)setEditing:(BOOL)editing animated:(BOOL)animated {
    [super setEditing:editing animated:animated];
    self.editButtonItem.title = editing ? @"完成" : @"编辑";
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadData) name:ASAppCallDidChangeNotification object:nil];
    [self reloadData];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:ASAppCallDidChangeNotification object:nil];
}

- (void)reloadData {
    _records = [[ASLocalHistoryStore sharedStore] callHistory];
    [self.tableView reloadData];
}

#pragma mark - UITableViewDataSource

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)_records.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"RecentCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    }
    // Q13: Unconditionally reset all visual properties on reuse
    ASCallRecord *rec = _records[(NSUInteger)indexPath.row];
    NSString *name = [[ASContactStore sharedStore] displayNameForNumber:rec.number];
    cell.textLabel.text = name;
    cell.textLabel.textColor = rec.missed ? [UIColor redColor] : [UIColor blackColor];

    NSString *dir = [rec.direction isEqualToString:@"outgoing"] ? @"去电" : (rec.missed ? @"未接来电" : @"来电");
    NSString *timeStr = [ASDateParser shortTimeString:rec.startedAt];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@", dir, rec.number ?: @"", timeStr];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    ASCallRecord *rec = _records[(NSUInteger)indexPath.row];
    if (rec.number.length == 0) return;
    [[ASAppController sharedController] dialNumber:rec.number simAccount:nil completion:^(NSError *error) {
        if (error) {
            UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"回拨失败"
                                                         message:error.localizedDescription
                                                        delegate:nil
                                               cancelButtonTitle:@"确定"
                                               otherButtonTitles:nil];
            [av show];
        }
    }];
}

// Q14: Consistent Chinese delete button title
- (NSString *)tableView:(UITableView *)tableView titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    return @"删除";
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        [[ASLocalHistoryStore sharedStore] deleteCallRecordAtIndex:(NSUInteger)indexPath.row];
        [self reloadData];
    }
}

@end
