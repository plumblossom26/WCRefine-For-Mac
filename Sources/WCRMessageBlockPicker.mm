#import "WCRMessageBlock.h"

#import "WCRConfigStore.h"
#import "WCRContactName.h"
#import "WCRGroupLeaveMemberHook.h"
#import "WCRGroupName.h"
#import "WCROriginalID.h"
#import "WCRProfileWXID.h"

#import <AppKit/AppKit.h>

@protocol WCRPrivateFriendBridgeLookup <NSObject>
+ (BOOL)shouldConcealUsername:(NSString *)username;
+ (BOOL)isSelectedUsername:(NSString *)username;
@end

static BOOL WCRConcealsPrivateFriend(NSString *username) {
    if (!username.length) return NO;
    Class<WCRPrivateFriendBridgeLookup> bridge = NSClassFromString(@"WCRPrivateFriendBridge");
    return bridge ? [bridge shouldConcealUsername:username] : NO;
}

static NSString *Trimmed(NSString *value) {
    if (![value isKindOfClass:[NSString class]]) return @"";
    return [value stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

static BOOL IsGroupID(NSString *userName) {
    return [userName hasSuffix:@"@chatroom"] || [userName hasSuffix:@"@im.chatroom"];
}

static void AddPickerRow(NSMutableArray<NSMutableDictionary<NSString *, id> *> *rows,
                         NSMutableSet<NSString *> *seen,
                         NSString *userName,
                         NSSet<NSString *> *blocked) {
    NSString *who = Trimmed(userName);
    if (!WCRMessageBlockValidSessionID(who) || [seen containsObject:who]) return;
    if (WCRConcealsPrivateFriend(who)) return;
    NSString *title = WCRContactShowNameLive(who);
    if (title.length == 0 || [title isEqualToString:who]) {
        title = WCRContactNameDisplay(who);
    }
    if (title.length == 0) title = who;
    [rows addObject:[@{
        @"userName": who,
        @"title": title,
        @"kind": IsGroupID(who) ? @"群" : @"联系人",
        @"blocked": @([blocked containsObject:who]),
    } mutableCopy]];
    [seen addObject:who];
}

@interface WCRMessageBlockPickerController : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTableView *table;
@property(nonatomic, strong) NSSearchField *searchField;
@property(nonatomic, strong) NSTextField *addField;
@property(nonatomic, strong) NSMutableArray<NSMutableDictionary<NSString *, id> *> *rows;
@property(nonatomic, strong) NSMutableArray<NSMutableDictionary<NSString *, id> *> *visible;
@end

@implementation WCRMessageBlockPickerController

- (void)present {
    if (!self.window) [self build];
    NSMutableArray<NSMutableDictionary<NSString *, id> *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSSet<NSString *> *blocked = [NSSet setWithArray:WCRMessageBlockSessions()];
    for (NSString *session in WCRMessageBlockSessions()) {
        AddPickerRow(rows, seen, session, blocked);
    }
    for (NSDictionary<NSString *, NSString *> *session in WCROriginalIDRecentSessions()) {
        AddPickerRow(rows, seen, session[@"value"], blocked);
    }
    for (NSDictionary<NSString *, NSString *> *record in WCRContactNameRecords()) {
        AddPickerRow(rows, seen, record[@"userName"], blocked);
    }
    self.rows = rows;
    self.searchField.stringValue = @"";
    self.addField.stringValue = @"";
    [self applyFilter];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)build {
    NSWindow *window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 640, 520)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.title = @"选择屏蔽的联系人或群";
    window.releasedWhenClosed = NO;
    window.level = NSFloatingWindowLevel;
    self.window = window;

    NSTextField *hint = [NSTextField labelWithString:
        @"勾选要屏蔽的人或群，取消勾选再点完成就会去掉这个人。每个人挡哪些类型，在「已屏蔽会话」里单独选；不单独选就跟随「屏蔽类型」。"];
    hint.frame = NSMakeRect(20, 460, 600, 44);
    hint.font = [NSFont systemFontOfSize:12];
    hint.maximumNumberOfLines = 3;

    self.searchField = [[NSSearchField alloc] initWithFrame:NSMakeRect(20, 424, 600, 28)];
    self.searchField.placeholderString = @"搜索名称或用户名";
    self.searchField.delegate = self;
    self.searchField.target = self;
    self.searchField.action = @selector(searchChanged:);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 148, 600, 268)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTableView *table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn *check = [[NSTableColumn alloc] initWithIdentifier:@"blocked"];
    check.title = @"屏蔽";
    check.width = 48;
    NSButtonCell *checkCell = [[NSButtonCell alloc] init];
    checkCell.buttonType = NSButtonTypeSwitch;
    checkCell.title = @"";
    check.dataCell = checkCell;
    [table addTableColumn:check];
    NSTableColumn *name = [[NSTableColumn alloc] initWithIdentifier:@"title"];
    name.title = @"名称";
    name.width = 180;
    [table addTableColumn:name];
    NSTableColumn *kind = [[NSTableColumn alloc] initWithIdentifier:@"kind"];
    kind.title = @"类型";
    kind.width = 64;
    [table addTableColumn:kind];
    NSTableColumn *who = [[NSTableColumn alloc] initWithIdentifier:@"userName"];
    who.title = @"用户名";
    who.width = 260;
    [table addTableColumn:who];
    table.dataSource = self;
    table.delegate = self;
    table.headerView = [[NSTableHeaderView alloc] init];
    scroll.documentView = table;
    self.table = table;

    self.addField = [[NSTextField alloc] initWithFrame:NSMakeRect(20, 108, 430, 24)];
    self.addField.placeholderString = @"手填用户名，例如 wxid_xxx 或 123456@chatroom";
    NSButton *add = [NSButton buttonWithTitle:@"加入名单" target:self action:@selector(addUser:)];
    add.frame = NSMakeRect(462, 104, 158, 30);

    NSButton *cancel = [NSButton buttonWithTitle:@"取消" target:self action:@selector(cancel:)];
    cancel.frame = NSMakeRect(430, 20, 88, 32);
    NSButton *done = [NSButton buttonWithTitle:@"完成" target:self action:@selector(commit:)];
    done.frame = NSMakeRect(528, 20, 92, 32);
    done.keyEquivalent = @"\r";

    for (NSView *view in @[hint, self.searchField, scroll, self.addField, add, cancel, done]) {
        [window.contentView addSubview:view];
    }
}

