//
//  WQPatch.h
//  WQ Files
//
//  Reads a unified diff (git diff, git format-patch or diff -u), or search and
//  replace blocks (docs/claude-patches.md) or a "*** Begin Patch" envelope, and
//  applies it to text. Strict: anything it does not fully understand, or that does not
//  match, is refused. Foundation only, so the host tests can run it.
//
#import <Foundation/Foundation.h>
#import <zlib.h>

// One file section is a dictionary:
//   old, new  path strings; old is absent for a new file, new for a deleted one
//   mode      the new file mode, when the patch states one (100644, 100755,
//             120000 for a link, 160000 for a submodule)
//   binary    {delta, size, data (zlib)} from "git diff --binary"
//   newid     the start of the new blob name, from the "index" line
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

static inline BOOL WQPatchMode(NSString *mode)
{
    return [mode isEqualToString:@"100644"] || [mode isEqualToString:@"100755"]
        || [mode isEqualToString:@"120000"] || [mode isEqualToString:@"160000"];
}

// One line of git's base85, appended to out. NO if it is damaged.
static inline BOOL WQPatchDecode85(NSString *line, NSMutableData *out)
{
    static const char *digits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~";
    unichar first = [line characterAtIndex:0];
    NSUInteger bytes = first >= 'A' && first <= 'Z' ? (NSUInteger)(first - 'A' + 1)
        : first >= 'a' && first <= 'z' ? (NSUInteger)(first - 'a' + 27) : 0;
    if (!bytes || line.length != 1 + (bytes + 3) / 4 * 5) return NO;
    for (NSUInteger at = 1; bytes; at += 5) {
        unsigned long long word = 0;
        for (NSUInteger n = 0; n < 5; n++) {
            unichar c = [line characterAtIndex:at + n];
            const char *found = c && c < 128 ? strchr(digits, (int)c) : NULL;
            if (!found) return NO;
            word = word * 85 + (unsigned long long)(found - digits);
        }
        if (word > 0xFFFFFFFFULL) return NO;
        unsigned char four[4] = {(unsigned char)(word >> 24), (unsigned char)(word >> 16), (unsigned char)(word >> 8), (unsigned char)word};
        NSUInteger take = bytes < 4 ? bytes : 4;
        [out appendBytes:four length:take];
        bytes -= take;
    }
    return YES;
}

static inline NSString *WQPatchTrimEnd(NSString *line)
{
    NSUInteger end = line.length;
    NSCharacterSet *space = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    while (end && [space characterIsMember:[line characterAtIndex:end - 1]]) end--;
    return [line substringToIndex:end];
}

// A change block without line numbers: rows marked ' ', '+' or '-' from *index
// to the first other line. nil if it changes nothing or has no line to find.
static inline NSDictionary *WQPatchLoose(NSArray *lines, NSUInteger *index, NSString *anchor)
{
    NSMutableArray *before = [NSMutableArray array], *after = [NSMutableArray array];
    NSUInteger i = *index, blank = 0;
    BOOL changed = NO;
    for (; i < lines.count; i++) {
        NSString *row = [lines objectAtIndex:i];
        // An empty row is an empty context line, unless the block ends there.
        if (!WQPatchTrimEnd(row).length && (!row.length || [row characterAtIndex:0] == '\r')) { blank++; continue; }
        unichar mark = [row characterAtIndex:0];
        if ((mark != ' ' && mark != '+' && mark != '-') || [WQPatchTrimEnd(row) isEqualToString:@"--"]
            || (WQPatchStarts(row, @"--- ") && i + 1 < lines.count && WQPatchStarts([lines objectAtIndex:i + 1], @"+++ "))) break;
        for (; blank; blank--) { [before addObject:@""]; [after addObject:@""]; }
        if (mark != '+') [before addObject:[row substringFromIndex:1]];
        if (mark != '-') [after addObject:[row substringFromIndex:1]];
        if (mark != ' ') changed = YES;
    }
    *index = i;
    if (!changed || (!before.count && !anchor.length)) return nil;
    return [NSDictionary dictionaryWithObjectsAndKeys:@"1", @"search", before, @"old", after, @"new",
        anchor.length ? anchor : @"", @"anchor", nil];
}

