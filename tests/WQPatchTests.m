#import "../WQPatch.h"
#include <assert.h>

static NSString *Apply(NSString *text, NSString *patch)
{
    NSString *problem = nil;
    NSArray *files = WQPatchParse(patch, &problem);
    return files ? WQPatchApply(text, [files objectAtIndex:0], &problem) : nil;
}

static BOOL Refused(NSString *patch)
{
    NSString *problem = nil;
    return !WQPatchParse(patch, &problem) && problem;
}

#define HEAD @"--- a/f\n+++ b/f\n"

int main(void)
{
    @autoreleasepool {
        NSString *change = HEAD @"@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n";
        assert([Apply(@"a\nb\nc\n", change) isEqualToString:@"a\nB\nc\n"]);
        assert([Apply(@"x\ny\na\nb\nc\n", change) isEqualToString:@"x\ny\na\nB\nc\n"]); // moved
        assert(!Apply(@"a\nz\nc\n", change));                                        // does not match
        assert(!Apply(@"q\na\nb\nc\na\nb\nc\n", change));                            // two places
        assert(!Apply(@"a\nb\nc", change));                                          // newline differs
        assert([Apply(@"a", HEAD @"@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+b\n") isEqualToString:@"b\n"]);
        assert([Apply(@"a\r\n", HEAD @"@@ -1 +1 @@\n-a\r\n+b\r\n") isEqualToString:@"b\r\n"]);
        assert([Apply(@"", @"--- /dev/null\n+++ b/n\n@@ -0,0 +1 @@\n+hi\n") isEqualToString:@"hi\n"]);
        assert(Refused(@"hello"));
        assert(Refused(HEAD @"@@ -1,3 +1,3 @@\n a\n"));
        assert(Refused(@"--- a/../x\n+++ b/../x\n@@ -1 +1 @@\n-a\n+b\n"));
        assert(Refused(@"--- a/.git/config\n+++ b/.git/config\n@@ -1 +1 @@\n-a\n+b\n"));
        assert(Refused(@"diff --git a/l b/l\nnew file mode 120000\n--- /dev/null\n+++ b/l\n@@ -0,0 +1 @@\n+/etc\n"));
        assert(Refused(@"diff --git a/p b/p\nGIT binary patch\n"));
        NSString *problem = nil;
        NSArray *files = WQPatchParse(@"diff --git a/o b/n\nsimilarity index 100%\nrename from o\nrename to n\n"
            @"diff --git a/e b/e\nnew file mode 100644\n-- \n2.43.0\n", &problem);
        assert(files.count == 2);
        assert([[[files objectAtIndex:0] objectForKey:@"new"] isEqualToString:@"n"]);
        assert(![[files objectAtIndex:1] objectForKey:@"old"]);
        NSDictionary *paths = WQImportPaths([NSArray arrayWithObjects:@"top/a", @"top/.git/x", @"top/.env", @"top/d/b", nil]);
        assert(paths.count == 2 && [[paths objectForKey:@"d/b"] isEqualToString:@"top/d/b"]);
        assert([WQImportPaths([NSArray arrayWithObjects:@".github/w.yml", nil]) objectForKey:@".github/w.yml"]);
        assert([WQImportPaths([NSArray arrayWithObjects:@"a/x", @"b", nil]) objectForKey:@"a/x"]);
        puts("WQPatchTests: PASS");
    }
    return 0;
}
