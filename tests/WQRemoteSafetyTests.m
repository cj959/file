#import "../WQRemoteSafety.h"
#include <assert.h>

static NSData *gItem;
static OSStatus gCopyStatus, gWriteStatus;

static OSStatus FakeCopy(CFDictionaryRef __unused q, CFTypeRef *out)
{
    if (gCopyStatus) return gCopyStatus;
    if (!gItem) return errSecItemNotFound;
    *out = CFBridgingRetain(gItem);
    return errSecSuccess;
}
static OSStatus FakeAdd(CFDictionaryRef item, CFTypeRef *__unused out)
{
    if (gWriteStatus) return gWriteStatus;
    gItem = ((__bridge NSDictionary *)item)[(__bridge id)kSecValueData];
    return errSecSuccess;
}
static OSStatus FakeUpdate(CFDictionaryRef __unused q, CFDictionaryRef value)
{
    if (gWriteStatus) return gWriteStatus;
    if (!gItem) return errSecItemNotFound;
    gItem = ((__bridge NSDictionary *)value)[(__bridge id)kSecValueData];
    return errSecSuccess;
}

int main(void)
{
    @autoreleasepool {
        assert(WQRemoteRepoBranch(@"cj959/file@main"));
        assert(WQRemoteRepoBranch(@"o/r.x@feature/a-b#1%"));
        assert(WQRemoteRepoBranch(@"o/r@\u00e9t\u00e9"));
        for (NSString *bad in @[@"o/r", @"o@main", @"o/r/s@main", @"../r@main", @"o/..@main", @"o/r?x@main", @"o/r#@main",
                @"o/r%2f@main", @"o\\x/r@main", @"o//r@main", @"\u00f6/r@main", @"o/r@", @"o/r@a?b", @"o/r@a\\b", @"o/r@a..b",
                @"o/r@a//b", @"o/r@/a", @"o/r@a/", @"o/r@.a", @"o/r@a/..", @"o/r@a.lock", @"o/r@a b", @"o/r@a\nb",
                @"o/r@-a", @"o/r@a.", @"o/r@a:b"])
            assert(!WQRemoteRepoBranch(bad));
        assert([WQURLSegments(@"a b/c?d#e%2f&f") isEqualToString:@"a%20b/c%3Fd%23e%252f%26f"]);
        assert([WQURLValue(@"x&ref=y/z+") isEqualToString:@"x%26ref%3Dy%2Fz%2B"]);
        assert(WQGHTrustedURL([NSURL URLWithString:@"https://api.github.com/repos/a/b"]));
        for (NSString *bad in @[@"http://api.github.com/", @"https://api.github.com.evil.test/", @"https://evil.test/",
                @"https://api.github.com:8443/", @"https://u@api.github.com/"])
            assert(!WQGHTrustedURL([NSURL URLWithString:bad]));

        WQKeychain chain = {FakeCopy, FakeAdd, FakeUpdate};
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:@"wq.tests.remote"];
        [defaults removeObjectForKey:@"k"];
        OSStatus why = 0;
        // Write failure: no key, no plaintext copy; a legacy value stays for a later try.
        gWriteStatus = errSecNotAvailable;
        assert(!WQRemoteLoadKey(chain, defaults, @"k", &why) && why == errSecNotAvailable);
        assert(![defaults stringForKey:@"k"]);
        [defaults setObject:@"legacy" forKey:@"k"];
        assert(!WQRemoteLoadKey(chain, defaults, @"k", &why));
        assert([[defaults stringForKey:@"k"] isEqualToString:@"legacy"]);
        // Migration.
        gWriteStatus = errSecSuccess;
        assert([WQRemoteLoadKey(chain, defaults, @"k", &why) isEqualToString:@"legacy"]);
        assert(![defaults stringForKey:@"k"] && gItem);
        // Locked: nothing is generated or replaced.
        NSData *kept = gItem;
        gCopyStatus = errSecInteractionNotAllowed;
        assert(!WQRemoteLoadKey(chain, defaults, @"k", &why) && why == errSecInteractionNotAllowed && gItem == kept);
        gCopyStatus = errSecSuccess;
        // Rotation, and a failed rotation keeps the old key.
        assert(WQRemoteStoreKey(chain, @"new", @"k") == errSecSuccess);
        assert([WQRemoteLoadKey(chain, defaults, @"k", NULL) isEqualToString:@"new"]);
        gWriteStatus = errSecNotAvailable;
        assert(WQRemoteStoreKey(chain, @"newer", @"k") != errSecSuccess);
        assert([WQRemoteLoadKey(chain, defaults, @"k", NULL) isEqualToString:@"new"]);
        [defaults removeObjectForKey:@"k"];
        puts("WQRemoteSafetyTests: PASS");
    }
    return 0;
}