// *** Begin Patch / Add File / Update File / Delete File / Move to / End Patch.
static inline NSArray *WQPatchEnvelope(NSArray *lines, NSString **problem)
{
    NSMutableArray *files = [NSMutableArray array];
    NSMutableDictionary *file = nil;
    BOOL inside = NO, ended = NO;
    NSUInteger i = 0;
    while (i < lines.count) {
        NSString *mark = WQPatchTrimEnd([lines objectAtIndex:i]);
        i++;
        if ([mark isEqualToString:@"*** Begin Patch"]) { inside = YES; ended = NO; file = nil; continue; }
        if (!inside) continue;
        if ([mark isEqualToString:@"*** End Patch"]) { inside = NO; ended = YES; continue; }
        if (WQPatchStarts(mark, @"*** Add File: ")) {
            NSString *path = [mark substringFromIndex:14];
            NSMutableArray *after = [NSMutableArray array];
            for (; i < lines.count && WQPatchStarts([lines objectAtIndex:i], @"+"); i++)
                [after addObject:[[lines objectAtIndex:i] substringFromIndex:1]];
            NSDictionary *hunk = [NSDictionary dictionaryWithObjectsAndKeys:@"1", @"search", [NSArray array], @"old", after, @"new", nil];
            file = [NSMutableDictionary dictionaryWithObjectsAndKeys:path, @"new", [NSMutableArray arrayWithObject:hunk], @"hunks", nil];
            [files addObject:file];
            file = nil;
        } else if (WQPatchStarts(mark, @"*** Delete File: ")) {
            [files addObject:[NSMutableDictionary dictionaryWithObjectsAndKeys:
                [mark substringFromIndex:17], @"old", [NSMutableArray array], @"hunks", nil]];
            file = nil;
        } else if (WQPatchStarts(mark, @"*** Update File: ")) {
            NSString *path = [mark substringFromIndex:17];
            file = [NSMutableDictionary dictionaryWithObjectsAndKeys:path, @"old", path, @"new", [NSMutableArray array], @"hunks", nil];
            [files addObject:file];
        } else if (file && WQPatchStarts(mark, @"*** Move to: ")) {
            [file setObject:[mark substringFromIndex:13] forKey:@"new"];
        } else if (!mark.length || [mark isEqualToString:@"*** End of File"]) {
            continue;
        } else if (file) {
            NSString *anchor = nil;
            if (WQPatchStarts(mark, @"@@")) anchor = [[mark substringFromIndex:2] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            else i--;
            NSUInteger from = i;
            NSDictionary *hunk = WQPatchLoose(lines, &i, anchor);
            if (!hunk) {
                // Several "@@" lines may narrow down one block.
                if (anchor && i == from) continue;
                return WQPatchFail(problem, @"A change block is damaged.");
            }
            [[file objectForKey:@"hunks"] addObject:hunk];
        } else {
            return WQPatchFail(problem, @"A change block is damaged.");
        }
    }
    // Without the last line the text may have been cut off.
    if (!ended) return WQPatchFail(problem, @"The patch is cut short: *** End Patch is missing.");
    if (!files.count) return WQPatchFail(problem, @"This file has no changes in it.");
    for (NSDictionary *each in files) {
        NSString *old = [each objectForKey:@"old"], *new_ = [each objectForKey:@"new"];
        if ((old && !WQPatchGoodPath(old)) || (new_ && !WQPatchGoodPath(new_)))
            return WQPatchFail(problem, @"The patch has an unsafe or unreadable file name.");
    }
    return files;
}

// Blocks that need no line numbers. Text around them is ignored.
//   === path
//   <<<<<<< SEARCH     (nothing to search for: a new file)
//   =======
//   >>>>>>> REPLACE
static inline NSArray *WQPatchBlocks(NSArray *lines, NSString **problem)
{
    NSMutableArray *files = [NSMutableArray array];
    NSMutableDictionary *byPath = [NSMutableDictionary dictionary];
    NSMutableArray *before = nil, *after = nil;
    NSString *path = nil;
    int state = 0; // 0 outside, 1 in SEARCH, 2 in REPLACE
    for (NSString *line in lines) {
        NSString *mark = WQPatchTrimEnd(line);
        if (state == 0) {
            if (WQPatchStarts(mark, @"=== ")) {
                path = [[mark substringFromIndex:4] stringByTrimmingCharactersInSet:
                    [NSCharacterSet characterSetWithCharactersInString:@" `*"]];
            } else if ([mark isEqualToString:@"<<<<<<< SEARCH"]) {
                if (!path || !WQPatchGoodPath(path)) return WQPatchFail(problem, @"A block needs a \"=== path\" line before it.");
                before = [NSMutableArray array];
                after = [NSMutableArray array];
                state = 1;
            }
        } else if (state == 1 && [mark isEqualToString:@"======="]) {
            state = 2;
        } else if (state == 2 && [mark isEqualToString:@">>>>>>> REPLACE"]) {
            NSMutableDictionary *file = [byPath objectForKey:path];
            if (!file) {
                file = [NSMutableDictionary dictionaryWithObjectsAndKeys:[NSMutableArray array], @"hunks", path, @"new", nil];
                if (before.count) [file setObject:path forKey:@"old"];
                [byPath setObject:file forKey:path];
                [files addObject:file];
            } else if (!before.count || ![file objectForKey:@"old"]) {
                return WQPatchFail(problem, [path stringByAppendingString:@": a new file takes one block only."]);
            }
            [[file objectForKey:@"hunks"] addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                @"1", @"search", before, @"old", after, @"new", nil]];
            state = 0;
        } else {
            [(state == 1 ? before : after) addObject:line];
        }
    }
    if (state) return WQPatchFail(problem, @"The last block is cut short.");
    if (!files.count) return WQPatchFail(problem, @"This file has no changes in it.");
    return files;
}

