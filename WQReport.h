//
//  WQReport.h
//  WQ Files
//
//  The text behind "Copy for Claude": build failures and refused patches.
//  Secrets are blanked and long parts cut. Foundation only, for the host tests.
//
#import <Foundation/Foundation.h>

static inline NSString *WQReportRedact(NSString *text)
{
    if (!text) return nil;
    NSArray *rules = [NSArray arrayWithObjects:
        @"-----BEGIN [A-Z ]*PRIVATE KEY-----[\\s\\S]*?(-----END [A-Z ]*PRIVATE KEY-----|\\z)", @"[redacted key]",
        @"\\b(gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16}|xox[abprs]-[A-Za-z0-9-]{10,})", @"[redacted]",
        @"\\beyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]+", @"[redacted]",
        @"(?i)(authorization[\"']?\\s*[:=]\\s*)[^\\r\\n]+", @"$1[redacted]",
        @"(?i)\\b(bearer\\s+)[A-Za-z0-9._~+/=-]{8,}", @"$1[redacted]",
        @"(?i)((password|passwd|secret|token|api[_-]?key)[A-Za-z0-9_]*[\"']?\\s*[:=]\\s*@?[\"']?)(?!\\[[A-Za-z_]\\w* |[A-Za-z_]\\w*\\(|(?:nil|NULL)\\b)[^\\s\"',;]{4,}", @"$1[redacted]",
        @"(://)[^/\\s:@]+:[^/\\s@]+@", @"$1[redacted]@", nil];
    for (NSUInteger i = 0; i < rules.count; i += 2) {
        NSRegularExpression *rule = [NSRegularExpression regularExpressionWithPattern:[rules objectAtIndex:i] options:0 error:NULL];
        text = [rule stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length)
                                         withTemplate:[rules objectAtIndex:i + 1]];
    }
    return text;
}

// Writes, then reads back: the pasteboard reports no error of its own.
static inline BOOL WQReportCopy(id pasteboard, NSString *text)
{
    [pasteboard setValue:text forKey:@"string"];
    return [[pasteboard valueForKey:@"string"] isEqual:text];
}

// Keeps the start and, mostly, the end: that is where a build log fails.
static inline NSString *WQReportBound(NSString *text, NSUInteger most)
{
    if (text.length <= most) return text;
    NSUInteger head = most / 4, tail = most - head;
    return [NSString stringWithFormat:@"%@\n[... %lu characters left out ...]\n%@", [text substringToIndex:head],
        (unsigned long)(text.length - most), [text substringFromIndex:text.length - tail]];
}

static inline NSString *WQReportValue(id value)
{
    NSString *text = [value isKindOfClass:[NSString class]] ? value
        : [value isKindOfClass:[NSNumber class]] ? [value stringValue] : nil;
    return text.length ? text : @"(not available)";
}

// Keys: repo, branch, commit, run, job, step, files (array of strings), errors.
static inline NSString *WQReportBuild(NSDictionary *info)
{
    NSArray *files = [info objectForKey:@"files"];
    NSString *list = @"(not available)";
    if (files.count) {
        NSUInteger shown = MIN(files.count, (NSUInteger)100);
        list = [[files subarrayWithRange:NSMakeRange(0, shown)] componentsJoinedByString:@"\n"];
        if (files.count > shown) list = [list stringByAppendingFormat:@"\n(%lu more)", (unsigned long)(files.count - shown)];
    }
    return WQReportRedact([NSString stringWithFormat:
        @"The build failed. Please find the cause and fix it.\n\nRepository: %@\nBranch: %@\nCommit: %@\nRun: %@\nFailed job: %@\nFailed step: %@\n\n"
        @"Files changed in this commit:\n%@\n\nBuild errors:\n%@\n",
        WQReportValue([info objectForKey:@"repo"]), WQReportValue([info objectForKey:@"branch"]),
        WQReportValue([info objectForKey:@"commit"]), WQReportValue([info objectForKey:@"run"]),
        WQReportValue([info objectForKey:@"job"]), WQReportValue([info objectForKey:@"step"]), list,
        WQReportValue(WQReportBound(WQReportRedact([info objectForKey:@"errors"]), 20000))]);
}

static inline BOOL WQReportPrivatePath(NSString *path)
{
    NSString *name = path.lastPathComponent.lowercaseString;
    return [name hasPrefix:@".env"] || [name hasPrefix:@"id_rsa"] || [name hasPrefix:@"id_ed25519"]
        || [[NSArray arrayWithObjects:@"pem", @"key", @"p12", @"pfx", @"mobileprovision", nil] containsObject:name.pathExtension];
}

