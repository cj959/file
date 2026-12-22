//
//  WQRemoteSafety.h
//  WQ Files
//
//  Input checks and key storage for remote control. Foundation and Security
//  only, so the host tests can run them.
//
#import <Foundation/Foundation.h>
#import <Security/Security.h>

static inline BOOL WQOnlyCharacters(NSString *text, NSString *allowed)
{
    NSCharacterSet *others = [NSCharacterSet characterSetWithCharactersInString:allowed].invertedSet;
    return text.length && [text rangeOfCharacterFromSet:others].location == NSNotFound;
}

#define WQ_ALNUM @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"

static inline BOOL WQGHGoodRepo(NSString *repo)
{
    NSArray<NSString *> *parts = [repo componentsSeparatedByString:@"/"];
    if (parts.count != 2) return NO;
    NSString *owner = parts[0], *name = parts[1];
    return owner.length <= 100 && name.length <= 100
        && WQOnlyCharacters(owner, [WQ_ALNUM stringByAppendingString:@"-_"])
        && WQOnlyCharacters(name, [WQ_ALNUM stringByAppendingString:@"-_."])
        && ![name isEqualToString:@"."] && ![name isEqualToString:@".."];
}

// The rules of git check-ref-format, for a branch name.
static inline BOOL WQGHGoodBranch(NSString *branch)
{
    if (!branch.length || branch.length > 255 || [branch isEqualToString:@"@"]) return NO;
    if ([branch hasPrefix:@"-"] || [branch hasSuffix:@"."]) return NO;
    if ([branch rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return NO;
    if ([branch rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) return NO;
    if ([branch rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"~^:?*[\\"]].location != NSNotFound) return NO;
    if ([branch containsString:@".."] || [branch containsString:@"@{"]) return NO;
    for (NSString *part in [branch componentsSeparatedByString:@"/"])
        if (!part.length || [part hasPrefix:@"."] || [part hasSuffix:@".lock"]) return NO;
    return YES;
}

// "owner/name@branch" -> @[repo, branch], or nil. The last "@" separates.
static inline NSArray<NSString *> *WQRemoteRepoBranch(NSString *repoBranch)
{
    NSRange at = [repoBranch rangeOfString:@"@" options:NSBackwardsSearch];
    if (!repoBranch || at.location == NSNotFound) return nil;
    NSString *repo = [repoBranch substringToIndex:at.location], *branch = [repoBranch substringFromIndex:at.location + 1];
    return WQGHGoodRepo(repo) && WQGHGoodBranch(branch) ? @[repo, branch] : nil;
}

// One URL path segment or query value: everything but unreserved characters is encoded.
static inline NSString *WQURLValue(NSString *text)
{
    NSCharacterSet *plain = [NSCharacterSet characterSetWithCharactersInString:[WQ_ALNUM stringByAppendingString:@"-._~"]];
    return [text stringByAddingPercentEncodingWithAllowedCharacters:plain] ?: @"";
}

// A slash-separated path, encoded segment by segment.
static inline NSString *WQURLSegments(NSString *path)
{
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *part in [path componentsSeparatedByString:@"/"]) [parts addObject:WQURLValue(part)];
    return [parts componentsJoinedByString:@"/"];
}

// Only these may be sent the GitHub token.
static inline BOOL WQGHTrustedURL(NSURL *url)
{
    return [url.scheme.lowercaseString isEqualToString:@"https"] && [url.host.lowercaseString isEqualToString:@"api.github.com"]
        && !url.port && !url.user && !url.password;
}

#pragma mark - Keys

typedef struct {
    OSStatus (*copy)(CFDictionaryRef, CFTypeRef *);
    OSStatus (*add)(CFDictionaryRef, CFTypeRef *);
    OSStatus (*update)(CFDictionaryRef, CFDictionaryRef);
} WQKeychain;

static inline NSDictionary *WQRemoteKeyQuery(NSString *name)
{
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"wqfiles.remote", (__bridge id)kSecAttrAccount: name};
}

// Stores or replaces in place, so a failure keeps the previous key.
// AfterFirstUnlock: the server keeps polling while the phone is locked.
static inline OSStatus WQRemoteStoreKey(WQKeychain chain, NSString *key, NSString *name)
{
    NSDictionary *value = @{(__bridge id)kSecValueData: [key dataUsingEncoding:NSUTF8StringEncoding],
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly};
    OSStatus status = chain.update((__bridge CFDictionaryRef)WQRemoteKeyQuery(name), (__bridge CFDictionaryRef)value);
    if (status != errSecItemNotFound) return status;
    NSMutableDictionary *item = [WQRemoteKeyQuery(name) mutableCopy];
    [item addEntriesFromDictionary:value];
    return chain.add((__bridge CFDictionaryRef)item, NULL);
}

static inline NSString *WQRemoteNewKey(void)
{
    return [[NSUUID.UUID.UUIDString stringByAppendingString:NSUUID.UUID.UUIDString]
        stringByReplacingOccurrencesOfString:@"-" withString:@""];
}

// The key, creating it on first use. nil when secure storage cannot be read or
// written: nothing is then replaced and nothing is kept anywhere weaker.
// A key an older version left in preferences moves to the Keychain.
static inline NSString *WQRemoteLoadKey(WQKeychain chain, NSUserDefaults *defaults, NSString *name, OSStatus *failure)
{
    NSMutableDictionary *query = [WQRemoteKeyQuery(name) mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    OSStatus status = chain.copy((__bridge CFDictionaryRef)query, &result);
    NSString *key = nil;
    if (status == errSecSuccess) {
        key = [[NSString alloc] initWithData:CFBridgingRelease(result) encoding:NSUTF8StringEncoding];
        if (key.length) [defaults removeObjectForKey:name];
        else status = errSecDecode;
    } else if (status == errSecItemNotFound) {
        key = [defaults stringForKey:name] ?: WQRemoteNewKey();
        status = WQRemoteStoreKey(chain, key, name);
        if (status == errSecSuccess) [defaults removeObjectForKey:name];
    }
    if (failure) *failure = status;
    return status == errSecSuccess ? key : nil;
}
