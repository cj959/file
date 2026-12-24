//
//  WQGitHub.m
//  WQ Files
//
//  The token is kept in the Keychain and sent only to api.github.com.
//

#import "WQGitHub.h"
#import "WQTerminal.h"
#import "WQPatch.h"
#import "WQReport.h"
#import "WQDiff.h"
#import "WQMerge.h"
#import "WQHistory.h"
#import "WQEditing.h"
#import "WQArchive.h"
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <UserNotifications/UserNotifications.h>

static NSDictionary *WQGHKey(void)
{
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"wqfiles.github", (__bridge id)kSecAttrAccount: @"token"};
}

// Kept in memory too: the Keychain item cannot be read while the screen is locked.
static NSString *WQGHCachedToken;

static NSString *WQGHToken(void)
{
    if (WQGHCachedToken) return WQGHCachedToken;
    NSMutableDictionary *query = [WQGHKey() mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess) return nil;
    WQGHCachedToken = [[NSString alloc] initWithData:CFBridgingRelease(result) encoding:NSUTF8StringEncoding];
    return WQGHCachedToken;
}

// nil or empty removes the token. A failed save keeps the previous one.
static BOOL WQGHSetToken(NSString *token)
{
    WQGHCachedToken = nil;
    if (!token.length) {
        OSStatus gone = SecItemDelete((__bridge CFDictionaryRef)WQGHKey());
        return gone == errSecSuccess || gone == errSecItemNotFound;
    }
    NSDictionary *value = @{(__bridge id)kSecValueData: [token dataUsingEncoding:NSUTF8StringEncoding],
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)WQGHKey(), (__bridge CFDictionaryRef)value);
    if (status != errSecItemNotFound) return status == errSecSuccess;
    NSMutableDictionary *item = [WQGHKey() mutableCopy];
    [item addEntriesFromDictionary:value];
    return SecItemAdd((__bridge CFDictionaryRef)item, NULL) == errSecSuccess;
}

// Deletes the secrets and settings that versions up to 0.9.80 saved for a removed feature.
__attribute__((constructor)) static void WQGHForgetOldSecrets(void)
{
    @autoreleasepool {
        SecItemDelete((__bridge CFDictionaryRef)@{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: @"wqfiles.remote"});
        for (NSString *name in @[@"wqRemoteKey", @"wqRemoteAskKey", @"wqRemoteRelay", @"wqRemoteOn", @"wqRemoteQueue"])
            [NSUserDefaults.standardUserDefaults removeObjectForKey:name];
    }
}

// Follows a redirect only where the GitHub token may go.
@interface WQGHSameHost : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic) BOOL never;
@end
@implementation WQGHSameHost
- (void)URLSession:(NSURLSession *)__unused session task:(NSURLSessionTask *)__unused task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)__unused response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))done
{
    NSURL *url = request.URL;
    BOOL trusted = [url.scheme.lowercaseString isEqualToString:@"https"]
        && [url.host.lowercaseString isEqualToString:@"api.github.com"] && !url.port && !url.user && !url.password;
    done(!self.never && trusted ? request : nil);
}
@end

// GitHub's replies to GETs, each with its ETag. Kept in memory only, and per
// token, so one account is never answered with another's reply.
static NSCache<NSString *, NSArray *> *WQGHReplies(void)
{
    static NSCache *replies;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        replies = [NSCache new];
        replies.totalCostLimit = 16 * 1024 * 1024;
    });
    return replies;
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
    // Ask "has this changed?": GitHub answers 304, with no body, if it has not.
    NSString *key = !raw && [method isEqualToString:@"GET"] ? [NSString stringWithFormat:@"%@ %@", WQGHToken() ?: @"", path] : nil;
    NSArray *kept = key ? [WQGHReplies() objectForKey:key] : nil;
    if (kept) [request setValue:kept[0] forHTTPHeaderField:@"If-None-Match"];
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (kept && !error && status == 304) {
            data = kept[1];
            status = 200;
        } else if (key && !error && status == 200 && data) {
            NSString *tag = [(NSHTTPURLResponse *)response valueForHTTPHeaderField:@"ETag"];
            if (tag) [WQGHReplies() setObject:@[tag, data] forKey:key cost:data.length];
        }
        id json = data && !(raw && status < 300) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        NSString *problem = error.localizedDescription;
        if (!problem && (status < 200 || status > 299)) {
            id said = [json isKindOfClass:NSDictionary.class] ? json[@"message"] : nil;
            problem = [NSString stringWithFormat:@"GitHub said %ld. %@", (long)status, said ?: @""];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(problem ? nil : raw ? data : json, problem); });
    }];
    task.delegate = [WQGHSameHost new];
    [task resume];
}

// Every page of a list, up to 10. path has per_page=100. key names the array
// when GitHub wraps it in an object; done then gets the same shape back.
static void WQGHPages(NSString *path, NSString *key, NSUInteger page, NSMutableArray *all, void (^done)(id result, NSString *error))
{
    WQGHSend(@"GET", [NSString stringWithFormat:@"%@&page=%lu", path, (unsigned long)page], nil, NO, ^(id json, NSString *error) {
        id items = key ? ([json isKindOfClass:NSDictionary.class] ? json[key] : nil) : json;
        if (error || ![items isKindOfClass:NSArray.class]) { done(nil, error ?: @"Unexpected answer."); return; }
        [all addObjectsFromArray:items];
        if ([items count] == 100 && page < 10) WQGHPages(path, key, page + 1, all, done);
        else done(key ? @{key: all} : all, nil);
    });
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

static void WQGHChoose(UIViewController *from, NSString *title, NSArray<UIAlertAction *> *actions);
static UIAlertAction *WQGHChoice(NSString *title, void (^run)(void));

// Edits waiting to go in one commit: path -> {sha: the version edited, text}.
// Kept in memory only, per repository and branch.
static NSMutableDictionary *WQGHStaged(NSString *repo, NSString *branch)
{
    static NSMutableDictionary *all;
    if (!all) all = [NSMutableDictionary dictionary];
    NSString *key = [NSString stringWithFormat:@"%@@%@", repo, branch];
    if (!all[key]) all[key] = [NSMutableDictionary dictionary];
    return all[key];
}

// Text viewer and editor. Save commits or stages; a commit is refused if the file changed on GitHub.
@interface WQGitHubEditor : UIViewController <WQUnsavedEditing>
@property (nonatomic, copy) NSString *repo, *branch, *path, *sha;
- (BOOL)unsaved;
- (void)leave;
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
    // A staged file keeps the version it was edited from.
    NSString *staged = WQGHStaged(self.repo, self.branch)[self.path][@"sha"];
    if (staged) self.sha = staged;
    if (self.sha) { [self fetch]; return; }
    // Text search only knows the default branch: ask for this branch's file.
    __weak typeof(self) weakSelf = self;
    NSString *address = [NSString stringWithFormat:@"/repos/%@/contents/%@?ref=%@", self.repo,
        [self.path stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet],
        [self.branch stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet]];
    WQGHSend(@"GET", address, nil, NO, ^(id json, NSString *error) {
        NSString *found = [json isKindOfClass:NSDictionary.class] ? json[@"sha"] : nil;
        if (!found) { [weakSelf loaded:nil error:error]; return; }
        weakSelf.sha = found;
        [weakSelf fetch];
    });
}

- (void)fetch
{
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
    NSString *staged = WQGHStaged(self.repo, self.branch)[self.path][@"text"];
    if (staged) _text.text = staged;
    _original = [_text.text copy];
    _text.editable = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemSave target:self action:@selector(save)];
}

- (void)save
{
    [_text resignFirstResponder];
    WQGHChoose(self, @"Save", @[WQGHChoice(@"Commit Now", ^{ [self commitNow]; }),
        WQGHChoice(@"Stage for Later", ^{
            WQGHStaged(self.repo, self.branch)[self.path] = @{@"sha": self.sha, @"text": [self->_text.text copy]};
            [self.navigationController popViewControllerAnimated:YES];
        })]);
}

- (void)commitNow
{
    NSString *text = [_text.text copy], *path = self.path, *sha = self.sha;
    [_text resignFirstResponder];
    WQGHRun(self, self.repo, self.branch, [@"Update " stringByAppendingString:path], ^NSArray *(NSDictionary *files, NSString **problem) {
        NSDictionary *old = files[path];
        if (![old[@"sha"] isEqualToString:sha]) { *problem = @"This file changed on GitHub. Copy your text and reopen it."; return nil; }
        return @[@{@"path": path, @"mode": old[@"mode"], @"type": @"blob", @"content": text}];
    }, ^{
        [WQGHStaged(self.repo, self.branch) removeObjectForKey:path];
        [self.navigationController popViewControllerAnimated:YES];
    });
}

- (BOOL)unsaved
{
    return _original && ![_original isEqualToString:_text.text];
}

- (void)leave
{
    if (!self.unsaved) { [self.navigationController popViewControllerAnimated:YES]; return; }
    __weak typeof(self) weakSelf = self;
    [self confirmLeaveThen:^{ [weakSelf.navigationController popViewControllerAnimated:YES]; }];
}

// Swiping back, Home and closing a window ask through these.
- (BOOL)wq_needsLeaveConfirmation
{
    return self.unsaved;
}

- (void)confirmLeaveThen:(void (^)(void))proceed
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Discard changes?" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Keep Editing" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Discard" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *__unused a) {
        proceed();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

// The window a shared file opens in. Swiping it down goes back one
// page, and closes it from the first page. It does neither while a change is
// being written, and asks first in an editor with unsaved text.
@interface WQGitHubWindow : UINavigationController <UIAdaptivePresentationControllerDelegate>
@end

@implementation WQGitHubWindow

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    self.presentationController.delegate = self;
}

// Committing, applying and uploading switch touches off while they run.
- (BOOL)wq_isWriting
{
    return !self.view.userInteractionEnabled || !self.topViewController.view.userInteractionEnabled;
}

- (WQGitHubEditor *)wq_unsavedEditor
{
    for (UIViewController *page in self.viewControllers)
        if ([page isKindOfClass:WQGitHubEditor.class] && ((WQGitHubEditor *)page).unsaved) return (WQGitHubEditor *)page;
    return nil;
}

- (BOOL)presentationControllerShouldDismiss:(UIPresentationController *)presentationController
{
    return self.viewControllers.count <= 1 && !self.wq_isWriting && !self.wq_unsavedEditor;
}

// A refused swipe goes back; over unsaved text it asks, the same as Close does.
- (void)presentationControllerDidAttemptToDismiss:(UIPresentationController *)presentationController
{
    if (self.wq_isWriting || self.presentedViewController || self.transitionCoordinator) return;
    WQGitHubEditor *editor = self.wq_unsavedEditor;
    if (editor) {
        [self popToViewController:editor animated:NO];
        [editor leave];
    } else if (self.viewControllers.count > 1) {
        [self popViewControllerAnimated:YES];
    }
}

@end

static NSString *WQGHText(id value) { return [value isKindOfClass:NSString.class] ? value : @""; }

static NSString *WQGHQuery(NSString *value)
{
    return [value stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet] ?: @"";
}

static NSString *WQGHEscape(NSString *path)
{
    return [path stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet] ?: @"";
}

// GitHub redirects downloads to a storage host, which must not get the token.
@interface WQGHRedirect : NSObject <NSURLSessionTaskDelegate>
@end
@implementation WQGHRedirect
- (void)URLSession:(NSURLSession *)__unused session task:(NSURLSessionTask *)__unused task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)__unused response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))done
{
    NSMutableURLRequest *next = [request mutableCopy];
    [next setValue:nil forHTTPHeaderField:@"Authorization"];
    done(next);
}
@end

static void WQGHDownload(NSString *address, NSString *accept, NSString *name, void (^done)(NSURL *file, NSString *error))
{
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:address]];
    [request setValue:[@"Bearer " stringByAppendingString:WQGHToken() ?: @""] forHTTPHeaderField:@"Authorization"];
    [request setValue:accept forHTTPHeaderField:@"Accept"];
    NSURL *file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name.lastPathComponent]];
    NSURLSessionDownloadTask *task = [NSURLSession.sharedSession downloadTaskWithRequest:request
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        [NSFileManager.defaultManager removeItemAtURL:file error:NULL];
        BOOL ok = location && status == 200 && [NSFileManager.defaultManager moveItemAtURL:location toURL:file error:NULL];
        NSString *problem = ok ? nil : error.localizedDescription ?: [NSString stringWithFormat:@"Download failed (%ld).", (long)status];
        dispatch_async(dispatch_get_main_queue(), ^{ done(ok ? file : nil, problem); });
    }];
    task.delegate = [WQGHRedirect new];
    [task resume];
}

static void WQGHShare(UIViewController *from, NSURL *file)
{
    UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[file] applicationActivities:nil];
    sheet.popoverPresentationController.sourceView = from.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(from.view.bounds), CGRectGetMidY(from.view.bounds), 1, 1);
    [from presentViewController:sheet animated:YES completion:nil];
}

static void WQGHFetchShare(UIViewController *from, NSString *address, NSString *accept, NSString *name)
{
    from.navigationItem.prompt = @"Downloading…";
    WQGHDownload(address, accept, name, ^(NSURL *file, NSString *error) {
        from.navigationItem.prompt = nil;
        if (file) WQGHShare(from, file);
        else WQGHTell(from, error);
    });
}

// A list of rows loaded from GitHub; each row does something when tapped.
typedef void (^WQGHTap)(UIViewController *from);
typedef void (^WQGHRows)(NSArray *rows, NSString *error);
typedef UIMenu *(^WQGHMenu)(UIViewController *from);

static NSDictionary *WQGHRow(NSString *title, NSString *detail, WQGHTap tap)
{
    return @{@"title": title, @"detail": detail, @"tap": [tap copy]};
}

// A row that also has a long-press menu; a nil menu gives a plain row.
static NSDictionary *WQGHMenuRow(NSString *title, NSString *detail, WQGHTap tap, WQGHMenu menu)
{
    NSMutableDictionary *row = [WQGHRow(title, detail, tap) mutableCopy];
    if (menu) row[@"menu"] = [menu copy];
    return row;
}

@interface WQGitHubList : UITableViewController
@property (nonatomic, copy) void (^loader)(WQGHRows done);
@end

@implementation WQGitHubList {
    NSArray<NSDictionary *> *_rows;
    NSString *_status;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(load) forControlEvents:UIControlEventValueChanged];
    [self load];
}

- (void)load
{
    _status = @"Loading…";
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    self.loader(^(NSArray *rows, NSString *error) { [weakSelf show:rows error:error]; });
}

- (void)show:(NSArray *)rows error:(NSString *)error
{
    _rows = rows;
    _status = error ?: rows.count ? nil : @"Nothing here.";
    [self.refreshControl endRefreshing];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)__unused t numberOfRowsInSection:(NSInteger)__unused s { return (NSInteger)_rows.count; }
- (NSString *)tableView:(UITableView *)__unused t titleForFooterInSection:(NSInteger)__unused s { return _status; }

- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSDictionary *row = _rows[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [t dequeueReusableCellWithIdentifier:@"row"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"row"];
    cell.textLabel.text = row[@"title"];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.text = row[@"detail"];
    cell.detailTextLabel.numberOfLines = 0;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    WQGHTap tap = _rows[(NSUInteger)indexPath.row][@"tap"];
    tap(self);
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)__unused t
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)__unused point
{
    WQGHMenu menu = _rows[(NSUInteger)indexPath.row][@"menu"];
    if (!menu) return nil;
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray *__unused suggested) {
        WQGitHubList *list = weakSelf;
        return list ? menu(list) : nil;
    }];
}

@end

static void WQGHPush(UIViewController *from, NSString *title, void (^loader)(WQGHRows done))
{
    WQGitHubList *list = [[WQGitHubList alloc] initWithStyle:UITableViewStyleInsetGrouped];
    list.title = title;
    list.loader = loader;
    [from.navigationController pushViewController:list animated:YES];
}

static UIViewController *WQGHShowText(UIViewController *from, NSString *title, NSString *string)
{
    UIViewController *page = [UIViewController new];
    page.title = title;
    UITextView *text = [UITextView new];
    text.editable = NO;
    text.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    text.text = string;
    page.view = text;
    [from.navigationController pushViewController:page animated:YES];
    return page;
}

static void WQGHChoose(UIViewController *from, NSString *title, NSArray<UIAlertAction *> *actions)
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleAlert];
    for (UIAlertAction *action in actions) [alert addAction:action];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [from presentViewController:alert animated:YES completion:nil];
}

static UIAlertAction *WQGHChoice(NSString *title, void (^run)(void))
{
    return [UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *__unused a) { run(); }];
}

static void WQGHPrompt(UIViewController *from, NSString *title, NSString *message, NSString *button, void (^done)(NSString *text));

// The staged files of one branch: commit them together, open or unstage one.
static void WQGHShowStaged(UIViewController *from, NSString *repo, NSString *branch)
{
    NSMutableDictionary *staged = WQGHStaged(repo, branch);
    WQGHPush(from, @"Staged Changes", ^(WQGHRows done) {
        NSMutableArray *rows = [NSMutableArray array];
        if (staged.count) [rows addObject:WQGHRow(@"Commit All…", [@"One commit on " stringByAppendingString:branch], ^(UIViewController *list) {
            WQGHPrompt(list, @"Commit Message", [NSString stringWithFormat:@"%lu file(s)", (unsigned long)staged.count], @"Commit", ^(NSString *message) {
                NSDictionary *sent = [staged copy];
                WQGHRun(list, repo, branch, message, ^NSArray *(NSDictionary *files, NSString **problem) {
                    NSMutableArray *changes = [NSMutableArray array];
                    for (NSString *path in sent) {
                        NSDictionary *old = files[path];
                        if (![old[@"sha"] isEqual:sent[path][@"sha"]]) {
                            *problem = [NSString stringWithFormat:@"%@ changed on GitHub. Nothing was committed. Copy your text, unstage it and reopen it.", path];
                            return nil;
                        }
                        [changes addObject:@{@"path": path, @"mode": old[@"mode"], @"type": @"blob", @"content": sent[path][@"text"]}];
                    }
                    return changes;
                }, ^{
                    [staged removeObjectsForKeys:sent.allKeys];
                    [list.navigationController popViewControllerAnimated:YES];
                });
            });
        })];
        for (NSString *path in [staged.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
            [rows addObject:WQGHRow(path.lastPathComponent, path, ^(UIViewController *list) {
                WQGHChoose(list, path, @[WQGHChoice(@"Open", ^{
                    WQGitHubEditor *editor = [WQGitHubEditor new];
                    editor.repo = repo;
                    editor.branch = branch;
                    editor.path = path;
                    [list.navigationController pushViewController:editor animated:YES];
                }), WQGHChoice(@"Unstage (discards the edit)", ^{
                    [staged removeObjectForKey:path];
                    [(WQGitHubList *)list load];
                })]);
            })];
        }
        done(rows, nil);
    });
}

// Puts `path` ("" = everything) back as it was in the tree `old`, as a new commit.
static void WQGHRestore(UIViewController *from, NSString *repo, NSString *branch, NSString *path, NSString *old)
{
    WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/git/trees/%@?recursive=1", repo, old], nil, NO, ^(id tree, NSString *error) {
        if (error || [tree[@"truncated"] boolValue]) { WQGHTell(from, error ?: @"Too large to restore here."); return; }
        NSMutableDictionary *then = [NSMutableDictionary dictionary];
        for (NSDictionary *entry in tree[@"tree"])
            if (![entry[@"type"] isEqualToString:@"tree"]) then[entry[@"path"]] = entry;
        NSString *message = [NSString stringWithFormat:@"Restore %@", path.length ? path : @"repository"];
        WQGHRun(from, repo, branch, message, ^NSArray *(NSDictionary *now, NSString **problem) {
            NSArray *wanted = path.length ? WQGHUnder(then, path) : then.allKeys;
            if (!wanted.count) { *problem = @"It did not exist in that version."; return nil; }
            NSMutableArray *changes = [NSMutableArray array];
            for (NSString *key in (path.length ? WQGHUnder(now, path) : now.allKeys))
                if (!then[key]) [changes addObject:WQGHEntry(key, now[key], NSNull.null)];
            for (NSString *key in wanted)
                if (![now[key][@"sha"] isEqual:then[key][@"sha"]]) [changes addObject:WQGHEntry(key, then[key], then[key][@"sha"])];
            return changes;
        }, ^{ WQGHTell(from, @"Restored."); });
    });
}

// One new commit that takes back what commit sha changed. History is kept.
// Refused if a file it changed has been changed again since.
static NSArray *WQPatchHistory(void)
{
    return [NSUserDefaults.standardUserDefaults arrayForKey:@"WQPatchHistory"] ?: @[];
}

static void WQPatchHistorySave(NSArray *history)
{
    [NSUserDefaults.standardUserDefaults setObject:history forKey:@"WQPatchHistory"];
}

// The workflow that builds and tests a repository: build.yml unless one was chosen.
static NSString *WQBuildFile(NSString *repo)
{
    return [NSUserDefaults.standardUserDefaults dictionaryForKey:@"WQBuildWorkflow"][repo] ?: @"build.yml";
}

static NSString *WQBuildDispatch(NSString *repo)
{
    return [NSString stringWithFormat:@"/repos/%@/actions/workflows/%@/dispatches", repo, WQGHEscape(WQBuildFile(repo))];
}

static void WQBuildPick(UIViewController *from, NSString *repo);
static void WQPatchUndo(UIViewController *from, NSString *repo, NSString *commit);
static void WQPatchList(UIViewController *from, NSString *repo, NSString *branch);

// The tree changes of an undo plan.
static NSArray *WQUndoEntries(NSDictionary *plan)
{
    NSMutableArray *entries = [NSMutableArray array];
    for (NSDictionary *change in plan[@"changes"]) {
        NSString *path = change[@"path"];
        BOOL gone = change[@"sha"] == NSNull.null;
        [entries addObject:WQGHEntry(path, gone ? plan[@"existing"][path] : change, change[@"sha"])];
    }
    return entries;
}