- (void)applyFilter {
    NSString *query = Trimmed(self.searchField.stringValue).lowercaseString;
    self.visible = [NSMutableArray array];
    for (NSMutableDictionary<NSString *, id> *row in self.rows) {
        if (query.length == 0) {
            [self.visible addObject:row];
            continue;
        }
        NSString *title = [row[@"title"] lowercaseString] ?: @"";
        NSString *who = [row[@"userName"] lowercaseString] ?: @"";
        if ([title containsString:query] || [who containsString:query]) {
            [self.visible addObject:row];
        }
    }
    [self.table reloadData];
}

- (void)searchChanged:(id)sender {
    (void)sender;
    [self applyFilter];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.searchField) [self applyFilter];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)self.visible.count;
}

- (id)tableView:(NSTableView *)tableView
objectValueForTableColumn:(NSTableColumn *)column
            row:(NSInteger)row {
    (void)tableView;
    if (row < 0 || row >= (NSInteger)self.visible.count) return nil;
    return self.visible[(NSUInteger)row][column.identifier];
}

- (void)tableView:(NSTableView *)tableView
   setObjectValue:(id)object
   forTableColumn:(NSTableColumn *)column
              row:(NSInteger)row {
    (void)tableView;
    if (row < 0 || row >= (NSInteger)self.visible.count) return;
    if (![column.identifier isEqualToString:@"blocked"]) return;
    self.visible[(NSUInteger)row][@"blocked"] = @([object boolValue]);
}

- (BOOL)tableView:(NSTableView *)tableView
shouldEditTableColumn:(NSTableColumn *)column
              row:(NSInteger)row {
    (void)tableView;
    (void)row;
    return [column.identifier isEqualToString:@"blocked"];
}

