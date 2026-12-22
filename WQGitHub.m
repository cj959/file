//
//  WQGitHub.m
//  WQ Files
//
//  The token is kept in the Keychain and sent only to api.github.com.
//

#import "WQGitHub.h"
#import "WQRemoteSafety.h"
#import <Security/Security.h>
#import <AVFoundation/AVFoundation.h>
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

// nil or empty removes the token. A failed save keeps the previous one.
static BOOL WQGHSetToken(NSString *token)
{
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

// Follows a redirect only where the request's credentials may go.
@interface WQGHSameHost : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic) BOOL never;
@end
@implementation WQGHSameHost
- (void)URLSession:(NSURLSession *)__unused session task:(NSURLSessionTask *)__unused task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)__unused response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))done
{
    done(!self.never && WQGHTrustedURL(request.URL) ? request : nil);
}
@end

static void WQGHSend(NSString *method, NSString *path, NSDictionary *body, BOOL raw, void (^done)(id result, NSString *error))
{
    NSURL *url = [NSURL URLWithString:[@"https://api.github.com" stringByAppendingString:path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    if (body) request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [request setValue:[@"Bearer " stringByAppendingString:WQGHToken() ?: @""] forHTTPHeaderField:@"Authorization"];
    [request setValue:raw ? @"application/vnd.github.raw+json" : @"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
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

// files: path -> tree entry. Returns the entries to change, or nil if refused.
typedef NSArray *(^WQGHPlan)(NSDictionary<NSString *, NSDictionary *> *files, NSString **problem);

// One commit on top of the branch head. Never forced: if the branch moved
// meanwhile, GitHub refuses and nothing changes.
static void WQGHCommit(NSString *repo, NSString *branch, NSString *message, WQGHPlan plan, void (^done)(NSString *error))
{
    NSString *git = [NSString stringWithFormat:@"/repos/%@/git", repo];
    NSString *ref = WQURLSegments(branch);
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

static NSDictionary *WQGHRow(NSString *title, NSString *detail, WQGHTap tap)
{
    return @{@"title": title, @"detail": detail, @"tap": [tap copy]};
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

- (UITableViewCell *)tableView:(UITableView *)__unused t cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSDictionary *row = _rows[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = row[@"title"];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.text = row[@"detail"];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    WQGHTap tap = _rows[(NSUInteger)indexPath.row][@"tap"];
    tap(self);
}

@end

static void WQGHPush(UIViewController *from, NSString *title, void (^loader)(WQGHRows done))
{
    WQGitHubList *list = [[WQGitHubList alloc] initWithStyle:UITableViewStyleInsetGrouped];
    list.title = title;
    list.loader = loader;
    [from.navigationController pushViewController:list animated:YES];
}

static void WQGHShowText(UIViewController *from, NSString *title, NSString *string)
{
    UIViewController *page = [UIViewController new];
    page.title = title;
    UITextView *text = [UITextView new];
    text.editable = NO;
    text.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    text.text = string;
    page.view = text;
    [from.navigationController pushViewController:page animated:YES];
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

static void WQGHHistory(UIViewController *from, NSString *repo, NSString *branch, NSString *path)
{
    NSString *address = [NSString stringWithFormat:@"/repos/%@/commits?per_page=100&sha=%@&path=%@", repo, WQGHQuery(branch), WQGHQuery(path)];
    WQGHPush(from, @"History", ^(WQGHRows done) {
        WQGHSend(@"GET", address, nil, NO, ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *item in json) {
                NSString *sha = item[@"sha"], *tree = item[@"commit"][@"tree"][@"sha"];
                [rows addObject:WQGHRow(item[@"commit"][@"message"], item[@"commit"][@"author"][@"date"], ^(UIViewController *list) {
                    WQGHChoose(list, [sha substringToIndex:7], @[
                        WQGHChoice(@"View Changes", ^{
                            WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/commits/%@", repo, sha], nil, NO, ^(id commit, NSString *e) {
                                NSMutableString *out = [NSMutableString stringWithString:e ?: @""];
                                for (NSDictionary *f in commit[@"files"])
                                    [out appendFormat:@"=== %@ (%@)\n%@\n\n", f[@"filename"], f[@"status"], WQGHText(f[@"patch"])];
                                WQGHShowText(list, @"Changes", out);
                            });
                        }),
                        WQGHChoice(@"Restore This Version", ^{ WQGHRestore(list, repo, branch, path, tree); })]);
                })];
            }
            done(rows, error);
        });
    });
}

static void WQGHActions(UIViewController *from, NSString *repo, NSString *branch)
{
    NSString *api = [NSString stringWithFormat:@"/repos/%@/actions", repo];
    WQGHPush(from, @"Actions", ^(WQGHRows done) {
        WQGHSend(@"GET", [api stringByAppendingString:@"/runs?per_page=30"], nil, NO, ^(id json, NSString *error) {
            NSMutableArray *rows = [NSMutableArray array];
            [rows addObject:WQGHRow(@"Start a Workflow…", @"", ^(UIViewController *list) {
                WQGHPush(list, @"Workflows", ^(WQGHRows loaded) {
                    WQGHSend(@"GET", [api stringByAppendingString:@"/workflows"], nil, NO, ^(id all, NSString *e) {
                        NSMutableArray *flows = [NSMutableArray array];
                        for (NSDictionary *flow in all[@"workflows"])
                            [flows addObject:WQGHRow(flow[@"name"], flow[@"path"], ^(UIViewController *page) {
                                WQGHSend(@"POST", [NSString stringWithFormat:@"%@/workflows/%@/dispatches", api, flow[@"id"]],
                                    @{@"ref": branch}, NO, ^(id __unused r, NSString *failed) { WQGHTell(page, failed ?: @"Started."); });
                            })];
                        loaded(flows, e);
                    });
                });
            })];
            for (NSDictionary *run in json[@"workflow_runs"]) {
                NSString *one = [NSString stringWithFormat:@"%@/runs/%@", api, run[@"id"]];
                NSString *state = [run[@"conclusion"] isKindOfClass:NSString.class] ? run[@"conclusion"] : WQGHText(run[@"status"]);
                void (^post)(UIViewController *, NSString *) = ^(UIViewController *page, NSString *verb) {
                    WQGHSend(@"POST", [NSString stringWithFormat:@"%@/%@", one, verb], nil, NO,
                        ^(id __unused r, NSString *failed) { WQGHTell(page, failed ?: @"Done. Pull to refresh."); });
                };
                [rows addObject:WQGHRow(WQGHText(run[@"display_title"]), [NSString stringWithFormat:@"%@ · %@", state, run[@"created_at"]], ^(UIViewController *list) {
                    WQGHChoose(list, state, @[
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
                                        [jobs addObject:WQGHRow(job[@"name"], WQGHText(job[@"conclusion"]), ^(UIViewController *page) {
                                            NSString *log = [NSString stringWithFormat:@"https://api.github.com%@/jobs/%@/logs", api, job[@"id"]];
                                            WQGHDownload(log, @"application/vnd.github+json", @"job.log", ^(NSURL *file, NSString *failed) {
                                                NSString *string = file ? [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:NULL] : nil;
                                                if (string.length > 200000) string = [string substringFromIndex:string.length - 200000];
                                                WQGHShowText(page, @"Log", string ?: failed ?: @"The log could not be read.");
                                            });
                                        })];
                                    loaded(jobs, e);
                                });
                            });
                        }),
                        WQGHChoice(@"Run Again", ^{ post(list, @"rerun"); }),
                        WQGHChoice(@"Cancel Run", ^{ post(list, @"cancel"); })]);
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
                    editor.sha = sha;
                    [list.navigationController pushViewController:editor animated:YES];
                })];
            }
            done(rows, error);
        });
    });
}