static void WQGHUndo(UIViewController *list, NSString *repo, NSString *branch, NSString *message, NSString *sha,
                     NSString *tree, NSString *parent)
{
    NSString *git = [NSString stringWithFormat:@"/repos/%@/git", repo];
    // The files of one tree, by path.
    void (^files)(NSString *, void (^)(NSDictionary *, NSString *)) = ^(NSString *of, void (^got)(NSDictionary *, NSString *)) {
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/trees/%@?recursive=1", git, of], nil, NO, ^(id json, NSString *error) {
            if (error || [json[@"truncated"] boolValue]) { got(nil, error ?: @"This repository is too large to change here."); return; }
            NSMutableDictionary *found = [NSMutableDictionary dictionary];
            for (NSDictionary *entry in json[@"tree"])
                if (![entry[@"type"] isEqualToString:@"tree"]) found[entry[@"path"]] = entry;
            got(found, nil);
        });
    };
    WQGHSend(@"GET", [NSString stringWithFormat:@"%@/commits/%@", git, parent], nil, NO, ^(id before, NSString *e1) {
        if (e1) { WQGHTell(list, e1); return; }
        files(before[@"tree"][@"sha"], ^(NSDictionary *old, NSString *e2) {
            if (e2) { WQGHTell(list, e2); return; }
            files(tree, ^(NSDictionary *made, NSString *e3) {
                if (e3) { WQGHTell(list, e3); return; }
                NSString *title = [@"Revert " stringByAppendingString:[message componentsSeparatedByString:@"\n"].firstObject];
                NSString *full = [NSString stringWithFormat:@"%@\n\nThis reverts commit %@.", title, sha];
                WQGHRun(list, repo, branch, full, ^NSArray *(NSDictionary *now, NSString **problem) {
                    NSDictionary *plan = WQUndoPlan(old, made, now);
                    if ([plan[@"blocked"] count]) {
                        *problem = [NSString stringWithFormat:@"%@ was changed again after this commit. Nothing was undone.",
                            [plan[@"blocked"] firstObject]];
                        return nil;
                    }
                    return WQUndoEntries(plan);
                }, ^{
                    [(WQGitHubList *)list load];
                });
            });
        });
    });
}

static void WQGHHistory(UIViewController *from, NSString *repo, NSString *branch, NSString *path)
{
    NSString *address = [NSString stringWithFormat:@"/repos/%@/commits?per_page=100&sha=%@&path=%@", repo, WQGHQuery(branch), WQGHQuery(path)];
    WQGHPush(from, @"History", ^(WQGHRows done) {
        WQGHPages(address, nil, 1, [NSMutableArray array], ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *item in json) {
                NSString *sha = item[@"sha"], *tree = item[@"commit"][@"tree"][@"sha"];
                [rows addObject:WQGHRow(item[@"commit"][@"message"], item[@"commit"][@"author"][@"date"], ^(UIViewController *list) {
                    NSMutableArray *choices = [NSMutableArray arrayWithArray:@[
                        WQGHChoice(@"View Changes", ^{
                            WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/commits/%@", repo, sha], nil, NO, ^(id commit, NSString *e) {
                                NSMutableString *out = [NSMutableString stringWithString:e ?: @""];
                                for (NSDictionary *f in commit[@"files"])
                                    [out appendFormat:@"=== %@ (%@)\n%@\n\n", f[@"filename"], f[@"status"], WQGHText(f[@"patch"])];
                                WQGHShowText(list, @"Changes", out);
                            });
                        }),
                        WQGHChoice(@"Restore This Version", ^{ WQGHRestore(list, repo, branch, path, tree); })]];
                    // A merge or the first commit has no single "before" to go back to.
                    NSArray *parents = item[@"parents"];
                    if (parents.count == 1) [choices addObject:WQGHChoice(@"Undo This Commit", ^{
                        WQGHChoose(list, [NSString stringWithFormat:@"Undo %@ on %@? This adds a new commit.", [sha substringToIndex:7], branch],
                            @[WQGHChoice(@"Yes, Undo", ^{
                                WQGHUndo(list, repo, branch, item[@"commit"][@"message"], sha, tree, parents.firstObject[@"sha"]);
                            })]);
                    })];
                    WQGHChoose(list, [sha substringToIndex:7], choices);
                })];
            }
            done(rows, error);
        });
    });
}

static void WQBuildOffer(UIViewController *from, NSString *repo, NSString *sha);
static void WQBuildShowErrors(NSString *repo, NSNumber *run, NSUInteger tries);
static WQGHMenu WQBuildRunMenu(NSString *repo, NSDictionary *run);
static WQGHMenu WQBuildJobMenu(NSString *repo, NSDictionary *job);
static void WQBuildLogButtons(UIViewController *page, NSString *repo, NSDictionary *job, NSString *errors, NSURL *file);
static BOOL WQBuildBad(NSDictionary *item);

static NSString *WQBuildErrorLines(NSString *log);

static void WQGHActions(UIViewController *from, NSString *repo, NSString *branch)
{
    NSString *api = [NSString stringWithFormat:@"/repos/%@/actions", repo];
    WQGHPush(from, @"Actions", ^(WQGHRows done) {
        WQGHPages([api stringByAppendingString:@"/runs?per_page=100"], @"workflow_runs", 1, [NSMutableArray array], ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            [rows addObject:WQGHRow(@"Start a Workflow…", @"", ^(UIViewController *list) {
                WQGHPush(list, @"Workflows", ^(WQGHRows loaded) {
                    WQGHSend(@"GET", [api stringByAppendingString:@"/workflows"], nil, NO, ^(id all, NSString *e) {
                        NSMutableArray *flows = [NSMutableArray array];
                        for (NSDictionary *flow in all[@"workflows"])
                            [flows addObject:WQGHRow(flow[@"name"], flow[@"path"], ^(UIViewController *page) {
                                WQGHSend(@"POST", [NSString stringWithFormat:@"%@/workflows/%@/dispatches", api, flow[@"id"]],
                                    @{@"ref": branch}, NO, ^(id __unused r, NSString *failed) {
                                    if (!failed && [[flow[@"path"] lastPathComponent] isEqualToString:WQBuildFile(repo)]) WQBuildOffer(page, repo, nil);
                                    else WQGHTell(page, failed ?: @"Started.");
                                });
                            })];
                        loaded(flows, e);
                    });
                });
            })];
            [rows addObject:WQGHRow(@"Build Workflow", [WQBuildFile(repo) stringByAppendingString:@" · must pass before a merge"],
                ^(UIViewController *list) { WQBuildPick(list, repo); })];
            for (NSDictionary *run in json[@"workflow_runs"]) {
                NSString *one = [NSString stringWithFormat:@"%@/runs/%@", api, run[@"id"]];
                NSString *state = [run[@"conclusion"] isKindOfClass:NSString.class] ? run[@"conclusion"] : WQGHText(run[@"status"]);
                void (^post)(UIViewController *, NSString *) = ^(UIViewController *page, NSString *verb) {
                    WQGHSend(@"POST", [NSString stringWithFormat:@"%@/%@", one, verb], nil, NO,
                        ^(id __unused r, NSString *failed) { WQGHTell(page, failed ?: @"Done. Pull to refresh."); });
                };
                [rows addObject:WQGHMenuRow(WQGHText(run[@"display_title"]), [NSString stringWithFormat:@"%@ · %@", state, run[@"created_at"]], ^(UIViewController *list) {
                    NSMutableArray *choices = [NSMutableArray array];
                    if (WQBuildBad(run))
                        [choices addObject:WQGHChoice(@"Errors and Copy for Claude", ^{ WQBuildShowErrors(repo, run[@"id"], 0); })];
                    [choices addObjectsFromArray:@[
                        WQGHChoice(@"Artifacts", ^{
                            WQGHPush(list, @"Artifacts", ^(WQGHRows loaded) {
                                WQGHSend(@"GET", [one stringByAppendingString:@"/artifacts"], nil, NO, ^(id all, NSString *e) {
                                    NSMutableArray *found = [NSMutableArray array];
                                    for (NSDictionary *a in all[@"artifacts"])
                                        [found addObject:WQGHRow(a[@"name"], @"Download .zip", ^(UIViewController *page) {
                                            WQGHFetchShare(page, a[@"archive_download_url"], @"application/vnd.github+json",
                                                [a[@"name"] stringByAppendingString:@".zip"]);
                                        })];
                                    loaded(found, e);
                                });
                            });
                        }),
                        WQGHChoice(@"Jobs and Logs", ^{
                            WQGHPush(list, @"Jobs", ^(WQGHRows loaded) {
                                WQGHSend(@"GET", [one stringByAppendingString:@"/jobs"], nil, NO, ^(id all, NSString *e) {
                                    NSMutableArray *jobs = [NSMutableArray array];
                                    for (NSDictionary *job in all[@"jobs"])
                                        [jobs addObject:WQGHMenuRow(job[@"name"], WQGHText(job[@"conclusion"]), ^(UIViewController *page) {
                                            NSString *log = [NSString stringWithFormat:@"https://api.github.com%@/jobs/%@/logs", api, job[@"id"]];
                                            WQGHDownload(log, @"application/vnd.github+json", @"job.log", ^(NSURL *file, NSString *failed) {
                                                NSString *string = file ? [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:NULL] : nil;
                                                NSString *errors = string && WQBuildBad(job) ? WQBuildErrorLines(string) : nil;
                                                if (string.length > 200000) string = [string substringFromIndex:string.length - 200000];
                                                UIViewController *shown = WQGHShowText(page, @"Log", string ?: failed ?: @"The log could not be read.");
                                                WQBuildLogButtons(shown, repo, job, errors, file);
                                            });
                                        }, WQBuildJobMenu(repo, job))];
                                    loaded(jobs, e);
                                });
                            });
                        }),
                        WQGHChoice(@"Run Again", ^{ post(list, @"rerun"); }),
                        WQGHChoice(@"Cancel Run", ^{ post(list, @"cancel"); })]];
                    WQGHChoose(list, state, choices);
                }, WQBuildRunMenu(repo, run))];
            }
            done(rows, error);
        });
    });
}

// One pull request: read it, then merge or close it.
static void WQGHShowPull(UIViewController *from, NSString *repo, NSNumber *number)
{
    NSString *api = [NSString stringWithFormat:@"/repos/%@/pulls/%@", repo, number];
    WQGHPush(from, [NSString stringWithFormat:@"#%@", number], ^(WQGHRows done) {
        WQGHSend(@"GET", api, nil, NO, ^(id pull, NSString *error) {
            if (error || ![pull isKindOfClass:NSDictionary.class]) { done(@[], error ?: @"Unexpected answer."); return; }
            NSString *head = WQGHText(pull[@"head"][@"label"]), *base = WQGHText(pull[@"base"][@"ref"]);
            NSString *sha = pull[@"head"][@"sha"];
            BOOL open = [pull[@"state"] isEqual:@"open"];
            BOOL merged = [pull[@"merged"] isEqual:@YES];
            // GitHub works this out in the background: null means not known yet.
            NSString *state = merged ? @"Merged" : !open ? @"Closed"
                : [pull[@"mergeable"] isEqual:@NO] ? @"Has conflicts"
                : [pull[@"mergeable"] isEqual:@YES] ? @"Can be merged" : @"Checking. Open again in a moment.";
            if (open && [pull[@"draft"] isEqual:@YES]) state = @"Draft";
            NSMutableArray *rows = [NSMutableArray array];
            [rows addObject:WQGHRow(WQGHText(pull[@"title"]), [NSString stringWithFormat:@"%@ into %@ · %@", head, base, state], ^(UIViewController *list) {
                NSString *body = WQGHText(pull[@"body"]);
                WQGHShowText(list, @"Description", body.length ? body : @"(no description)");
            })];
            [rows addObject:WQGHRow(@"View Changes", [NSString stringWithFormat:@"%@ file(s), +%@ -%@",
                pull[@"changed_files"], pull[@"additions"], pull[@"deletions"]], ^(UIViewController *list) {
                WQGHPages([api stringByAppendingString:@"/files?per_page=100"], nil, 1, [NSMutableArray array], ^(id files, NSString *e) {
                    if (e) { WQGHTell(list, e); return; }
                    NSMutableString *out = [NSMutableString string];
                    for (NSDictionary *f in files) {
                        NSString *patch = WQGHText(f[@"patch"]);
                        [out appendFormat:@"=== %@ (%@)\n%@\n\n", f[@"filename"], f[@"status"],
                            patch.length ? patch : @"(no text diff: binary, too large or only renamed)"];
                    }
                    if ([files count] < [pull[@"changed_files"] unsignedIntegerValue]) [out appendString:@"More files are not shown."];
                    WQGHShowText(list, @"Changes", out);
                });
            })];
            if (open) {
                void (^merge)(UIViewController *, NSString *, NSString *) = ^(UIViewController *list, NSString *title, NSString *method) {
                    WQGHChoose(list, [NSString stringWithFormat:@"%@ #%@ into %@?", title, number, base], @[WQGHChoice(title, ^{
                        // sha: refused if the branch got new commits since this screen loaded.
                        WQGHSend(@"PUT", [api stringByAppendingString:@"/merge"], @{@"sha": sha, @"merge_method": method}, NO,
                            ^(id __unused r, NSString *e) {
                                if (e) WQGHTell(list, e);
                                else { WQGHTell(list, @"Merged."); [(WQGitHubList *)list load]; }
                            });
                    })]);
                };
                [rows addObject:WQGHRow(@"Merge…", @"", ^(UIViewController *list) {
                    WQGHChoose(list, @"Merge", @[WQGHChoice(@"Merge Commit", ^{ merge(list, @"Merge", @"merge"); }),
                        WQGHChoice(@"Squash and Merge", ^{ merge(list, @"Squash and Merge", @"squash"); }),
                        WQGHChoice(@"Rebase and Merge", ^{ merge(list, @"Rebase and Merge", @"rebase"); })]);
                })];
                [rows addObject:WQGHRow(@"Close Without Merging", @"", ^(UIViewController *list) {
                    WQGHChoose(list, [NSString stringWithFormat:@"Close #%@?", number], @[WQGHChoice(@"Close", ^{
                        WQGHSend(@"PATCH", api, @{@"state": @"closed"}, NO, ^(id __unused r, NSString *e) {
                            if (e) WQGHTell(list, e); else [(WQGitHubList *)list load];
                        });
                    })]);
                })];
            }
            done(rows, nil);
        });
    });
}

// A pull request into target from branch of repo: pick the base, then a title.
static void WQGHNewPull(UIViewController *list, NSString *target, NSString *repo, NSString *branch)
{
    NSString *api = [@"/repos/" stringByAppendingString:target];
    BOOL across = ![target isEqualToString:repo];
    // Across repositories GitHub wants "owner:branch".
    NSString *head = across ? [NSString stringWithFormat:@"%@:%@", repo.pathComponents.firstObject, branch] : branch;
    WQGHPush(list, across ? target : @"Merge Into", ^(WQGHRows picked) {
        WQGHPages([api stringByAppendingString:@"/branches?per_page=100"], nil, 1, [NSMutableArray array], ^(id all, NSString *e) {
            NSMutableArray *bases = [NSMutableArray array];
            for (NSDictionary *item in all) {
                NSString *base = item[@"name"];
                if (!across && [base isEqualToString:branch]) continue;
                [bases addObject:WQGHRow(base, @"", ^(UIViewController *chooser) {
                    WQGHPrompt(chooser, @"Pull Request Title", [NSString stringWithFormat:@"%@ into %@:%@", head, target, base], @"Create", ^(NSString *title) {
                        WQGHSend(@"POST", [api stringByAppendingString:@"/pulls"],
                            @{@"title": title, @"head": head, @"base": base}, NO, ^(id made, NSString *failed) {
                                if (failed) { WQGHTell(chooser, failed); return; }
                                [chooser.navigationController popViewControllerAnimated:NO];
                                WQGHShowPull(list, target, made[@"number"]);
                            });
                    });
                })];
            }
            picked(bases, e);
        });
    });
}

// Open pull requests, and a new one from the branch on screen.
static void WQGHShowPulls(UIViewController *from, NSString *repo, NSString *branch)
{
    NSString *api = [@"/repos/" stringByAppendingString:repo];
    WQGHPush(from, @"Pull Requests", ^(WQGHRows done) {
        WQGHPages([api stringByAppendingString:@"/pulls?state=open&per_page=100"], nil, 1, [NSMutableArray array], ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            [rows addObject:WQGHRow([@"New Pull Request from " stringByAppendingString:branch], @"", ^(UIViewController *list) {
                WQGHNewPull(list, repo, repo, branch);
            })];
            // A fork can also send this branch to the repository it came from.
            [rows addObject:WQGHRow(@"New Pull Request to Original Repo", @"For forks", ^(UIViewController *list) {
                WQGHSend(@"GET", api, nil, NO, ^(id info, NSString *e) {
                    NSDictionary *parent = [info isKindOfClass:NSDictionary.class] ? info[@"parent"] : nil;
                    NSString *target = [parent isKindOfClass:NSDictionary.class] ? WQGHText(parent[@"full_name"]) : @"";
                    if (!target.length) { WQGHTell(list, e ?: @"This repository is not a fork."); return; }
                    WQGHNewPull(list, target, repo, branch);
                });
            })];
            for (NSDictionary *pull in json) {
                NSNumber *number = pull[@"number"];
                [rows addObject:WQGHRow(WQGHText(pull[@"title"]), [NSString stringWithFormat:@"#%@ · %@ into %@", number,
                    WQGHText(pull[@"head"][@"label"]), WQGHText(pull[@"base"][@"ref"])], ^(UIViewController *list) {
                    WQGHShowPull(list, repo, number);
                })];
            }
            done(rows, error);
        });
    });
}

static void WQGHPrompt(UIViewController *from, NSString *title, NSString *message, NSString *button, void (^done)(NSString *text))
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:button style:UIAlertActionStyleDefault handler:^(UIAlertAction *__unused a) {
        NSString *text = weakAlert.textFields.firstObject.text;
        if (text.length) done(text);
    }]];
    [from presentViewController:alert animated:YES completion:nil];
}

// A file picker that hands the chosen file to a block.
@interface WQGHPicker : NSObject <UIDocumentPickerDelegate>
@property (nonatomic, copy) void (^picked)(NSURL *url);
@end
@implementation WQGHPicker
- (void)documentPicker:(UIDocumentPickerViewController *)__unused picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    if (urls.count) self.picked(urls.firstObject);
}
@end

static void WQGHUploadAsset(UIViewController *from, NSString *repo, id releaseID)
{
    static WQGHPicker *delegate; // the picker holds its delegate weakly
    delegate = [WQGHPicker new];
    delegate.picked = ^(NSURL *file) {
        NSString *address = [NSString stringWithFormat:@"https://uploads.github.com/repos/%@/releases/%@/assets?name=%@",
            repo, releaseID, WQGHQuery(file.lastPathComponent)];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:address]];
        request.HTTPMethod = @"POST";
        [request setValue:[@"Bearer " stringByAppendingString:WQGHToken() ?: @""] forHTTPHeaderField:@"Authorization"];
        [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
        from.navigationItem.prompt = @"Uploading…";
        NSURLSessionUploadTask *task = [NSURLSession.sharedSession uploadTaskWithRequest:request fromFile:file
            completionHandler:^(NSData *__unused data, NSURLResponse *response, NSError *error) {
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSString *result = status == 201 ? @"Uploaded." : error.localizedDescription
                ?: [NSString stringWithFormat:@"Upload failed (%ld).", (long)status];
            dispatch_async(dispatch_get_main_queue(), ^{
                from.navigationItem.prompt = nil;
                WQGHTell(from, result);
            });
        }];
        WQGHSameHost *stay = [WQGHSameHost new];
        stay.never = YES;
        task.delegate = stay;
        [task resume];
    };
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
    picker.delegate = delegate;
    [from presentViewController:picker animated:YES completion:nil];
}

static void WQGHReleases(UIViewController *from, NSString *repo, NSString *branch)
{
    NSString *api = [NSString stringWithFormat:@"/repos/%@/releases", repo];
    WQGHPush(from, @"Releases", ^(WQGHRows done) {
        WQGHSend(@"GET", api, nil, NO, ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            [rows addObject:WQGHRow(@"New Release…", [@"From " stringByAppendingString:branch], ^(UIViewController *list) {
                WQGHPrompt(list, @"New Release", @"Tag name, such as v1.0", @"Publish", ^(NSString *tag) {
                    WQGHSend(@"POST", api, @{@"tag_name": tag, @"name": tag, @"target_commitish": branch, @"generate_release_notes": @YES}, NO,
                        ^(id __unused r, NSString *e) { if (e) WQGHTell(list, e); else [(WQGitHubList *)list load]; });
                });
            })];
            for (NSDictionary *item in json) {
                NSString *tag = item[@"tag_name"], *one = [NSString stringWithFormat:@"%@/%@", api, item[@"id"]];
                [rows addObject:WQGHRow(tag, WQGHText(item[@"name"]), ^(UIViewController *list) {
                    WQGHChoose(list, tag, @[
                        WQGHChoice(@"Download Files", ^{
                            WQGHPush(list, tag, ^(WQGHRows loaded) {
                                WQGHSend(@"GET", one, nil, NO, ^(id release, NSString *e) {
                                    NSMutableArray *assets = [NSMutableArray array];
                                    for (NSDictionary *asset in release[@"assets"])
                                        [assets addObject:WQGHRow(asset[@"name"], @"", ^(UIViewController *page) {
                                            WQGHFetchShare(page, asset[@"url"], @"application/octet-stream", asset[@"name"]);
                                        })];
                                    loaded(assets, e);
                                });
                            });
                        }),
                        WQGHChoice(@"Upload File", ^{ WQGHUploadAsset(list, repo, item[@"id"]); }),
                        [UIAlertAction actionWithTitle:@"Delete Release" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *__unused a) {
                            WQGHChoose(list, [NSString stringWithFormat:@"Really delete %@ and its files?", tag], @[WQGHChoice(@"Yes, Delete", ^{
                                WQGHSend(@"DELETE", one, nil, NO,
                                    ^(id __unused r, NSString *e) { if (e) WQGHTell(list, e); else [(WQGitHubList *)list load]; });
                            })]);
                        }]]);
                })];
            }
            done(rows, error);
        });
    });
}

// Files whose path contains `words`, or (inside == YES) whose text does.
static void WQGHFind(UIViewController *from, NSString *repo, NSString *branch, NSString *words, BOOL inside)
{
    NSString *address = inside
        ? [NSString stringWithFormat:@"/search/code?per_page=100&q=%@+repo:%@", WQGHQuery(words), repo]
        : [NSString stringWithFormat:@"/repos/%@/git/trees/%@?recursive=1", repo, WQGHQuery(branch)];
    WQGHPush(from, words, ^(WQGHRows done) {
        WQGHSend(@"GET", address, nil, NO, ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *item in json[inside ? @"items" : @"tree"]) {
                NSString *path = item[@"path"], *sha = item[@"sha"];
                if (!inside && (![item[@"type"] isEqualToString:@"blob"] || ![path localizedCaseInsensitiveContainsString:words])) continue;
                [rows addObject:WQGHRow(path.lastPathComponent, path, ^(UIViewController *list) {
                    WQGitHubEditor *editor = [WQGitHubEditor new];
                    editor.repo = repo;
                    editor.branch = branch;
                    editor.path = path;
                    editor.sha = inside ? nil : sha;
                    [list.navigationController pushViewController:editor animated:YES];
                })];
            }
            done(rows, error);
        });
    });
}