- (void)addUser:(id)sender {
    (void)sender;
    NSString *who = Trimmed(self.addField.stringValue);
    if (!WCRMessageBlockValidSessionID(who)) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"用户名无效";
        alert.informativeText = @"需要不含空格的用户名或群 ID，最长 128 个字符。";
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }
    if (WCRConcealsPrivateFriend(who)) {
        self.addField.stringValue = @"";
        return;
    }
    for (NSMutableDictionary *row in self.rows) {
        if ([row[@"userName"] isEqualToString:who]) {
            row[@"blocked"] = @YES;
            self.addField.stringValue = @"";
            [self applyFilter];
            return;
        }
    }
    NSString *title = WCRContactShowNameLive(who);
    if (title.length == 0 || [title isEqualToString:who]) {
        title = WCRContactNameDisplay(who);
    }
    if (title.length == 0) title = who;
    [self.rows insertObject:[@{
        @"userName": who,
        @"title": title,
        @"kind": IsGroupID(who) ? @"群" : @"联系人",
        @"blocked": @YES,
    } mutableCopy] atIndex:0];
    self.addField.stringValue = @"";
    [self applyFilter];
}

- (void)cancel:(id)sender {
    (void)sender;
    [self.window orderOut:nil];
}

- (void)commit:(id)sender {
    (void)sender;
    NSMutableArray<NSString *> *chosen = [NSMutableArray array];
    for (NSDictionary *row in self.rows) {
        if (![row[@"blocked"] boolValue]) continue;
        NSString *who = row[@"userName"];
        if (!WCRMessageBlockValidSessionID(who) || [chosen containsObject:who]) continue;
        [chosen addObject:who];
    }
    if (chosen.count > 256) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"最多屏蔽 256 个会话";
        alert.informativeText = @"先去掉多出来的勾选，再点完成。";
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }
    NSMutableArray<NSString *> *sessions = [NSMutableArray array];
    for (NSString *saved in WCRMessageBlockSessions()) {
        if (!WCRMessageBlockValidSessionID(saved) || !WCRConcealsPrivateFriend(saved)) continue;
        if ([sessions containsObject:saved]) continue;
        [sessions addObject:saved];
        if (sessions.count >= 256) break;
    }
    for (NSString *who in chosen) {
        if (sessions.count >= 256) break;
        if ([sessions containsObject:who]) continue;
        [sessions addObject:who];
    }
    if (!WCRMessageBlockReplaceSessions(sessions)) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"无法保存屏蔽名单";
        alert.informativeText = @"名单没有写入。请减少勾选后再试。";
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }
    WCRConfigStoreBumpRevision();
    [self.window orderOut:nil];
}

@end

static WCRMessageBlockPickerController *gMessageBlockPicker;

void WCRMessageBlockPresentPicker(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gMessageBlockPicker) {
            gMessageBlockPicker = [[WCRMessageBlockPickerController alloc] init];
        }
        [gMessageBlockPicker present];
    });
}

#pragma mark - 群内指定成员屏蔽选择器

static NSString *const kWCRAllGroupsOptionTitle = @"全局屏蔽（所有群和私聊）";

static BOOL IsAllGroupsScope(NSString *value) {
    NSString *t = Trimmed(value);
    return [t isEqualToString:kWCRMessageBlockAllGroupsKey] ||
           [t isEqualToString:kWCRAllGroupsOptionTitle];
}

static NSString *FormatGroupOption(NSString *groupID) {
    if (IsAllGroupsScope(groupID)) return kWCRAllGroupsOptionTitle;
    NSString *name = WCRContactShowNameLive(groupID);
    if (name.length == 0 || [name isEqualToString:groupID]) {
        name = WCRContactNameDisplay(groupID);
    }
    if (name.length > 0 && ![name isEqualToString:groupID]) {
        return [NSString stringWithFormat:@"%@ (%@)", name, groupID];
    }
    return groupID;
}

static NSString *ExtractGroupIDFromOption(NSString *text) {
    NSString *trimmed = Trimmed(text);
    if (trimmed.length == 0) return @"";
    if (IsAllGroupsScope(trimmed)) return kWCRMessageBlockAllGroupsKey;
    if (IsGroupID(trimmed) && WCRMessageBlockValidSessionID(trimmed)) return trimmed;
    NSRange open = [trimmed rangeOfString:@"(" options:NSBackwardsSearch];
    NSRange close = [trimmed rangeOfString:@")" options:NSBackwardsSearch];
    if (open.location != NSNotFound && close.location != NSNotFound &&
        close.location > NSMaxRange(open)) {
        NSString *inner = Trimmed([trimmed substringWithRange:
            NSMakeRange(NSMaxRange(open), close.location - NSMaxRange(open))]);
        if (IsGroupID(inner) && WCRMessageBlockValidSessionID(inner)) return inner;
    }
    return trimmed;
}