static inline NSString *WQReportWindow(NSArray *lines, NSInteger at)
{
    NSMutableString *out = [NSMutableString string];
    for (NSInteger i = MAX((NSInteger)0, at - 8); i < MIN((NSInteger)lines.count, at + 20); i++) {
        NSString *line = [lines objectAtIndex:(NSUInteger)i];
        if (line.length > 300) line = [[line substringToIndex:300] stringByAppendingString:@" [cut]"];
        [out appendFormat:@"%ld: %@\n", (long)i + 1, line];
    }
    return out;
}

// What the failed change expected, and what the file really holds near there.
// lines is the file now; wanted the change's old lines; start its stated line or 0.
static inline NSString *WQReportContext(NSString *path, NSArray *lines, NSArray *wanted, NSInteger start)
{
    if (WQReportPrivatePath(path))
        return [NSString stringWithFormat:@"File: %@\n(contents left out: this may hold secrets)\n", path];
    NSCharacterSet *space = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSMutableString *out = [NSMutableString stringWithFormat:@"File: %@ (%lu lines now)\n\nThe patch expected:\n%@\n",
        path, (unsigned long)lines.count,
        wanted.count ? WQReportBound([wanted componentsJoinedByString:@"\n"], 3000) : @"(no existing lines)"];
    // The first expected line with some substance that the file still has.
    NSInteger at = -1;
    for (NSString *one in wanted) {
        NSString *want = [one stringByTrimmingCharactersInSet:space];
        if (want.length < 4) continue;
        for (NSUInteger i = 0; i < lines.count && at < 0; i++)
            if ([[[lines objectAtIndex:i] stringByTrimmingCharactersInSet:space] isEqualToString:want]) at = (NSInteger)i;
        if (at >= 0) break;
    }
    if (at >= 0) [out appendFormat:@"\nThe file now, around the first expected line found:\n%@", WQReportWindow(lines, at)];
    else if (start > 0 && start <= (NSInteger)lines.count)
        [out appendFormat:@"\nNone of those lines were found. The file now, at line %ld named by the patch:\n%@",
            (long)start, WQReportWindow(lines, start - 1)];
    else [out appendString:@"\nNone of those lines were found in the file.\n"];
    return out;
}

static inline NSString *WQReportRejected(NSString *repo, NSString *branch, NSString *commit, NSString *name,
                                         NSString *reason, NSString *context)
{
    NSString *report = WQReportRedact([NSString stringWithFormat:
        @"A patch was refused. Please make it again against the file as it is now.\n\n"
        @"Repository: %@\nBranch: %@\nCommit: %@\nPatch: %@\n\nReason: %@\n\n%@\n",
        WQReportValue(repo), WQReportValue(branch), WQReportValue(commit), WQReportValue(name), WQReportValue(reason),
        context.length ? WQReportBound(WQReportRedact(context), 12000) : @"File and line context: (not available)"]);
    if ([report rangeOfString:@"[redacted"].location == NSNotFound) return report;
    return [report stringByAppendingString:@"\nText marked [redacted] was hidden here and is not what the file holds.\n"];
}

static inline NSString *WQReportConflict(NSString *repo, NSString *source, NSString *sourceCommit,
                                         NSString *target, NSString *targetCommit, NSString *reason, NSArray *paths)
{
    NSString *list = @"(not available)";
    if (paths.count) {
        NSUInteger shown = MIN(paths.count, (NSUInteger)100);
        list = [[paths subarrayWithRange:NSMakeRange(0, shown)] componentsJoinedByString:@"\n"];
        if (paths.count > shown) list = [list stringByAppendingFormat:@"\n(%lu more)", (unsigned long)(paths.count - shown)];
    }
    return WQReportRedact([NSString stringWithFormat:
        @"A branch could not be merged cleanly. Please update it to fit the target.\n\n"
        @"Repository: %@\nSource branch: %@\nSource commit: %@\nTarget branch: %@\nTarget commit: %@\n\nReason: %@\n\n"
        @"Files changed on both branches:\n%@\n",
        WQReportValue(repo), WQReportValue(source), WQReportValue(sourceCommit), WQReportValue(target),
        WQReportValue(targetCommit), WQReportValue(reason), list]);
}
