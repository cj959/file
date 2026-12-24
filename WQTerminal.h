//
//  WQTerminal.h
//  WQ Files
//
//  Terminal parsing and 3-way merge. Foundation only, for the host tests.
//
#import <Foundation/Foundation.h>

// Words of a command line; quotes group words. nil if a quote is left open.
static inline NSArray *WQTermWords(NSString *line)
{
    NSMutableArray *words = [NSMutableArray array];
    NSMutableString *word = [NSMutableString string];
    unichar quote = 0;
    BOOL any = NO;
    for (NSUInteger i = 0; i < line.length; i++) {
        unichar c = [line characterAtIndex:i];
        if (quote ? c == quote : (c == '"' || c == '\'')) { quote = quote ? 0 : c; any = YES; }
        else if (!quote && (c == ' ' || c == '\t' || c == '\r')) {
            if (any || word.length) [words addObject:[NSString stringWithString:word]];
            [word setString:@""];
            any = NO;
        } else [word appendFormat:@"%C", c];
    }
    if (quote) return nil;
    if (any || word.length) [words addObject:[NSString stringWithString:word]];
    return words;
}

// The patches of a format-patch file (one or many), or the text itself.
static inline NSArray *WQTermMails(NSString *text)
{
    NSMutableArray *mails = [NSMutableArray array], *part = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        BOOL starts = [line hasPrefix:@"From "] && line.length > 46 && [line characterAtIndex:45] == ' ';
        if (starts && part.count) {
            [mails addObject:[[part componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]];
            [part removeAllObjects];
        }
        [part addObject:line];
    }
    NSString *last = [part componentsJoinedByString:@"\n"];
    [mails addObject:[last hasSuffix:@"\n"] ? last : [last stringByAppendingString:@"\n"]];
    return mails;
}

// "=?UTF-8?q?...?=" as git writes non-ASCII names and subjects.
static inline NSString *WQTermDecode(NSString *value)
{
    NSMutableString *out = [NSMutableString string];
    BOOL wasCoded = NO;
    for (NSString *word in [value componentsSeparatedByString:@" "]) {
        NSArray *p = [word componentsSeparatedByString:@"?"];
        NSString *plain = nil;
        if (p.count == 5 && [[p objectAtIndex:0] isEqualToString:@"="]) {
            NSString *body = [p objectAtIndex:3];
            if ([[[p objectAtIndex:2] lowercaseString] isEqualToString:@"b"]) {
                NSData *data = [[NSData alloc] initWithBase64EncodedString:body options:0];
                if (data) plain = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            } else {
                NSString *percent = [body stringByReplacingOccurrencesOfString:@"%" withString:@"%25"];
                percent = [percent stringByReplacingOccurrencesOfString:@"=" withString:@"%"];
                percent = [percent stringByReplacingOccurrencesOfString:@"_" withString:@"%20"];
                plain = [percent stringByRemovingPercentEncoding];
            }
        }
        if (out.length && !(plain && wasCoded)) [out appendString:@" "];
        [out appendString:plain ? plain : word];
        wasCoded = plain != nil;
    }
    return out;
}

// "name", "email", "date", "message" and "diff" of one mail. A bare diff has no message.
static inline NSDictionary *WQTermMail(NSString *mail)
{
    NSRange diff = [mail rangeOfString:@"\ndiff --git "];
    NSString *head = diff.location == NSNotFound ? mail : [mail substringToIndex:diff.location];
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithObject:
        diff.location == NSNotFound ? mail : [mail substringFromIndex:diff.location + 1] forKey:@"diff"];
    NSMutableString *subject = nil;
    NSMutableArray *body = nil;
    for (NSString *raw in [head componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw hasSuffix:@"\r"] ? [raw substringToIndex:raw.length - 1] : raw;
        if (body) {
            if ([line isEqualToString:@"---"]) break;
            [body addObject:line];
        } else if (!line.length && subject) body = [NSMutableArray array];
        else if (subject && [line hasPrefix:@" "]) [subject appendString:line];
        else if ([line hasPrefix:@"Subject: "]) subject = [NSMutableString stringWithString:[line substringFromIndex:9]];
        else if ([line hasPrefix:@"Date: "]) [out setObject:[line substringFromIndex:6] forKey:@"date"];
        else if ([line hasPrefix:@"From: "]) {
            NSRange open = [line rangeOfString:@"<" options:NSBackwardsSearch];
            if (open.location != NSNotFound && open.location >= 6 && [line hasSuffix:@">"]) {
                NSString *name = [[line substringWithRange:NSMakeRange(6, open.location - 6)]
                    stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" \""]];
                [out setObject:WQTermDecode(name) forKey:@"name"];
                [out setObject:[line substringWithRange:NSMakeRange(open.location + 1, line.length - open.location - 2)] forKey:@"email"];
            }
        }
    }
    if (subject) {
        NSString *title = WQTermDecode(subject);
        NSRange end = [title rangeOfString:@"] "];
        if ([title hasPrefix:@"[PATCH"] && end.location != NSNotFound) title = [title substringFromIndex:end.location + 2];
        NSString *rest = [[body componentsJoinedByString:@"\n"]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [out setObject:rest.length ? [NSString stringWithFormat:@"%@\n\n%@", title, rest] : title forKey:@"message"];
    }
    return out;
}