// repo == nil lists repositories; otherwise the folder `path` of repo.
static void WQApplyPaste(UIViewController *from, NSString *repo, NSString *branch);
static void WQBranchReview(UIViewController *from, NSString *repo, NSString *source, NSString *target);

@interface WQGitHubController : UITableViewController <UIDocumentPickerDelegate, UISearchBarDelegate, UISearchResultsUpdating, WQSwipeBackOnly>
@property (nonatomic, copy) NSString *repo, *path, *branch;
@end

@implementation WQGitHubController {
    NSArray<NSDictionary *> *_items;
    NSString *_status;
    // _items is what the table shows: the folder, or the matches while typing.
    NSArray<NSDictionary *> *_folder, *_tree;
    NSString *_folderStatus;
    BOOL _treeLoading, _treeCut, _treeStale;
    // Goes up on every load, so that an older answer cannot replace a newer one.
    NSUInteger _generation;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = self.path.length ? self.path.lastPathComponent : self.repo ?: @"My Repos";
    if (!self.repo) {
        __weak typeof(self) weakSelf = self;
        UIAction *(^item)(NSString *, void (^)(void)) = ^(NSString *title, void (^run)(void)) {
            return [UIAction actionWithTitle:title image:nil identifier:nil handler:^(UIAction *__unused a) { run(); }];
        };
        NSArray *add = @[
            item(@"New Private Repo", ^{ [weakSelf wqNewRepo:YES]; }),
            item(@"New Public Repo", ^{ [weakSelf wqNewRepo:NO]; }),
            item(@"Fork a Repo", ^{
                WQGHPrompt(weakSelf, @"Fork a Repo", @"owner/name", @"Fork", ^(NSString *name) {
                    [weakSelf wqRepo:@"POST" path:[NSString stringWithFormat:@"/repos/%@/forks", WQGHEscape(name)] body:@{}
                        done:@"Fork started. Pull to refresh in a moment."];
                });
            })];
        self.navigationItem.rightBarButtonItems = @[
            [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"plus"] menu:[UIMenu menuWithChildren:add]],
            [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"doc.on.clipboard"] style:UIBarButtonItemStylePlain
                target:self action:@selector(wqPaste)],
            [[UIBarButtonItem alloc] initWithTitle:@"Token" style:UIBarButtonItemStylePlain target:self action:@selector(askToken)]];
    }
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(load) forControlEvents:UIControlEventValueChanged];
    if (self.repo) {
        // Where you are, under the search bar.
        UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 32)];
        UILabel *where = [[UILabel alloc] initWithFrame:CGRectInset(header.bounds, 32, 0)];
        where.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        where.text = self.path.length ? [NSString stringWithFormat:@"%@/%@", self.repo, self.path] : self.repo;
        where.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        where.textColor = UIColor.secondaryLabelColor;
        where.lineBreakMode = NSLineBreakByTruncatingHead;
        [header addSubview:where];
        self.tableView.tableHeaderView = header;
        [self addMenu];
        UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
        search.searchBar.delegate = self;
        search.searchResultsUpdater = self;
        search.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
        search.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
        search.searchBar.placeholder = @"Search this repo";
        search.searchBar.scopeButtonTitles = @[@"Files", @"Text"];
        search.obscuresBackgroundDuringPresentation = NO;
        search.hidesNavigationBarDuringPresentation = NO;
        self.navigationItem.searchController = search;
        // Keep it at the top: iOS 26 may otherwise move it to the bottom.
        if (@available(iOS 16.0, *)) self.navigationItem.preferredSearchBarPlacement = UINavigationItemSearchBarPlacementStacked;
        self.navigationItem.hidesSearchBarWhenScrolling = NO;
        self.definesPresentationContext = YES;
    }
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self load];
}


// In a repo the patch goes to the branch on screen; in My Repos you pick one.
- (void)wqPaste { WQApplyPaste(self, self.repo, self.branch); }

- (void)show:(NSArray *)items status:(NSString *)status
{
    _folder = items;
    _folderStatus = status;
    [self.refreshControl endRefreshing];
    // Reloading the table drops the selection: put it back by path.
    NSArray *selected = self.tableView.isEditing ? [self wqSelected] : nil;
    [self wqFilter];
    for (NSUInteger row = 0; selected.count && row < _items.count; row++)
        if ([selected containsObject:_items[row][@"path"]])
            [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)row inSection:0]
                animated:NO scrollPosition:UITableViewScrollPositionNone];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)controller
{
    // With thousands of files, wait for a pause in typing. Clearing is at once.
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(wqFilter) object:nil];
    if (controller.searchBar.text.length && _tree.count > 1000)
        [self performSelector:@selector(wqFilter) withObject:nil afterDelay:0.15 inModes:@[NSRunLoopCommonModes]];
    else [self wqFilter];
}

// Lists every file and folder in the repo whose path has all the typed words.
- (void)wqFilter
{
    UISearchBar *bar = self.navigationItem.searchController.searchBar;
    NSMutableArray<NSString *> *words = [[bar.text componentsSeparatedByString:@" "] mutableCopy];
    [words removeObject:@""];
    if (!words.count || bar.selectedScopeButtonIndex != 0) {
        _items = _folder;
        _status = _folderStatus;
    } else if (!_tree) {
        _items = @[];
        _status = @"Searching…";
        [self wqLoadTree];
    } else {
        // Search the old tree until the new one arrives.
        if (_treeStale) [self wqLoadTree];
        NSMutableArray *named = [NSMutableArray array], *others = [NSMutableArray array];
        for (NSDictionary *item in _tree) {
            BOOL all = YES, inName = YES;
            for (NSString *word in words) {
                if (![item[@"path"] localizedCaseInsensitiveContainsString:word]) { all = NO; break; }
                if (inName && ![item[@"name"] localizedCaseInsensitiveContainsString:word]) inName = NO;
            }
            if (all) [inName ? named : others addObject:item];
        }
        [named addObjectsFromArray:others];
        BOOL many = named.count > 200;
        _items = many ? [named subarrayWithRange:NSMakeRange(0, 200)] : named;
        _status = many ? @"Showing the first 200. Keep typing." : _treeCut ? @"This repo is too big to list fully."
            : named.count ? nil : @"No matching files.";
    }
    [self.tableView reloadData];
}

// The whole branch in one request, fetched again after the folder is reloaded.
- (void)wqLoadTree
{
    if (_treeLoading) return;
    _treeLoading = YES;
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = _generation;
    NSString *address = [NSString stringWithFormat:@"/repos/%@/git/trees/%@?recursive=1", self.repo, WQGHQuery(self.branch)];
    WQGHSend(@"GET", address, nil, NO, ^(id json, NSString *error) {
        typeof(self) list = weakSelf;
        if (!list) return;
        list->_treeLoading = NO;
        // Asked before the latest load: ask again if a search still needs it.
        if (generation != list->_generation) { [list wqFilter]; return; }
        if (![json isKindOfClass:NSDictionary.class] || ![json[@"tree"] isKindOfClass:NSArray.class]) {
            list->_status = error ?: @"Unexpected answer.";
            [list.tableView reloadData];
            return;
        }
        NSMutableArray *found = [NSMutableArray array];
        for (NSDictionary *entry in json[@"tree"]) {
            BOOL folder = [entry[@"type"] isEqualToString:@"tree"];
            if (!folder && ![entry[@"type"] isEqualToString:@"blob"]) continue;
            NSString *path = entry[@"path"];
            [found addObject:@{@"name": path.lastPathComponent, @"path": path, @"where": path,
                @"type": folder ? @"dir" : @"file", @"sha": entry[@"sha"], @"size": entry[@"size"] ?: @0}];
        }
        list->_tree = found;
        list->_treeStale = NO;
        list->_treeCut = [json[@"truncated"] boolValue];
        [list wqFilter];
    });
}

- (NSString *)apiPath
{
    if (!self.repo) return @"/user/repos?per_page=100&sort=pushed";
    NSString *escaped = [self.path ?: @"" stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    return [NSString stringWithFormat:@"/repos/%@/contents/%@?ref=%@", self.repo, escaped,
        [self.branch stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet]];
}

// The list on screen stays until the new one arrives.
- (void)load
{
    NSUInteger generation = ++_generation;
    _treeStale = YES;
    if (!WQGHToken()) { _tree = nil; [self show:@[] status:@"Tap Token to sign in."]; return; }
    if (!_folder.count) [self show:@[] status:@"Loading…"];
    __weak typeof(self) weakSelf = self;
    void (^got)(id, NSString *) = ^(id json, NSString *error) {
        typeof(self) list = weakSelf;
        if (!list || generation != list->_generation) return;
        if (![json isKindOfClass:NSArray.class]) {
            // A failed refresh keeps the old list, unless GitHub says it is gone.
            BOOL gone = [error hasPrefix:@"GitHub said 404."];
            [list show:gone ? @[] : list->_folder ?: @[] status:error ?: @"Unexpected answer."];
            return;
        }
        NSSortDescriptor *kind = [NSSortDescriptor sortDescriptorWithKey:@"type" ascending:YES];
        NSSortDescriptor *name = [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES selector:@selector(localizedStandardCompare:)];
        NSArray *items = list.repo ? [json sortedArrayUsingDescriptors:@[kind, name]] : json;
        [list show:items status:[items count] ? nil : @"Nothing here."];
    };
    if (self.repo) WQGHSend(@"GET", [self apiPath], nil, NO, got);
    else WQGHPages([self apiPath], nil, 1, [NSMutableArray array], got);
}

- (void)askToken
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"GitHub Token"
        message:@"Use a fine-grained token with read and write access to Contents (plus Actions, to start runs, and Workflows, to change workflow files). Save an empty box to sign out."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.secureTextEntry = YES; }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakAlert = alert;
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(UIAlertAction *__unused a) {
        BOOL saved = WQGHSetToken([weakAlert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]);
        // Another account must not see the previous one's list.
        if (saved) { [weakSelf show:@[] status:@"Loading…"]; [weakSelf load]; }
        else [weakSelf show:@[] status:@"The token could not be saved to the Keychain."];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)__unused section
{
    return (NSInteger)_items.count;
}

// The branch on screen, above the files. Set again on display so that the
// system's header style does not change its capitals.
- (NSString *)tableView:(UITableView *)__unused tableView titleForHeaderInSection:(NSInteger)__unused section
{
    return self.repo && self.branch ? [@"Branch: " stringByAppendingString:self.branch] : nil;
}

- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section
{
    ((UITableViewHeaderFooterView *)view).textLabel.text = [self tableView:tableView titleForHeaderInSection:section];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)__unused section
{
    return _status;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSDictionary *item = _items[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"item"];
    UIListContentConfiguration *content = cell.defaultContentConfiguration;
    content.text = self.repo ? item[@"name"] : item[@"full_name"];
    NSString *symbol = !self.repo ? @"shippingbox" : [item[@"type"] isEqualToString:@"dir"] ? @"folder" : @"doc";
    content.image = [UIImage systemImageNamed:symbol];
    content.secondaryText = item[@"where"];
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (tableView.isEditing) return;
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

- (void)searchBar:(UISearchBar *)searchBar selectedScopeButtonIndexDidChange:(NSInteger)scope
{
    searchBar.placeholder = scope == 1 ? @"Search text (default branch only)" : @"Search this repo";
    [self wqFilter];
}

// Scope 0 = file names (current branch), scope 1 = code search (default branch only).
- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar
{
    NSString *words = [searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!words.length) return;
    // File names are already listed as you type; text search needs the button.
    if (searchBar.selectedScopeButtonIndex == 0) { [searchBar resignFirstResponder]; return; }
    self.navigationItem.searchController.active = NO;
    WQGHFind(self, self.repo, self.branch, words, YES);
}

- (void)wqRepo:(NSString *)method path:(NSString *)path body:(NSDictionary *)body done:(NSString *)message
{
    WQGHSend(method, path, body, NO, ^(id __unused r, NSString *error) {
        if (error) { WQGHTell(self, error); return; }
        [self load];
        WQGHTell(self, message);
    });
}

- (void)wqNewRepo:(BOOL)isPrivate
{
    WQGHPrompt(self, isPrivate ? @"New Private Repo" : @"New Public Repo", nil, @"Create", ^(NSString *name) {
        [self wqRepo:@"POST" path:@"/user/repos" body:@{@"name": name, @"private": @(isPrivate), @"auto_init": @YES} done:@"Created."];
    });
}

- (UIContextMenuConfiguration *)wqRepoMenu:(NSDictionary *)repo
{
    NSString *full = repo[@"full_name"];
    NSString *api = [@"/repos/" stringByAppendingString:full];
    BOOL isPrivate = [repo[@"private"] boolValue];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray *__unused suggested) {
        NSMutableArray *actions = [NSMutableArray array];
        [actions addObject:[UIAction actionWithTitle:@"Branches" image:[UIImage systemImageNamed:@"arrow.triangle.branch"]
            identifier:nil handler:^(UIAction *__unused a) {
            WQGHPush(weakSelf, @"Branches", ^(WQGHRows done) {
                WQGHPages([api stringByAppendingString:@"/branches?per_page=100"], nil, 1, [NSMutableArray array],
                    ^(id json, NSString *error) {
                    NSMutableArray *rows = [NSMutableArray array];
                    for (NSDictionary *entry in [json isKindOfClass:NSArray.class] ? json : @[]) {
                        NSString *name = entry[@"name"];
                        NSString *note = [name isEqualToString:repo[@"default_branch"]] ? @"Default" : @"";
                        [rows addObject:WQGHRow(name, note, ^(UIViewController *list) {
                            WQGitHubController *next = [[WQGitHubController alloc] initWithStyle:UITableViewStyleInsetGrouped];
                            next.repo = full;
                            next.branch = name;
                            next.path = @"";
                            [list.navigationController pushViewController:next animated:YES];
                        })];
                    }
                    done(rows, error);
                });
            });
        }]];
        [actions addObject:[UIAction actionWithTitle:@"Rename" image:nil identifier:nil handler:^(UIAction *__unused a) {
            WQGHPrompt(weakSelf, @"New name", full, @"Rename", ^(NSString *name) {
                [weakSelf wqRepo:@"PATCH" path:api body:@{@"name": name} done:@"Renamed."];
            });
        }]];
        NSString *flip = isPrivate ? @"Make Public" : @"Make Private";
        [actions addObject:[UIAction actionWithTitle:flip image:nil identifier:nil handler:^(UIAction *__unused a) {
            WQGHChoose(weakSelf, [NSString stringWithFormat:@"%@: %@?", flip, full], @[WQGHChoice(flip, ^{
                [weakSelf wqRepo:@"PATCH" path:api body:@{@"private": isPrivate ? @NO : @YES} done:@"Visibility changed."];
            })]);
        }]];
        if ([repo[@"fork"] boolValue])
            [actions addObject:[UIAction actionWithTitle:@"Sync Fork" image:nil identifier:nil handler:^(UIAction *__unused a) {
                [weakSelf wqRepo:@"POST" path:[api stringByAppendingString:@"/merge-upstream"]
                    body:@{@"branch": repo[@"default_branch"]} done:@"Synced."];
            }]];
        UIAction *del = [UIAction actionWithTitle:@"Delete Repo" image:nil identifier:nil handler:^(UIAction *__unused a) {
            WQGHPrompt(weakSelf, @"Delete Repo", [NSString stringWithFormat:@"This cannot be undone here. Type %@ to confirm.", full],
                @"Delete", ^(NSString *typed) {
                if ([typed isEqualToString:full]) [weakSelf wqRepo:@"DELETE" path:api body:nil done:@"Deleted."];
                else WQGHTell(weakSelf, @"The name did not match. Nothing was deleted.");
            });
        }];
        del.attributes = UIMenuElementAttributesDestructive;
        [actions addObject:del];
        return [UIMenu menuWithChildren:actions];
    }];
}

- (void)wqSelect
{
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    [self.tableView setEditing:YES animated:YES];
    __weak typeof(self) weakSelf = self;
    UIAction *move = [UIAction actionWithTitle:@"Move to Folder" image:[UIImage systemImageNamed:@"folder"] identifier:nil
        handler:^(UIAction *__unused a) { [weakSelf wqMoveSelected]; }];
    UIAction *del = [UIAction actionWithTitle:@"Delete" image:[UIImage systemImageNamed:@"trash"] identifier:nil
        handler:^(UIAction *__unused a) { [weakSelf wqDeleteSelected]; }];
    del.attributes = UIMenuElementAttributesDestructive;
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(wqEndSelect)],
        [[UIBarButtonItem alloc] initWithTitle:@"Actions" menu:[UIMenu menuWithChildren:@[move, del]]]];
}

- (void)wqEndSelect
{
    [self.tableView setEditing:NO animated:YES];
    [self addMenu];
}

- (NSArray<NSString *> *)wqSelected
{
    NSMutableArray *paths = [NSMutableArray array];
    for (NSIndexPath *row in self.tableView.indexPathsForSelectedRows) [paths addObject:_items[(NSUInteger)row.row][@"path"]];
    return paths;
}

- (void)wqDeleteSelected
{
    NSArray<NSString *> *paths = [self wqSelected];
    if (!paths.count) return;
    NSString *title = [NSString stringWithFormat:@"Delete %lu item(s)", (unsigned long)paths.count];
    WQGHChoose(self, title, @[[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *__unused a) {
        [self wqEndSelect];
        [self commit:title plan:^NSArray *(NSDictionary *files, NSString **__unused problem) {
            NSMutableArray *changes = [NSMutableArray array];
            for (NSString *path in paths)
                for (NSString *old in WQGHUnder(files, path)) [changes addObject:WQGHEntry(old, files[old], NSNull.null)];
            return changes;
        }];
    }]]);
}

