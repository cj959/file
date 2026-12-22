//
//  WQPatch.h
//  WQ Files
//
//  Reads a unified diff (git diff, git format-patch or diff -u) and applies it
//  to text. Strict: anything it does not fully understand, or that does not
//  match, is refused. Foundation only, so the host tests can run it.
//
#import <Foundation/Foundation.h>

// One file section is a dictionary:
//   old, new  path strings; old is absent for a new file, new for a deleted one
//   mode      the new file mode, when the patch states one
//   hunks     array of {start, old (lines), new (lines), oldOpen, newOpen}
//             "Open" means that side ends without a newline.

// Splits on "\n" only, character by character.
static inline NSArray *WQPatchLines(NSString *text)
{
    NSMutableArray *lines = [NSMutableArray array];
    NSUInteger from = 0, length = text.length;
    for (NSUInteger i = 0; i < length; i++)
        if ([text characterAtIndex:i] == '\n') {
            [lines addObject:[text substringWithRange:NSMakeRange(from, i - from)]];
            from = i + 1;
        }
    if (from < length) [lines addObject:[text substringFromIndex:from]];
    return lines;
}

static inline BOOL WQPatchStarts(NSString *line, NSString *prefix)
{
    return line.length >= prefix.length
        && [[line substringToIndex:prefix.length] isEqualToString:prefix];
}

static inline BOOL WQPatchGoodPath(NSString *path)
{
    if (!path.length || [path characterAtIndex:0] == '"') return NO;
    if ([path rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) return NO;
    for (NSString *part in [path componentsSeparatedByString:@"/"])
        if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]
            || [part caseInsensitiveCompare:@".git"] == NSOrderedSame) return NO;
    return YES;
}

// The path of a "--- " or "+++ " line: nil for /dev/null.
static inline NSString *WQPatchSide(NSString *line)
{
    NSString *path = [line substringFromIndex:4];
    NSRange tab = [path rangeOfString:@"\t"];
    if (tab.location != NSNotFound) path = [path substringToIndex:tab.location];
    if ([path hasSuffix:@"\r"]) path = [path substringToIndex:path.length - 1];
    if ([path isEqualToString:@"/dev/null"]) return nil;
    if (WQPatchStarts(path, @"a/") || WQPatchStarts(path, @"b/")) path = [path substringFromIndex:2];
    return path;
}

// "-12,3" or "+4" -> start and count.
static inline BOOL WQPatchRange(NSString *word, unichar sign, NSInteger *start, NSInteger *count)
{
    if (word.length < 2 || [word characterAtIndex:0] != sign) return NO;
    NSArray *parts = [[word substringFromIndex:1] componentsSeparatedByString:@","];
    if (parts.count > 2) return NO;
    NSCharacterSet *others = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
    for (NSString *part in parts)
        if (!part.length || part.length > 7 || [part rangeOfCharacterFromSet:others].location != NSNotFound) return NO;
    *start = [[parts objectAtIndex:0] integerValue];
    *count = parts.count == 2 ? [[parts objectAtIndex:1] integerValue] : 1;
    return YES;
}

static inline NSArray *WQPatchFail(NSString **problem, NSString *text)
{
    if (problem) *problem = text;
    return nil;
}