static void AddMemberRow(NSMutableArray<NSMutableDictionary<NSString *, id> *> *rows,
                         NSMutableSet<NSString *> *seen,
                         NSString *wxid,
                         NSString *fallbackName,
                         NSString *source,
                         NSSet<NSString *> *blocked) {
    NSString *who = Trimmed(wxid);
    if (!WCRMessageBlockValidSessionID(who) || IsGroupID(who) || [seen containsObject:who]) return;
    NSString *selfID = WCROriginalIDSelfWXID();
    if (selfID.length > 0 && [who isEqualToString:selfID]) return;
    if (WCRConcealsPrivateFriend(who)) return;
    NSString *title = WCRContactShowNameLive(who);
    if (title.length == 0 || [title isEqualToString:who]) {
        title = WCRContactNameDisplay(who);
    }
    if (title.length == 0 || [title isEqualToString:who]) {
        if (fallbackName.length > 0) title = fallbackName;
    }
    if (title.length == 0) title = who;
    [rows addObject:[@{
        @"wxid": who,
        @"title": title,
        @"source": source ?: @"",
        @"blocked": @([blocked containsObject:who]),
    } mutableCopy]];
    [seen addObject:who];
}

@interface WCRMessageBlockGroupMemberPickerController : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSComboBoxDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSComboBox *groupCombo;
@property(nonatomic, strong) NSSearchField *searchField;
@property(nonatomic, strong) NSTableView *table;
@property(nonatomic, strong) NSTextField *addWXIDField;
@property(nonatomic, copy) NSString *currentGroupID;
@property(nonatomic, strong) NSMutableArray<NSString *> *groupIDs;
@property(nonatomic, strong) NSMutableArray<NSMutableDictionary<NSString *, id> *> *rows;
@property(nonatomic, strong) NSMutableArray<NSMutableDictionary<NSString *, id> *> *visible;
@end

@implementation WCRMessageBlockGroupMemberPickerController

