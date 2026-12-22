#import "../WQReport.h"
#import "../WQMerge.h"
#import "../WQHistory.h"
#include <assert.h>

@interface FakeBoard : NSObject {
    NSString *_string;
    BOOL _refuses;
}
@property (nonatomic, copy) NSString *string;
@property (nonatomic) BOOL refuses;
@end
@implementation FakeBoard
@synthesize string = _string, refuses = _refuses;
- (void)setString:(NSString *)text { if (!_refuses) _string = [text copy]; }
@end

static BOOL Has(NSString *text, NSString *part) { return [text rangeOfString:part].location != NSNotFound; }

static NSDictionary *Run(int i, NSString *path, NSString *sha, NSString *status, id conclusion)
{
    return [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithInt:i], @"id", path, @"path",
        sha, @"head_sha", status, @"status", conclusion, @"conclusion", nil];
}

static NSString *Blocked(NSArray *runs)
{
    return WQMergeBlocked([NSDictionary dictionaryWithObjectsAndKeys:runs, @"workflow_runs",
        [NSNumber numberWithUnsignedInteger:runs.count], @"total_count", nil], @"abc", @"build.yml");
}

static void TestMerge(void)
{
    NSString *build = @".github/workflows/build.yml", *scan = @".github/workflows/security.yml";
    NSDictionary *good = Run(2, build, @"abc", @"completed", @"success");
    assert(!Blocked([NSArray arrayWithObject:good]));
    assert(!Blocked([NSArray arrayWithObjects:good, Run(1, build, @"abc", @"completed", @"failure"), nil]));   // newer run counts
    assert(!Blocked([NSArray arrayWithObjects:good, Run(3, scan, @"abc", @"completed", @"skipped"), nil]));
    assert(Blocked([NSArray array]));
    assert(Blocked([NSArray arrayWithObject:Run(1, scan, @"abc", @"completed", @"success")]));   // no build
    assert(Blocked([NSArray arrayWithObject:Run(1, build, @"other", @"completed", @"success")]));
    assert(Blocked([NSArray arrayWithObject:Run(1, build, @"abc", @"completed", @"skipped")]));
    assert(Blocked([NSArray arrayWithObject:Run(1, build, @"abc", @"in_progress", [NSNull null])]));
    assert(Blocked([NSArray arrayWithObjects:good, Run(3, scan, @"abc", @"completed", @"failure"), nil]));
    assert(Blocked([NSArray arrayWithObjects:good, Run(3, build, @"abc", @"completed", @"cancelled"), nil]));
    assert(WQMergeBlocked(nil, @"abc", @"build.yml"));
    assert(WQMergeBlocked([NSDictionary dictionaryWithObject:[NSArray arrayWithObject:good] forKey:@"workflow_runs"], @"abc", @"ci.yml"));
    assert(WQMergeBlocked([NSDictionary dictionaryWithObjectsAndKeys:[NSArray arrayWithObject:good], @"workflow_runs",
        [NSNumber numberWithInt:101], @"total_count", nil], @"abc", @"build.yml"));
}

static NSDictionary *Blob(NSString *sha)
{
    return [NSDictionary dictionaryWithObjectsAndKeys:sha, @"sha", @"100644", @"mode", nil];
}

