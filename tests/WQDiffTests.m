#import "../WQDiff.h"
#include <assert.h>
#include <stdlib.h>

static NSUInteger Count(NSArray *rows, NSString *kind)
{
    NSUInteger n = 0;
    for (NSDictionary *row in rows) if ([[row objectForKey:@"kind"] isEqualToString:kind]) n++;
    return n;
}

// The old or new side rebuilt from a diff with all its context.
static NSArray *Side(NSArray *rows, NSString *skip)
{
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *row in rows)
        if (![[row objectForKey:@"kind"] isEqualToString:skip]) [out addObject:[row objectForKey:@"text"]];
    return out;
}

int main(void)
{
    @autoreleasepool {
        NSArray *rows = WQDiffLines(@"a\nb\nc\n", @"a\nB\nc\n", 5);
        assert(rows.count == 4 && Count(rows, @"-") == 1 && Count(rows, @"+") == 1);
        assert([WQDiffShown([rows objectAtIndex:0]) isEqualToString:@"    1     1   a"]);
        assert(!WQDiffLines(@"a\n", @"a\n", 5).count && !WQDiffLines(@"", @"", 5).count);
        assert(Count(WQDiffLines(@"", @"x\ny\n", 5), @"+") == 2);
        assert(Count(WQDiffLines(@"x\ny\n", @"", 5), @"-") == 2);

        NSMutableString *before = [NSMutableString string];
        for (int i = 1; i <= 100; i++) [before appendFormat:@"line %d\n", i];
        NSString *after = [before stringByReplacingOccurrencesOfString:@"line 50\n" withString:@"new\n"];
        rows = WQDiffLines(before, after, 3);
        assert(rows.count == 10 && Count(rows, @"@") == 2);
        assert([[[rows objectAtIndex:0] objectForKey:@"text"] isEqualToString:@"46 unchanged lines"]);

        srand(1);
        for (int round = 0; round < 3000; round++) {
            NSMutableString *a = [NSMutableString string], *b = [NSMutableString string];
            for (int i = rand() % 20; i > 0; i--) [a appendFormat:@"%d\n", rand() % 4];
            for (int i = rand() % 20; i > 0; i--) [b appendFormat:@"%d\n", rand() % 4];
            rows = WQDiffLines(a, b, 100);
            if (!rows.count) { assert([a isEqualToString:b]); continue; }
            assert([Side(rows, @"+") isEqualToArray:WQPatchLines(a)]);
            assert([Side(rows, @"-") isEqualToArray:WQPatchLines(b)]);
        }

        NSMutableString *x = [NSMutableString string], *y = [NSMutableString string];
        for (int i = 0; i < 1500; i++) { [x appendFormat:@"x%d\n", i]; [y appendFormat:@"y%d\n", i]; }
        rows = WQDiffLines(x, y, 5);
        assert(Count(rows, @"-") == 1500 && Count(rows, @"+") == 1500);

        assert(WQDiffEndNote(@"a\n", @"a") && !WQDiffEndNote(@"a\n", @"b\n"));
        rows = WQDiffLines(@"a\n", @"a\r\n", 5);
        assert([WQDiffShown([rows lastObject]) hasSuffix:@"a\u240D"]);
        NSString *wide = [@"" stringByPaddingToLength:5000 withString:@"w" startingAtIndex:0];
        assert([WQDiffShown([WQDiffLines(@"", wide, 5) lastObject]) hasSuffix:@"[cut: 3000 more characters]"]);
        puts("WQDiffTests: PASS");
    }
    return 0;
}