static void WQRemoteShow(UIViewController *from);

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
            [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"antenna.radiowaves.left.and.right"]
                style:UIBarButtonItemStylePlain target:self action:@selector(wqRemote)],
            [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"plus"] menu:[UIMenu menuWithChildren:add]],
            [[UIBarButtonItem alloc] initWithTitle:@"Token" style:UIBarButtonItemStylePlain target:self action:@selector(askToken)]];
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
        message:@"Use a fine-grained token with read and write access to Contents (plus Actions, to start runs, and Workflows, to change workflow files). Save an empty box to sign out."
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

- (void)wqSearch:(BOOL)inside
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:inside ? @"Search Text" : @"Find Files"
        message:inside ? @"Searches the default branch." : nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:nil];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Search" style:UIAlertActionStyleDefault handler:^(UIAlertAction *__unused a) {
        NSString *words = weakAlert.textFields.firstObject.text;
        if (words.length) WQGHFind(self, self.repo, self.branch, words, inside);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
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

- (void)wqRemote
{
    WQRemoteShow(self);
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
        WQGHSend(@"GET", [api stringByAppendingString:@"/branches?per_page=100"], nil, NO, ^(id json, NSString *error) {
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
        item(@"Branches", @"arrow.triangle.branch", ^{ [weakSelf wqBranches]; }),
        item(@"Download Repo", @"arrow.down.circle", ^{
            WQGHFetchShare(weakSelf, [NSString stringWithFormat:@"https://api.github.com/repos/%@/zipball/%@", weakSelf.repo,
                [weakSelf.branch stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet]],
                @"application/vnd.github+json", [weakSelf.repo.lastPathComponent stringByAppendingString:@".zip"]);
        }),
        item(@"History", @"clock", ^{ WQGHHistory(weakSelf, weakSelf.repo, weakSelf.branch, weakSelf.path); }),
        item(@"Find Files", @"magnifyingglass", ^{ [weakSelf wqSearch:NO]; }),
        item(@"Search Text", @"text.magnifyingglass", ^{ [weakSelf wqSearch:YES]; }),
        item(@"Actions", @"play.circle", ^{ WQGHActions(weakSelf, weakSelf.repo, weakSelf.branch); }),
        item(@"Releases", @"tag", ^{ WQGHReleases(weakSelf, weakSelf.repo, weakSelf.branch); })];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"plus"] menu:[UIMenu menuWithChildren:@[file, folder, upload]]],
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:[UIMenu menuWithChildren:more]]];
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