- (void)presentWithInitialGroup:(NSString * _Nullable)initialGroup {
    if (!self.window) [self build];

    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    [groups addObject:kWCRMessageBlockAllGroupsKey];
    [seen addObject:kWCRMessageBlockAllGroupsKey];
    void (^addGroup)(NSString *) = ^(NSString *gid) {
        NSString *clean = Trimmed(gid);
        if (!IsGroupID(clean) || !WCRMessageBlockValidSessionID(clean)) return;
        if (WCRConcealsPrivateFriend(clean) || [seen containsObject:clean]) return;
        [seen addObject:clean];
        [groups addObject:clean];
    };

    if (initialGroup.length > 0 && !IsAllGroupsScope(initialGroup)) addGroup(initialGroup);
    NSString *front = WCROriginalIDFrontValue();
    if (front.length > 0) addGroup(front);
    for (NSString *gid in WCRMessageBlockGroupMembersMap().allKeys) {
        addGroup(gid);
    }
    for (NSDictionary<NSString *, NSString *> *session in WCROriginalIDRecentSessions()) {
        addGroup(session[@"value"]);
    }
    for (NSDictionary<NSString *, NSString *> *record in WCRContactNameRecords()) {
        addGroup(record[@"userName"]);
    }
    self.groupIDs = groups;

    [self.groupCombo removeAllItems];
    for (NSString *gid in groups) {
        [self.groupCombo addItemWithObjectValue:FormatGroupOption(gid)];
    }

    NSString *selectedGroup = nil;
    if (initialGroup.length > 0 && (IsAllGroupsScope(initialGroup) || IsGroupID(Trimmed(initialGroup)))) {
        selectedGroup = IsAllGroupsScope(initialGroup) ? kWCRMessageBlockAllGroupsKey : Trimmed(initialGroup);
    } else if (front.length > 0 && IsGroupID(front)) {
        selectedGroup = front;
    } else {
        selectedGroup = kWCRMessageBlockAllGroupsKey;
    }

    self.searchField.stringValue = @"";
    self.addWXIDField.stringValue = @"";
    if (selectedGroup.length > 0) {
        self.groupCombo.stringValue = FormatGroupOption(selectedGroup);
        [self reloadRowsForGroup:selectedGroup];
    } else {
        self.groupCombo.stringValue = @"";
        self.currentGroupID = @"";
        self.rows = [NSMutableArray array];
        [self applyFilter];
    }

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)build {
    NSWindow *window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 680, 560)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.title = @"屏蔽群内指定成员";
    window.releasedWhenClosed = NO;
    window.level = NSFloatingWindowLevel;
    self.window = window;

    NSTextField *hint = [NSTextField labelWithString:
        @"选择「全局屏蔽（所有群和私聊）」或指定某个群聊，输入对方 wxid（可在对方资料页「微信号」行复制）或直接勾选。\n指定群仅在该群生效；全局屏蔽在所有群聊和私聊均生效；屏蔽类型跟随全局「屏蔽类型」。"];
    hint.frame = NSMakeRect(20, 502, 640, 44);
    hint.font = [NSFont systemFontOfSize:12];
    hint.maximumNumberOfLines = 3;

    NSTextField *groupLabel = [NSTextField labelWithString:@"目标群聊："];
    groupLabel.frame = NSMakeRect(20, 466, 72, 20);
    groupLabel.font = [NSFont systemFontOfSize:13];

    self.groupCombo = [[NSComboBox alloc] initWithFrame:NSMakeRect(92, 462, 568, 26)];
    self.groupCombo.editable = YES;
    self.groupCombo.completes = YES;
    self.groupCombo.placeholderString = @"选择群聊，或手动输入群 ID（如 123456@chatroom）";
    self.groupCombo.delegate = self;
    self.groupCombo.target = self;
    self.groupCombo.action = @selector(groupComboChanged:);

    self.searchField = [[NSSearchField alloc] initWithFrame:NSMakeRect(20, 424, 640, 28)];
    self.searchField.placeholderString = @"搜索成员名称或 wxid";
    self.searchField.delegate = self;
    self.searchField.target = self;
    self.searchField.action = @selector(searchChanged:);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 148, 640, 268)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTableView *table = [[NSTableView alloc] initWithFrame:scroll.bounds];

    NSTableColumn *check = [[NSTableColumn alloc] initWithIdentifier:@"blocked"];
    check.title = @"屏蔽";
    check.width = 48;
    NSButtonCell *checkCell = [[NSButtonCell alloc] init];
    checkCell.buttonType = NSButtonTypeSwitch;
    checkCell.title = @"";
    check.dataCell = checkCell;
    [table addTableColumn:check];

    NSTableColumn *name = [[NSTableColumn alloc] initWithIdentifier:@"title"];
    name.title = @"名称";
    name.width = 160;
    [table addTableColumn:name];

    NSTableColumn *source = [[NSTableColumn alloc] initWithIdentifier:@"source"];
    source.title = @"来源";
    source.width = 110;
    [table addTableColumn:source];

    NSTableColumn *who = [[NSTableColumn alloc] initWithIdentifier:@"wxid"];
    who.title = @"wxid";
    who.width = 280;
    [table addTableColumn:who];

    table.dataSource = self;
    table.delegate = self;
    table.headerView = [[NSTableHeaderView alloc] init];
    scroll.documentView = table;
    self.table = table;

    self.addWXIDField = [[NSTextField alloc] initWithFrame:NSMakeRect(20, 108, 466, 24)];
    self.addWXIDField.placeholderString = @"输入要屏蔽的群成员 wxid，例如 wxid_xxxxxxxxxxxxxx";
    self.addWXIDField.target = self;
    self.addWXIDField.action = @selector(addMemberWXID:);

    NSButton *add = [NSButton buttonWithTitle:@"加入该群屏蔽" target:self action:@selector(addMemberWXID:)];
    add.frame = NSMakeRect(498, 104, 162, 30);

    NSButton *cancel = [NSButton buttonWithTitle:@"取消" target:self action:@selector(cancel:)];
    cancel.frame = NSMakeRect(470, 20, 88, 32);
    NSButton *done = [NSButton buttonWithTitle:@"保存" target:self action:@selector(commit:)];
    done.frame = NSMakeRect(568, 20, 92, 32);

    for (NSView *view in @[hint, groupLabel, self.groupCombo, self.searchField, scroll,
                           self.addWXIDField, add, cancel, done]) {
        [window.contentView addSubview:view];
    }
}

