//
//  WQMerge.h
//  WQ Files
//
//  Whether an applied commit may be merged. Foundation only, for the host tests.
//
#import <Foundation/Foundation.h>

// nil when the build workflow (a file name in .github/workflows) passed for exactly this commit and every other run of it
// passed or was skipped. Otherwise why not. `answer` is GitHub's list of runs.
static inline NSString *WQMergeBlocked(id answer, NSString *sha, NSString *workflow)
{
    id runs = [answer isKindOfClass:[NSDictionary class]] ? [answer objectForKey:@"workflow_runs"] : nil;
    if (![runs isKindOfClass:[NSArray class]]) return @"The build results could not be read.";
    if ([[answer objectForKey:@"total_count"] unsignedIntegerValue] > [runs count])
        return @"Too many runs to check them all.";
    // Only the newest run of each workflow counts.
    NSMutableDictionary *latest = [NSMutableDictionary dictionary];
    for (NSDictionary *run in runs) {
        if (![[run objectForKey:@"head_sha"] isEqual:sha]) continue;
        id key = [run objectForKey:@"path"];
        if (!key) return @"The build results could not be read.";
        NSDictionary *seen = [latest objectForKey:key];
        if (!seen || [[run objectForKey:@"id"] longLongValue] > [[seen objectForKey:@"id"] longLongValue])
            [latest setObject:run forKey:key];
    }
    BOOL built = NO;
    for (NSString *path in latest) {
        NSDictionary *run = [latest objectForKey:path];
        if (![[run objectForKey:@"status"] isEqual:@"completed"]) return @"The build is still running.";
        id result = [run objectForKey:@"conclusion"];
        BOOL passed = [result isEqual:@"success"];
        if (!passed && ![result isEqual:@"skipped"]) return @"A build or check did not pass.";
        // GitHub may add "@ref" to a workflow's path.
        NSString *file = [[path componentsSeparatedByString:@"@"] objectAtIndex:0];
        if (passed && [file isEqualToString:[@".github/workflows/" stringByAppendingString:workflow]]) built = YES;
    }
    return built ? nil : [NSString stringWithFormat:@"%@ has not passed for this commit.", workflow];
}

static inline BOOL WQBranchSame(NSDictionary *a, NSDictionary *b)
{
    if (!a || !b) return !a && !b;
    return [[a objectForKey:@"sha"] isEqual:[b objectForKey:@"sha"]]
        && [[a objectForKey:@"mode"] isEqual:[b objectForKey:@"mode"]];
}

// What a branch changed since it left the target. The arguments are path -> tree
// entry at the merge base, the branch and the target. Returns "changes" (entries
// as Apply uses them, sorted by path), "existing" (path -> entry at the base) and
// "overlap" (paths the target changed differently, which may conflict).
static inline NSDictionary *WQBranchCompare(NSDictionary *base, NSDictionary *source, NSDictionary *target)
{
    NSMutableSet *paths = [NSMutableSet setWithArray:[base allKeys]];
    [paths addObjectsFromArray:[source allKeys]];
    NSMutableArray *changes = [NSMutableArray array], *overlap = [NSMutableArray array];
    NSMutableDictionary *existing = [NSMutableDictionary dictionary];
    for (NSString *path in [[paths allObjects] sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *was = [base objectForKey:path], *is = [source objectForKey:path], *now = [target objectForKey:path];
        if (WQBranchSame(was, is)) continue;
        NSDictionary *change = is ? is : [NSDictionary dictionaryWithObjectsAndKeys:path, @"path",
            [NSNull null], @"sha", [was objectForKey:@"mode"], @"mode", nil];
        [changes addObject:change];
        if (was) [existing setObject:was forKey:path];
        if (!WQBranchSame(was, now) && !WQBranchSame(is, now)) [overlap addObject:path];
    }
    return [NSDictionary dictionaryWithObjectsAndKeys:changes, @"changes", existing, @"existing", overlap, @"overlap", nil];
}