UIViewController *wq_github_controller(void)
{
    WQGitHubController *root = [[WQGitHubController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *window = [[UINavigationController alloc] initWithRootViewController:root];
    window.modalPresentationStyle = UIModalPresentationFullScreen;
    return window;
}

// Remote control: the phone long-polls a relay and runs the commands it gets.
@interface WQRemote : NSObject
@property (nonatomic) BOOL on;
@property (nonatomic, copy) NSString *status;
@property (nonatomic, strong) NSMutableArray<NSString *> *log;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pending;
@property (nonatomic, strong) NSMutableDictionary *decisions;
// id -> what the request would touch, as it was when it arrived.
@property (nonatomic, strong) NSMutableDictionary *seen;
@end

static BOOL WQRemoteChanges(NSDictionary *command)
{
    return [@[@"write", @"mkdir", @"delete", @"move"] containsObject:WQGHText(command[@"cmd"])];
}

// The entries a change replaces or removes: at or inside path and to, or a file standing where a folder must be.
static NSDictionary *WQRemoteTouched(NSDictionary *files, NSDictionary *command)
{
    NSMutableDictionary *touched = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"path", @"to"]) {
        NSString *path = WQGHText(command[name]);
        if (!path.length) continue;
        for (NSString *key in WQGHUnder(files, path)) touched[key] = files[key][@"sha"];
        for (NSString *up = path.stringByDeletingLastPathComponent; up.length; up = up.stringByDeletingLastPathComponent)
            if (files[up]) touched[up] = files[up][@"sha"];
    }
    return touched;
}

// Why a change would do more than its title says, or nil.
static NSString *WQRemoteProblem(NSDictionary *files, NSDictionary *command)
{
    NSString *cmd = WQGHText(command[@"cmd"]), *path = WQGHText(command[@"path"]);
    NSString *target = [cmd isEqualToString:@"move"] ? WQGHText(command[@"to"]) : path;
    if ([cmd isEqualToString:@"delete"]) return nil;
    for (NSString *up = target.stringByDeletingLastPathComponent; up.length; up = up.stringByDeletingLastPathComponent)
        if (files[up]) return [NSString stringWithFormat:@"%@ is a file, not a folder.", up];
    if ([cmd isEqualToString:@"write"]) {
        for (NSString *key in WQGHUnder(files, path))
            if (![key isEqualToString:path]) return @"That is a folder. Writing would replace all of it.";
        NSDictionary *old = files[path];
        if (old && (![old[@"type"] isEqual:@"blob"] || [old[@"mode"] isEqual:@"120000"])) return @"That is a link or submodule, not a file.";
    }
    return nil;
}

// Control and direction characters can make a title read as something else.
static BOOL WQRemotePlain(NSString *text)
{
    return [text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound
        && [text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound;
}

@implementation WQRemote {
    AVAudioPlayer *_player;
    NSTimer *_timer;
    NSUInteger _generation;
}

+ (WQRemote *)shared
{
    static WQRemote *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [WQRemote new];
        shared.log = [NSMutableArray array];
        shared.pending = [NSMutableArray array];
        shared.decisions = [NSMutableDictionary dictionary];
        shared.seen = [NSMutableDictionary dictionary];
        shared.status = @"Off";
        [shared restore];
    });
    return shared;
}