- (void)reloadRowsForGroup:(NSString *)groupID {
    NSString *clean = ExtractGroupIDFromOption(groupID);
    self.currentGroupID = clean;
    NSMutableArray<NSMutableDictionary<NSString *, id> *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    const BOOL isGlobal = IsAllGroupsScope(clean);
    NSSet<NSString *> *blocked = [NSSet setWithArray:
        (isGlobal || IsGroupID(clean)) ? WCRMessageBlockGroupMembersForGroup(clean) : @[]];

    if (isGlobal) {
        for (NSString *wxid in WCRMessageBlockGroupMembersForGroup(kWCRMessageBlockAllGroupsKey)) {
            AddMemberRow(rows, seen, wxid, nil, @"全局已屏蔽", blocked);
        }
    } else if (IsGroupID(clean)) {
        for (NSString *wxid in WCRMessageBlockGroupMembersForGroup(clean)) {
            AddMemberRow(rows, seen, wxid, nil, @"已屏蔽", blocked);
        }
        for (NSDictionary<NSString *, NSString *> *speaker in WCROriginalIDRecentGroupSpeakers(clean)) {
            AddMemberRow(rows, seen, speaker[@"wxid"], speaker[@"nickName"], @"本群最近发言", blocked);
        }
        for (NSDictionary<NSString *, NSString *> *member in WCRGroupLeaveQueryRoomMembers(clean)) {
            AddMemberRow(rows, seen, member[@"wxid"], member[@"displayName"], @"本群成员", blocked);
        }
    }
    for (NSDictionary<NSString *, NSString *> *prof in WCRProfileWXIDRecentProfiles()) {
        AddMemberRow(rows, seen, prof[@"wxid"], prof[@"nickName"], @"最近查看资料", blocked);
    }
    self.rows = rows;
    [self applyFilter];
}

- (void)groupComboChanged:(id)sender {
    (void)sender;
    NSString *gid = ExtractGroupIDFromOption(self.groupCombo.stringValue);
    if (![gid isEqualToString:self.currentGroupID ?: @""]) {
        [self reloadRowsForGroup:gid];
    }
}

- (void)comboBoxSelectionDidChange:(NSNotification *)notification {
    (void)notification;
    NSInteger idx = self.groupCombo.indexOfSelectedItem;
    if (idx >= 0 && idx < (NSInteger)self.groupIDs.count) {
        [self reloadRowsForGroup:self.groupIDs[(NSUInteger)idx]];
    }
}

- (void)applyFilter {
    NSString *query = Trimmed(self.searchField.stringValue).lowercaseString;
    self.visible = [NSMutableArray array];
    for (NSMutableDictionary<NSString *, id> *row in self.rows) {
        if (query.length == 0) {
            [self.visible addObject:row];
            continue;
        }
        NSString *title = [row[@"title"] lowercaseString] ?: @"";
        NSString *who = [row[@"wxid"] lowercaseString] ?: @"";
        if ([title containsString:query] || [who containsString:query]) {
            [self.visible addObject:row];
        }
    }
    [self.table reloadData];
}

- (void)searchChanged:(id)sender {
    (void)sender;
    [self applyFilter];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.searchField) {
        [self applyFilter];
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)self.visible.count;
}

- (id)tableView:(NSTableView *)tableView
objectValueForTableColumn:(NSTableColumn *)column
            row:(NSInteger)row {
    (void)tableView;
    if (row < 0 || row >= (NSInteger)self.visible.count) return nil;
    return self.visible[(NSUInteger)row][column.identifier];
}

- (void)tableView:(NSTableView *)tableView
   setObjectValue:(id)object
   forTableColumn:(NSTableColumn *)column
              row:(NSInteger)row {
    (void)tableView;
    if (row < 0 || row >= (NSInteger)self.visible.count) return;
    if (![column.identifier isEqualToString:@"blocked"]) return;
    self.visible[(NSUInteger)row][@"blocked"] = @([object boolValue]);
}

