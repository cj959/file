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
// undone, undoneDate.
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