+ (NSString *)relay { return [NSUserDefaults.standardUserDefaults stringForKey:@"wqRemoteRelay"] ?: @""; }

// Keys live only in the Keychain. nil means remote control cannot run.
static const WQKeychain WQRemoteChain = {SecItemCopyMatching, SecItemAdd, SecItemUpdate};

+ (NSString *)keyNamed:(NSString *)name
{
    return WQRemoteLoadKey(WQRemoteChain, NSUserDefaults.standardUserDefaults, name, NULL);
}

// A new key, or nil with the old one still in place.
+ (NSString *)rotateKeyNamed:(NSString *)name
{
    NSString *key = WQRemoteNewKey();
    if (WQRemoteStoreKey(WQRemoteChain, key, name) != errSecSuccess) return nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:name];
    return key;
}

// Waiting requests survive closing the app.
- (void)save
{
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"pending": self.pending, @"seen": self.seen} options:0 error:NULL];
    [NSUserDefaults.standardUserDefaults setObject:data forKey:@"wqRemoteQueue"];
}

- (void)restore
{
    NSData *data = [NSUserDefaults.standardUserDefaults dataForKey:@"wqRemoteQueue"];
    NSDictionary *queue = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    [self.pending addObjectsFromArray:queue[@"pending"] ?: @[]];
    [self.seen addEntriesFromDictionary:queue[@"seen"] ?: @{}];
    for (NSDictionary *command in self.pending) self.decisions[command[@"id"]] = @"pending";
}

// Records what the change would touch, so Accept can tell if it has changed since.
- (void)look:(NSDictionary *)command
{
    NSArray<NSString *> *where = WQRemoteRepoBranch(WQGHText(command[@"repo"]));
    if (!where) return;
    WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/git/trees/%@?recursive=1", where[0], WQURLValue(where[1])], nil, NO,
        ^(id tree, NSString *error) {
        if (error || [tree[@"truncated"] boolValue] || ![self.pending containsObject:command]) return;
        NSMutableDictionary *files = [NSMutableDictionary dictionary];
        for (NSDictionary *entry in tree[@"tree"])
            if (![entry[@"type"] isEqualToString:@"tree"]) files[entry[@"path"]] = entry;
        self.seen[command[@"id"]] = WQRemoteTouched(files, command);
        [self save];
    });
}

- (void)change:(NSDictionary *)command message:(NSString *)message seen:(NSDictionary *)seen plan:(WQGHPlan)plan
{
    NSArray<NSString *> *where = WQRemoteRepoBranch(WQGHText(command[@"repo"]));
    id identifier = command[@"id"];
    WQGHCommit(where[0], where[1], message, ^NSArray *(NSDictionary *files, NSString **problem) {
        *problem = WQRemoteProblem(files, command);
        if (!*problem && ![WQRemoteTouched(files, command) isEqual:seen]) *problem = @"The files changed since this was asked. Ask again.";
        return *problem ? nil : plan(files, problem);
    }, ^(NSString *error) { [self reply:identifier result:@{@"ok": error ? @NO : @YES, @"error": error ?: @""}]; });
}

// A looping second of silence keeps iOS from suspending the app.
- (void)keepAlive
{
    if (!self.on) return;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:NULL];
    [session setActive:YES error:NULL];
    if (!_player) {
        uint8_t wav[44 + 16000] = {'R','I','F','F', 0xa4,0x3e,0,0, 'W','A','V','E', 'f','m','t',' ', 16,0,0,0,
            1,0, 1,0, 0x40,0x1f,0,0, 0x80,0x3e,0,0, 2,0, 16,0, 'd','a','t','a', 0x80,0x3e,0,0};
        _player = [[AVAudioPlayer alloc] initWithData:[NSData dataWithBytes:wav length:sizeof wav] error:NULL];
        _player.numberOfLoops = -1;
    }
    if (!_player.playing) [_player play];
}

