//
//  WQMerge.h
//  WQ Files
//
//  Whether an applied commit may be merged. Foundation only, for the host tests.
//
#import <Foundation/Foundation.h>

// nil when build.yml passed for exactly this commit and every other run of it
// passed or was skipped. Otherwise why not. `answer` is GitHub's list of runs.
static inline NSString *WQMergeBlocked(id answer, NSString *sha)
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
        if (passed && [file isEqualToString:@".github/workflows/build.yml"]) built = YES;
    }
    return built ? nil : @"build.yml has not passed for this commit.";
}