- (void)wqMoveSelected
{
    NSArray<NSString *> *paths = [self wqSelected];
    if (!paths.count) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Move to Folder"
        message:@"Leave empty for the top folder." preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = self.path;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Commit" style:UIAlertActionStyleDefault handler:^(UIAlertAction *__unused a) {
        NSString *folder = weakAlert.textFields.firstObject.text ?: @"";
        if (folder.length && !WQGHGoodPath(folder)) { WQGHTell(self, @"That is not a valid path."); return; }
        [self wqEndSelect];
        [self commit:[NSString stringWithFormat:@"Move %lu item(s)", (unsigned long)paths.count]
                plan:^NSArray *(NSDictionary *files, NSString **problem) {
            NSMutableArray *changes = [NSMutableArray array];
            for (NSString *from in paths) {
                NSString *to = folder.length ? [NSString stringWithFormat:@"%@/%@", folder, from.lastPathComponent] : from.lastPathComponent;
                if (WQGHUnder(files, to).count || [to hasPrefix:[from stringByAppendingString:@"/"]] || (folder.length && files[folder])) {
                    *problem = [@"Cannot move to " stringByAppendingString:to];
                    return nil;
                }
                for (NSString *old in WQGHUnder(files, from)) {
                    NSDictionary *entry = files[old];
                    [changes addObject:WQGHEntry([to stringByAppendingString:[old substringFromIndex:from.length]], entry, entry[@"sha"])];
                    [changes addObject:WQGHEntry(old, entry, NSNull.null)];
                }
            }
            return changes;
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)wqBranches
{
    NSString *repo = self.repo, *current = self.branch;
    NSString *api = [@"/repos/" stringByAppendingString:repo];
    WQGHPush(self, @"Branches", ^(WQGHRows done) {
        WQGHPages([api stringByAppendingString:@"/branches?per_page=100"], nil, 1, [NSMutableArray array], ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            [rows addObject:WQGHRow([@"New Branch from " stringByAppendingString:current], @"", ^(UIViewController *list) {
                [self ask:@"Branch name" text:@"" done:^(NSString *name) {
                    NSString *ref = [current stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
                    WQGHSend(@"GET", [NSString stringWithFormat:@"%@/git/ref/heads/%@", api, ref], nil, NO, ^(id head, NSString *e1) {
                        if (e1) { WQGHTell(list, e1); return; }
                        WQGHSend(@"POST", [api stringByAppendingString:@"/git/refs"],
                            @{@"ref": [@"refs/heads/" stringByAppendingString:name], @"sha": head[@"object"][@"sha"]}, NO,
                            ^(id __unused r, NSString *e2) { if (e2) WQGHTell(list, e2); else [(WQGitHubList *)list load]; });
                    });
                }];
            })];
            for (NSDictionary *item in json) {
                NSString *name = item[@"name"];
                NSString *safe = [name stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
                NSString *base = [current stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
                [rows addObject:WQGHRow(name, [name isEqualToString:current] ? @"Current" : @"", ^(UIViewController *list) {
                    NSMutableArray *actions = [NSMutableArray arrayWithObject:WQGHChoice(@"Browse", ^{
                        WQGitHubController *next = [[WQGitHubController alloc] initWithStyle:UITableViewStyleInsetGrouped];
                        next.repo = repo;
                        next.branch = name;
                        next.path = @"";
                        next.title = name;
                        [list.navigationController pushViewController:next animated:YES];
                    })];
                    if (![name isEqualToString:current]) {
                        [actions addObject:WQGHChoice(@"Compare with Current", ^{
                            WQGHSend(@"GET", [NSString stringWithFormat:@"%@/compare/%@...%@", api, base, safe], nil, NO, ^(id diff, NSString *e) {
                                NSMutableString *out = [NSMutableString stringWithString:e ?: @""];
                                if (!e) [out appendFormat:@"%@ ahead, %@ behind\n\n", diff[@"ahead_by"], diff[@"behind_by"]];
                                for (NSDictionary *f in diff[@"files"])
                                    [out appendFormat:@"=== %@ (%@)\n%@\n\n", f[@"filename"], f[@"status"], WQGHText(f[@"patch"])];
                                WQGHShowText(list, name, out);
                            });
                        })];
                        [actions addObject:WQGHChoice([@"Review and Merge into " stringByAppendingString:current], ^{
                            WQBranchReview(list, repo, name, current);
                        })];
                        [actions addObject:WQGHChoice([@"Merge into " stringByAppendingString:current], ^{
                            WQGHSend(@"POST", [api stringByAppendingString:@"/merges"], @{@"base": current, @"head": name}, NO,
                                ^(id __unused r, NSString *e) { WQGHTell(list, e ?: @"Merged."); });
                        })];
                        [actions addObject:[UIAlertAction actionWithTitle:@"Delete Branch" style:UIAlertActionStyleDestructive
                            handler:^(UIAlertAction *__unused a) {
                            WQGHChoose(list, [NSString stringWithFormat:@"Really delete %@? Unmerged commits can be lost.", name],
                                @[WQGHChoice(@"Yes, Delete", ^{
                                    WQGHSend(@"DELETE", [NSString stringWithFormat:@"%@/git/refs/heads/%@", api, safe], nil, NO,
                                        ^(id __unused r, NSString *e) { if (e) WQGHTell(list, e); else [(WQGitHubList *)list load]; });
                                })]);
                        }]];
                    }
                    WQGHChoose(list, name, actions);
                })];
            }
            done(rows, error);
        });
    });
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
    UIAction *(^item)(NSString *, NSString *, void (^)(void)) = ^(NSString *title, NSString *symbol, void (^run)(void)) {
        return [UIAction actionWithTitle:title image:[UIImage systemImageNamed:symbol] identifier:nil handler:^(UIAction *__unused a) { run(); }];
    };
    NSArray *more = @[
        item(@"Select", @"checkmark.circle", ^{ [weakSelf wqSelect]; }),
        item(@"Staged Changes", @"tray.full", ^{ WQGHShowStaged(weakSelf, weakSelf.repo, weakSelf.branch); }),
        item(@"Branches", @"arrow.triangle.branch", ^{ [weakSelf wqBranches]; }),
        item(@"Download Repo", @"arrow.down.circle", ^{
            WQGHFetchShare(weakSelf, [NSString stringWithFormat:@"https://api.github.com/repos/%@/zipball/%@", weakSelf.repo,
                [weakSelf.branch stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet]],
                @"application/vnd.github+json", [weakSelf.repo.lastPathComponent stringByAppendingString:@".zip"]);
        }),
        item(@"Pull Requests", @"arrow.triangle.pull", ^{ WQGHShowPulls(weakSelf, weakSelf.repo, weakSelf.branch); }),
        item(@"Patch History", @"list.bullet.rectangle", ^{ WQPatchList(weakSelf, weakSelf.repo, weakSelf.branch); }),
        item(@"Undo Last Patch", @"arrow.uturn.backward", ^{ WQPatchUndo(weakSelf, weakSelf.repo, nil); }),
        item(@"History", @"clock", ^{ WQGHHistory(weakSelf, weakSelf.repo, weakSelf.branch, weakSelf.path); }),
        item(@"Actions", @"play.circle", ^{ WQGHActions(weakSelf, weakSelf.repo, weakSelf.branch); }),
        item(@"Releases", @"tag", ^{ WQGHReleases(weakSelf, weakSelf.repo, weakSelf.branch); })];
    self.navigationItem.rightBarButtonItems = @[
        // Two buttons only: with a third, the bar can run out of room and hide one.
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:[UIMenu menuWithChildren:
            [@[[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[file, folder, upload]]]
                arrayByAddingObjectsFromArray:more]]],
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"doc.on.clipboard"] style:UIBarButtonItemStylePlain
            target:self action:@selector(wqPaste)]];
}

// Uploads the blobs one by one, then commits them all together. An existing
// file of the same name is replaced (the old one stays in history).
- (void)upload:(NSArray<NSURL *> *)urls from:(NSUInteger)index entries:(NSMutableArray *)entries
{
    if (index == urls.count) {
        self.view.userInteractionEnabled = YES;
        [self commit:[NSString stringWithFormat:@"Upload %lu file(s)", (unsigned long)entries.count]
                plan:^NSArray *(NSDictionary *files, NSString **__unused problem) {
            NSMutableArray *changes = [NSMutableArray array];
            for (NSDictionary *entry in entries) {
                NSMutableDictionary *change = [entry mutableCopy];
                if ([files[entry[@"path"]][@"mode"] isEqual:@"100755"]) change[@"mode"] = @"100755";
                [changes addObject:change];
            }
            return changes;
        }];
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
    NSDictionary *item = _items[(NSUInteger)indexPath.row];
    if (!self.repo) return [self wqRepoMenu:item];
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
        [actions addObject:[UIAction actionWithTitle:@"History" image:[UIImage systemImageNamed:@"clock"] identifier:nil
            handler:^(UIAction *__unused a) { WQGHHistory(weakSelf, weakSelf.repo, weakSelf.branch, path); }]];
        UIAction *del = [UIAction actionWithTitle:@"Delete" image:[UIImage systemImageNamed:@"trash"] identifier:nil
            handler:^(UIAction *__unused a) { [weakSelf remove:path]; }];
        del.attributes = UIMenuElementAttributesDestructive;
        [actions addObject:del];
        return [UIMenu menuWithChildren:actions];
    }];
}

@end

// Applying a .patch or .diff file as one commit. Everything is checked before
// Apply is offered, and Apply commits exactly what was checked.

static void WQPatchStep(NSDictionary *job, NSUInteger index, void (^done)(NSString *problem));

static NSString *WQGitBlobSHA(NSData *data);

// What is at path now, counting the sections already applied; nil if nothing.
static NSDictionary *WQPatchAt(NSDictionary *job, NSString *path)
{
    id changed = job[@"result"][path];
    if (changed) return changed == NSNull.null ? nil : changed;
    return job[@"tree"][path];
}

static BOOL WQPatchFree(NSDictionary *job, NSString *path)
{
    if (WQPatchAt(job, path)) return NO;
    NSString *inside = [path stringByAppendingString:@"/"];
    for (NSDictionary *all in @[job[@"tree"], job[@"result"]])
        for (NSString *key in all)
            if ([key hasPrefix:inside] && WQPatchAt(job, key)) return NO;
    for (NSString *up = path.stringByDeletingLastPathComponent; up.length; up = up.stringByDeletingLastPathComponent)
        if (WQPatchAt(job, up)) return NO;
    return YES;
}

static void WQCopyForClaude(UIViewController *from, NSString *text)
{
    BOOL copied = WQReportCopy(UIPasteboard.generalPasteboard, text);
    WQGHTell(from, copied ? @"Copied. Paste it into Claude." : @"Could not copy to the clipboard.");
}

// An alert for a refused patch, with its details ready to copy.
static void WQGHRefused(UIViewController *from, NSString *reason, NSString *report)
{
    WQGHChoose(from, reason, @[WQGHChoice(@"Copy Details for Claude", ^{ WQCopyForClaude(from, report); })]);
}

// The first change block that fails, against the file as it is now.
static NSString *WQPatchFailedContext(NSString *path, NSString *text, NSDictionary *file)
{
    NSArray *hunks = file[@"hunks"];
    for (NSUInteger n = 1; n <= hunks.count; n++) {
        NSMutableDictionary *part = [file mutableCopy];
        part[@"hunks"] = [hunks subarrayWithRange:NSMakeRange(0, n)];
        NSString *ignored = nil;
        if (WQPatchApply(text, part, &ignored)) continue;
        NSDictionary *bad = hunks[n - 1];
        return WQReportContext(path, WQPatchLines(text), bad[@"old"], [bad[@"start"] integerValue]);
    }
    return @"";
}

static void WQPatchStore(NSDictionary *job, NSUInteger index, NSDictionary *source, NSString *text, void (^done)(NSString *))
{
    NSDictionary *file = job[@"files"][index];
    NSString *old = file[@"old"], *fresh = file[@"new"], *out = nil;
    if ([file[@"hunks"] count]) {
        NSString *problem = nil;
        out = WQPatchApply(text ?: @"", file, &problem);
        if (!out) {
            done([NSString stringWithFormat:@"%@: %@\x1E%@", old ?: fresh, problem,
                WQPatchFailedContext(old ?: fresh, text ?: @"", file)]);
            return;
        }
        if (!fresh && out.length) { done([old stringByAppendingString:@": the file has more in it than the patch deletes."]); return; }
    }
    if (old && ![old isEqualToString:fresh]) ((NSMutableDictionary *)job[@"result"])[old] = NSNull.null;
    if (fresh) {
        NSMutableDictionary *made = [NSMutableDictionary dictionary];
        made[@"mode"] = file[@"mode"] ?: source[@"mode"] ?: @"100644";
        if ([made[@"mode"] isEqual:@"160000"] && out) {
            NSString *commit = [out hasPrefix:@"Subproject commit "]
                ? [[out substringFromIndex:18] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
            NSCharacterSet *other = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
            if (commit.length != 40 || [commit rangeOfCharacterFromSet:other].location != NSNotFound) {
                done([fresh stringByAppendingString:@": the submodule commit is not a full commit ID."]);
                return;
            }
            made[@"sha"] = commit;
        }
        else if (out) made[@"content"] = out;
        else if (source[@"data"]) made[@"data"] = source[@"data"];
        else if (source[@"content"]) made[@"content"] = source[@"content"];
        else if (source[@"sha"]) made[@"sha"] = source[@"sha"];
        else made[@"content"] = @"";
        ((NSMutableDictionary *)job[@"result"])[fresh] = made;
    }
    WQPatchStep(job, index + 1, done);
}

static void WQPatchStoreBinary(NSDictionary *job, NSUInteger index, NSDictionary *source, NSData *before, void (^done)(NSString *))
{
    NSDictionary *file = job[@"files"][index];
    NSString *old = file[@"old"], *fresh = file[@"new"], *problem = nil;
    NSData *data = WQPatchBinary(before, file[@"binary"], &problem);
    if (!data) { done([NSString stringWithFormat:@"%@: %@", fresh, problem]); return; }
    NSString *wanted = file[@"newid"];
    if (wanted.length && ![WQGitBlobSHA(data) hasPrefix:wanted]) {
        done([fresh stringByAppendingString:@": the result is not the file the patch describes."]);
        return;
    }
    if (old && ![old isEqualToString:fresh]) ((NSMutableDictionary *)job[@"result"])[old] = NSNull.null;
    ((NSMutableDictionary *)job[@"result"])[fresh] = @{@"mode": file[@"mode"] ?: source[@"mode"] ?: @"100644", @"data": data};
    WQPatchStep(job, index + 1, done);
}

static void WQPatchStep(NSDictionary *job, NSUInteger index, void (^done)(NSString *problem))
{
    if (index >= [job[@"files"] count]) { done(nil); return; }
    NSDictionary *file = job[@"files"][index];
    NSString *old = file[@"old"], *fresh = file[@"new"];
    NSDictionary *source = old ? WQPatchAt(job, old) : nil;
    if (old && !source) { done([old stringByAppendingString:@" is not in this branch."]); return; }
    if (source && !WQPatchMode(source[@"mode"])) {
        done([old stringByAppendingString:@" cannot be patched."]);
        return;
    }
    if (fresh && ![fresh isEqualToString:old] && !WQPatchFree(job, fresh)) {
        done([fresh stringByAppendingString:@" already exists, or a file is where a folder must be."]);
        return;
    }
    // A deleted binary file needs no bytes.
    BOOL binary = file[@"binary"] && fresh;
    NSData *held = source[@"data"] ?: [source[@"content"] dataUsingEncoding:NSUTF8StringEncoding];
    if (binary && (!source || held)) { WQPatchStoreBinary(job, index, source, held ?: [NSData data], done); return; }
    if (!binary && [source[@"mode"] isEqual:@"160000"]) {
        // A submodule is only a commit ID; this is how a patch writes it.
        WQPatchStore(job, index, source, [NSString stringWithFormat:@"Subproject commit %@\n", source[@"sha"]], done);
        return;
    }
    if (!binary && (!source || ![file[@"hunks"] count] || held)) {
        NSString *text = held ? [[NSString alloc] initWithData:held encoding:NSUTF8StringEncoding] : nil;
        if (held && !text && [file[@"hunks"] count]) { done([old stringByAppendingString:@" is not a text file."]); return; }
        WQPatchStore(job, index, source, text, done);
        return;
    }
    WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/git/blobs/%@", job[@"repo"], source[@"sha"]], nil, YES,
        ^(id data, NSString *error) {
        if (error) { done(error); return; }
        if (binary) { WQPatchStoreBinary(job, index, source, data, done); return; }
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) { done([old stringByAppendingString:@" is not a text file."]); return; }
        WQPatchStore(job, index, source, text, done);
    });
}

// Shared patches, ZIPs and files all become tree changes, shown first and then
// committed exactly as shown. A change is a tree entry: sha NSNull deletes,
// "content" is text and "data" is uploaded as a blob when applying.
typedef void (^WQApplyMade)(NSArray *changes, NSString *problem);
typedef void (^WQApplyMake)(NSString *repo, NSDictionary *existing, WQApplyMade done);

static void WQApplyPrepare(NSString *repo, NSString *branch, WQApplyMake make, void (^done)(NSDictionary *ready, NSString *problem))
{
    NSString *git = [NSString stringWithFormat:@"/repos/%@/git", repo];
    WQGHSend(@"GET", [NSString stringWithFormat:@"%@/ref/heads/%@", git, WQGHEscape(branch)], nil, NO, ^(id head, NSString *e1) {
        if (e1) { done(nil, e1); return; }
        NSString *parent = head[@"object"][@"sha"];
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/commits/%@", git, parent], nil, NO, ^(id commit, NSString *e2) {
            if (e2) { done(nil, e2); return; }
            NSString *base = commit[@"tree"][@"sha"];
            WQGHSend(@"GET", [NSString stringWithFormat:@"%@/trees/%@?recursive=1", git, base], nil, NO, ^(id tree, NSString *e3) {
                if (e3) { done(nil, e3); return; }
                if ([tree[@"truncated"] boolValue]) { done(nil, @"This repository is too large to change here."); return; }
                NSMutableDictionary *existing = [NSMutableDictionary dictionary];
                for (NSDictionary *entry in tree[@"tree"])
                    if (![entry[@"type"] isEqualToString:@"tree"]) existing[entry[@"path"]] = entry;
                make(repo, existing, ^(NSArray *changes, NSString *problem) {
                    if (problem || !changes.count) { done(@{@"parent": parent}, problem ?: @"Nothing to change. The branch already has this."); return; }
                    done(@{@"git": git, @"repo": repo, @"branch": branch, @"parent": parent, @"base": base,
                        @"changes": changes, @"existing": existing}, nil);
                });
            });
        });
    });
}

static WQApplyMake WQApplyPatch(NSArray *files)
{
    return ^(NSString *repo, NSDictionary *existing, WQApplyMade done) {
        NSDictionary *job = @{@"repo": repo, @"files": files, @"tree": existing, @"result": [NSMutableDictionary dictionary]};
        WQPatchStep(job, 0, ^(NSString *problem) {
            NSMutableArray *changes = [NSMutableArray array];
            NSDictionary *result = job[@"result"];
            for (NSString *path in result) {
                id made = result[path];
                if (made == NSNull.null) {
                    if (existing[path]) [changes addObject:WQGHEntry(path, existing[path], NSNull.null)];
                    continue;
                }
                NSMutableDictionary *entry = [made mutableCopy];
                entry[@"path"] = path;
                entry[@"type"] = [entry[@"mode"] isEqual:@"160000"] ? @"commit" : @"blob";
                [changes addObject:entry];
            }
            done(changes, problem);
        });
    };
}

// The name git gives these bytes, to leave unchanged files out.
static NSString *WQGitBlobSHA(NSData *data)
{
    NSString *head = [NSString stringWithFormat:@"blob %lu", (unsigned long)data.length];
    NSMutableData *all = [NSMutableData dataWithData:[head dataUsingEncoding:NSUTF8StringEncoding]];
    [all appendBytes:"\0" length:1];
    [all appendData:data];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(all.bytes, (CC_LONG)all.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// path -> bytes, written over what is there. Nothing is deleted.
// GitHub takes at most 100 MB per file. The rest is what a phone can hold and
// what GitHub lets one token send in an hour.
static const NSUInteger WQApplyMaxFileBytes = 100 * 1024 * 1024;
static const NSUInteger WQApplyMaxBytes = 1024 * 1024 * 1024;
static const NSUInteger WQApplyMaxPatchBytes = 100 * 1024 * 1024;
static const NSUInteger WQApplyMaxPatchFiles = 1000;
static const NSUInteger WQApplyMaxFiles = 5000;

static WQApplyMake WQApplyFiles(NSDictionary<NSString *, NSData *> *files)
{
    return ^(NSString *__unused repo, NSDictionary *existing, WQApplyMade done) {
        NSMutableArray *changes = [NSMutableArray array];
        for (NSString *path in [files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            NSDictionary *old = existing[path];
            if (files[path].length > WQApplyMaxFileBytes) {
                done(nil, [path stringByAppendingString:@" is over 100 MB, which GitHub does not accept."]);
                return;
            }
            if (old && !([old[@"mode"] isEqual:@"100644"] || [old[@"mode"] isEqual:@"100755"])) {
                done(nil, [path stringByAppendingString:@" is a link or submodule."]);
                return;
            }
            NSString *inside = [path stringByAppendingString:@"/"];
            for (NSString *key in existing)
                if ([key hasPrefix:inside]) { done(nil, [path stringByAppendingString:@" is a folder."]); return; }
            for (NSString *up = path.stringByDeletingLastPathComponent; up.length; up = up.stringByDeletingLastPathComponent)
                if (existing[up] || files[up]) { done(nil, [up stringByAppendingString:@" is a file, not a folder."]); return; }
            if ([old[@"sha"] isEqual:WQGitBlobSHA(files[path])]) continue;
            [changes addObject:@{@"path": path, @"type": @"blob", @"mode": old[@"mode"] ?: @"100644", @"data": files[path]}];
        }
        done(changes, nil);
    };
}

static void WQApplyUpload(NSString *git, NSArray *changes, NSMutableArray *entries, void (^done)(NSString *problem))
{
    // Small text files ride along in the one tree request (up to 10 MB in all),
    // because GitHub limits how many uploads it takes per minute.
    NSUInteger inlined = 0;
    for (NSDictionary *entry in entries) inlined += [entry[@"content"] length];
    // A loop, not recursion: thousands of files would overflow the stack.
    while (entries.count < changes.count) {
        NSDictionary *change = changes[entries.count];
        NSData *data = change[@"data"];
        if (!data) { [entries addObject:change]; continue; }
        NSString *text = data.length <= 1024 * 1024 && inlined + data.length <= 10 * 1024 * 1024
            ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        // Only if the text turns back into exactly the same bytes.
        if (text && [[text dataUsingEncoding:NSUTF8StringEncoding] isEqualToData:data]) {
            inlined += text.length;
            [entries addObject:@{@"path": change[@"path"], @"type": @"blob", @"mode": change[@"mode"], @"content": text}];
            continue;
        }
        WQGHSend(@"POST", [git stringByAppendingString:@"/blobs"],
            @{@"content": [data base64EncodedStringWithOptions:0], @"encoding": @"base64"}, NO, ^(id blob, NSString *error) {
            if (error) { done(error); return; }
            [entries addObject:@{@"path": change[@"path"], @"type": @"blob", @"mode": change[@"mode"], @"sha": blob[@"sha"]}];
            WQApplyUpload(git, changes, entries, done);
        });
        return;
    }
    done(nil);
}
static void WQApplyCommit(NSDictionary *ready, NSString *message, NSString *fresh, void (^done)(NSString *sha, NSString *problem))
{
    NSString *git = ready[@"git"];
    NSMutableArray *entries = [NSMutableArray array];
    WQApplyUpload(git, ready[@"changes"], entries, ^(NSString *e0) {
        if (e0) { done(nil, e0); return; }
        WQGHSend(@"POST", [git stringByAppendingString:@"/trees"], @{@"base_tree": ready[@"base"], @"tree": entries}, NO,
            ^(id tree, NSString *e1) {
            if (e1) { done(nil, e1); return; }
            WQGHSend(@"POST", [git stringByAppendingString:@"/commits"],
                @{@"message": message, @"tree": tree[@"sha"], @"parents": @[ready[@"parent"]]}, NO, ^(id commit, NSString *e2) {
                if (e2) { done(nil, e2); return; }
                NSString *sha = commit[@"sha"];
                NSString *path = fresh ? [git stringByAppendingString:@"/refs"]
                    : [NSString stringWithFormat:@"%@/refs/heads/%@", git, WQGHEscape(ready[@"branch"])];
                NSDictionary *body = fresh ? @{@"ref": [@"refs/heads/" stringByAppendingString:fresh], @"sha": sha} : @{@"sha": sha};
                WQGHSend(fresh ? @"POST" : @"PATCH", path, body, NO, ^(id __unused r, NSString *e3) {
                    done(e3 ? nil : sha, e3);
                });
            });
        });
    });
}

static BOOL WQBuildBad(NSDictionary *item)
{
    return [item[@"conclusion"] isEqual:@"failure"] || [item[@"conclusion"] isEqual:@"timed_out"];
}

// The first failed job of a run, or why there is none.
static void WQBuildFailedJob(NSString *repo, NSNumber *run, void (^done)(NSDictionary *job, NSString *problem))
{
    NSString *address = [NSString stringWithFormat:@"/repos/%@/actions/runs/%@/jobs?per_page=100", repo, run];
    WQGHSend(@"GET", address, nil, NO, ^(id all, NSString *error) {
        for (NSDictionary *job in [all isKindOfClass:NSDictionary.class] ? all[@"jobs"] : @[])
            if (WQBuildBad(job)) { done(job, nil); return; }
        done(nil, error ?: @"No failed job was found.");
    });
}

static NSString *WQBuildLogAddress(NSString *repo, NSDictionary *job)
{
    return [NSString stringWithFormat:@"https://api.github.com/repos/%@/actions/jobs/%@/logs", repo, job[@"id"]];
}

static void WQBuildShareLog(UIViewController *from, NSString *repo, NSDictionary *run)
{
    WQBuildFailedJob(repo, run[@"id"], ^(NSDictionary *job, NSString *problem) {
        if (!job) { WQGHTell(from, problem); return; }
        // Logs redirect to a storage host, so they go through the downloader.
        WQGHFetchShare(from, WQBuildLogAddress(repo, job), @"application/vnd.github+json", @"build-log.txt");
    });
}

// The runs for one commit. Pull to refresh while they are going.
static void WQBuildResult(UIViewController *from, NSString *repo, NSString *branch, NSString *sha)
{
    WQGHPush(from, @"Build Result", ^(WQGHRows done) {
        NSString *api = [@"/repos/" stringByAppendingString:repo];
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/actions/runs?head_sha=%@", api, sha], nil, NO, ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *run in [json isKindOfClass:NSDictionary.class] ? json[@"workflow_runs"] : @[]) {
                BOOL over = [run[@"status"] isEqual:@"completed"];
                NSString *state = over ? [NSString stringWithFormat:@"%@", run[@"conclusion"]] : [NSString stringWithFormat:@"%@", run[@"status"]];
                BOOL failed = [run[@"conclusion"] isEqual:@"failure"];
                [rows addObject:WQGHMenuRow([NSString stringWithFormat:@"%@: %@", run[@"name"], state],
                    failed ? @"Tap to share the log" : @"Pull to refresh", ^(UIViewController *list) {
                    if (failed) WQBuildShareLog(list, repo, run);
                }, WQBuildRunMenu(repo, run))];
                if (failed) [rows addObject:WQGHRow([NSString stringWithFormat:@"Errors: %@", run[@"name"]], @"See them and copy for Claude",
                    ^(UIViewController *__unused list) { WQBuildShowErrors(repo, run[@"id"], 0); })];
            }
            [rows addObject:WQGHRow([@"Start " stringByAppendingString:WQBuildFile(repo)], [@"On " stringByAppendingString:branch], ^(UIViewController *list) {
                WQGHSend(@"POST", WQBuildDispatch(repo), @{@"ref": branch}, YES,
                    ^(id __unused r, NSString *e) { if (e) WQGHTell(list, e); else WQBuildOffer(list, repo, nil); });
            })];
            done(rows, error);
        });
    });
}