- (void)setRunning:(BOOL)on
{
    [NSUserDefaults.standardUserDefaults setBool:on forKey:@"wqRemoteOn"];
    if (on == self.on) return;
    self.on = on;
    _generation++;
    [_timer invalidate];
    if (!on) {
        [_player stop];
        _player = nil;
        self.status = @"Off";
        return;
    }
    self.status = @"Connecting…";
    // Restarts the sound after a call, another player or a media reset.
    _timer = [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *__unused t) { [WQRemote.shared keepAlive]; }];
    [self keepAlive];
    [self poll:_generation];
}

- (void)send:(NSString *)path body:(NSDictionary *)body done:(void (^)(NSDictionary *json))done
{
    NSURL *url = [NSURL URLWithString:[[WQRemote relay] stringByAppendingString:path]];
    NSString *key = [WQRemote keyNamed:@"wqRemoteKey"];
    if (!key) self.status = @"Cannot read the key from the Keychain.";
    if (!key || ![url.scheme.lowercaseString isEqualToString:@"https"]) { done(nil); return; }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    if (body) {
        request.HTTPMethod = @"POST";
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    }
    [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *__unused error) {
        BOOL ok = [response isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)response).statusCode == 200;
        id json = ok && data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ done([json isKindOfClass:NSDictionary.class] ? json : nil); });
    }];
    WQGHSameHost *stay = [WQGHSameHost new];
    stay.never = YES;
    task.delegate = stay;
    [task resume];
}

- (void)poll:(NSUInteger)generation
{
    if (generation != _generation) return;
    [self send:@"/poll" body:nil done:^(NSDictionary *json) {
        if (generation != self->_generation) return;
        if (!json) {
            self.status = [WQRemote keyNamed:@"wqRemoteKey"] ? @"Cannot reach the relay. Retrying."
                : @"Cannot read the key from the Keychain. Retrying.";
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self poll:generation]; });
            return;
        }
        self.status = @"Online";
        for (id command in json[@"commands"])
            if ([command isKindOfClass:NSDictionary.class]) [self receive:command];
        [self poll:generation];
    }];
}

- (void)reply:(id)identifier result:(NSDictionary *)result
{
    // An accepted request was already answered "pending": keep its outcome for "check".
    if (identifier && self.decisions[identifier]) {
        if (![result[@"ok"] boolValue])
            [self.log insertObject:[NSString stringWithFormat:@"Failed: %@", result[@"error"]] atIndex:0];
        self.decisions[identifier] = result;
        return;
    }
    [self send:@"/result" body:@{@"id": identifier ?: @"", @"result": result} done:^(NSDictionary *__unused json) {}];
}

// Everything waits for Accept. Only "check" answers at once: it reports on earlier requests.
- (void)receive:(NSDictionary *)command
{
    NSString *cmd = WQGHText(command[@"cmd"]);
    id identifier = command[@"id"];
    if (![identifier isKindOfClass:NSString.class] || self.decisions[identifier]) return;
    if ([cmd isEqualToString:@"check"]) {
        NSString *request = WQGHText(command[@"request"]);
        id state = self.decisions[request];
        [self reply:identifier result:@{@"ok": state ? @YES : @NO, @"state": state ?: @"unknown"}];
        // A finished answer is handed out once.
        if (state && ![state isEqual:@"pending"] && ![state isEqual:@"accepted"]) [self.decisions removeObjectForKey:request];
        return;
    }
    for (NSString *name in @[@"cmd", @"repo", @"path", @"to"])
        if (!WQRemotePlain(WQGHText(command[name]))) { [self reply:identifier result:@{@"ok": @NO, @"error": @"Hidden characters are not allowed."}]; return; }
    NSString *path = WQGHText(command[@"path"]), *to = WQGHText(command[@"to"]);
    if (![@[@"ping", @"list", @"read", @"write", @"mkdir", @"delete", @"move"] containsObject:cmd]
        || (![cmd isEqualToString:@"ping"] && !WQRemoteRepoBranch(WQGHText(command[@"repo"])))
        || (path.length && !WQGHGoodPath(path)) || (to.length && !WQGHGoodPath(to))) {
        [self reply:identifier result:@{@"ok": @NO, @"error": @"Bad command, repo (owner/name@branch) or path."}];
        return;
    }
    if (self.pending.count >= 50) { [self reply:identifier result:@{@"ok": @NO, @"error": @"Too many requests waiting."}]; return; }
    [self reply:identifier result:@{@"ok": @YES, @"state": @"pending", @"request": identifier}];
    [self.pending addObject:command];
    self.decisions[identifier] = @"pending";
    [self save];
    if (WQRemoteChanges(command)) [self look:command];
}

