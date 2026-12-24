#import "../WQPatch.h"
#import "../WQTerminal.h"
#include <assert.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        NSMutableString *t = [NSMutableString string];
        for (int i = 1; i <= 40; i++) [t appendFormat:@"%d\n", i];
        assert([WQTermWords(@"git am --3way \"/a b/c.patch\"") count] == 4);
        assert(!WQTermWords(@"git \"open"));
        NSArray *base = WQPatchLines(t);
        NSArray *mine = WQPatchLines([t stringByReplacingOccurrencesOfString:@"\n5\n" withString:@"\nfive\n"]);
        NSArray *yours = WQPatchLines([t stringByReplacingOccurrencesOfString:@"\n20\n" withString:@"\ntwenty\n"]);
        NSArray *both = WQTermMerge(base, mine, yours);
        assert([both count] == 40 && [both containsObject:@"five"] && [both containsObject:@"twenty"]);
        assert(!WQTermMerge(base, WQPatchLines([t stringByReplacingOccurrencesOfString:@"\n20\n" withString:@"\nXX\n"]), yours));
        if (argc > 1) {
            NSString *p = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:NULL];
            NSString *now = t, *why = nil;
            NSArray *mails = WQTermMails(p);
            assert([mails count] == 2);
            for (NSString *mail in mails) {
                NSDictionary *m = WQTermMail(mail);
                NSArray *files = WQPatchParse([m objectForKey:@"diff"], &why);
                assert(files);
                now = WQPatchApply(now, [files objectAtIndex:0], &why);
                assert(now);
                NSLog(@"%@ <%@> [%@] bases=%@", [m objectForKey:@"name"], [m objectForKey:@"email"], [m objectForKey:@"message"],
                    WQTermBases([m objectForKey:@"diff"]));
            }
            assert([now rangeOfString:@"twenty"].length && [now rangeOfString:@"thirty"].length);
        }
        NSLog(@"PASS");
    }
    return 0;
}