- (BOOL)tableView:(NSTableView *)tableView
shouldEditTableColumn:(NSTableColumn *)column
              row:(NSInteger)row {
    (void)tableView;
    (void)row;
    return [column.identifier isEqualToString:@"blocked"];
}

- (void)addMemberWXID:(id)sender {
    (void)sender;
    NSString *who = Trimmed(self.addWXIDField.stringValue);
    if (!WCRMessageBlockValidSessionID(who) || IsGroupID(who)) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"成员 wxid 无效";
        alert.informativeText = @"请输入不含空格的个人 wxid（如 wxid_xxx），不能填写群 ID。";
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }
    NSString *selfID = WCROriginalIDSelfWXID();
    if (selfID.length > 0 && [who isEqualToString:selfID]) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"不能屏蔽自己";
        alert.informativeText = @"不能将当前登录账号加入屏蔽名单。";
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }
    if (WCRConcealsPrivateFriend(who)) {
        self.addWXIDField.stringValue = @"";
        return;
    }
    for (NSMutableDictionary *row in self.rows) {
        if ([row[@"wxid"] isEqualToString:who]) {
            row[@"blocked"] = @YES;
            self.addWXIDField.stringValue = @"";
            [self applyFilter];
            return;
        }
    }
    NSString *title = WCRContactShowNameLive(who);
    if (title.length == 0 || [title isEqualToString:who]) {
        title = WCRContactNameDisplay(who);
    }
    if (title.length == 0) title = who;
    [self.rows insertObject:[@{
        @"wxid": who,
        @"title": title,
        @"source": @"手动添加",
        @"blocked": @YES,
    } mutableCopy] atIndex:0];
    self.addWXIDField.stringValue = @"";
    [self applyFilter];
}

- (void)cancel:(id)sender {
    (void)sender;
    [self.window orderOut:nil];
}

- (void)commit:(id)sender {
    (void)sender;
    NSString *groupID = ExtractGroupIDFromOption(self.groupCombo.stringValue);
    const BOOL validScope = IsAllGroupsScope(groupID) ||
                            (IsGroupID(groupID) && WCRMessageBlockValidSessionID(groupID));
    if (!validScope) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"请先选择范围或输入有效的群 ID";
        alert.informativeText = @"可选择「全局屏蔽（所有群和私聊）」，或输入以 @chatroom / @im.chatroom 结尾的群 ID。";
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }
    if (WCRConcealsPrivateFriend(groupID)) {
        [self.window orderOut:nil];
        return;
    }

    NSMutableArray<NSString *> *members = [NSMutableArray array];
    // 保留该群中已隐藏的私密好友规则，避免编辑界面误删。
    for (NSString *saved in WCRMessageBlockGroupMembersForGroup(groupID)) {
        if (WCRConcealsPrivateFriend(saved) && ![members containsObject:saved]) {
            [members addObject:saved];
        }
    }
    for (NSDictionary *row in self.rows) {
        if (![row[@"blocked"] boolValue]) continue;
        NSString *who = row[@"wxid"];
        if (!WCRMessageBlockValidSessionID(who) || IsGroupID(who)) continue;
        if (![members containsObject:who]) [members addObject:who];
    }

    if (!WCRMessageBlockReplaceGroupMembersForGroup(groupID, members)) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"无法保存群成员屏蔽名单";
        alert.informativeText = @"群成员屏蔽规则总数最多 256 条，请减少勾选后再试。";
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }
    WCRConfigStoreBumpRevision();
    [self.window orderOut:nil];
}

@end

static WCRMessageBlockGroupMemberPickerController *gGroupMemberPicker;

void WCRMessageBlockPresentGroupMemberPicker(void) {
    WCRMessageBlockPresentGroupMemberPickerForGroup(nil);
}

void WCRMessageBlockPresentGroupMemberPickerForGroup(NSString *groupID) {
    NSString *copy = [groupID copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gGroupMemberPicker) {
            gGroupMemberPicker = [[WCRMessageBlockGroupMemberPickerController alloc] init];
        }
        [gGroupMemberPicker presentWithInitialGroup:copy];
    });
}