// Only the buttons on this phone call these two.
- (NSString *)accept:(NSDictionary *)command
{
    if (![self.pending containsObject:command]) return nil;
    if (WQRemoteChanges(command) && !self.seen[command[@"id"]]) {
        [self look:command];
        return @"Still reading the files. Try again in a moment. If this repeats, reject it.";
    }
    NSDictionary *seen = self.seen[command[@"id"]];
    [self.pending removeObject:command];
    [self.seen removeObjectForKey:command[@"id"]];
    [self save];
    self.decisions[command[@"id"]] = @"accepted";
    [self run:command seen:seen];
    return nil;
}

- (void)reject:(NSDictionary *)command
{
    if (![self.pending containsObject:command]) return;
    [self.pending removeObject:command];
    [self.seen removeObjectForKey:command[@"id"]];
    [self save];
    self.decisions[command[@"id"]] = @"rejected";
}

- (void)run:(NSDictionary *)command seen:(NSDictionary *)seen
{
    NSString *cmd = WQGHText(command[@"cmd"]), *path = WQGHText(command[@"path"]);
    id identifier = command[@"id"];
    NSArray *where = WQRemoteRepoBranch(WQGHText(command[@"repo"]));
    [self.log insertObject:[NSString stringWithFormat:@"%@ %@ %@", cmd, where.firstObject ?: @"?", path] atIndex:0];
    if (self.log.count > 100) [self.log removeLastObject];
    if ((!where && ![cmd isEqualToString:@"ping"]) || (path.length && !WQGHGoodPath(path))) { [self reply:identifier result:@{@"ok": @NO, @"error": @"Give repo as owner/name@branch."}]; return; }
    NSString *repo = where[0], *branch = where[1];

    if ([cmd isEqualToString:@"ping"]) { [self reply:identifier result:@{@"ok": @YES}]; return; }

    if ([cmd isEqualToString:@"list"]) {
        WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/contents/%@?ref=%@", repo, WQURLSegments(path), WQURLValue(branch)], nil, NO,
            ^(id json, NSString *error) {
            NSMutableArray *items = [NSMutableArray array];
            for (NSDictionary *entry in [json isKindOfClass:NSArray.class] ? json : @[])
                [items addObject:[entry[@"type"] isEqualToString:@"dir"] ? [entry[@"name"] stringByAppendingString:@"/"] : entry[@"name"]];
            [self reply:identifier result:@{@"ok": error ? @NO : @YES, @"error": error ?: @"", @"items": items}];
        });
        return;
    }

    if ([cmd isEqualToString:@"read"]) {
        if (!path.length) { [self reply:identifier result:@{@"ok": @NO, @"error": @"Give a file path."}]; return; }
        WQGHSend(@"GET", [NSString stringWithFormat:@"/repos/%@/contents/%@?ref=%@", repo, WQURLSegments(path), WQURLValue(branch)], nil, NO,
            ^(id json, NSString *error) {
            NSString *content = [json isKindOfClass:NSDictionary.class] ? json[@"content"] : nil;
            [self reply:identifier result:@{@"ok": content ? @YES : @NO, @"error": error ?: (content ? @"" : @"Not a readable file."),
                @"data": [[content componentsSeparatedByString:@"\n"] componentsJoinedByString:@""] ?: @""}];
        });
        return;
    }

    if ([cmd isEqualToString:@"write"]) {
        if (!path.length) { [self reply:identifier result:@{@"ok": @NO, @"error": @"Give a file path."}]; return; }
        NSData *data = [[NSData alloc] initWithBase64EncodedString:WQGHText(command[@"data"]) options:0];
        NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (!text) { [self reply:identifier result:@{@"ok": @NO, @"error": @"data must be base64 text."}]; return; }
        [self change:command message:[@"Update " stringByAppendingString:path] seen:seen plan: ^NSArray *(NSDictionary *files, NSString **__unused problem) {
            return @[@{@"path": path, @"mode": files[path][@"mode"] ?: @"100644", @"type": @"blob", @"content": text}];
        }];
        return;
    }

    if ([cmd isEqualToString:@"mkdir"]) {
        if (!path.length) { [self reply:identifier result:@{@"ok": @NO, @"error": @"Give a folder path."}]; return; }
        NSString *keep = [path stringByAppendingString:@"/.gitkeep"];
        [self change:command message:[@"Create " stringByAppendingString:path] seen:seen plan: ^NSArray *(NSDictionary *files, NSString **problem) {
            if (WQGHUnder(files, path).count) { *problem = @"Something with that name already exists."; return nil; }
            return @[@{@"path": keep, @"mode": @"100644", @"type": @"blob", @"content": @""}];
        }];
        return;
    }

    if ([cmd isEqualToString:@"delete"]) {
        if (!path.length) { [self reply:identifier result:@{@"ok": @NO, @"error": @"Give a path."}]; return; }
        [self change:command message:[@"Delete " stringByAppendingString:path] seen:seen plan: ^NSArray *(NSDictionary *files, NSString **problem) {
            NSMutableArray *changes = [NSMutableArray array];
            for (NSString *old in WQGHUnder(files, path)) [changes addObject:WQGHEntry(old, files[old], NSNull.null)];
            if (!changes.count) *problem = @"Nothing there to delete.";
            return changes;
        }];
        return;
    }

    if ([cmd isEqualToString:@"move"]) {
        NSString *to = WQGHText(command[@"to"]);
        if (!path.length || !to.length || !WQGHGoodPath(to)) { [self reply:identifier result:@{@"ok": @NO, @"error": @"Give path and to."}]; return; }
        [self change:command message:[NSString stringWithFormat:@"Move %@ to %@", path, to] seen:seen plan: ^NSArray *(NSDictionary *files, NSString **problem) {
            if (WQGHUnder(files, to).count) { *problem = @"Something with that name already exists."; return nil; }
            NSMutableArray *changes = [NSMutableArray array];
            for (NSString *old in WQGHUnder(files, path)) {
                NSDictionary *entry = files[old];
                [changes addObject:WQGHEntry([to stringByAppendingString:[old substringFromIndex:path.length]], entry, entry[@"sha"])];
                [changes addObject:WQGHEntry(old, entry, NSNull.null)];
            }
            if (!changes.count) *problem = @"Nothing there to move.";
            return changes;
        }];
        return;
    }

    [self reply:identifier result:@{@"ok": @NO, @"error": @"Unknown command."}];
}


