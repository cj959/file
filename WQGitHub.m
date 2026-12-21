//
//  WQGitHub.m
//  WQ Files
//
//  The token is kept in the Keychain and sent only to api.github.com.
//

#import "WQGitHub.h"
#import <Security/Security.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSDictionary *WQGHKey(void)
{
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"wqfiles.github", (__bridge id)kSecAttrAccount: @"token"};
}

static NSString *WQGHToken(void)
{
    NSMutableDictionary *query = [WQGHKey() mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(result) encoding:NSUTF8StringEncoding];
}

// nil or empty removes the token.
static BOOL WQGHSetToken(NSString *token)
{
    SecItemDelete((__bridge CFDictionaryRef)WQGHKey());
    if (!token.length) return YES;
    NSMutableDictionary *item = [WQGHKey() mutableCopy];
    item[(__bridge id)kSecValueData] = [token dataUsingEncoding:NSUTF8StringEncoding];
    item[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly;
    return SecItemAdd((__bridge CFDictionaryRef)item, NULL) == errSecSuccess;
}

static void WQGHSend(NSString *method, NSString *path, NSDictionary *body, BOOL raw, void (^done)(id result, NSString *error))
{
    NSURL *url = [NSURL URLWithString:[@"https://api.github.com" stringByAppendingString:path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    if (body) request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [request setValue:[@"Bearer " stringByAppendingString:WQGHToken() ?: @""] forHTTPHeaderField:@"Authorization"];
    [request setValue:raw ? @"application/vnd.github.raw+json" : @"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id json = data && !(raw && status < 300) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        NSString *problem = error.localizedDescription;
        if (!problem && (status < 200 || status > 299)) {
            id said = [json isKindOfClass:NSDictionary.class] ? json[@"message"] : nil;
            problem = [NSString stringWithFormat:@"GitHub said %ld. %@", (long)status, said ?: @""];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(problem ? nil : raw ? data : json, problem); });
    }] resume];
}

// files: path -> tree entry. Returns the entries to change, or nil if refused.
typedef NSArray *(^WQGHPlan)(NSDictionary<NSString *, NSDictionary *> *files, NSString **problem);

// One commit on top of the branch head. Never forced: if the branch moved
// meanwhile, GitHub refuses and nothing changes.
static void WQGHCommit(NSString *repo, NSString *branch, NSString *message, WQGHPlan plan, void (^done)(NSString *error))
{
    NSString *git = [NSString stringWithFormat:@"/repos/%@/git", repo];
    NSString *ref = [branch stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    WQGHSend(@"GET", [NSString stringWithFormat:@"%@/ref/heads/%@", git, ref], nil, NO, ^(id head, NSString *e1) {
        if (e1) { done(e1); return; }
        NSString *parent = head[@"object"][@"sha"];
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/commits/%@", git, parent], nil, NO, ^(id commit, NSString *e2) {
            if (e2) { done(e2); return; }
            NSString *base = commit[@"tree"][@"sha"];
            WQGHSend(@"GET", [NSString stringWithFormat:@"%@/trees/%@?recursive=1", git, base], nil, NO, ^(id tree, NSString *e3) {
                if (e3) { done(e3); return; }
                if ([tree[@"truncated"] boolValue]) { done(@"This repository is too large to change here."); return; }
                NSMutableDictionary *files = [NSMutableDictionary dictionary];
                for (NSDictionary *entry in tree[@"tree"])
                    if (![entry[@"type"] isEqualToString:@"tree"]) files[entry[@"path"]] = entry;
                NSString *refused = nil;
                NSArray *changes = plan(files, &refused);
                if (!changes.count) { done(refused ?: @"Nothing to change."); return; }
                WQGHSend(@"POST", [git stringByAppendingString:@"/trees"], @{@"base_tree": base, @"tree": changes}, NO, ^(id made, NSString *e4) {
                    if (e4) { done(e4); return; }
                    WQGHSend(@"POST", [git stringByAppendingString:@"/commits"],
                        @{@"message": message, @"tree": made[@"sha"], @"parents": @[parent]}, NO, ^(id next, NSString *e5) {
                        if (e5) { done(e5); return; }
                        WQGHSend(@"PATCH", [NSString stringWithFormat:@"%@/refs/heads/%@", git, ref], @{@"sha": next[@"sha"]}, NO,
                            ^(id __unused r, NSString *e6) { done(e6); });
                    });
                });
            });
        });
    });
}

