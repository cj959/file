#import "../WQReport.h"
#include <assert.h>

static BOOL Has(NSString *text, NSString *part) { return [text rangeOfString:part].location != NSNotFound; }

int main(void)
{
    @autoreleasepool {
        NSString *secrets = @"ghp_abcdefghijklmnopqrstuvwxyz0123\nAuthorization: Basic dXNlcjpwYXNz\n"
            @"API_KEY=hunter2hunter2\nhttps://bob:pa55word@host/x\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow";
        NSString *clean = WQReportRedact(secrets);
        assert(!Has(clean, @"ghp_") && !Has(clean, @"dXNl") && !Has(clean, @"hunter2") && !Has(clean, @"pa55") && !Has(clean, @"MIIE"));
        assert(Has(WQReportRedact(@"a.m:3: error: expected ';'"), @"a.m:3: error: expected ';'"));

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
        puts("WQReportTests: PASS");
    }
    return 0;
}