// nil with *problem set when the patch cannot be used.
static inline NSArray *WQPatchParse(NSString *patch, NSString **problem)
{
    NSMutableArray *files = [NSMutableArray array];
    NSArray *lines = WQPatchLines(patch);
    NSMutableDictionary *file = nil;
    BOOL named = NO; // the current section already has its --- / +++ pair
    NSUInteger i = 0, count = lines.count;
    while (i < count) {
        NSString *line = [lines objectAtIndex:i];
        if (WQPatchStarts(line, @"diff --git ")) {
            file = [NSMutableDictionary dictionaryWithObject:[NSMutableArray array] forKey:@"hunks"];
            [file setObject:line forKey:@"header"];
            [files addObject:file];
            named = NO;
        } else if (WQPatchStarts(line, @"GIT binary patch") || WQPatchStarts(line, @"Binary files ")) {
            return WQPatchFail(problem, @"Binary changes are not supported.");
        } else if (file && !named && (WQPatchStarts(line, @"new file mode ") || WQPatchStarts(line, @"new mode ")
                || WQPatchStarts(line, @"deleted file mode "))) {
            NSString *mode = [[line componentsSeparatedByString:@" "] lastObject];
            if (![mode isEqualToString:@"100644"] && ![mode isEqualToString:@"100755"])
                return WQPatchFail(problem, @"Links and submodules are not supported.");
            if (WQPatchStarts(line, @"deleted")) [file setObject:@"1" forKey:@"gone"];
            else {
                [file setObject:mode forKey:@"mode"];
                if (WQPatchStarts(line, @"new file")) [file setObject:@"1" forKey:@"added"];
            }
        } else if (file && !named && WQPatchStarts(line, @"rename from ")) {
            [file setObject:[line substringFromIndex:12] forKey:@"old"];
        } else if (file && !named && WQPatchStarts(line, @"rename to ")) {
            [file setObject:[line substringFromIndex:10] forKey:@"new"];
        } else if (file && !named && WQPatchStarts(line, @"copy ")) {
            return WQPatchFail(problem, @"Copies are not supported.");
        } else if (WQPatchStarts(line, @"--- ") && i + 1 < count && WQPatchStarts([lines objectAtIndex:i + 1], @"+++ ")) {
            if (!file || named) { // plain diff -u
                file = [NSMutableDictionary dictionaryWithObject:[NSMutableArray array] forKey:@"hunks"];
                [files addObject:file];
            }
            named = YES;
            NSString *old = WQPatchSide(line), *new_ = WQPatchSide([lines objectAtIndex:i + 1]);
            if (!old && !new_) return WQPatchFail(problem, @"A file section names no file.");
            if (old) [file setObject:old forKey:@"old"]; else [file setObject:@"1" forKey:@"added"];
            if (new_) [file setObject:new_ forKey:@"new"]; else [file setObject:@"1" forKey:@"gone"];
            i += 2;
            continue;
        } else if (WQPatchStarts(line, @"@@ ")) {
            NSArray *words = [line componentsSeparatedByString:@" "];
            NSInteger oldStart, oldLeft, newStart, newLeft;
            if (!named || words.count < 4 || ![[words objectAtIndex:3] isEqualToString:@"@@"]
                || !WQPatchRange([words objectAtIndex:1], '-', &oldStart, &oldLeft)
                || !WQPatchRange([words objectAtIndex:2], '+', &newStart, &newLeft))
                return WQPatchFail(problem, @"A change block has a bad header.");
            NSMutableArray *before = [NSMutableArray array], *after = [NSMutableArray array];
            BOOL oldOpen = NO, newOpen = NO;
            unichar last = 0;
            i++;
            while (i < count) {
                NSString *row = [lines objectAtIndex:i];
                unichar mark = row.length ? [row characterAtIndex:0] : 0;
                if (mark == '\\') {
                    if (!last) return WQPatchFail(problem, @"A change block is damaged.");
                    if (last != '+') oldOpen = YES;
                    if (last != '-') newOpen = YES;
                    i++;
                    continue;
                }
                if (oldLeft <= 0 && newLeft <= 0) break;
                if (mark != ' ' && mark != '+' && mark != '-') return WQPatchFail(problem, @"A change block is cut short or damaged.");
                NSString *body = [row substringFromIndex:1];
                if (mark != '+') { [before addObject:body]; oldLeft--; }
                if (mark != '-') { [after addObject:body]; newLeft--; }
                last = mark;
                i++;
            }
            if (oldLeft || newLeft) return WQPatchFail(problem, @"A change block is cut short or damaged.");
            [[file objectForKey:@"hunks"] addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                [NSNumber numberWithInteger:oldStart], @"start", before, @"old", after, @"new",
                [NSNumber numberWithBool:oldOpen], @"oldOpen", [NSNumber numberWithBool:newOpen], @"newOpen", nil]];
            continue;
        }
        i++;
    }
    for (NSMutableDictionary *each in files) {
        // A section with no ---/+++ pair: an empty file, a mode change or a plain rename.
        NSString *header = [each objectForKey:@"header"];
        if (header && ![each objectForKey:@"old"] && ![each objectForKey:@"new"]) {
            // "diff --git a/P b/P": both names are the same here.
            NSString *rest = [header substringFromIndex:11];
            NSUInteger half = rest.length / 2;
            if (rest.length < 5 || rest.length % 2 == 0 || !WQPatchStarts(rest, @"a/")
                || !WQPatchStarts([rest substringFromIndex:half + 1], @"b/")
                || ![[rest substringWithRange:NSMakeRange(2, half - 2)] isEqualToString:[rest substringFromIndex:half + 3]])
                return WQPatchFail(problem, @"A file name could not be read.");
            NSString *path = [rest substringFromIndex:half + 3];
            [each setObject:path forKey:@"old"];
            [each setObject:path forKey:@"new"];
        }
        if ([each objectForKey:@"added"]) [each removeObjectForKey:@"old"];
        if ([each objectForKey:@"gone"]) [each removeObjectForKey:@"new"];
        NSString *old = [each objectForKey:@"old"], *new_ = [each objectForKey:@"new"];
        if ((!old && !new_) || (old && !WQPatchGoodPath(old)) || (new_ && !WQPatchGoodPath(new_)))
            return WQPatchFail(problem, @"The patch has an unsafe or unreadable file name.");
    }
    if (!files.count) return WQPatchFail(problem, @"This file has no changes in it.");
    return files;
}