static NSDictionary *WQGHEntry(NSString *path, NSDictionary *like, id sha)
{
    return @{@"path": path, @"mode": like[@"mode"] ?: @"100644", @"type": like[@"type"] ?: @"blob", @"sha": sha};
}

// The paths that are `path` itself or inside it.
static NSArray<NSString *> *WQGHUnder(NSDictionary *files, NSString *path)
{
    NSString *prefix = [path stringByAppendingString:@"/"];
    NSMutableArray *found = [NSMutableArray array];
    for (NSString *key in files)
        if ([key isEqualToString:path] || [key hasPrefix:prefix]) [found addObject:key];
    return found;
}

static BOOL WQGHGoodPath(NSString *path)
{
    for (NSString *part in [path componentsSeparatedByString:@"/"])
        if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) return NO;
    return YES;
}

static void WQGHTell(UIViewController *from, NSString *text)
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [from presentViewController:alert animated:YES completion:nil];
}

static void WQGHRun(UIViewController *from, NSString *repo, NSString *branch, NSString *message, WQGHPlan plan, void (^success)(void))
{
    UIView *window = from.navigationController.view;
    window.userInteractionEnabled = NO;
    from.navigationItem.prompt = @"Committing…";
    WQGHCommit(repo, branch, message, plan, ^(NSString *error) {
        window.userInteractionEnabled = YES;
        from.navigationItem.prompt = nil;
        if (error) WQGHTell(from, error);
        else success();
    });
}

// Text viewer and editor. Save commits, unless the file changed on GitHub.
@interface WQGitHubEditor : UIViewController
@property (nonatomic, copy) NSString *repo, *branch, *path, *sha;
@end

@implementation WQGitHubEditor {
    UITextView *_text;
    NSString *_original;
}

- (void)loadView
{
    _text = [UITextView new];
    _text.editable = NO;
    _text.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    _text.autocorrectionType = UITextAutocorrectionTypeNo;
    _text.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _text.smartQuotesType = UITextSmartQuotesTypeNo;
    _text.smartDashesType = UITextSmartDashesTypeNo;
    _text.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.view = _text;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = self.path.lastPathComponent;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(leave)];
    __weak typeof(self) weakSelf = self;
    WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/git/blobs/%@", self.repo, self.sha], nil, YES, ^(id data, NSString *error) {
        [weakSelf loaded:data error:error];
    });
}

- (void)loaded:(NSData *)data error:(NSString *)error
{
    NSString *string = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    _text.text = string ?: error ?: @"This is not a text file.";
    if (!string) return;
    _original = [_text.text copy];
    _text.editable = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemSave target:self action:@selector(save)];
}

- (void)save
{
    NSString *text = [_text.text copy], *path = self.path, *sha = self.sha;
    [_text resignFirstResponder];
    WQGHRun(self, self.repo, self.branch, [@"Update " stringByAppendingString:path], ^NSArray *(NSDictionary *files, NSString **problem) {
        NSDictionary *old = files[path];
        if (![old[@"sha"] isEqualToString:sha]) { *problem = @"This file changed on GitHub. Copy your text and reopen it."; return nil; }
        return @[@{@"path": path, @"mode": old[@"mode"], @"type": @"blob", @"content": text}];
    }, ^{ [self.navigationController popViewControllerAnimated:YES]; });
}