// nil with *problem set when the patch cannot be used.
static inline NSArray *WQPatchParse(NSString *patch, NSString **problem)
{
    NSMutableArray *files = [NSMutableArray array];
    NSArray *lines = WQPatchLines(patch);
    NSMutableDictionary *file = nil;
    BOOL named = NO; // the current section already has its --- / +++ pair
    for (NSString *line in lines) {
        NSString *mark = WQPatchTrimEnd(line);
        if ([mark isEqualToString:@"*** Begin Patch"]) return WQPatchEnvelope(lines, problem);
        if ([mark isEqualToString:@"<<<<<<< SEARCH"]) return WQPatchBlocks(lines, problem);
    }
    NSUInteger i = 0, count = lines.count;
    while (i < count) {
        NSString *line = [lines objectAtIndex:i];
        if (WQPatchStarts(line, @"diff --git ")) {
            file = [NSMutableDictionary dictionaryWithObject:[NSMutableArray array] forKey:@"hunks"];
            [file setObject:line forKey:@"header"];
            [files addObject:file];
            named = NO;
        } else if (WQPatchStarts(line, @"Binary files ")) {
            return WQPatchFail(problem, @"The patch holds no binary data. Make it with git diff --binary.");
        } else if (WQPatchStarts(line, @"GIT binary patch")) {
            // The first block makes the new file; the one after it undoes that.
            NSArray *head = i + 1 < count ? [WQPatchTrimEnd([lines objectAtIndex:i + 1]) componentsSeparatedByString:@" "] : nil;
            BOOL delta = head.count == 2 && [[head objectAtIndex:0] isEqualToString:@"delta"];
            if (!file || head.count != 2 || (!delta && ![[head objectAtIndex:0] isEqualToString:@"literal"]))
                return WQPatchFail(problem, @"A binary change is damaged.");
            NSMutableData *data = [NSMutableData data];
            for (i += 2; i < count && WQPatchTrimEnd([lines objectAtIndex:i]).length; i++)
                if (!WQPatchDecode85(WQPatchTrimEnd([lines objectAtIndex:i]), data))
                    return WQPatchFail(problem, @"A binary change is damaged.");
            // The empty line shows that the block is whole.
            if (i >= count || !data.length) return WQPatchFail(problem, @"A binary change is cut short.");
            [file setObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithBool:delta], @"delta",
                [NSNumber numberWithLongLong:[[head objectAtIndex:1] longLongValue]], @"size", data, @"data", nil] forKey:@"binary"];
        } else if (file && !named && WQPatchStarts(line, @"index ")) {
            NSArray *words = [line componentsSeparatedByString:@" "];
            NSArray *ids = [[words objectAtIndex:1] componentsSeparatedByString:@".."];
            if (ids.count == 2) [file setObject:WQPatchTrimEnd([ids objectAtIndex:1]) forKey:@"newid"];
        } else if (file && !named && (WQPatchStarts(line, @"new file mode ") || WQPatchStarts(line, @"new mode ")
                || WQPatchStarts(line, @"deleted file mode "))) {
            NSString *mode = [[line componentsSeparatedByString:@" "] lastObject];
            if (!WQPatchMode(mode)) return WQPatchFail(problem, @"The patch has an unknown file mode.");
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
        } else if (named && [WQPatchTrimEnd(line) isEqualToString:@"@@"]) {
            // A hand-written diff with no line numbers.
            i++;
            NSDictionary *hunk = WQPatchLoose(lines, &i, nil);
            if (!hunk) return WQPatchFail(problem, @"A change block is damaged.");
            [[file objectForKey:@"hunks"] addObject:hunk];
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

// Where the one match of wanted is: exact first, then ignoring spaces at line
// ends. -1 if there is none, -2 if there is more than one.
static inline NSInteger WQPatchFind(NSArray *lines, NSArray *wanted)
{
    for (int loose = 0; loose < 2; loose++) {
        NSInteger found = -1;
        for (NSInteger i = 0; i + (NSInteger)wanted.count <= (NSInteger)lines.count; i++) {
            NSUInteger n = 0;
            for (; n < wanted.count; n++) {
                NSString *have = [lines objectAtIndex:(NSUInteger)i + n], *want = [wanted objectAtIndex:n];
                if (loose) { have = WQPatchTrimEnd(have); want = WQPatchTrimEnd(want); }
                if (![have isEqualToString:want]) break;
            }
            if (n < wanted.count) continue;
            if (found >= 0) return -2;
            found = i;
        }
        if (found >= 0) return found;
    }
    return -1;
}

// The new bytes of a binary section. old is what the file holds now.
static inline NSData *WQPatchBinary(NSData *old, NSDictionary *binary, NSString **problem)
{
    long long size = [[binary objectForKey:@"size"] longLongValue];
    NSData *packed = [binary objectForKey:@"data"];
    const long long most = 100 * 1024 * 1024;
    if (problem) *problem = @"A binary change is damaged or over 100 MB.";
    if (size < 0 || size > most) return nil;
    NSMutableData *raw = [NSMutableData dataWithLength:(NSUInteger)size + 1];
    uLongf got = (uLongf)size + 1;
    if (uncompress(raw.mutableBytes, &got, packed.bytes, (uLong)packed.length) != Z_OK || got != (uLongf)size) return nil;
    [raw setLength:(NSUInteger)size];
    if (![[binary objectForKey:@"delta"] boolValue]) return raw;

    // A delta: both sizes, then "copy from old" and "insert these" steps.
    const unsigned char *p = raw.bytes, *end = p + raw.length, *from = old.bytes;
    unsigned long long sizes[2] = {0, 0};
    for (int n = 0; n < 2; n++) {
        int shift = 0;
        unsigned char c = 0x80;
        while (c & 0x80) {
            if (p >= end || shift > 35) return nil;
            c = *p++;
            sizes[n] |= (unsigned long long)(c & 0x7F) << shift;
            shift += 7;
        }
    }
    if (sizes[0] != old.length) {
        if (problem) *problem = @"The binary file in this branch is not the one the patch was made from.";
        return nil;
    }
    if (sizes[1] > (unsigned long long)most) return nil;
    NSMutableData *out = [NSMutableData data];
    while (p < end) {
        unsigned char op = *p++;
        if (op & 0x80) {
            unsigned long long at = 0, length = 0;
            for (int bit = 0; bit < 7; bit++) {
                if (!(op & (1 << bit))) continue;
                if (p >= end) return nil;
                if (bit < 4) at |= (unsigned long long)*p++ << (8 * bit);
                else length |= (unsigned long long)*p++ << (8 * (bit - 4));
            }
            if (!length) length = 0x10000;
            if (at + length > old.length || out.length + length > sizes[1]) return nil;
            [out appendBytes:from + at length:(NSUInteger)length];
        } else {
            if (!op || op > end - p || out.length + op > sizes[1]) return nil;
            [out appendBytes:p length:op];
            p += op;
        }
    }
    return out.length == sizes[1] ? out : nil;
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
        if ([hunk objectForKey:@"search"]) {
            NSString *anchor = [hunk objectForKey:@"anchor"];
            NSInteger at = old.count ? WQPatchFind(lines, old) : (lines.count ? -1 : 0);
            // Not one place by itself: take the first one after the "@@" line.
            if (anchor.length && (at == -2 || !old.count)) {
                NSString *want = [anchor stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                for (NSUInteger a = 0; a < lines.count; a++) {
                    if (![[[lines objectAtIndex:a] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] isEqualToString:want]) continue;
                    NSInteger after = (NSInteger)a + 1;
                    if (!old.count) { at = after; break; }
                    for (; after + (NSInteger)old.count <= (NSInteger)lines.count; after++)
                        if (WQPatchMatches(lines, old, after)) { at = after; break; }
                    break;
                }
            }
            if (at < 0) {
                if (problem) *problem = [NSString stringWithFormat:@"%@: %@",
                    at == -2 ? @"These lines are in the file more than once" : @"These lines are not in the file",
                    old.count ? [old objectAtIndex:0] : @"(empty search)"];
                return nil;
            }
            // A file with CRLF line ends keeps them.
            NSMutableArray *put = [NSMutableArray arrayWithArray:new_];
            if (old.count && [[lines objectAtIndex:(NSUInteger)at] hasSuffix:@"\r"])
                for (NSUInteger n = 0; n < put.count; n++)
                    if (![[put objectAtIndex:n] hasSuffix:@"\r"])
                        [put replaceObjectAtIndex:n withObject:[[put objectAtIndex:n] stringByAppendingString:@"\r"]];
            [lines replaceObjectsInRange:NSMakeRange((NSUInteger)at, old.count) withObjectsFromArray:put];
            continue;
        }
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