// One file of a review, as a red and green diff of exactly what Apply commits.
@interface WQGitHubDiff : UIViewController
@property (nonatomic, copy) NSDictionary *ready;
@property (nonatomic) NSUInteger index;
@end

@implementation WQGitHubDiff {
    UITextView *_text;
    NSMutableArray<NSNumber *> *_marks;
    NSUInteger _mark, _generation;
    UIBarButtonItem *_previous, *_next, *_change;
}

- (void)loadView
{
    _text = [UITextView new];
    _text.editable = NO;
    _text.alwaysBounceVertical = YES;
    self.view = _text;
}

- (UIBarButtonItem *)button:(NSString *)image label:(NSString *)label action:(SEL)action
{
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:image]
        style:UIBarButtonItemStylePlain target:self action:action];
    item.accessibilityLabel = label;
    return item;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    _previous = [self button:@"chevron.left" label:@"Previous file" action:@selector(previousFile)];
    _next = [self button:@"chevron.right" label:@"Next file" action:@selector(nextFile)];
    _change = [self button:@"chevron.down" label:@"Next change" action:@selector(nextChange)];
    UIBarButtonItem *space = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:NULL];
    self.toolbarItems = @[_previous, space, _change, space, _next];
    [self showFile];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self.navigationController setToolbarHidden:NO animated:animated];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    [self.navigationController setToolbarHidden:YES animated:animated];
}

- (void)previousFile { if (_index) { _index--; [self showFile]; } }
- (void)nextFile { if (_index + 1 < [_ready[@"changes"] count]) { _index++; [self showFile]; } }

- (void)nextChange
{
    if (!_marks.count) return;
    _mark = (_mark + 1) % _marks.count;
    NSUInteger at = _marks[_mark].unsignedIntegerValue;
    [_text scrollRangeToVisible:NSMakeRange(at, MIN((NSUInteger)600, _text.textStorage.length - at))];
}

- (void)say:(NSString *)message
{
    _text.text = message;
    _text.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _text.textColor = UIColor.secondaryLabelColor;
}

- (void)showFile
{
    NSArray *changes = _ready[@"changes"];
    NSDictionary *change = changes[_index], *old = _ready[@"existing"][change[@"path"]];
    NSUInteger generation = ++_generation;
    self.title = [change[@"path"] lastPathComponent];
    _previous.enabled = _index > 0;
    _next.enabled = _index + 1 < changes.count;
    _change.enabled = NO;
    _marks = [NSMutableArray array];
    [self say:@"Loading…"];
    __weak typeof(self) weakSelf = self;
    // A side of the diff: the bytes given, or else the named blob. A side that
    // cannot be read must not pass for an empty one.
    void (^side)(NSDictionary *, void (^)(NSData *)) = ^(NSDictionary *entry, void (^got)(NSData *)) {
        NSData *data = entry[@"data"] ?: [entry[@"content"] dataUsingEncoding:NSUTF8StringEncoding];
        id sha = entry[@"sha"];
        if (data) { got(data); return; }
        if ([entry[@"mode"] isEqual:@"160000"] && sha != NSNull.null && sha) {
            got([[NSString stringWithFormat:@"Subproject commit %@\n", sha] dataUsingEncoding:NSUTF8StringEncoding]);
            return;
        }
        if (!sha || sha == NSNull.null) { got([NSData data]); return; }
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/blobs/%@", weakSelf.ready[@"git"], sha], nil, YES,
            ^(id bytes, NSString *error) {
            WQGitHubDiff *page = weakSelf;
            if (!page || page->_generation != generation) return;
            if (error) [page say:[NSString stringWithFormat:@"Could not load this file, so its changes are not shown.\n\n%@", error]];
            else got(bytes);
        });
    };
    side(old, ^(NSData *before) {
        side(change, ^(NSData *after) { [weakSelf render:change old:old before:before after:after]; });
    });
}

- (void)render:(NSDictionary *)change old:(NSDictionary *)old before:(NSData *)before after:(NSData *)after
{
    const NSUInteger mostBytes = 5 * 1024 * 1024, mostRows = 5000;
    BOOL gone = change[@"sha"] == NSNull.null;
    NSMutableString *head = [NSMutableString stringWithFormat:@"%@\nFile %lu of %lu · %@", change[@"path"],
        (unsigned long)_index + 1, (unsigned long)[_ready[@"changes"] count], gone ? @"Deleted" : old ? @"Changed" : @"New file"];
    if (old && !gone && ![old[@"mode"] isEqual:change[@"mode"]])
        [head appendFormat:@"\nMode %@ becomes %@", old[@"mode"], change[@"mode"]];
    NSString *was = before.length <= mostBytes ? [[NSString alloc] initWithData:before encoding:NSUTF8StringEncoding] : nil;
    NSString *is = after.length <= mostBytes ? [[NSString alloc] initWithData:after encoding:NSUTF8StringEncoding] : nil;
    NSArray *rows = nil;
    if (!was || !is) {
        [head appendFormat:@"\nNot shown line by line: not text, or over 5 MB.\nNow: %lu bytes. After: %lu bytes.",
            (unsigned long)before.length, (unsigned long)after.length];
    } else {
        rows = WQDiffLines(was, is, 5);
        NSUInteger added = 0, removed = 0;
        for (NSDictionary *row in rows) {
            if ([row[@"kind"] isEqual:@"+"]) added++;
            if ([row[@"kind"] isEqual:@"-"]) removed++;
        }
        [head appendFormat:@" · +%lu −%lu", (unsigned long)added, (unsigned long)removed];
        NSString *end = WQDiffEndNote(was, is);
        if (end) [head appendFormat:@"\n%@", end];
        if (!rows.count && !end) [head appendString:@"\nNo lines change."];
        if (rows.count > mostRows)
            [head appendFormat:@"\nOnly the first %lu of %lu diff lines are shown. Check the rest elsewhere before applying.",
                (unsigned long)mostRows, (unsigned long)rows.count];
    }
    UIFont *font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    NSDictionary *plain = @{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.labelColor};
    NSDictionary *quiet = @{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.secondaryLabelColor};
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc]
        initWithString:[head stringByAppendingString:@"\n\n"] attributes:quiet];
    BOOL inChange = NO;
    NSUInteger shown = MIN(rows.count, mostRows);
    for (NSUInteger i = 0; i < shown; i++) {
        NSDictionary *row = rows[i];
        NSString *kind = row[@"kind"];
        BOOL added = [kind isEqual:@"+"], removed = [kind isEqual:@"-"];
        if ((added || removed) && !inChange) [_marks addObject:@(out.length)];
        inChange = added || removed;
        NSMutableDictionary *look = [([kind isEqual:@"@"] ? quiet : plain) mutableCopy];
        if (inChange)
            look[NSBackgroundColorAttributeName] = [(added ? UIColor.systemGreenColor : UIColor.systemRedColor) colorWithAlphaComponent:0.22];
        [out appendAttributedString:[[NSAttributedString alloc]
            initWithString:[WQDiffShown(row) stringByAppendingString:@"\n"] attributes:look]];
    }
    _text.attributedText = out;
    [_text setContentOffset:CGPointMake(0, -_text.adjustedContentInset.top) animated:NO];
    // The first press goes to the first change.
    _mark = _marks.count ? _marks.count - 1 : 0;
    _change.enabled = _marks.count > 0;
}

@end

static void WQApplyShowChange(UIViewController *from, NSDictionary *ready, NSDictionary *change)
{
    WQGitHubDiff *page = [WQGitHubDiff new];
    page.ready = ready;
    page.index = [ready[@"changes"] indexOfObjectIdenticalTo:change];
    [from.navigationController pushViewController:page animated:YES];
}

// Build alerts are local notifications: the app asks GitHub every 15 seconds.
// Silent audio keeps it asking in the background; closing the app stops it.
// The lines of a job log around each error, or its last lines if none match.
static NSString *WQBuildErrorLines(NSString *log)
{
    NSRegularExpression *noise = [NSRegularExpression regularExpressionWithPattern:
        @"^\\uFEFF?\\d{4}-\\d\\d-\\d\\dT[\\d:.]+Z |\\x1B\\[[0-9;]*m" options:NSRegularExpressionAnchorsMatchLines error:NULL];
    NSString *clean = [noise stringByReplacingMatchesInString:log options:0 range:NSMakeRange(0, log.length) withTemplate:@""];
    NSArray<NSString *> *lines = [clean componentsSeparatedByString:@"\n"];
    NSMutableIndexSet *keep = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *line = lines[i];
        if (![line containsString:@"error:"] && ![line containsString:@"##[error]"] && ![line containsString:@"FAIL"]) continue;
        NSUInteger from = i < 3 ? 0 : i - 3;
        [keep addIndexesInRange:NSMakeRange(from, MIN(lines.count, i + 4) - from)];
    }
    if (!keep.count) {
        NSUInteger from = lines.count > 80 ? lines.count - 80 : 0;
        return [[lines subarrayWithRange:NSMakeRange(from, lines.count - from)] componentsJoinedByString:@"\n"];
    }
    NSMutableArray *out = [NSMutableArray array];
    __block NSUInteger next = 0;
    [keep enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *__unused stop) {
        if (out.count && i != next) [out addObject:@"…"];
        [out addObject:lines[i]];
        next = i + 1;
    }];
    // A very noisy log: the last matches are the ones that ended the build.
    if (out.count > 300) [out removeObjectsInRange:NSMakeRange(0, out.count - 300)];
    return [out componentsJoinedByString:@"\n"];
}

// Asks for the run and its commit; whatever GitHub does not give is labelled missing.
static void WQBuildCopy(UIViewController *from, NSString *repo, NSNumber *run, NSDictionary *job, NSString *errors)
{
    NSString *api = [@"/repos/" stringByAppendingString:repo];
    NSMutableDictionary *info = [@{@"repo": repo} mutableCopy];
    info[@"job"] = job[@"name"];
    info[@"errors"] = errors;
    for (NSDictionary *step in job[@"steps"])
        if (!info[@"step"] && [step[@"conclusion"] isEqual:@"failure"]) info[@"step"] = step[@"name"];
    WQGHSend(@"GET", [NSString stringWithFormat:@"%@/actions/runs/%@", api, run], nil, NO, ^(id got, NSString *__unused e1) {
        NSDictionary *about = [got isKindOfClass:NSDictionary.class] ? got : @{};
        info[@"branch"] = about[@"head_branch"];
        info[@"commit"] = about[@"head_sha"];
        info[@"run"] = about[@"run_number"];
        NSString *sha = WQGHText(about[@"head_sha"]);
        if (!sha.length) { WQCopyForClaude(from, WQReportBuild(info)); return; }
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/commits/%@", api, sha], nil, NO, ^(id commit, NSString *__unused e2) {
            NSMutableArray *files = [NSMutableArray array];
            for (NSDictionary *file in [commit isKindOfClass:NSDictionary.class] ? commit[@"files"] : @[])
                [files addObject:[NSString stringWithFormat:@"%@ %@", file[@"status"], file[@"filename"]]];
            info[@"files"] = files;
            WQCopyForClaude(from, WQReportBuild(info));
        });
    });
}

// Opens the errors of a failed run over whatever is on screen.
static void WQBuildShowErrors(NSString *repo, NSNumber *run, NSUInteger tries)
{
    UIViewController *top = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows)
            if (window.isKeyWindow) top = window.rootViewController;
    }
    if (!top) {
        // Just launched by the tap: wait for the window.
        if (tries < 20) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC / 2)), dispatch_get_main_queue(), ^{
            WQBuildShowErrors(repo, run, tries + 1);
        });
        return;
    }
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;

    UIViewController *page = [UIViewController new];
    page.title = @"Build Errors";
    UITextView *text = [UITextView new];
    text.editable = NO;
    text.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    text.text = @"Loading…";
    page.view = text;
    UINavigationController *window = [[UINavigationController alloc] initWithRootViewController:page];
    __weak UINavigationController *weakWindow = window;
    page.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
        primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
            [weakWindow dismissViewControllerAnimated:YES completion:nil];
        }]];
    [top presentViewController:window animated:YES completion:nil];

    __weak UIViewController *weakPage = page;
    WQBuildFailedJob(repo, run, ^(NSDictionary *bad, NSString *problem) {
        if (!bad) { text.text = problem; return; }
        WQGHDownload(WQBuildLogAddress(repo, bad), @"application/vnd.github+json", @"build-log.txt", ^(NSURL *file, NSString *failed) {
            NSString *log = file ? [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:NULL] : nil;
            NSString *errors = log ? WQBuildErrorLines(log) : nil;
            text.text = errors ?: failed ?: @"The log could not be read.";
            if (weakPage) WQBuildLogButtons(weakPage, repo, bad, errors, file);
        });
    });
}

// Copy for Claude on a failed job, and the whole log to share.
static void WQBuildLogButtons(UIViewController *page, NSString *repo, NSDictionary *job, NSString *errors, NSURL *file)
{
    __weak UIViewController *weakPage = page;
    NSMutableArray *buttons = [NSMutableArray array];
    if (WQBuildBad(job))
        [buttons addObject:[[UIBarButtonItem alloc] initWithPrimaryAction:
            [UIAction actionWithTitle:@"Copy for Claude" image:nil identifier:nil handler:^(UIAction *__unused a) {
                if (weakPage) WQBuildCopy(weakPage, repo, job[@"run_id"], job, errors);
            }]]];
    if (file)
        [buttons addObject:[[UIBarButtonItem alloc] initWithPrimaryAction:
            [UIAction actionWithTitle:@"Full Log" image:nil identifier:nil handler:^(UIAction *__unused a) {
                if (weakPage) WQGHShare(weakPage, file);
            }]]];
    page.navigationItem.rightBarButtonItems = buttons;
}

// Downloads one failed job's log and copies its errors, without opening it.
static void WQBuildCopyJob(UIViewController *from, NSString *repo, NSDictionary *job)
{
    from.navigationItem.prompt = @"Downloading…";
    WQGHDownload(WQBuildLogAddress(repo, job), @"application/vnd.github+json", @"build-log.txt", ^(NSURL *file, NSString *failed) {
        from.navigationItem.prompt = nil;
        NSString *log = file ? [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:NULL] : nil;
        if (!log) { WQGHTell(from, failed ?: @"The log could not be read."); return; }
        WQBuildCopy(from, repo, job[@"run_id"], job, WQBuildErrorLines(log));
    });
}

static UIAction *WQBuildAction(NSString *title, NSString *image, void (^run)(void))
{
    return [UIAction actionWithTitle:title image:[UIImage systemImageNamed:image] identifier:nil
        handler:^(UIAction *__unused a) { run(); }];
}

// Long press on a finished run: what the build notification offers.
static WQGHMenu WQBuildRunMenu(NSString *repo, NSDictionary *run)
{
    if (![run[@"status"] isEqual:@"completed"]) return nil;
    return [^UIMenu *(UIViewController *from) {
        NSMutableArray *actions = [NSMutableArray array];
        if (WQBuildBad(run)) {
            [actions addObject:WQBuildAction(@"Copy Errors for Claude", @"doc.on.clipboard", ^{
                WQBuildFailedJob(repo, run[@"id"], ^(NSDictionary *job, NSString *problem) {
                    if (job) WQBuildCopyJob(from, repo, job);
                    else WQGHTell(from, problem);
                });
            })];
            [actions addObject:WQBuildAction(@"See Errors", @"exclamationmark.triangle", ^{ WQBuildShowErrors(repo, run[@"id"], 0); })];
            [actions addObject:WQBuildAction(@"Export Failed Job Log", @"square.and.arrow.up", ^{ WQBuildShareLog(from, repo, run); })];
        }
        [actions addObject:WQBuildAction(@"Export All Logs (.zip)", @"archivebox", ^{
            WQGHFetchShare(from, [NSString stringWithFormat:@"https://api.github.com/repos/%@/actions/runs/%@/logs", repo, run[@"id"]],
                @"application/vnd.github+json", @"run-logs.zip");
        })];
        return [UIMenu menuWithChildren:actions];
    } copy];
}

static WQGHMenu WQBuildJobMenu(NSString *repo, NSDictionary *job)
{
    if (![job[@"status"] isEqual:@"completed"]) return nil;
    return [^UIMenu *(UIViewController *from) {
        NSMutableArray *actions = [NSMutableArray array];
        if (WQBuildBad(job))
            [actions addObject:WQBuildAction(@"Copy Errors for Claude", @"doc.on.clipboard", ^{ WQBuildCopyJob(from, repo, job); })];
        [actions addObject:WQBuildAction(@"Export Full Log", @"square.and.arrow.up", ^{
            WQGHFetchShare(from, WQBuildLogAddress(repo, job), @"application/vnd.github+json", @"job.log");
        })];
        return [UIMenu menuWithChildren:actions];
    } copy];
}

@interface WQBuildAlerts : NSObject <UNUserNotificationCenterDelegate>
@end
@implementation WQBuildAlerts
// Show the banner even while the app is in front.
- (void)userNotificationCenter:(UNUserNotificationCenter *)__unused center willPresentNotification:(UNNotification *)__unused notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done
{
    done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList | UNNotificationPresentationOptionSound);
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)__unused center didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))done
{
    NSDictionary *info = response.notification.request.content.userInfo;
    NSString *repo = info[@"repo"];
    NSNumber *run = info[@"run"];
    if (repo && run && [response.actionIdentifier isEqualToString:UNNotificationDefaultActionIdentifier])
        dispatch_async(dispatch_get_main_queue(), ^{ WQBuildShowErrors(repo, run, 0); });
    done();
}
@end

// Set at launch, so a tap that starts the app is still delivered.
__attribute__((constructor)) static void WQBuildListen(void)
{
    static WQBuildAlerts *alerts;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:nil
        usingBlock:^(NSNotification *__unused note) {
        alerts = [WQBuildAlerts new];
        UNUserNotificationCenter.currentNotificationCenter.delegate = alerts;
    }];
}

static void WQBuildNotify(NSString *title, NSString *body, NSString *sha, NSDictionary *info)
{
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = title;
    content.body = body;
    content.sound = UNNotificationSound.defaultSound;
    if (info) content.userInfo = info;
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:
        [UNNotificationRequest requestWithIdentifier:sha content:content trigger:nil] withCompletionHandler:nil];
}

// iOS suspends a background app unless it plays audio, so loop silence while
// a build is watched. It mixes with other audio.
static AVAudioPlayer *WQBuildSilence;
// Only the newest watch counts; starting one retires the one before.
static NSUInteger WQBuildCurrent;

static void WQBuildStayAwake(void)
{
    if (WQBuildSilence.playing) return;
    if (!WQBuildSilence) {
        // A WAV header, then one second of zeros: 8 kHz, 16 bit, mono.
        const uint8_t header[44] = {'R','I','F','F', 0xA4,0x3E,0,0, 'W','A','V','E', 'f','m','t',' ', 16,0,0,0,
            1,0, 1,0, 0x40,0x1F,0,0, 0x80,0x3E,0,0, 2,0, 16,0, 'd','a','t','a', 0x80,0x3E,0,0};
        NSMutableData *wav = [NSMutableData dataWithBytes:header length:sizeof(header)];
        [wav increaseLengthBy:16000];
        WQBuildSilence = [[AVAudioPlayer alloc] initWithData:wav error:NULL];
        WQBuildSilence.numberOfLoops = -1;
    }
    [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback
        withOptions:AVAudioSessionCategoryOptionMixWithOthers error:NULL];
    [AVAudioSession.sharedInstance setActive:YES error:NULL];
    [WQBuildSilence play];
}

// polls counts requests, not minutes, so time spent paused does not use it up.
// Follows the repository's latest build, which may be newer than commit sha.
// sha is nil for a build started by hand.
static void WQBuildWatch(NSString *repo, NSString *sha, NSUInteger polls, NSUInteger watch, UIBackgroundTaskIdentifier task)
{
    NSString *address = [NSString stringWithFormat:@"/repos/%@/actions/runs?per_page=30", repo];
    WQGHSend(@"GET", address, nil, NO, ^(id json, NSString *__unused error) {
        if (watch != WQBuildCurrent) {
            if (task != UIBackgroundTaskInvalid) [UIApplication.sharedApplication endBackgroundTask:task];
            return;
        }
        NSArray *runs = [json isKindOfClass:NSDictionary.class] ? json[@"workflow_runs"] : nil;
        // The app build is what matters; without one, take any run.
        NSArray *wanted = [runs filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"path ENDSWITH %@", [@"/" stringByAppendingString:WQBuildFile(repo)]]];
        if (!wanted.count) wanted = runs;
        NSDictionary *latest = nil;
        // By hand: give GitHub two polls to list the new run.
        BOOL listed = !sha && polls >= 2;
        for (NSDictionary *run in wanted) {
            if ([run[@"head_sha"] isEqual:sha]) listed = YES;
            // A run that was started again counts from its new start.
            if (!latest || [WQGHText(run[@"run_started_at"]) compare:WQGHText(latest[@"run_started_at"])] == NSOrderedDescending)
                latest = run;
        }
        BOOL over = listed && [latest[@"status"] isEqual:@"completed"];
        // About 3 minutes without the run, or about an hour in total.
        BOOL none = runs && !listed && polls >= 12;
        BOOL bad = [latest[@"conclusion"] isEqual:@"failure"] || [latest[@"conclusion"] isEqual:@"timed_out"];
        if (over) WQBuildNotify(bad ? @"Build failed" : @"Build finished", [NSString stringWithFormat:@"%@ #%@: %@%@",
            latest[@"name"], latest[@"run_number"], latest[@"conclusion"], bad ? @". Tap to see the errors." : @""], repo,
            bad ? @{@"repo": repo, @"run": latest[@"id"]} : nil);
        else if (none) WQBuildNotify(@"No build started", repo, repo, nil);
        else if (polls >= 240) WQBuildNotify(@"Stopped watching the build", repo, repo, nil);
        else {
            WQBuildStayAwake();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                WQBuildWatch(repo, sha, polls + 1, watch, task);
            });
            return;
        }
        [WQBuildSilence stop];
        WQBuildSilence = nil;
        if (task != UIBackgroundTaskInvalid) [UIApplication.sharedApplication endBackgroundTask:task];
    });
}