- (void)leave
{
    if (!_original || [_original isEqualToString:_text.text]) { [self.navigationController popViewControllerAnimated:YES]; return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Discard changes?" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Keep Editing" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Discard" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *__unused a) {
        [self.navigationController popViewControllerAnimated:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

// repo == nil lists repositories; otherwise the folder `path` of repo.
@interface WQGitHubController : UITableViewController <UIDocumentPickerDelegate>
@property (nonatomic, copy) NSString *repo, *path, *branch;
@end

@implementation WQGitHubController {
    NSArray<NSDictionary *> *_items;
    NSString *_status;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = self.path.length ? self.path.lastPathComponent : self.repo ?: @"My Repos";
    if (!self.repo) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
            initWithTitle:@"Token" style:UIBarButtonItemStylePlain target:self action:@selector(askToken)];
    }
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(load) forControlEvents:UIControlEventValueChanged];
    if (self.repo) [self addMenu];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self load];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)show:(NSArray *)items status:(NSString *)status
{
    _items = items;
    _status = status;
    [self.refreshControl endRefreshing];
    [self.tableView reloadData];
}

- (NSString *)apiPath
{
    if (!self.repo) return @"/user/repos?per_page=100&sort=pushed";
    NSString *escaped = [self.path ?: @"" stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    return [NSString stringWithFormat:@"/repos/%@/contents/%@?ref=%@", self.repo, escaped,
        [self.branch stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet]];
}

- (void)load
{
    if (!WQGHToken()) { [self show:@[] status:@"Tap Token to sign in."]; return; }
    [self show:@[] status:@"Loading…"];
    __weak typeof(self) weakSelf = self;
    WQGHSend(@"GET", [self apiPath], nil, NO, ^(id json, NSString *error) {
        if (![json isKindOfClass:NSArray.class]) { [weakSelf show:@[] status:error ?: @"Unexpected answer."]; return; }
        NSSortDescriptor *kind = [NSSortDescriptor sortDescriptorWithKey:@"type" ascending:YES];
        NSSortDescriptor *name = [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES selector:@selector(localizedStandardCompare:)];
        NSArray *items = weakSelf.repo ? [json sortedArrayUsingDescriptors:@[kind, name]] : json;
        [weakSelf show:items status:[items count] ? nil : @"Nothing here."];
    });
}

- (void)askToken
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"GitHub Token"
        message:@"Use a fine-grained token with read and write access to Contents (and Workflows, to change workflow files). Save an empty box to sign out."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.secureTextEntry = YES; }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakAlert = alert;
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(UIAlertAction *__unused a) {
        BOOL saved = WQGHSetToken([weakAlert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]);
        if (saved) [weakSelf load];
        else [weakSelf show:@[] status:@"The token could not be saved to the Keychain."];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)__unused section
{
    return (NSInteger)_items.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)__unused section
{
    return _status;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSDictionary *item = _items[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = cell.defaultContentConfiguration;
    content.text = self.repo ? item[@"name"] : item[@"full_name"];
    NSString *symbol = !self.repo ? @"shippingbox" : [item[@"type"] isEqualToString:@"dir"] ? @"folder" : @"doc";
    content.image = [UIImage systemImageNamed:symbol];
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *item = _items[(NSUInteger)indexPath.row];
    if (!self.repo || [item[@"type"] isEqualToString:@"dir"]) {
        WQGitHubController *next = [[WQGitHubController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        next.repo = self.repo ?: item[@"full_name"];
        next.branch = self.branch ?: item[@"default_branch"];
        next.path = self.repo ? item[@"path"] : @"";
        [self.navigationController pushViewController:next animated:YES];
    } else if (![item[@"type"] isEqualToString:@"file"] || [item[@"size"] integerValue] > 1000000) {
        WQGHTell(self, @"Only files up to 1 MB open here. Touch and hold to share it.");
    } else {
        WQGitHubEditor *editor = [WQGitHubEditor new];
        editor.repo = self.repo;
        editor.branch = self.branch;
        editor.path = item[@"path"];
        editor.sha = item[@"sha"];
        [self.navigationController pushViewController:editor animated:YES];
    }
}

- (void)commit:(NSString *)message plan:(WQGHPlan)plan
{
    WQGHRun(self, self.repo, self.branch, message, plan, ^{ [self load]; });
}

- (NSString *)pathFor:(NSString *)name
{
    return self.path.length ? [NSString stringWithFormat:@"%@/%@", self.path, name] : name;
}

- (void)ask:(NSString *)title text:(NSString *)text done:(void (^)(NSString *answer))done
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = text;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Commit" style:UIAlertActionStyleDefault handler:^(UIAlertAction *__unused a) {
        NSString *answer = weakAlert.textFields.firstObject.text;
        if (WQGHGoodPath(answer)) done(answer);
        else WQGHTell(self, @"That is not a valid path.");
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)create:(NSString *)path
{
    [self commit:[@"Create " stringByAppendingString:path] plan:^NSArray *(NSDictionary *files, NSString **problem) {
        if (WQGHUnder(files, path).count) { *problem = @"Something with that name already exists."; return nil; }
        return @[@{@"path": path, @"mode": @"100644", @"type": @"blob", @"content": @""}];
    }];
}

- (void)addMenu
{
    __weak typeof(self) weakSelf = self;
    UIAction *file = [UIAction actionWithTitle:@"New File" image:[UIImage systemImageNamed:@"doc.badge.plus"] identifier:nil handler:^(UIAction *__unused a) {
        [weakSelf ask:@"New File" text:@"" done:^(NSString *name) { [weakSelf create:[weakSelf pathFor:name]]; }];
    }];
    // Git has no empty folders, so a new folder holds a .gitkeep file.
    UIAction *folder = [UIAction actionWithTitle:@"New Folder" image:[UIImage systemImageNamed:@"folder.badge.plus"] identifier:nil handler:^(UIAction *__unused a) {
        [weakSelf ask:@"New Folder" text:@"" done:^(NSString *name) {
            [weakSelf create:[[weakSelf pathFor:name] stringByAppendingString:@"/.gitkeep"]];
        }];
    }];
    UIAction *upload = [UIAction actionWithTitle:@"Upload Files" image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil handler:^(UIAction *__unused a) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
        picker.allowsMultipleSelection = YES;
        picker.delegate = weakSelf;
        [weakSelf presentViewController:picker animated:YES completion:nil];
    }];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"plus"] menu:[UIMenu menuWithChildren:@[file, folder, upload]]];
}