static inline BOOL WQPatchMatches(NSArray *lines, NSArray *wanted, NSInteger at)
{
    if (at < 0 || at + (NSInteger)wanted.count > (NSInteger)lines.count) return NO;
    for (NSUInteger i = 0; i < wanted.count; i++)
        if (![[lines objectAtIndex:(NSUInteger)at + i] isEqualToString:[wanted objectAtIndex:i]]) return NO;
    return YES;
}

// The text after the section's change blocks, or nil if any does not match.
// A block may have moved, but then exactly one place must fit it.
static inline NSString *WQPatchApply(NSString *text, NSDictionary *file, NSString **problem)
{
    NSMutableArray *lines = [NSMutableArray arrayWithArray:WQPatchLines(text)];
    BOOL open = text.length && [text characterAtIndex:text.length - 1] != '\n';
    NSInteger shift = 0, floor = 0;
    for (NSDictionary *hunk in [file objectForKey:@"hunks"]) {
        NSArray *old = [hunk objectForKey:@"old"], *new_ = [hunk objectForKey:@"new"];
        NSInteger start = [[hunk objectForKey:@"start"] integerValue];
        // With no old lines, "start" is the line the new ones follow.
        NSInteger at = (old.count ? start - 1 : start) + shift;
        if (!old.count) {
            if (at < floor || at > (NSInteger)lines.count) at = -1;
        } else if (at < floor || !WQPatchMatches(lines, old, at)) {
            NSInteger found = -1, hits = 0;
            for (NSInteger i = floor; i + (NSInteger)old.count <= (NSInteger)lines.count && hits < 2; i++)
                if (WQPatchMatches(lines, old, i)) { found = i; hits++; }
            at = hits == 1 ? found : -1;
        }
        BOOL atEnd = at >= 0 && at + (NSInteger)old.count == (NSInteger)lines.count;
        BOOL oldOpen = [[hunk objectForKey:@"oldOpen"] boolValue], newOpen = [[hunk objectForKey:@"newOpen"] boolValue];
        // The final newline must be as the patch says it was.
        if (at < 0 || (oldOpen && !(atEnd && open)) || (atEnd && old.count && open && !oldOpen) || (newOpen && !atEnd)) {
            if (problem) *problem = [NSString stringWithFormat:@"The change at line %ld does not match the file.", (long)start];
            return nil;
        }
        [lines replaceObjectsInRange:NSMakeRange((NSUInteger)at, old.count) withObjectsFromArray:new_];
        if (atEnd) open = newOpen;
        shift = at - (old.count ? start - 1 : start) + (NSInteger)new_.count - (NSInteger)old.count;
        floor = at + (NSInteger)new_.count;
    }
    if (!lines.count) return @"";
    NSString *joined = [lines componentsJoinedByString:@"\n"];
    return open ? joined : [joined stringByAppendingString:@"\n"];
}

// Where each file of a ZIP goes: one folder wrapping everything is dropped, and
// repository internals and likely secrets are left out. path -> name in the ZIP.
static inline NSDictionary *WQImportPaths(NSArray *names)
{
    NSString *wrap = nil;
    BOOL wrapped = names.count > 0;
    for (NSString *name in names) {
        NSRange slash = [name rangeOfString:@"/"];
        NSString *top = slash.location == NSNotFound ? nil : [name substringToIndex:slash.location + 1];
        if (!top || (wrap && ![wrap isEqualToString:top])) { wrapped = NO; break; }
        wrap = top;
    }
    // .github is part of the repository, not a wrapper.
    if ([wrap isEqualToString:@".github/"]) wrapped = NO;
    NSMutableDictionary *paths = [NSMutableDictionary dictionary];
    for (NSString *name in names) {
        NSString *path = wrapped ? [name substringFromIndex:wrap.length] : name;
        BOOL skip = !WQPatchGoodPath(path);
        for (NSString *part in [path componentsSeparatedByString:@"/"])
            if ([part isEqualToString:@".DS_Store"] || [part isEqualToString:@"__MACOSX"]
                || WQPatchStarts(part, @".env") || WQPatchStarts(part, @".ghp")) skip = YES;
        if (!skip) [paths setObject:name forKey:path];
    }
    return paths;
}