@end

// Shows every file affected and, for a write, the new text beside the current one.
static void WQRemoteReview(UIViewController *from, NSDictionary *command, NSDictionary *seen, NSString *title)
{
    NSString *cmd = WQGHText(command[@"cmd"]), *repo = WQGHText(command[@"repo"]);
    NSString *affected = seen ? [[seen.allKeys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@"\n"]
        : WQRemoteChanges(command) ? @"(not loaded yet)" : @"(read only)";
    NSString *top = [NSString stringWithFormat:@"%@\n%@\n\n=== EXISTING FILES AFFECTED\n%@", title, repo, affected];
    NSArray<NSString *> *where = WQRemoteRepoBranch(repo);
    if (![cmd isEqualToString:@"write"] || !where) { WQGHShowText(from, title, top); return; }
    NSData *data = [[NSData alloc] initWithBase64EncodedString:WQGHText(command[@"data"]) options:0];
    NSString *proposed = (data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil) ?: @"(not text)";
    NSString *address = [NSString stringWithFormat:@"/repos/%@/contents/%@?ref=%@", where[0],
        WQURLSegments(WQGHText(command[@"path"])), WQURLValue(where[1])];
    WQGHSend(@"GET", address, nil, NO, ^(id json, NSString *error) {
        NSString *encoded = [json isKindOfClass:NSDictionary.class] ? json[@"content"] : nil;
        NSData *old = encoded ? [[NSData alloc] initWithBase64EncodedString:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        NSString *current = (old ? [[NSString alloc] initWithData:old encoding:NSUTF8StringEncoding] : nil) ?: error ?: @"(none)";
        WQGHShowText(from, title, [NSString stringWithFormat:@"%@\n\n=== PROPOSED\n%@\n\n=== CURRENT\n%@", top, proposed, current]);
    });
}

// The clipboard copy expires after five minutes.
static void WQRemoteCopy(UIViewController *from, NSString *key, NSString *done)
{
    if (!key) { WQGHTell(from, @"The Keychain refused. Unlock the phone and try again."); return; }
    [UIPasteboard.generalPasteboard setItems:@[@{UTTypeUTF8PlainText.identifier: key}]
        options:@{UIPasteboardOptionExpirationDate: [NSDate dateWithTimeIntervalSinceNow:300]}];
    WQGHTell(from, done);
}

static void WQRemoteShow(UIViewController *from)
{
    WQGHPush(from, @"Remote", ^(WQGHRows done) {
        WQRemote *remote = WQRemote.shared;
        NSMutableArray *rows = [NSMutableArray array];
        [rows addObject:WQGHRow(remote.on ? @"Server is ON. Tap to turn off." : @"Server is OFF. Tap to turn on.",
            [remote.status stringByAppendingString:@" · pull to refresh"], ^(UIViewController *list) {
            [remote setRunning:!remote.on];
            [(WQGitHubList *)list load];
        })];
        [rows addObject:WQGHRow(@"Relay Address", [WQRemote relay], ^(UIViewController *list) {
            WQGHPrompt(list, @"Relay Address", @"https://wq-relay.NAME.workers.dev", @"Save", ^(NSString *text) {
                while ([text hasSuffix:@"/"]) text = [text substringToIndex:text.length - 1];
                if ([text hasPrefix:@"https://"]) [NSUserDefaults.standardUserDefaults setObject:text forKey:@"wqRemoteRelay"];
                else WQGHTell(list, @"The address must start with https://");
                [(WQGitHubList *)list load];
            });
        })];
        for (NSDictionary *command in remote.pending) {
            NSString *what = [NSString stringWithFormat:@"%@ %@", WQGHText(command[@"cmd"]), WQGHText(command[@"path"])];
            if ([command[@"cmd"] isEqual:@"move"]) what = [what stringByAppendingFormat:@" → %@", WQGHText(command[@"to"])];
            NSString *where = WQGHText(command[@"repo"]);
            NSString *warning = @"";
            if (WQRemoteChanges(command))
                for (NSString *name in @[@"path", @"to"]) {
                    NSString *path = WQGHText(command[name]).lowercaseString;
                    if ([path hasPrefix:@".github"] || [path hasSuffix:@".sh"] || [path hasSuffix:@".m"] || [path hasPrefix:@"relay"])
                        warning = @"\nChanges code or the build. It could remove this approval step. Read it all.";
                }
            [rows addObject:WQGHRow([@"Request: " stringByAppendingString:what], where, ^(UIViewController *list) {
                WQGHChoose(list, [NSString stringWithFormat:@"%@\n%@%@", what, where, warning], @[
                    WQGHChoice(@"View", ^{ WQRemoteReview(list, command, remote.seen[command[@"id"]], what); }),
                    WQGHChoice(@"Accept", ^{
                        NSString *wait = [remote accept:command];
                        if (wait) WQGHTell(list, wait);
                        [(WQGitHubList *)list load];
                    }),
                    WQGHChoice(@"Reject", ^{ [remote reject:command]; [(WQGitHubList *)list load]; })]);
            })];
        }
        [rows addObject:WQGHRow(@"Copy Ask Key", @"Give this one to the assistant. Worker secret ASK_KEY", ^(UIViewController *list) {
            WQRemoteCopy(list, [WQRemote keyNamed:@"wqRemoteAskKey"], @"Copied.");
        })];
        [rows addObject:WQGHRow(@"Copy Phone Key", @"Keep private. Worker secret KEY", ^(UIViewController *list) {
            WQRemoteCopy(list, [WQRemote keyNamed:@"wqRemoteKey"], @"Copied.");
        })];
        [rows addObject:WQGHRow(@"New Ask Key", @"Then update ASK_KEY in the Worker", ^(UIViewController *list) {
            WQRemoteCopy(list, [WQRemote rotateKeyNamed:@"wqRemoteAskKey"], @"New key copied.");
        })];
        [rows addObject:WQGHRow(@"New Phone Key", @"Then update KEY in the Worker", ^(UIViewController *list) {
            WQRemoteCopy(list, [WQRemote rotateKeyNamed:@"wqRemoteKey"], @"New key copied.");
        })];
        if (remote.pending.count) [rows addObject:WQGHRow(@"Reject All", @"Every waiting request", ^(UIViewController *list) {
            for (NSDictionary *command in [remote.pending copy]) [remote reject:command];
            [(WQGitHubList *)list load];
        })];
        for (NSString *line in remote.log) [rows addObject:WQGHRow(line, @"Activity", ^(UIViewController *__unused list) {})];
        done(rows, nil);
    });
}

// Comes back on by itself whenever the app launches.
__attribute__((constructor)) static void WQRemoteAutostart(void)
{
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *__unused note) {
        if ([NSUserDefaults.standardUserDefaults boolForKey:@"wqRemoteOn"]) [WQRemote.shared setRunning:YES];
    }];
}