// Uploads the blobs one by one, then commits them all together. An existing
// file of the same name is replaced (the old one stays in history).
- (void)upload:(NSArray<NSURL *> *)urls from:(NSUInteger)index entries:(NSMutableArray *)entries
{
    if (index == urls.count) {
        self.view.userInteractionEnabled = YES;
        [self commit:[NSString stringWithFormat:@"Upload %lu file(s)", (unsigned long)entries.count]
                plan:^NSArray *(NSDictionary *__unused files, NSString **__unused problem) { return entries; }];
        return;
    }
    NSURL *url = urls[index];
    NSNumber *size = nil;
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
    NSData *data = size.unsignedLongLongValue <= 25000000 ? [NSData dataWithContentsOfURL:url] : nil;
    if (!data) {
        self.view.userInteractionEnabled = YES;
        WQGHTell(self, [NSString stringWithFormat:@"%@ is unreadable or over 25 MB. Nothing was committed.", url.lastPathComponent]);
        return;
    }
    self.view.userInteractionEnabled = NO;
    NSString *path = [self pathFor:url.lastPathComponent];
    WQGHSend(@"POST", [NSString stringWithFormat:@"/repos/%@/git/blobs", self.repo],
        @{@"content": [data base64EncodedStringWithOptions:0], @"encoding": @"base64"}, NO, ^(id blob, NSString *error) {
        if (error) { self.view.userInteractionEnabled = YES; WQGHTell(self, error); return; }
        [entries addObject:WQGHEntry(path, nil, blob[@"sha"])];
        [self upload:urls from:index + 1 entries:entries];
    });
}