static void WQBuildOffer(UIViewController *from, NSString *repo, NSString *sha)
{
    WQGHChoose(from, @"Notify you when the build finishes?", @[WQGHChoice(@"Notify Me", ^{
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                              completionHandler:^(BOOL granted, NSError *__unused error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!granted) { WQGHTell(from, @"Notifications are off. Turn them on for WQ Files in Settings."); return; }
                // Extra time if you leave the app; ended when iOS asks or the watch is done.
                __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
                task = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"WQ build alert" expirationHandler:^{
                    [UIApplication.sharedApplication endBackgroundTask:task];
                }];
                WQBuildStayAwake();
                WQBuildWatch(repo, sha, 0, ++WQBuildCurrent, task);
            });
        }];
    })]);
}

static void WQApplyRun(UIViewController *list, NSDictionary *ready, NSString *name, NSString *fresh, NSMutableDictionary *state)
{
    if (state[@"busy"] || state[@"sha"]) return;
    state[@"busy"] = @YES;
    list.view.userInteractionEnabled = NO;
    WQApplyCommit(ready, [@"Apply " stringByAppendingString:name], fresh, ^(NSString *sha, NSString *error) {
        list.view.userInteractionEnabled = YES;
        [state removeObjectForKey:@"busy"];
        if (error) WQGHRefused(list, error,
            WQReportRejected(ready[@"repo"], fresh ?: ready[@"branch"], ready[@"parent"], name, error, nil));
        else {
            state[@"sha"] = sha;
            NSMutableDictionary *record = [@{@"repo": ready[@"repo"], @"branch": fresh ?: ready[@"branch"],
                @"commit": sha, @"base": ready[@"parent"], @"name": name, @"date": @(NSDate.date.timeIntervalSince1970),
                @"files": [ready[@"changes"] valueForKey:@"path"]} mutableCopy];
            if (fresh) record[@"into"] = ready[@"branch"];
            for (NSDictionary *change in ready[@"changes"])
                if ([[change[@"path"] lowercaseString] hasPrefix:@".github/"]) record[@"workflows"] = @YES;
            WQPatchHistorySave(WQHistoryAdd(WQPatchHistory(), record));
            state[@"branch"] = fresh ?: ready[@"branch"];
            if (fresh) {
                state[@"base"] = ready[@"branch"];
                for (NSDictionary *change in ready[@"changes"])
                    if ([[change[@"path"] lowercaseString] hasPrefix:@".github/"]) state[@"workflows"] = @YES;
            }
        }
        [(WQGitHubList *)list load];
        if (error) return;
        if (!fresh) { WQBuildOffer(list, ready[@"repo"], sha); return; }
        // The build may only start by itself on main, so a new branch needs asking.
        WQGHSend(@"POST", WQBuildDispatch(ready[@"repo"]),
            @{@"ref": fresh}, YES, ^(id __unused r, NSString *failed) {
            if (failed) WQGHTell(list, [@"Committed, but the build did not start, so merge is not offered. " stringByAppendingString:failed]);
            else WQBuildOffer(list, ready[@"repo"], sha);
        });
    });
}

static void WQApplyChecks(NSString *repo, NSString *sha, void (^done)(NSString *blocked))
{
    WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/actions/runs?head_sha=%@&per_page=100", repo, sha], nil, NO,
        ^(id json, NSString *error) { done(error ?: WQMergeBlocked(json, sha, WQBuildFile(repo))); });
}

// Moves the base branch to exactly the commit that was built. GitHub refuses
// (no force) if the base has moved on, so nothing untested gets in.
static void WQApplyMerge(UIViewController *list, NSString *repo, NSMutableDictionary *state)
{
    NSString *sha = state[@"sha"], *base = state[@"base"];
    NSString *ask = [NSString stringWithFormat:@"Merge %@ into %@?%@", state[@"branch"], base,
        state[@"workflows"] ? @" This change edits .github, so check what the build really ran." : @""];
    WQGHChoose(list, ask, @[WQGHChoice(@"Merge", ^{
        list.view.userInteractionEnabled = NO;
        // The runs may have changed since the row was shown.
        WQApplyChecks(repo, sha, ^(NSString *blocked) {
            if (blocked) {
                list.view.userInteractionEnabled = YES;
                WQGHTell(list, blocked);
                [(WQGitHubList *)list load];
                return;
            }
            WQGHSend(@"PATCH", [NSString stringWithFormat:@"/repos/%@/git/refs/heads/%@", repo, WQGHEscape(base)],
                @{@"sha": sha, @"force": @NO}, NO, ^(id __unused r, NSString *error) {
                list.view.userInteractionEnabled = YES;
                if (error) WQGHTell(list, [NSString stringWithFormat:
                    @"Not merged. %@ may have new commits or be protected. %@", base, error]);
                else {
                    state[@"merged"] = @YES;
                    WQPatchHistorySave(WQHistorySet(WQHistorySet(WQPatchHistory(), sha, @"branch", base),
                        sha, @"merged", @YES));
                    void (^then)(void) = state[@"then"];
                    if (then) then();
                }
                [(WQGitHubList *)list load];
            });
        });
    })]);
}

static void WQBuildPick(UIViewController *from, NSString *repo)
{
    WQGHPush(from, @"Build Workflow", ^(WQGHRows done) {
        WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/actions/workflows?per_page=100", repo], nil, NO,
            ^(id all, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *flow in [all isKindOfClass:NSDictionary.class] ? all[@"workflows"] : @[]) {
                if (![flow[@"path"] hasPrefix:@".github/workflows/"]) continue;
                NSString *file = [flow[@"path"] lastPathComponent];
                NSString *detail = [file isEqualToString:WQBuildFile(repo)] ? [file stringByAppendingString:@" · chosen"] : file;
                [rows addObject:WQGHRow(flow[@"name"], detail, ^(UIViewController *list) {
                    NSDictionary *old = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"WQBuildWorkflow"];
                    NSMutableDictionary *chosen = [NSMutableDictionary dictionaryWithDictionary:old ?: @{}];
                    chosen[repo] = file;
                    [NSUserDefaults.standardUserDefaults setObject:chosen forKey:@"WQBuildWorkflow"];
                    [list.navigationController popViewControllerAnimated:YES];
                })];
            }
            done(rows, error ?: rows.count ? @"Pick the one that builds and tests. A merge is offered when it passes."
                : @"This repository has no workflows, so no merge is offered after a check.");
        });
    });
}

static void WQBuildBlocked(UIViewController *list, NSString *repo, NSString *blocked)
{
    WQGHChoose(list, blocked, @[WQGHChoice(@"Choose Build Workflow", ^{ WQBuildPick(list, repo); })]);
}

static void WQApplyReview(UIViewController *from, NSString *repo, NSString *branch, NSString *name, WQApplyMake make)
{
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    WQGHPush(from, @"Review", ^(WQGHRows done) {
        NSString *sha = state[@"sha"], *target = state[@"branch"];
        if (sha) {
            NSArray *rows = @[WQGHRow(@"Committed", [NSString stringWithFormat:@"%@@%@", repo, target], ^(UIViewController *__unused list) {}),
                WQGHRow(@"Build Result", @"Check it, start it or share the log", ^(UIViewController *list) {
                    WQBuildResult(list, repo, target, sha);
                }), WQGHRow(@"Undo This Patch", @"See what changes back first", ^(UIViewController *list) {
                    WQPatchUndo(list, repo, sha);
                })];
            NSString *base = state[@"base"];
            if (!base) { done(rows, nil); return; }
            if (state[@"merged"]) {
                done([rows arrayByAddingObject:WQGHRow(@"Merged", [@"Into " stringByAppendingString:base],
                    ^(UIViewController *__unused list) {})], nil);
                return;
            }
            WQApplyChecks(repo, sha, ^(NSString *blocked) {
                done([rows arrayByAddingObject:blocked
                    ? WQGHRow(@"Cannot Merge Yet", [blocked stringByAppendingString:@" Pull to refresh."], ^(UIViewController *list) {
                        WQBuildBlocked(list, repo, blocked);
                    })
                    : WQGHRow([@"Merge into " stringByAppendingString:base], @"The build passed", ^(UIViewController *list) {
                        WQApplyMerge(list, repo, state);
                    })], nil);
            });
            return;
        }
        WQApplyPrepare(repo, branch, make, ^(NSDictionary *ready, NSString *problem) {
            NSMutableArray *rows = [NSMutableArray array];
            if (problem) {
                NSArray *parts = [problem componentsSeparatedByString:@"\x1E"];
                NSString *reason = parts.firstObject, *report = WQReportRejected(repo, branch, ready[@"parent"], name,
                    reason, parts.count > 1 ? parts[1] : nil);
                [rows addObject:WQGHRow(@"Cannot Apply", reason, ^(UIViewController *list) { WQGHRefused(list, reason, report); })];
                [rows addObject:WQGHRow(@"Copy Details for Claude", @"The reason and the file as it is now",
                    ^(UIViewController *list) { WQCopyForClaude(list, report); })];
            }
            if (!ready[@"changes"]) { done(rows, nil); return; }
            [rows addObject:WQGHRow(@"Apply on a New Branch", [@"Leaves this branch alone: " stringByAppendingString:branch], ^(UIViewController *list) {
                WQGHPrompt(list, @"New Branch", repo, @"Apply", ^(NSString *text) {
                    if (WQPatchGoodPath(text) && [text rangeOfCharacterFromSet:
                            [NSCharacterSet characterSetWithCharactersInString:@" ~^:?*[\\"]].location == NSNotFound)
                        WQApplyRun(list, ready, name, text, state);
                    else WQGHTell(list, @"That is not a usable branch name.");
                });
            })];
            [rows addObject:WQGHRow([@"Apply to " stringByAppendingString:branch], @"One commit", ^(UIViewController *list) {
                WQGHChoose(list, [NSString stringWithFormat:@"Commit %@ to %@@%@?", name, repo, branch],
                    @[WQGHChoice(@"Apply", ^{ WQApplyRun(list, ready, name, nil, state); })]);
            })];
            for (NSDictionary *change in ready[@"changes"]) {
                NSString *path = change[@"path"], *low = path.lowercaseString;
                NSString *what = change[@"sha"] == NSNull.null ? @"Deleted" : ready[@"existing"][path] ? @"Changed" : @"New file";
                if ([low hasPrefix:@".github/"] || [@[@"sh", @"py", @"m", @"h", @"swift", @"plist"] containsObject:low.pathExtension])
                    what = [what stringByAppendingString:@" · code or build file, read it"];
                if ([change[@"mode"] isEqual:@"120000"]) what = [what stringByAppendingString:@" · link"];
                if ([change[@"mode"] isEqual:@"160000"]) what = [what stringByAppendingString:@" · submodule"];
                [rows addObject:WQGHRow(path, what, ^(UIViewController *list) { WQApplyShowChange(list, ready, change); })];
            }
            done(rows, nil);
        });
    });
}

// Repo, then branch, then whatever `next` shows.
// Reviewing a branch someone else pushed. Everything on the screen belongs to the
// two commits read when it loaded, and only that reviewed commit can be merged.

// path -> entry for every file of a commit.
static void WQBranchTree(NSString *git, NSString *commit, void (^done)(NSDictionary *files, NSString *problem))
{
    WQGHSend(@"GET", [NSString stringWithFormat:@"%@/commits/%@", git, commit], nil, NO, ^(id got, NSString *e1) {
        if (e1) { done(nil, e1); return; }
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/trees/%@?recursive=1", git, got[@"tree"][@"sha"]], nil, NO,
            ^(id tree, NSString *e2) {
            if (e2) { done(nil, e2); return; }
            if ([tree[@"truncated"] boolValue]) { done(nil, @"This repository is too large to review here."); return; }
            NSMutableDictionary *files = [NSMutableDictionary dictionary];
            for (NSDictionary *entry in tree[@"tree"])
                if (![entry[@"type"] isEqual:@"tree"]) files[entry[@"path"]] = entry;
            done(files, nil);
        });
    });
}

static void WQBranchLoad(NSString *repo, NSString *source, NSString *target,
                         void (^done)(NSDictionary *review, NSString *problem))
{
    NSString *api = [@"/repos/" stringByAppendingString:repo];
    NSString *git = [api stringByAppendingString:@"/git"];
    void (^head)(NSString *, void (^)(NSString *)) = ^(NSString *branch, void (^got)(NSString *)) {
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/ref/heads/%@", git, WQGHEscape(branch)], nil, NO,
            ^(id ref, NSString *error) {
            if (error) done(nil, error);
            else got(ref[@"object"][@"sha"]);
        });
    };
    head(target, ^(NSString *onto) {
        head(source, ^(NSString *tip) {
            WQGHSend(@"GET", [NSString stringWithFormat:@"%@/compare/%@...%@?per_page=1", api, onto, tip], nil, NO,
                ^(id compare, NSString *error) {
                if (error) { done(nil, error); return; }
                NSString *fork = compare[@"merge_base_commit"][@"sha"];
                if (!fork) { done(nil, @"These branches share no history."); return; }
                WQBranchTree(git, fork, ^(NSDictionary *base, NSString *e1) {
                    if (e1) { done(nil, e1); return; }
                    WQBranchTree(git, tip, ^(NSDictionary *theirs, NSString *e2) {
                        if (e2) { done(nil, e2); return; }
                        WQBranchTree(git, onto, ^(NSDictionary *ours, NSString *e3) {
                            if (e3) { done(nil, e3); return; }
                            NSMutableDictionary *review = [WQBranchCompare(base, theirs, ours) mutableCopy];
                            review[@"git"] = git;
                            review[@"source"] = tip;
                            review[@"target"] = onto;
                            review[@"ahead"] = compare[@"ahead_by"];
                            review[@"behind"] = compare[@"behind_by"];
                            done(review, nil);
                        });
                    });
                });
            });
        });
    });
}

// Brings the target's new commits into the source branch, so the result can be
// built before it is merged. GitHub changes nothing if there is a conflict.
static void WQBranchUpdate(UIViewController *list, NSString *repo, NSString *source, NSString *target, NSDictionary *review)
{
    NSString *ask = [NSString stringWithFormat:@"Add the new commits of %@ to %@? This adds a merge commit to %@. "
        @"%@ is not changed.", target, source, source, target];
    WQGHChoose(list, ask, @[WQGHChoice(@"Update", ^{
        list.view.userInteractionEnabled = NO;
        WQGHSend(@"POST", [NSString stringWithFormat:@"/repos/%@/merges", repo],
            @{@"base": source, @"head": review[@"target"]}, NO, ^(id __unused r, NSString *error) {
            list.view.userInteractionEnabled = YES;
            if (error) WQGHRefused(list, error, WQReportConflict(repo, source, review[@"source"], target,
                review[@"target"], error, review[@"overlap"]));
            [(WQGitHubList *)list load];
        });
    })]);
}

static void WQBranchReview(UIViewController *from, NSString *repo, NSString *source, NSString *target)
{
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    WQGHPush(from, @"Review Branch", ^(WQGHRows done) {
        NSString *title = [NSString stringWithFormat:@"%@ into %@", source, target];
        if (state[@"merged"]) {
            done(@[WQGHRow(@"Merged", title, ^(UIViewController *__unused list) {})], nil);
            return;
        }
        WQBranchLoad(repo, source, target, ^(NSDictionary *review, NSString *problem) {
            if (problem) { done(@[], problem); return; }
            NSString *tip = review[@"source"];
            NSArray *overlap = review[@"overlap"], *changes = review[@"changes"];
            NSInteger ahead = [review[@"ahead"] integerValue], behind = [review[@"behind"] integerValue];
            NSMutableArray *rows = [NSMutableArray array];
            [rows addObject:WQGHRow(title, [NSString stringWithFormat:@"%@ · %ld ahead, %ld behind · %lu file(s)",
                [tip substringToIndex:7], (long)ahead, (long)behind, (unsigned long)changes.count],
                ^(UIViewController *__unused list) {})];
            if (!ahead) { done(rows, @"Nothing to merge."); return; }
            [rows addObject:WQGHRow(@"Build Result", @"Check it, start it or copy errors", ^(UIViewController *list) {
                WQBuildResult(list, repo, source, tip);
            })];
            if (overlap.count)
                [rows addObject:WQGHRow(@"Copy Conflict Details for Claude",
                    [NSString stringWithFormat:@"%lu file(s) changed on both branches", (unsigned long)overlap.count],
                    ^(UIViewController *list) {
                    WQCopyForClaude(list, WQReportConflict(repo, source, tip, target, review[@"target"],
                        @"Both branches changed the same files.", overlap));
                })];
            void (^finish)(NSDictionary *) = ^(NSDictionary *action) {
                [rows addObject:action];
                for (NSDictionary *change in changes) {
                    NSString *path = change[@"path"];
                    NSString *what = change[@"sha"] == NSNull.null ? @"Deleted"
                        : review[@"existing"][path] ? @"Changed" : @"New file";
                    if ([path.lowercaseString hasPrefix:@".github/"]) what = [what stringByAppendingString:@" · build file, read it"];
                    if ([overlap containsObject:path]) what = [what stringByAppendingFormat:@" · also changed on %@", target];
                    [rows addObject:WQGHRow(path, what, ^(UIViewController *list) { WQApplyShowChange(list, review, change); })];
                }
                done(rows, nil);
            };
            if (behind) {
                finish(WQGHRow([@"Update from " stringByAppendingString:target], @"Needed before merging, then build again",
                    ^(UIViewController *list) { WQBranchUpdate(list, repo, source, target, review); }));
                return;
            }
            WQApplyChecks(repo, tip, ^(NSString *blocked) {
                if (blocked) {
                    finish(WQGHRow(@"Cannot Merge Yet", [blocked stringByAppendingString:@" Pull to refresh."],
                        ^(UIViewController *list) { WQBuildBlocked(list, repo, blocked); }));
                    return;
                }
                finish(WQGHRow([@"Merge into " stringByAppendingString:target], @"The build passed", ^(UIViewController *list) {
                    NSMutableDictionary *merge = [@{@"sha": tip, @"branch": source, @"base": target} mutableCopy];
                    for (NSDictionary *change in changes)
                        if ([[change[@"path"] lowercaseString] hasPrefix:@".github/"]) merge[@"workflows"] = @YES;
                    merge[@"then"] = ^{ state[@"merged"] = @YES; };
                    WQApplyMerge(list, repo, merge);
                }));
            });
        });
    });
}

static NSString *WQPatchWhen(id seconds)
{
    return [NSDateFormatter localizedStringFromDate:[NSDate dateWithTimeIntervalSince1970:[seconds doubleValue]]
        dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle];
}

// One recorded patch. The build result is asked for each time and the last
// answer kept, so it can still be read without a connection.
static void WQPatchDetail(UIViewController *from, NSString *repo, NSString *sha)
{
    WQGHPush(from, @"Patch", ^(WQGHRows done) {
        WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/actions/runs?head_sha=%@&per_page=100", repo, sha], nil, NO,
            ^(id json, NSString *error) {
            NSString *build = WQHistoryBuild(json, sha);
            if (build) WQPatchHistorySave(WQHistorySet(WQPatchHistory(), sha, @"build", build));
            NSDictionary *entry = WQHistoryFindCommit(WQPatchHistory(), sha);
            if (!entry) { done(@[], @"This patch is no longer recorded."); return; }
            void (^nothing)(UIViewController *) = ^(UIViewController *__unused list) {};
            NSString *state = [entry[@"undone"] boolValue]
                ? [@"Undone " stringByAppendingString:WQPatchWhen(entry[@"undoneDate"])] : @"Applied";
            NSMutableArray *rows = [NSMutableArray arrayWithObjects:
                WQGHRow(entry[@"name"], [NSString stringWithFormat:@"%@ · %@", WQPatchWhen(entry[@"date"]), state], nothing),
                WQGHRow(@"Revision", [NSString stringWithFormat:@"%@ on %@, after %@", sha, entry[@"branch"],
                    entry[@"base"] ?: @"(not recorded)"], nothing),
                WQGHRow(@"Build and Tests", entry[@"build"] ?: @"No result recorded", ^(UIViewController *list) {
                    WQBuildResult(list, repo, entry[@"branch"], sha);
                }), nil];
            if (![entry[@"undone"] boolValue])
                [rows addObject:WQGHRow(@"Undo This Patch", @"See what changes back first", ^(UIViewController *list) {
                    WQPatchUndo(list, repo, sha);
                })];
            NSString *note = error ? [@"Build result not refreshed: " stringByAppendingString:error] : nil;
            void (^files)(void) = ^{
                NSDictionary *latest = WQHistoryFindCommit(WQPatchHistory(), sha);
                for (NSString *path in latest[@"files"])
                    [rows addObject:WQGHRow(path, @"Affected file", nothing)];
                done(rows, note);
            };
            void (^checks)(void) = ^{
                NSString *into = entry[@"into"];
                if (!into || [entry[@"merged"] boolValue] || [entry[@"undone"] boolValue]) { files(); return; }
                WQApplyChecks(repo, sha, ^(NSString *blocked) {
                    [rows addObject:blocked
                        ? WQGHRow(@"Cannot Merge Yet", blocked, ^(UIViewController *list) { WQBuildBlocked(list, repo, blocked); })
                        : WQGHRow([@"Merge into " stringByAppendingString:into], @"The build passed", ^(UIViewController *list) {
                            NSMutableDictionary *merge = [@{@"sha": sha, @"branch": entry[@"branch"], @"base": into} mutableCopy];
                            if (entry[@"workflows"]) merge[@"workflows"] = @YES;
                            WQApplyMerge(list, repo, merge);
                        })];
                    files();
                });
            };
            if (entry[@"files"]) { checks(); return; }
            // A patch found on GitHub: its files are asked for once.
            WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/commits/%@", repo, sha], nil, NO,
                ^(id commit, NSString *missing) {
                if (!missing) WQPatchHistorySave(WQHistorySet(WQPatchHistory(), sha, @"files",
                    [commit[@"files"] valueForKey:@"filename"] ?: @[]));
                checks();
            });
        });
    });
}

