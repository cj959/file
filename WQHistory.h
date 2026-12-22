//
//  WQHistory.h
//  WQ Files
//
//  The patches applied from this device, newest first, and what undoing one
//  would change. Foundation only, for the host tests.
//
#import <Foundation/Foundation.h>
#import "WQMerge.h"

// Keys: repo, branch, commit, base, name, date (seconds since 1970), files, build,
// undone, undoneDate, into (branch a new-branch patch may merge into), merged,
// workflows (it edits .github).
static inline NSArray *WQHistoryAdd(NSArray *history, NSDictionary *entry)
{
    NSMutableArray *all = [NSMutableArray arrayWithObject:entry];
    if (history) [all addObjectsFromArray:history];
    while (all.count > 200) [all removeLastObject];
    return all;
}

// The newest patch of a repository not undone yet; with a commit, that one.
static inline NSDictionary *WQHistoryFind(NSArray *history, NSString *repo, NSString *commit)
{
    for (NSDictionary *entry in history)
        if ([[entry objectForKey:@"repo"] isEqual:repo] && ![[entry objectForKey:@"undone"] boolValue]
            && (!commit || [[entry objectForKey:@"commit"] isEqual:commit])) return entry;
    return nil;
}

// The record of a commit, undone or not.
static inline NSDictionary *WQHistoryFindCommit(NSArray *history, NSString *commit)
{
    for (NSDictionary *entry in history)
        if ([[entry objectForKey:@"commit"] isEqual:commit]) return entry;
    return nil;
}

static inline NSArray *WQHistorySet(NSArray *history, NSString *commit, NSString *key, id value)
{
    NSMutableArray *all = [NSMutableArray array];
    for (NSDictionary *entry in history) {
        NSMutableDictionary *next = [NSMutableDictionary dictionaryWithDictionary:entry];
        if ([[entry objectForKey:@"commit"] isEqual:commit]) [next setObject:value forKey:key];
        [all addObject:next];
    }
    return all;
}

// One line per workflow run of a commit (its newest run), from GitHub's list of
// runs. nil when the answer has none, so an earlier record is kept.
static inline NSString *WQHistoryBuild(id answer, NSString *commit)
{
    id runs = [answer isKindOfClass:[NSDictionary class]] ? [answer objectForKey:@"workflow_runs"] : nil;
    if (![runs isKindOfClass:[NSArray class]]) return nil;
    NSMutableDictionary *latest = [NSMutableDictionary dictionary];
    for (NSDictionary *run in runs) {
        id name = [run objectForKey:@"name"];
        if (!name || ![[run objectForKey:@"head_sha"] isEqual:commit]) continue;
        NSDictionary *seen = [latest objectForKey:name];
        if (!seen || [[run objectForKey:@"id"] longLongValue] > [[seen objectForKey:@"id"] longLongValue])
            [latest setObject:run forKey:name];
    }
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *name in [[latest allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *run = [latest objectForKey:name];
        id result = [run objectForKey:@"conclusion"];
        if (![result isKindOfClass:[NSString class]]) result = [run objectForKey:@"status"];
        [lines addObject:[NSString stringWithFormat:@"%@: %@", name, result]];
    }
    return lines.count ? [lines componentsJoinedByString:@", "] : nil;
}

// Patches among GitHub's commits of a branch: single-parent commits this app
// named "Apply ...". "when" is GitHub's date text.
static inline NSArray *WQHistoryFound(id commits, NSString *repo, NSString *branch)
{
    NSMutableArray *found = [NSMutableArray array];
    if (![commits isKindOfClass:[NSArray class]]) return found;
    NSMutableString *messages = [NSMutableString string];
    for (NSDictionary *one in commits)
        [messages appendFormat:@"%@\n", [[one objectForKey:@"commit"] objectForKey:@"message"]];
    for (NSDictionary *one in commits) {
        NSDictionary *commit = [one objectForKey:@"commit"];
        NSString *message = [commit objectForKey:@"message"], *sha = [one objectForKey:@"sha"];
        NSArray *parents = [one objectForKey:@"parents"];
        NSString *when = [[commit objectForKey:@"committer"] objectForKey:@"date"];
        if (!sha || !when || parents.count != 1 || ![message hasPrefix:@"Apply "]) continue;
        NSString *name = [[[message componentsSeparatedByString:@"\n"] objectAtIndex:0] substringFromIndex:6];
        NSString *reverted = [NSString stringWithFormat:@"This reverts commit %@", sha];
        [found addObject:[NSDictionary dictionaryWithObjectsAndKeys:repo, @"repo", branch, @"branch", sha, @"commit",
            [[parents objectAtIndex:0] objectForKey:@"sha"], @"base", name, @"name", when, @"when",
            [NSNumber numberWithBool:[messages rangeOfString:reverted].location != NSNotFound], @"undone", nil]];
    }
    return found;
}

static inline NSInteger WQHistoryNewer(id a, id b, void *unused)
{
    (void)unused;
    double x = [[a objectForKey:@"date"] doubleValue], y = [[b objectForKey:@"date"] doubleValue];
    return x > y ? NSOrderedAscending : x < y ? NSOrderedDescending : NSOrderedSame;
}

// Adds the found patches not recorded yet and keeps the newest first.
static inline NSArray *WQHistoryMerge(NSArray *history, NSArray *found)
{
    NSMutableArray *all = [NSMutableArray arrayWithArray:history ? history : [NSArray array]];
    for (NSDictionary *entry in found) {
        BOOL known = NO;
        for (NSDictionary *old in all)
            if ([[old objectForKey:@"repo"] isEqual:[entry objectForKey:@"repo"]]
                && [[old objectForKey:@"commit"] isEqual:[entry objectForKey:@"commit"]]) known = YES;
        if (!known) [all addObject:entry];
    }
    [all sortUsingFunction:WQHistoryNewer context:NULL];
    while (all.count > 200) [all removeLastObject];
    return all;
}

// Undoing a commit. The arguments are path -> tree entry before it, after it and
// now. Returns "changes" and "existing" (as the diff screen takes them) and
// "blocked": files changed again since, which must stop the whole undo.
static inline NSDictionary *WQUndoPlan(NSDictionary *old, NSDictionary *made, NSDictionary *now)
{
    NSMutableSet *paths = [NSMutableSet setWithArray:[old allKeys]];
    [paths addObjectsFromArray:[made allKeys]];
    NSMutableArray *changes = [NSMutableArray array], *blocked = [NSMutableArray array];
    NSMutableDictionary *existing = [NSMutableDictionary dictionary];
    for (NSString *path in [[paths allObjects] sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *was = [old objectForKey:path], *did = [made objectForKey:path], *is = [now objectForKey:path];
        if (WQBranchSame(was, did) || WQBranchSame(is, was)) continue;
        if (!WQBranchSame(is, did)) { [blocked addObject:path]; continue; }
        [changes addObject:was ? was : [NSDictionary dictionaryWithObjectsAndKeys:path, @"path",
            [NSNull null], @"sha", [is objectForKey:@"mode"], @"mode", nil]];
        if (is) [existing setObject:is forKey:path];
    }
    return [NSDictionary dictionaryWithObjectsAndKeys:changes, @"changes", existing, @"existing", blocked, @"blocked", nil];
}