- (void)documentPicker:(UIDocumentPickerViewController *)__unused picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    [self upload:urls from:0 entries:[NSMutableArray array]];
}

// copy == NO moves (renames); copy == YES leaves the original.
- (void)transfer:(NSString *)from to:(NSString *)to copy:(BOOL)copy
{
    [self commit:[NSString stringWithFormat:@"%@ %@ to %@", copy ? @"Copy" : @"Move", from, to]
            plan:^NSArray *(NSDictionary *files, NSString **problem) {
        if (WQGHUnder(files, to).count) { *problem = @"Something with that name already exists."; return nil; }
        NSMutableArray *changes = [NSMutableArray array];
        for (NSString *old in WQGHUnder(files, from)) {
            NSDictionary *entry = files[old];
            [changes addObject:WQGHEntry([to stringByAppendingString:[old substringFromIndex:from.length]], entry, entry[@"sha"])];
            if (!copy) [changes addObject:WQGHEntry(old, entry, NSNull.null)];
        }
        return changes;
    }];
}

- (void)remove:(NSString *)path
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[@"Delete " stringByAppendingString:path.lastPathComponent]
        message:@"This commits right away. Git history keeps the old version." preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *__unused a) {
        [self commit:[@"Delete " stringByAppendingString:path] plan:^NSArray *(NSDictionary *files, NSString **__unused problem) {
            NSMutableArray *changes = [NSMutableArray array];
            for (NSString *old in WQGHUnder(files, path)) [changes addObject:WQGHEntry(old, files[old], NSNull.null)];
            return changes;
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)share:(NSDictionary *)item
{
    WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/git/blobs/%@", self.repo, item[@"sha"]], nil, YES, ^(id data, NSString *error) {
        NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:item[@"name"]]];
        if (error || ![data writeToURL:url atomically:YES]) { WQGHTell(self, error ?: @"Could not save the file."); return; }
        UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
        [self presentViewController:sheet animated:YES completion:nil];
    });
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)__unused tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)__unused point
{
    if (!self.repo) return nil;
    NSDictionary *item = _items[(NSUInteger)indexPath.row];
    NSString *path = item[@"path"];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray *__unused suggested) {
        NSMutableArray *actions = [NSMutableArray array];
        [actions addObject:[UIAction actionWithTitle:@"Rename or Move" image:[UIImage systemImageNamed:@"pencil"] identifier:nil handler:^(UIAction *__unused a) {
            [weakSelf ask:@"New path" text:path done:^(NSString *to) { [weakSelf transfer:path to:to copy:NO]; }];
        }]];
        [actions addObject:[UIAction actionWithTitle:@"Copy To" image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction *__unused a) {
            [weakSelf ask:@"Path of the copy" text:path done:^(NSString *to) { [weakSelf transfer:path to:to copy:YES]; }];
        }]];
        if ([item[@"type"] isEqualToString:@"file"])
            [actions addObject:[UIAction actionWithTitle:@"Share" image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
                handler:^(UIAction *__unused a) { [weakSelf share:item]; }]];
        UIAction *del = [UIAction actionWithTitle:@"Delete" image:[UIImage systemImageNamed:@"trash"] identifier:nil
            handler:^(UIAction *__unused a) { [weakSelf remove:path]; }];
        del.attributes = UIMenuElementAttributesDestructive;
        [actions addObject:del];
        return [UIMenu menuWithChildren:actions];
    }];
}

@end

UIViewController *wq_github_controller(void)
{
    WQGitHubController *root = [[WQGitHubController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *window = [[UINavigationController alloc] initWithRootViewController:root];
    window.modalPresentationStyle = UIModalPresentationFullScreen;
    return window;
}