// path -> the abbreviated blob ID the diff was made from.
static inline NSDictionary *WQTermBases(NSString *diff)
{
    NSMutableDictionary *bases = [NSMutableDictionary dictionary];
    NSString *old = nil;
    for (NSString *line in [diff componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"diff --git "]) old = nil;
        else if ([line hasPrefix:@"index "]) old = [[[line substringFromIndex:6] componentsSeparatedByString:@".."] objectAtIndex:0];
        else if (old && [line hasPrefix:@"--- a/"]) [bases setObject:old forKey:[line substringFromIndex:6]];
    }
    return bases;
}

// For each line of base, its partner in other, or -1 (longest common subsequence).
static inline BOOL WQTermMatch(NSArray *base, NSArray *other, NSInteger *map)
{
    NSUInteger n = base.count, m = other.count, head = 0, tail = 0;
    for (NSUInteger i = 0; i < n; i++) map[i] = -1;
    while (head < n && head < m && [[base objectAtIndex:head] isEqual:[other objectAtIndex:head]]) { map[head] = (NSInteger)head; head++; }
    while (tail < n - head && tail < m - head && [[base objectAtIndex:n - 1 - tail] isEqual:[other objectAtIndex:m - 1 - tail]]) {
        map[n - 1 - tail] = (NSInteger)(m - 1 - tail);
        tail++;
    }
    NSUInteger rows = n - head - tail, cols = m - head - tail, wide = cols + 1;
    if ((unsigned long long)(rows + 1) * wide > 16000000ULL) return NO;
    uint32_t *len = calloc((rows + 1) * wide, sizeof(uint32_t));
    if (!len) return NO;
    for (NSUInteger i = rows; i-- > 0;)
        for (NSUInteger j = cols; j-- > 0;)
            len[i * wide + j] = [[base objectAtIndex:head + i] isEqual:[other objectAtIndex:head + j]] ? len[(i + 1) * wide + j + 1] + 1
                : MAX(len[(i + 1) * wide + j], len[i * wide + j + 1]);
    for (NSUInteger i = 0, j = 0; i < rows && j < cols;) {
        if ([[base objectAtIndex:head + i] isEqual:[other objectAtIndex:head + j]]) { map[head + i] = (NSInteger)(head + j); i++; j++; }
        else if (len[(i + 1) * wide + j] >= len[i * wide + j + 1]) i++;
        else j++;
    }
    free(len);
    return YES;
}

// Line-based 3-way merge. nil on a conflict or if the files are too large.
static inline NSArray *WQTermMerge(NSArray *base, NSArray *ours, NSArray *theirs)
{
    NSInteger *a = calloc(base.count + 1, sizeof(NSInteger)), *b = calloc(base.count + 1, sizeof(NSInteger));
    BOOL ok = a && b && WQTermMatch(base, ours, a) && WQTermMatch(base, theirs, b);
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger i = 0, x = 0, y = 0;
    for (NSUInteger k = 0; ok && k <= base.count; k++) {
        BOOL end = k == base.count;
        if (!end && (a[k] < 0 || b[k] < 0)) continue;
        NSUInteger ax = end ? ours.count : (NSUInteger)a[k], by = end ? theirs.count : (NSUInteger)b[k];
        NSArray *was = [base subarrayWithRange:NSMakeRange(i, k - i)];
        NSArray *mine = [ours subarrayWithRange:NSMakeRange(x, ax - x)];
        NSArray *yours = [theirs subarrayWithRange:NSMakeRange(y, by - y)];
        if ([mine isEqual:was]) [out addObjectsFromArray:yours];
        else if ([yours isEqual:was] || [mine isEqual:yours]) [out addObjectsFromArray:mine];
        else ok = NO;
        if (ok && !end) [out addObject:[base objectAtIndex:k]];
        i = k + 1; x = ax + 1; y = by + 1;
    }
    free(a);
    free(b);
    return ok ? out : nil;
}