// Records patches applied before this device kept a history, or from another one.
static void WQPatchFindEarlier(UIViewController *list, NSString *repo, NSString *branch)
{
    WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/commits?sha=%@&per_page=100", repo,
        [branch stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet]], nil, NO,
        ^(id json, NSString *error) {
        if (error) { WQGHTell(list, error); return; }
        NSISO8601DateFormatter *reader = [NSISO8601DateFormatter new];
        NSMutableArray *found = [NSMutableArray array];
        for (NSDictionary *one in WQHistoryFound(json, repo, branch)) {
            NSMutableDictionary *entry = [one mutableCopy];
            entry[@"date"] = @([reader dateFromString:one[@"when"]].timeIntervalSince1970);
            [found addObject:entry];
        }
        NSUInteger before = WQPatchHistory().count;
        WQPatchHistorySave(WQHistoryMerge(WQPatchHistory(), found));
        [(WQGitHubList *)list load];
        if (WQPatchHistory().count == before)
            WQGHTell(list, [@"No other patches in the last 100 commits of " stringByAppendingString:branch]);
    });
}

static void WQPatchList(UIViewController *from, NSString *repo, NSString *branch)
{
    WQGHPush(from, @"Patch History", ^(WQGHRows done) {
        NSMutableArray *rows = [NSMutableArray arrayWithObject:WQGHRow(@"Find Earlier Patches",
            [@"Search the last 100 commits of " stringByAppendingString:branch],
            ^(UIViewController *list) { WQPatchFindEarlier(list, repo, branch); })];
        for (NSDictionary *entry in WQPatchHistory()) {
            if (![entry[@"repo"] isEqual:repo]) continue;
            NSString *sha = entry[@"commit"];
            NSString *detail = [NSString stringWithFormat:@"%@ · %@ on %@%@%@\n%@", WQPatchWhen(entry[@"date"]),
                [sha substringToIndex:7], entry[@"branch"], entry[@"files"]
                    ? [NSString stringWithFormat:@" · %lu file(s)", (unsigned long)[entry[@"files"] count]] : @"",
                [entry[@"undone"] boolValue] ? @" · Undone" : @"", entry[@"build"] ?: @"Build: not checked yet"];
            [rows addObject:WQGHRow(entry[@"name"], detail, ^(UIViewController *list) { WQPatchDetail(list, repo, sha); })];
        }
        done(rows, rows.count > 1 ? nil : @"No patches recorded yet.");
    });
}

// Undoes a recorded patch with one new commit, after showing what changes back.
static void WQPatchUndo(UIViewController *from, NSString *repo, NSString *commit)
{
    NSDictionary *entry = WQHistoryFind(WQPatchHistory(), repo, commit);
    __block BOOL undone = NO;
    WQGHPush(from, @"Undo Patch", ^(WQGHRows done) {
        if (undone || !entry) {
            done(@[], undone ? @"Undone with a new commit." : @"No recorded patch is left to undo. Patch History can find earlier ones.");
            return;
        }
        NSString *git = [NSString stringWithFormat:@"/repos/%@/git", repo];
        NSString *sha = entry[@"commit"], *branch = entry[@"branch"], *name = entry[@"name"];
        void (^failed)(NSString *) = ^(NSString *why) { done(@[], why); };
        WQGHSend(@"GET", [NSString stringWithFormat:@"%@/ref/heads/%@", git, WQGHEscape(branch)], nil, NO,
            ^(id ref, NSString *e1) {
            if (e1) { failed(e1); return; }
            NSString *head = ref[@"object"][@"sha"];
            WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/compare/%@...%@?per_page=1", repo, sha, head], nil, NO,
                ^(id compare, NSString *e2) {
                if (e2) { failed(e2); return; }
                if (![@[@"ahead", @"identical"] containsObject:compare[@"status"]]) {
                    failed([NSString stringWithFormat:@"This patch is no longer part of %@. Nothing to undo.", branch]);
                    return;
                }
                WQGHSend(@"GET", [NSString stringWithFormat:@"%@/commits/%@", git, sha], nil, NO, ^(id made, NSString *e3) {
                    if (e3) { failed(e3); return; }
                    if ([made[@"parents"] count] != 1) { failed(@"This commit cannot be safely undone."); return; }
                    WQBranchTree(git, made[@"parents"][0][@"sha"], ^(NSDictionary *before, NSString *e4) {
                        if (e4) { failed(e4); return; }
                        WQBranchTree(git, sha, ^(NSDictionary *after, NSString *e5) {
                            if (e5) { failed(e5); return; }
                            WQBranchTree(git, head, ^(NSDictionary *now, NSString *e6) {
                                if (e6) { failed(e6); return; }
                                NSMutableDictionary *plan = [WQUndoPlan(before, after, now) mutableCopy];
                                plan[@"git"] = git;
                                NSArray *blocked = plan[@"blocked"], *changes = plan[@"changes"];
                                NSString *when = WQPatchWhen(entry[@"date"]);
                                NSMutableArray *rows = [NSMutableArray arrayWithObject:WQGHRow(name,
                                    [NSString stringWithFormat:@"%@ on %@ · %@", [sha substringToIndex:7], branch, when],
                                    ^(UIViewController *__unused list) {})];
                                for (NSString *path in blocked)
                                    [rows addObject:WQGHRow(path, @"Changed again since this patch",
                                        ^(UIViewController *__unused list) {})];
                                if (!blocked.count && changes.count)
                                    [rows addObject:WQGHRow(@"Undo Now", [NSString stringWithFormat:
                                        @"One new commit on %@ changes back %lu file(s)", branch, (unsigned long)changes.count],
                                        ^(UIViewController *list) {
                                        NSString *message = [NSString stringWithFormat:@"Undo %@\n\nThis reverts commit %@.", name, sha];
                                        WQGHRun(list, repo, branch, message, ^NSArray *(NSDictionary *fresh, NSString **problem) {
                                            // Checked again against the branch as it is at this moment.
                                            NSDictionary *latest = WQUndoPlan(before, after, fresh);
                                            if ([latest[@"blocked"] count] || ![latest[@"changes"] count]) {
                                                *problem = @"The branch changed. Nothing was undone. Pull to refresh.";
                                                return nil;
                                            }
                                            return WQUndoEntries(latest);
                                        }, ^{
                                            WQPatchHistorySave(WQHistorySet(WQHistorySet(WQPatchHistory(), sha, @"undone", @YES),
                                                sha, @"undoneDate", @(NSDate.date.timeIntervalSince1970)));
                                            undone = YES;
                                            [(WQGitHubList *)list load];
                                        });
                                    })];
                                for (NSDictionary *change in changes) {
                                    NSString *path = change[@"path"];
                                    NSString *what = change[@"sha"] == NSNull.null ? @"Will be removed"
                                        : plan[@"existing"][path] ? @"Will be restored" : @"Will be brought back";
                                    [rows addObject:WQGHRow(path, what, ^(UIViewController *list) {
                                        WQApplyShowChange(list, plan, change);
                                    })];
                                }
                                done(rows, blocked.count ? @"Undo refused: it would lose later changes."
                                    : changes.count ? nil : @"These changes are already undone.");
                            });
                        });
                    });
                });
            });
        });
    });
}

static void WQApplyPickRepo(UIViewController *from, NSString *title, void (^next)(UIViewController *list, NSString *repo, NSString *branch))
{
    WQGitHubList *repos = [[WQGitHubList alloc] initWithStyle:UITableViewStyleInsetGrouped];
    repos.title = title;
    repos.loader = ^(WQGHRows done) {
        if (!WQGHToken()) { done(@[], @"Sign in first: My Repos, then Token."); return; }
        WQGHPages(@"/user/repos?per_page=100&sort=pushed", nil, 1, [NSMutableArray array], ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *repo in [json isKindOfClass:NSArray.class] ? json : @[]) {
                NSString *full = repo[@"full_name"], *usual = repo[@"default_branch"];
                [rows addObject:WQGHRow(full, usual, ^(UIViewController *list) {
                    WQGHChoose(list, full, @[
                        WQGHChoice([@"Branch " stringByAppendingString:usual], ^{ next(list, full, usual); }),
                        WQGHChoice(@"Another Branch", ^{
                            WQGHPush(list, @"Branches", ^(WQGHRows loaded) {
                                WQGHPages([NSString stringWithFormat:@"/repos/%@/branches?per_page=100", full], nil, 1,
                                    [NSMutableArray array], ^(id branches, NSString *problem) {
                                    NSMutableArray *others = [NSMutableArray array];
                                    for (NSDictionary *entry in [branches isKindOfClass:NSArray.class] ? branches : @[]) {
                                        NSString *branch = entry[@"name"];
                                        if (![branch isEqualToString:usual])
                                            [others addObject:WQGHRow(branch, full, ^(UIViewController *page) { next(page, full, branch); })];
                                    }
                                    loaded(others, problem ?: (others.count ? nil : @"There are no other branches."));
                                });
                            });
                        })]);
                })];
            }
            done(rows, error);
        });
    };
    UINavigationController *window = [[WQGitHubWindow alloc] initWithRootViewController:repos];
    __weak UINavigationController *weakWindow = window;
    repos.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
        primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
            [weakWindow dismissViewControllerAnimated:YES completion:nil];
        }]];
    [from presentViewController:window animated:YES completion:nil];
}

// The shared file's bytes, read while access to it lasts.
static NSData *WQApplyRead(NSURL *url, NSUInteger limit)
{
    BOOL scoped = [url startAccessingSecurityScopedResource];
    // Mapped, so a big file is not all held in memory at once.
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL];
    if (scoped) [url stopAccessingSecurityScopedResource];
    return data.length <= limit ? data : nil;
}

static void WQApplyOpenPatch(UIViewController *from, NSURL *url)
{
    NSData *data = WQApplyRead(url, WQApplyMaxPatchBytes);
    NSString *patch = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    NSString *problem = @"The patch could not be read, is over 100 MB or is not text.";
    NSArray *files = patch ? WQPatchParse(patch, &problem) : nil;
    if (files.count > WQApplyMaxPatchFiles) { files = nil; problem = @"The patch changes more than 1000 files."; }
    NSString *name = url.lastPathComponent;
    if (!files) { WQGHRefused(from, problem, WQReportRejected(nil, nil, nil, name, problem, nil)); return; }
    WQApplyPickRepo(from, @"Apply Patch To", ^(UIViewController *list, NSString *repo, NSString *branch) {
        WQApplyReview(list, repo, branch, name, WQApplyPatch(files));
    });
}

static void WQApplyPaste(UIViewController *from, NSString *repo, NSString *branch)
{
    NSString *patch = UIPasteboard.generalPasteboard.string;
    if (!patch.length) { WQGHTell(from, @"There is no text on the clipboard."); return; }
    // Copying often drops the last line break, which a patch needs.
    if (![patch hasSuffix:@"\n"]) patch = [patch stringByAppendingString:@"\n"];
    NSString *problem = nil;
    NSArray *files = WQPatchParse(patch, &problem);
    if (files.count > WQApplyMaxPatchFiles) { files = nil; problem = @"The patch changes more than 1000 files."; }
    if (!files) { WQGHRefused(from, problem, WQReportRejected(repo, branch, nil, @"pasted patch", problem, nil)); return; }
    if (repo) { WQApplyReview(from, repo, branch, @"pasted patch", WQApplyPatch(files)); return; }
    WQApplyPickRepo(from, @"Apply Patch To", ^(UIViewController *list, NSString *picked, NSString *on) {
        WQApplyReview(list, picked, on, @"pasted patch", WQApplyPatch(files));
    });
}

// The ZIP's files by repo path, or nil with *problem set.
static NSDictionary<NSString *, NSData *> *WQApplyUnzip(NSData *zip, NSString **problem)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *work = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"wq-apply-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *out = [work stringByAppendingPathComponent:@"out"], *copy = [work stringByAppendingPathComponent:@"in.zip"];
    NSMutableDictionary *files = [NSMutableDictionary dictionary];
    NSString *error = nil;
    if (![fm createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:NULL] || ![zip writeToFile:copy atomically:NO]
        || !wq_zip_extract(copy, out, wq_archive_posix_io(), WQApplyMaxBytes, nil, nil, NULL, NULL, &error)) {
        *problem = error ?: @"The ZIP could not be unpacked.";
    } else {
        NSMutableArray *names = [NSMutableArray array];
        for (NSString *name in [fm enumeratorAtPath:out]) {
            BOOL folder = NO;
            if ([fm fileExistsAtPath:[out stringByAppendingPathComponent:name] isDirectory:&folder] && !folder) [names addObject:name];
        }
        NSDictionary *paths = WQImportPaths(names);
        for (NSString *path in paths) {
            NSData *data = [NSData dataWithContentsOfFile:[out stringByAppendingPathComponent:paths[path]]
                options:NSDataReadingMappedIfSafe error:NULL];
            if (!data) { *problem = @"A file in the ZIP could not be read."; files = nil; break; }
            files[path] = data;
        }
        if (files.count > WQApplyMaxFiles) { files = nil; *problem = @"The ZIP has more than 5000 files."; }
        else if (files && !files.count) { files = nil; *problem = @"The ZIP has no files to add."; }
    }
    [fm removeItemAtPath:work error:NULL];
    return error || !files.count ? nil : files;
}

static void WQApplyOpenZip(UIViewController *from, NSString *name, NSData *zip)
{
    NSString *problem = nil;
    NSDictionary *files = WQApplyUnzip(zip, &problem);
    if (!files) { WQGHTell(from, problem); return; }
    WQApplyPickRepo(from, @"Add ZIP To", ^(UIViewController *list, NSString *repo, NSString *branch) {
        WQApplyReview(list, repo, branch, name, WQApplyFiles(files));
    });
}

// Offers the files that already have this name, or a path typed in.
static void WQApplyOpenOne(UIViewController *from, NSString *name, NSData *data)
{
    WQApplyPickRepo(from, @"Add File To", ^(UIViewController *list, NSString *repo, NSString *branch) {
        WQGHPush(list, @"Where", ^(WQGHRows done) {
            void (^review)(UIViewController *, NSString *) = ^(UIViewController *page, NSString *path) {
                if (!WQPatchGoodPath(path)) { WQGHTell(page, @"That is not a usable file path."); return; }
                WQApplyReview(page, repo, branch, name, WQApplyFiles(@{path: data}));
            };
            WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/git/trees/%@?recursive=1", repo, WQGHQuery(branch)], nil, NO,
                ^(id tree, NSString *error) {
                NSMutableArray *rows = [NSMutableArray array];
                [rows addObject:WQGHRow(@"Type a Path", name, ^(UIViewController *page) {
                    WQGHPrompt(page, @"Path in the Repository", [@"For example: folder/" stringByAppendingString:name], @"Check",
                        ^(NSString *text) { review(page, text); });
                })];
                for (NSDictionary *entry in [tree isKindOfClass:NSDictionary.class] ? tree[@"tree"] : @[])
                    if ([entry[@"type"] isEqualToString:@"blob"] && [[entry[@"path"] lastPathComponent] isEqualToString:name])
                        [rows addObject:WQGHRow(entry[@"path"], @"Replace this file", ^(UIViewController *page) { review(page, entry[@"path"]); })];
                done(rows, error);
            });
        });
    });
}

// A git bundle is a short text header followed by a pack. Sending that pack to
// receive-pack, as git push does, keeps the commit IDs. It only creates a new
// branch: the all-zero old ID makes GitHub refuse one that already exists.
static void WQBundleSend(UIViewController *from, NSString *repo, NSString *branch, NSString *sha, NSData *pack)
{
    NSString *ref = [@"refs/heads/" stringByAppendingString:branch];
    NSData *line = [[NSString stringWithFormat:@"%040d %@ %@%C report-status\n", 0, sha, ref, (unichar)0]
        dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *body = [NSMutableData dataWithData:[[NSString stringWithFormat:@"%04lx", (unsigned long)line.length + 4]
        dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:line];
    [body appendData:[@"0000" dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:pack];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[NSString stringWithFormat:@"https://github.com/%@.git/git-receive-pack", repo]]];
    request.HTTPMethod = @"POST";
    request.HTTPBody = body;
    request.timeoutInterval = 300;
    NSData *login = [[@"x-access-token:" stringByAppendingString:WQGHToken() ?: @""] dataUsingEncoding:NSUTF8StringEncoding];
    [request setValue:[@"Basic " stringByAppendingString:[login base64EncodedStringWithOptions:0]] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/x-git-receive-pack-request" forHTTPHeaderField:@"Content-Type"];
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        NSString *said = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        BOOL ok = status == 200 && [said containsString:@"unpack ok"]
            && [said containsString:[NSString stringWithFormat:@"ok %@\n", ref]];
        NSString *result = ok ? [NSString stringWithFormat:@"Created branch %@ in %@.", branch, repo]
            : [NSString stringWithFormat:@"The bundle was not applied (%ld). %@", (long)status,
               error.localizedDescription ?: said ?: @""];
        dispatch_async(dispatch_get_main_queue(), ^{ WQGHTell(from, result); });
    }];
    task.delegate = [WQGHSameHost new];
    [task resume];
}

static void WQBundleOpen(UIViewController *from, NSURL *url)
{
    NSData *data = WQApplyRead(url, WQApplyMaxPatchBytes);
    NSData *blank = [@"\n\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange end = data ? [data rangeOfData:blank options:0 range:NSMakeRange(0, data.length)] : NSMakeRange(NSNotFound, 0);
    NSString *header = end.location == NSNotFound ? nil
        : [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, end.location)] encoding:NSUTF8StringEncoding];
    NSString *sha = nil, *name = nil;
    if ([header hasPrefix:@"# v2 git bundle\n"])
        for (NSString *row in [header componentsSeparatedByString:@"\n"]) {
            NSArray *parts = [row componentsSeparatedByString:@" "];
            if (parts.count == 2 && [parts[0] length] == 40 && [parts[1] hasPrefix:@"refs/heads/"]) {
                sha = parts[0];
                name = [parts[1] substringFromIndex:11];
                break;
            }
        }
    if (!sha) { WQGHTell(from, @"This is not a bundle with a branch that WQ Files can read."); return; }
    NSData *pack = [data subdataWithRange:NSMakeRange(NSMaxRange(end), data.length - NSMaxRange(end))];
    WQApplyPickRepo(from, @"Apply Bundle To", ^(UIViewController *list, NSString *repo, NSString *__unused base) {
        WQGHPrompt(list, @"New Branch Name",
            [NSString stringWithFormat:@"The bundle holds %@. Type a branch name that does not exist yet.", name], @"Create",
            ^(NSString *text) {
                if (!text.length || [text rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) {
                    WQGHTell(list, @"That is not a usable branch name.");
                    return;
                }
                WQBundleSend(list, repo, text, sha, pack);
            });
    });
}

void wq_github_open_shared(UIViewController *from, NSURL *url, void (^inspector)(void))
{
    if (!from) return;
    NSString *name = url.lastPathComponent, *kind = url.pathExtension.lowercaseString;
    if ([kind isEqualToString:@"patch"] || [kind isEqualToString:@"diff"]) { WQApplyOpenPatch(from, url); return; }
    if ([kind isEqualToString:@"bundle"]) { WQBundleOpen(from, url); return; }
    BOOL zip = [kind isEqualToString:@"zip"];
    NSData *data = WQApplyRead(url, WQApplyMaxBytes);
    void (^repository)(void) = ^{
        if (!data) WQGHTell(from, @"The file could not be read or is over 1 GB.");
        else if (zip) WQApplyOpenZip(from, name, data);
        else WQApplyOpenOne(from, name, data);
    };
    // A patch saved under another name, such as .txt.
    NSString *text = !zip && data.length <= WQApplyMaxPatchBytes ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    NSString *ignored = nil;
    if (text && WQPatchParse(text, &ignored)) {
        WQGHChoose(from, name, @[WQGHChoice(@"Apply as Patch", ^{ WQApplyOpenPatch(from, url); }),
            WQGHChoice(@"Add as a File", repository)]);
        return;
    }
    if (!zip) { repository(); return; }
    WQGHChoose(from, name, @[WQGHChoice(@"Add to a Repository", repository), WQGHChoice(@"Install as Inspector", inspector)]);
}

UIViewController *wq_github_controller(void)
{
    return [[WQGitHubController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}

#pragma mark - Terminal

// git and gh commands over the GitHub API. There is no clone on the device:
// commits are made on GitHub but no branch moves until "git push".

static void WQTWait(void (^start)(dispatch_block_t finished))
{
    dispatch_semaphore_t wait = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{ start(^{ dispatch_semaphore_signal(wait); }); });
    dispatch_semaphore_wait(wait, DISPATCH_TIME_FOREVER);
}

// Off the main thread only.
static id WQTReq(NSString *method, NSString *path, NSDictionary *body, BOOL raw, NSString **problem)
{
    __block id out = nil;
    __block NSString *failed = nil;
    WQTWait(^(dispatch_block_t finished) {
        WQGHSend(method, path, body, raw, ^(id result, NSString *error) { out = result; failed = error; finished(); });
    });
    if (failed && problem) *problem = failed;
    return out;
}

static NSString *WQTDiff(NSString *path, NSString **problem)
{
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[@"https://api.github.com" stringByAppendingString:path]]];
    [request setValue:[@"Bearer " stringByAppendingString:WQGHToken() ?: @""] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/vnd.github.diff" forHTTPHeaderField:@"Accept"];
    dispatch_semaphore_t wait = dispatch_semaphore_create(0);
    __block NSString *out = nil, *failed = nil;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (status == 200 && data) out = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!out) failed = error.localizedDescription ?: [NSString stringWithFormat:@"GitHub said %ld.", (long)status];
        dispatch_semaphore_signal(wait);
    }];
    task.delegate = [WQGHSameHost new];
    [task resume];
    dispatch_semaphore_wait(wait, DISPATCH_TIME_FOREVER);
    if (failed && problem) *problem = failed;
    return out;
}

static NSString *const kWQTerm = @"WQTerminal";