int main(void)
{
    @autoreleasepool {
        NSString *secrets = @"ghp_abcdefghijklmnopqrstuvwxyz0123\nAuthorization: Basic dXNlcjpwYXNz\n"
            @"API_KEY=hunter2hunter2\nhttps://bob:pa55word@host/x\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow";
        NSDictionary *both = WQBranchCompare(
            [NSDictionary dictionaryWithObjectsAndKeys:Blob(@"1"), @"a", Blob(@"1"), @"b", Blob(@"1"), @"gone", Blob(@"1"), @"same", nil],
            [NSDictionary dictionaryWithObjectsAndKeys:Blob(@"2"), @"a", Blob(@"2"), @"b", Blob(@"1"), @"same", Blob(@"3"), @"new", nil],
            [NSDictionary dictionaryWithObjectsAndKeys:Blob(@"3"), @"a", Blob(@"2"), @"b", Blob(@"1"), @"gone", Blob(@"9"), @"same", nil]);
        assert([[both objectForKey:@"changes"] count] == 4);
        assert([[both objectForKey:@"overlap"] isEqual:[NSArray arrayWithObject:@"a"]]);
        assert([[both objectForKey:@"existing"] count] == 3);
        assert(Has(WQReportConflict(@"o/r", @"agent", nil, @"main", @"abc", @"Merge conflict", [NSArray arrayWithObject:@"a.m"]), @"a.m"));
        assert(Has(WQReportConflict(@"o/r", nil, nil, nil, nil, nil, nil), @"(not available)"));
        NSDictionary *before = [NSDictionary dictionaryWithObjectsAndKeys:Blob(@"1"), @"a", nil];
        NSDictionary *after = [NSDictionary dictionaryWithObjectsAndKeys:Blob(@"2"), @"a", Blob(@"3"), @"new", nil];
        NSDictionary *plan = WQUndoPlan(before, after, after);
        assert([[plan objectForKey:@"changes"] count] == 2 && ![[plan objectForKey:@"blocked"] count]);
        plan = WQUndoPlan(before, after, [NSDictionary dictionaryWithObjectsAndKeys:Blob(@"9"), @"a", Blob(@"3"), @"new", nil]);
        assert([[plan objectForKey:@"blocked"] isEqual:[NSArray arrayWithObject:@"a"]]);
        plan = WQUndoPlan(before, after, before);
        assert(![[plan objectForKey:@"changes"] count] && ![[plan objectForKey:@"blocked"] count]);
        NSArray *history = WQHistoryAdd(nil, [NSDictionary dictionaryWithObjectsAndKeys:@"o/r", @"repo", @"1", @"commit", nil]);
        history = WQHistoryAdd(history, [NSDictionary dictionaryWithObjectsAndKeys:@"o/r", @"repo", @"2", @"commit", nil]);
        assert([[WQHistoryFind(history, @"o/r", nil) objectForKey:@"commit"] isEqual:@"2"]);
        history = WQHistorySet(history, @"2", @"undone", [NSNumber numberWithBool:YES]);
        assert([[WQHistoryFind(history, @"o/r", nil) objectForKey:@"commit"] isEqual:@"1"]);
        assert(!WQHistoryFind(history, @"o/r", @"2") && !WQHistoryFind(history, @"other", nil));
        NSDictionary *older = [NSDictionary dictionaryWithObjectsAndKeys:@"s", @"head_sha", @"Build", @"name",
            @"1", @"id", @"failure", @"conclusion", nil];
        NSDictionary *newer = [NSDictionary dictionaryWithObjectsAndKeys:@"s", @"head_sha", @"Build", @"name",
            @"2", @"id", [NSNull null], @"conclusion", @"in_progress", @"status", nil];
        NSDictionary *answer = [NSDictionary dictionaryWithObject:[NSArray arrayWithObjects:older, newer, nil]
                                                           forKey:@"workflow_runs"];
        assert([WQHistoryBuild(answer, @"s") isEqual:@"Build: in_progress"]);
        assert(!WQHistoryBuild(answer, @"other") && !WQHistoryBuild(nil, @"s"));
        NSArray *parent = [NSArray arrayWithObject:[NSDictionary dictionaryWithObject:@"p" forKey:@"sha"]];
        NSDictionary *date = [NSDictionary dictionaryWithObject:@"2026-12-22T10:00:00Z" forKey:@"date"];
        NSArray *commits = [NSArray arrayWithObjects:
            [NSDictionary dictionaryWithObjectsAndKeys:@"u", @"sha", parent, @"parents", [NSDictionary dictionaryWithObjectsAndKeys:
                @"Undo x\n\nThis reverts commit a.", @"message", date, @"committer", nil], @"commit", nil],
            [NSDictionary dictionaryWithObjectsAndKeys:@"a", @"sha", parent, @"parents", [NSDictionary dictionaryWithObjectsAndKeys:
                @"Apply x.patch", @"message", date, @"committer", nil], @"commit", nil], nil];
        NSArray *found = WQHistoryFound(commits, @"o/r", @"main");
        assert(found.count == 1 && [[[found objectAtIndex:0] objectForKey:@"name"] isEqual:@"x.patch"]);
        assert([[[found objectAtIndex:0] objectForKey:@"undone"] boolValue]);
        assert(WQHistoryMerge(found, found).count == 1 && WQHistoryMerge(nil, found).count == 1);
        NSString *clean = WQReportRedact(secrets);
        assert(!Has(clean, @"ghp_") && !Has(clean, @"dXNl") && !Has(clean, @"hunter2") && !Has(clean, @"pa55") && !Has(clean, @"MIIE"));
        assert(Has(WQReportRedact(@"a.m:3: error: expected ';'"), @"a.m:3: error: expected ';'"));

        for (NSString *code in [NSArray arrayWithObjects:@"NSString *token = WQGHToken();",
                @"NSString *secret = [self readIt];", @"id password = nil;", nil])
            assert([WQReportRedact(code) isEqualToString:code]);
        assert(!Has(WQReportRedact(@"token = @\"abcd1234\""), @"abcd1234"));
        assert(!Has(WQReportRedact(@"password=[x9!kQ2"), @"x9!kQ2"));
        assert(Has(WQReportRejected(@"o/r", nil, nil, @"p", @"why", @"password=hunter22"), @"was hidden here"));
        assert(!Has(WQReportRejected(@"o/r", nil, nil, @"p", @"why", @"int a;"), @"was hidden here"));

        NSString *none = WQReportBuild([NSDictionary dictionary]);
        assert(Has(none, @"Commit: (not available)") && Has(none, @"Build errors:\n(not available)"));
        NSString *full = WQReportBuild([NSDictionary dictionaryWithObjectsAndKeys:@"o/r", @"repo", @"abc123", @"commit",
            [NSArray arrayWithObject:@"modified a.m"], @"files", @"error: boom", @"errors", nil]);
        assert(Has(full, @"o/r") && Has(full, @"abc123") && Has(full, @"modified a.m") && Has(full, @"error: boom"));

        NSString *big = [[@"" stringByPaddingToLength:90000 withString:@"x\n" startingAtIndex:0] stringByAppendingString:@"LAST"];
        NSString *cut = WQReportBound(big, 20000);
        assert(cut.length < 20100 && Has(cut, @"LAST") && Has(cut, @"left out"));

        NSArray *lines = [NSArray arrayWithObjects:@"one", @"int alpha = 1;", @"int beta = 3;", nil];
        NSString *ctx = WQReportContext(@"a.m", lines, [NSArray arrayWithObjects:@"int alpha = 1;", @"int beta = 2;", nil], 0);
        assert(Has(ctx, @"2: int alpha = 1;") && Has(ctx, @"int beta = 2;") && Has(ctx, @"3: int beta = 3;"));
        ctx = WQReportContext(@"a.m", lines, [NSArray arrayWithObject:@"nothing like it"], 0);
        assert(Has(ctx, @"None of those lines") && !Has(ctx, @"1: one"));
        assert(!Has(WQReportContext(@"x/.env", lines, lines, 1), @"alpha"));
        assert(Has(WQReportRejected(@"o/r", nil, nil, @"p", @"why", nil), @"context: (not available)"));
        FakeBoard *board = [[FakeBoard alloc] init];
        assert(WQReportCopy(board, @"report"));
        board.refuses = YES;
        assert(!WQReportCopy(board, @"another"));
        TestMerge();
        puts("WQReportTests: PASS");
    }
    return 0;
}