@interface WQTerminal : UIViewController <UITextFieldDelegate, UIDocumentPickerDelegate>
@end

@implementation WQTerminal {
    UITextView *_out;
    UITextField *_in;
    // "repo", "branch", and "heads": repo:branch -> {sha, up}
    NSMutableDictionary *_state;
    dispatch_queue_t _queue;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"Terminal";
    self.view.backgroundColor = UIColor.blackColor;
    _queue = dispatch_queue_create("wq.terminal", DISPATCH_QUEUE_SERIAL);
    NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:kWQTerm];
    _state = [NSMutableDictionary dictionaryWithDictionary:saved ?: @{}];
    _out = [UITextView new];
    _out.editable = NO;
    _out.backgroundColor = UIColor.blackColor;
    _out.textColor = UIColor.greenColor;
    _out.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    _in = [UITextField new];
    _in.delegate = self;
    _in.font = _out.font;
    _in.textColor = UIColor.whiteColor;
    _in.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"$ git …  (help)"
        attributes:@{NSForegroundColorAttributeName: UIColor.grayColor}];
    _in.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _in.autocorrectionType = UITextAutocorrectionTypeNo;
    _in.smartDashesType = UITextSmartDashesTypeNo;
    _in.smartQuotesType = UITextSmartQuotesTypeNo;
    _in.keyboardType = UIKeyboardTypeASCIICapable;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_out, _in]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:10],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-10],
        [_in.heightAnchor constraintEqualToConstant:36]]];
    if (@available(iOS 15.0, *))
        [stack.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-6].active = YES;
    else
        [stack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-6].active = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"paperclip"]
        style:UIBarButtonItemStylePlain target:self action:@selector(attach)];
    [self print:@"Type help. Paste several lines to run them in order."];
}

- (void)print:(NSString *)text
{
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_out.text = [NSString stringWithFormat:@"%@%@\n", self->_out.text ?: @"", text];
        [self->_out scrollRangeToVisible:NSMakeRange(self->_out.text.length, 0)];
    });
}

// The paperclip: a patch from Files, its path put on the command line.
- (void)attach
{
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)__unused picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    _in.text = [NSString stringWithFormat:@"git am --3way \"%@\"", urls.firstObject.path];
}

// A one-line field would join pasted lines, so run them from here.
- (BOOL)textField:(UITextField *)__unused field shouldChangeCharactersInRange:(NSRange)__unused range replacementString:(NSString *)string
{
    if (![string containsString:@"\n"]) return YES;
    [self runLines:string];
    return NO;
}

- (BOOL)textFieldShouldReturn:(UITextField *)field
{
    [self runLines:field.text ?: @""];
    field.text = @"";
    return NO;
}

// Like &&: the first failure stops the rest.
- (void)runLines:(NSString *)text
{
    dispatch_async(_queue, ^{
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            NSArray *words = WQTermWords(line);
            if (words && !words.count) continue;
            [self print:[@"$ " stringByAppendingString:line]];
            NSString *problem = words ? [self run:words] : @"unclosed quote";
            [NSUserDefaults.standardUserDefaults setObject:self->_state forKey:kWQTerm];
            if (problem) { [self print:[@"error: " stringByAppendingString:problem]]; break; }
        }
    });
}

- (NSString *)api { return [@"/repos/" stringByAppendingString:_state[@"repo"] ?: @""]; }

- (NSDictionary *)head:(NSString *)name { return _state[@"heads"][[NSString stringWithFormat:@"%@:%@", _state[@"repo"], name]]; }

- (void)setHead:(NSString *)name sha:(NSString *)sha up:(NSString *)up
{
    NSMutableDictionary *heads = [NSMutableDictionary dictionaryWithDictionary:_state[@"heads"] ?: @{}];
    NSString *key = [NSString stringWithFormat:@"%@:%@", _state[@"repo"], name];
    if (sha) heads[key] = @{@"sha": sha, @"up": up ?: @""};
    else [heads removeObjectForKey:key];
    _state[@"heads"] = heads;
}

- (NSString *)remote:(NSString *)branch problem:(NSString **)problem
{
    id ref = WQTReq(@"GET", [NSString stringWithFormat:@"%@/git/ref/heads/%@", self.api, WQGHEscape(branch)], nil, NO, problem);
    return [ref isKindOfClass:NSDictionary.class] ? ref[@"object"][@"sha"] : nil;
}

// A local branch, else origin's, which then becomes local.
- (NSString *)checkout:(NSString *)name
{
    if (![self head:name]) {
        NSString *problem = nil, *sha = [self remote:name problem:&problem];
        if (!sha) return problem ?: @"no such branch";
        [self setHead:name sha:sha up:sha];
    }
    _state[@"branch"] = name;
    [self print:[NSString stringWithFormat:@"Switched to branch '%@'", name]];
    return nil;
}

- (NSString *)pull
{
    NSString *name = _state[@"branch"], *problem = nil, *sha = [self remote:name problem:&problem];
    NSDictionary *head = [self head:name];
    if (!sha) return problem ?: @"not on origin";
    if ([sha isEqual:head[@"sha"]] || [sha isEqual:head[@"up"]]) {
        [self print:@"Already up to date."];
        return nil;
    }
    if (![head[@"sha"] isEqual:head[@"up"]]) return @"branches have diverged; push to a new branch or reset --hard";
    [self setHead:name sha:sha up:sha];
    [self print:[NSString stringWithFormat:@"Fast-forwarded to %@", [sha substringToIndex:7]]];
    return nil;
}

// --3way: where the patch no longer fits, merge it from the blob it was made from.
- (NSString *)merge:(NSMutableDictionary *)file tree:(NSDictionary *)tree base:(NSString *)want at:(NSString *)parent
{
    NSString *path = file[@"old"], *problem = nil;
    NSData *now = WQTReq(@"GET", [NSString stringWithFormat:@"%@/git/blobs/%@", self.api, tree[path][@"sha"]], nil, YES, &problem);
    if (!now) return problem;
    NSString *ours = [[NSString alloc] initWithData:now encoding:NSUTF8StringEncoding];
    if (!ours.length || WQPatchApply(ours, file, NULL)) return nil;
    NSArray *log = WQTReq(@"GET", [NSString stringWithFormat:@"%@/commits?path=%@&sha=%@&per_page=30",
        self.api, WQGHQuery(path), parent], nil, NO, &problem);
    for (NSDictionary *commit in log) {
        NSDictionary *found = WQTReq(@"GET", [NSString stringWithFormat:@"%@/contents/%@?ref=%@",
            self.api, WQGHEscape(path), commit[@"sha"]], nil, NO, NULL);
        if (![found isKindOfClass:NSDictionary.class] || ![found[@"sha"] hasPrefix:want]) continue;
        NSData *old = WQTReq(@"GET", [NSString stringWithFormat:@"%@/git/blobs/%@", self.api, found[@"sha"]], nil, YES, &problem);
        NSString *base = old ? [[NSString alloc] initWithData:old encoding:NSUTF8StringEncoding] : nil;
        NSString *theirs = base ? WQPatchApply(base, file, NULL) : nil;
        NSArray *merged = theirs ? WQTermMerge(WQPatchLines(base), WQPatchLines(ours), WQPatchLines(theirs)) : nil;
        if (!merged) return [@"CONFLICT in " stringByAppendingString:path];
        NSNumber *open = @(![ours hasSuffix:@"\n"]);
        file[@"hunks"] = @[@{@"start": @1, @"old": WQPatchLines(ours), @"new": merged, @"oldOpen": open, @"newOpen": open}];
        [self print:[@"Auto-merged " stringByAppendingString:path]];
        return nil;
    }
    return problem ?: [path stringByAppendingString:@": patch fails and its base version was not found"];
}

// One mail becomes one commit on parent. Returns why not.
- (NSString *)commit:(NSDictionary *)mail on:(NSString **)parent threeWay:(BOOL)threeWay
{
    NSString *git = [self.api stringByAppendingString:@"/git"], *problem = nil;
    NSArray *files = WQPatchParse(mail[@"diff"], &problem);
    if (!files) return problem;
    NSDictionary *at = WQTReq(@"GET", [NSString stringWithFormat:@"%@/commits/%@", git, *parent], nil, NO, &problem);
    if (!at) return problem;
    NSDictionary *listing = WQTReq(@"GET", [NSString stringWithFormat:@"%@/trees/%@?recursive=1", git, at[@"tree"][@"sha"]], nil, NO, &problem);
    if (!listing) return problem;
    if ([listing[@"truncated"] boolValue]) return @"repository is too large";
    NSMutableDictionary *tree = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in listing[@"tree"])
        if (![entry[@"type"] isEqual:@"tree"]) tree[entry[@"path"]] = entry;
    NSDictionary *bases = WQTermBases(mail[@"diff"]);
    for (NSMutableDictionary *file in threeWay ? files : @[]) {
        NSString *old = file[@"old"];
        if (old && tree[old] && bases[old] && [file[@"hunks"] count]
            && (problem = [self merge:file tree:tree base:bases[old] at:*parent])) return problem;
    }
    __block NSArray *changes = nil;
    __block NSString *refused = nil;
    WQTWait(^(dispatch_block_t finished) {
        WQApplyPatch(files)(self->_state[@"repo"], tree, ^(NSArray *made, NSString *why) { changes = made; refused = why; finished(); });
    });
    if (refused || !changes.count) return refused ?: @"nothing to change";
    NSMutableArray *entries = [NSMutableArray array];
    WQTWait(^(dispatch_block_t finished) {
        WQApplyUpload(git, changes, entries, ^(NSString *why) { refused = why; finished(); });
    });
    if (refused) return refused;
    NSDictionary *made = WQTReq(@"POST", [git stringByAppendingString:@"/trees"],
        @{@"base_tree": at[@"tree"][@"sha"], @"tree": entries}, NO, &problem);
    if (!made) return problem;
    NSString *message = mail[@"message"] ?: @"Apply patch";
    NSMutableDictionary *body = [@{@"message": message, @"tree": made[@"sha"], @"parents": @[*parent]} mutableCopy];
    if (mail[@"name"] && mail[@"email"]) {
        NSMutableDictionary *author = [@{@"name": mail[@"name"], @"email": mail[@"email"]} mutableCopy];
        NSDateFormatter *mailDate = [NSDateFormatter new];
        mailDate.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        mailDate.dateFormat = @"EEE, d MMM yyyy HH:mm:ss Z";
        NSDate *date = mail[@"date"] ? [mailDate dateFromString:mail[@"date"]] : nil;
        if (date) author[@"date"] = [[NSISO8601DateFormatter new] stringFromDate:date];
        body[@"author"] = author;
    }
    NSDictionary *commit = WQTReq(@"POST", [git stringByAppendingString:@"/commits"], body, NO, &problem);
    if (!commit) return problem;
    *parent = commit[@"sha"];
    [self print:[@"Applying: " stringByAppendingString:[message componentsSeparatedByString:@"\n"].firstObject]];
    return nil;
}

// All patches apply or the branch is left alone.
- (NSString *)am:(NSString *)patch threeWay:(BOOL)threeWay
{
    NSString *name = _state[@"branch"], *sha = [self head:name][@"sha"];
    for (NSString *mail in WQTermMails(patch)) {
        NSString *problem = [self commit:WQTermMail(mail) on:&sha threeWay:threeWay];
        if (problem) return problem;
    }
    [self setHead:name sha:sha up:[self head:name][@"up"]];
    return nil;
}

- (NSString *)run:(NSArray<NSString *> *)w
{
    if ([w[0] isEqual:@"clear"]) {
        dispatch_async(dispatch_get_main_queue(), ^{ self->_out.text = @""; });
        return nil;
    }
    if ([w[0] isEqual:@"help"]) {
        [self print:@"git clone owner/repo   (do this first)\n"
            "git status | fetch | pull | log | show [rev] | diff <base> [head]\n"
            "git branch [-d name] | checkout [-b] name | switch [-c] name\n"
            "git am [--3way] file|--paste (no file lists Documents) | cherry-pick <full sha> | reset --hard <full sha|origin/x>\n"
            "git push [-u] [-f] [origin] [branch]\n"
            "gh repo list | gh pr list | gh pr create [title] | gh pr merge <n> | gh run list"];
        return nil;
    }
    if (!WQGHToken()) return @"sign in first: My Repos, then Token";
    if (w.count < 2) return @"unknown command (try help)";
    NSString *tool = w[0], *cmd = w[1], *problem = nil;
    NSMutableArray<NSString *> *args = [NSMutableArray array], *flags = [NSMutableArray array];
    for (NSString *word in [w subarrayWithRange:NSMakeRange(2, w.count - 2)])
        [([word hasPrefix:@"-"] ? flags : args) addObject:word];

    if ([tool isEqual:@"git"] && [cmd isEqual:@"clone"] && args.count) {
        NSString *repo = [args[0] stringByReplacingOccurrencesOfString:@"https://github.com/" withString:@""];
        if ([repo hasSuffix:@".git"]) repo = [repo substringToIndex:repo.length - 4];
        NSDictionary *info = WQTReq(@"GET", [@"/repos/" stringByAppendingString:WQGHEscape(repo)], nil, NO, &problem);
        if (!info) return problem;
        _state[@"repo"] = info[@"full_name"];
        return [self checkout:info[@"default_branch"]];
    }
    if ([tool isEqual:@"gh"] && [cmd isEqual:@"repo"]) {
        for (NSDictionary *r in WQTReq(@"GET", @"/user/repos?per_page=50&sort=pushed", nil, NO, &problem)) [self print:r[@"full_name"]];
        return problem;
    }
    if (!_state[@"repo"]) return @"no repository; run: git clone owner/repo";
    NSString *branch = _state[@"branch"], *sha = [self head:branch][@"sha"];
    if (!sha) return @"no branch; run git clone again";

    if ([tool isEqual:@"gh"]) {
        NSString *sub = args.firstObject, *pulls = [self.api stringByAppendingString:@"/pulls"];
        if ([cmd isEqual:@"pr"] && [sub isEqual:@"list"]) {
            for (NSDictionary *p in WQTReq(@"GET", pulls, nil, NO, &problem)) [self print:[NSString stringWithFormat:@"#%@ %@", p[@"number"], p[@"title"]]];
        } else if ([cmd isEqual:@"pr"] && [sub isEqual:@"create"]) {
            NSDictionary *info = WQTReq(@"GET", self.api, nil, NO, &problem);
            if (!info) return problem;
            NSDictionary *made = WQTReq(@"POST", pulls, @{@"title": args.count > 1 ? args[1] : branch,
                @"head": branch, @"base": info[@"default_branch"]}, NO, &problem);
            if (made) [self print:made[@"html_url"]];
        } else if ([cmd isEqual:@"pr"] && [sub isEqual:@"merge"] && args.count > 1) {
            if (WQTReq(@"PUT", [NSString stringWithFormat:@"%@/%ld/merge", pulls, (long)args[1].integerValue], @{}, NO, &problem))
                [self print:@"Merged."];
        } else if ([cmd isEqual:@"run"]) {
            NSDictionary *runs = WQTReq(@"GET", [self.api stringByAppendingString:@"/actions/runs?per_page=10"], nil, NO, &problem);
            for (NSDictionary *r in runs[@"workflow_runs"])
                [self print:[NSString stringWithFormat:@"%@ %@ %@", r[@"name"], r[@"head_branch"], WQGHText(r[@"conclusion"])]];
        } else return @"unsupported gh command (try help)";
        return problem;
    }
    if (![tool isEqual:@"git"]) return @"only git and gh commands run here";

    if ([cmd isEqual:@"checkout"] || [cmd isEqual:@"switch"]) {
        if (!args.count) return @"which branch?";
        if (![flags containsObject:@"-b"] && ![flags containsObject:@"-c"]) return [self checkout:args[0]];
        if ([self head:args[0]] || [self remote:args[0] problem:NULL]) return @"a branch with that name already exists";
        [self setHead:args[0] sha:sha up:nil];
        return [self checkout:args[0]];
    }
    if ([cmd isEqual:@"pull"]) return [self pull];
    if ([cmd isEqual:@"fetch"] || [cmd isEqual:@"status"]) {
        NSString *origin = [self remote:branch problem:NULL];
        [self print:[NSString stringWithFormat:@"%@, branch %@ at %@\n%@", _state[@"repo"], branch, [sha substringToIndex:7],
            !origin ? @"Not on origin yet." : [origin isEqual:sha] ? @"Up to date with origin." : @"Differs from origin."]];
        return nil;
    }
    if ([cmd isEqual:@"branch"]) {
        if (args.count && ([flags containsObject:@"-d"] || [flags containsObject:@"-D"])) {
            if ([args[0] isEqual:branch]) return @"cannot delete the current branch";
            NSDictionary *head = [self head:args[0]];
            if (!head) return @"no such local branch";
            if (![flags containsObject:@"-D"] && ![head[@"sha"] isEqual:head[@"up"]]) return @"not pushed; use -D";
            [self setHead:args[0] sha:nil up:nil];
            return nil;
        }
        for (NSDictionary *b in WQTReq(@"GET", [self.api stringByAppendingString:@"/branches?per_page=100"], nil, NO, &problem))
            [self print:[NSString stringWithFormat:@"%@ origin/%@", [b[@"name"] isEqual:branch] ? @"*" : @" ", b[@"name"]]];
        return problem;
    }
    if ([cmd isEqual:@"log"]) {
        for (NSDictionary *c in WQTReq(@"GET", [NSString stringWithFormat:@"%@/commits?sha=%@&per_page=20", self.api, sha], nil, NO, &problem))
            [self print:[NSString stringWithFormat:@"%@ %@", [c[@"sha"] substringToIndex:7],
                [c[@"commit"][@"message"] componentsSeparatedByString:@"\n"].firstObject]];
        return problem;
    }
    if ([cmd isEqual:@"show"] || ([cmd isEqual:@"diff"] && args.count)) {
        NSString *path = [cmd isEqual:@"show"]
            ? [NSString stringWithFormat:@"%@/commits/%@", self.api, WQGHEscape(args.firstObject ?: sha)]
            : [NSString stringWithFormat:@"%@/compare/%@...%@", self.api, WQGHEscape(args[0]), WQGHEscape(args.count > 1 ? args[1] : sha)];
        NSString *diff = WQTDiff(path, &problem);
        if (diff) [self print:diff];
        return problem;
    }
    if ([cmd isEqual:@"am"]) {
        BOOL threeWay = [flags containsObject:@"--3way"] || [flags containsObject:@"-3"];
        if ([flags containsObject:@"--paste"]) {
            __block NSString *copied = nil;
            WQTWait(^(dispatch_block_t finished) { copied = UIPasteboard.generalPasteboard.string; finished(); });
            if (!copied.length) return @"the clipboard is empty";
            // Copying often drops the last line break, which a patch needs.
            return [self am:[copied hasSuffix:@"\n"] ? copied : [copied stringByAppendingString:@"\n"] threeWay:threeWay];
        }
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (!args.count) {
            [self print:@"Patches in Documents:"];
            for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:docs error:NULL])
                if ([@[@"patch", @"diff"] containsObject:name.pathExtension.lowercaseString]) [self print:name];
            return @"name one: git am --3way file.patch, or use --paste";
        }
        NSString *path = args[0].stringByExpandingTildeInPath;
        if (!path.isAbsolutePath) path = [docs stringByAppendingPathComponent:path];
        // Not there: look for the same file name in Documents.
        if (![NSFileManager.defaultManager fileExistsAtPath:path])
            path = [docs stringByAppendingPathComponent:args[0].lastPathComponent];
        NSString *patch = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
        if (!patch) return @"patch not found or not text; copy its contents, then run: git am --3way --paste";
        [self print:[@"Reading " stringByAppendingString:path]];
        return [self am:patch threeWay:threeWay];
    }
    if ([cmd isEqual:@"cherry-pick"] && args.count) {
        NSString *path = [NSString stringWithFormat:@"%@/commits/%@", self.api, WQGHEscape(args[0])];
        NSDictionary *info = WQTReq(@"GET", path, nil, NO, &problem);
        NSString *diff = info ? WQTDiff(path, &problem) : nil;
        if (!diff) return problem;
        NSString *picked = sha;
        NSDictionary *mail = @{@"diff": diff, @"message": info[@"commit"][@"message"],
            @"name": info[@"commit"][@"author"][@"name"], @"email": info[@"commit"][@"author"][@"email"]};
        if ((problem = [self commit:mail on:&picked threeWay:YES])) return problem;
        [self setHead:branch sha:picked up:[self head:branch][@"up"]];
        return nil;
    }
    if ([cmd isEqual:@"reset"] && [flags containsObject:@"--hard"] && args.count) {
        NSString *to = [args[0] hasPrefix:@"origin/"] ? [self remote:[args[0] substringFromIndex:7] problem:&problem]
            : WQTReq(@"GET", [NSString stringWithFormat:@"%@/git/commits/%@", self.api, WQGHEscape(args[0])], nil, NO, &problem)[@"sha"];
        if (!to) return problem ?: @"no such commit";
        [self setHead:branch sha:to up:[self head:branch][@"up"]];
        return nil;
    }
    if ([cmd isEqual:@"push"]) {
        if (args.count && ![args[0] isEqual:@"origin"]) return @"the only remote is origin";
        NSString *name = args.count > 1 ? args[1] : branch;
        NSDictionary *head = [self head:name];
        if (!head) return @"no such local branch";
        NSString *origin = [self remote:name problem:NULL];
        BOOL force = [flags containsObject:@"-f"] || [flags containsObject:@"--force"];
        id done = origin
            ? WQTReq(@"PATCH", [NSString stringWithFormat:@"%@/git/refs/heads/%@", self.api, WQGHEscape(name)],
                @{@"sha": head[@"sha"], @"force": @(force)}, NO, &problem)
            : WQTReq(@"POST", [self.api stringByAppendingString:@"/git/refs"],
                @{@"ref": [@"refs/heads/" stringByAppendingString:name], @"sha": head[@"sha"]}, NO, &problem);
        if (!done) return problem;
        [self setHead:name sha:head[@"sha"] up:head[@"sha"]];
        [self print:[NSString stringWithFormat:@"%@ -> origin/%@", [head[@"sha"] substringToIndex:7], name]];
        return nil;
    }
    return @"unsupported git command (try help)";
}
@end

UIViewController *wq_terminal_controller(void)
{
    UINavigationController *window = [[UINavigationController alloc] initWithRootViewController:[WQTerminal new]];
    window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    window.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *))
        window.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.mediumDetent,
            UISheetPresentationControllerDetent.largeDetent];
    return window;
}
