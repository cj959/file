//
//  WQDiff.h
//  WQ Files
//
//  Line differences between a file now and as a patch would leave it, for the
//  Review screen. Foundation only, for the host tests.
//
#import <Foundation/Foundation.h>
#import "WQPatch.h"

// Past this many added plus removed lines, the middle is shown as all removed,
// then all added: still right, only less fine-grained.
static const NSInteger WQDiffMaxSteps = 2000;

// A row: kind ' ' same, '-' removed, '+' added, '@' a note; old and new are
// line numbers, 0 where the line is not on that side.
static inline NSDictionary *WQDiffRow(unichar kind, NSUInteger old, NSUInteger new_, NSString *text)
{
    return [NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithCharacters:&kind length:1], @"kind",
        [NSNumber numberWithUnsignedInteger:old], @"old", [NSNumber numberWithUnsignedInteger:new_], @"new", text, @"text", nil];
}

// Myers' shortest edit for a[from, from + n) and b[from, from + m). NO if it
// needs more than WQDiffMaxSteps.
static inline BOOL WQDiffMiddle(NSArray *a, NSArray *b, NSUInteger from, NSInteger n, NSInteger m, NSMutableArray *rows)
{
    NSInteger most = MIN(n + m, WQDiffMaxSteps), found = -1;
    NSMutableData *now = [NSMutableData dataWithLength:(NSUInteger)(2 * most + 3) * sizeof(int)];
    int *v = (int *)now.mutableBytes + most + 1;
    NSMutableArray *trace = [NSMutableArray array];
    for (NSInteger d = 0; d <= most && found < 0; d++) {
        for (NSInteger k = -d; k <= d; k += 2) {
            NSInteger x = (k == -d || (k != d && v[k - 1] < v[k + 1])) ? v[k + 1] : v[k - 1] + 1;
            NSInteger y = x - k;
            while (x < n && y < m && [[a objectAtIndex:from + (NSUInteger)x] isEqualToString:[b objectAtIndex:from + (NSUInteger)y]]) { x++; y++; }
            v[k] = (int)x;
            if (x >= n && y >= m) { found = d; break; }
        }
        [trace addObject:[NSData dataWithBytes:v - d length:(NSUInteger)(2 * d + 1) * sizeof(int)]];
    }
    if (found < 0) return NO;
    NSMutableArray *back = [NSMutableArray array];
    NSInteger x = n, y = m;
    for (NSInteger d = found; d > 0; d--) {
        const int *p = (const int *)[[trace objectAtIndex:(NSUInteger)d - 1] bytes] + d - 1;
        NSInteger k = x - y;
        BOOL added = k == -d || (k != d && p[k - 1] < p[k + 1]);
        NSInteger px = p[added ? k + 1 : k - 1], py = px - (added ? k + 1 : k - 1);
        NSInteger stop = added ? px : px + 1;
        while (x > stop) {
            x--; y--;
            [back addObject:WQDiffRow(' ', from + (NSUInteger)x + 1, from + (NSUInteger)y + 1, [a objectAtIndex:from + (NSUInteger)x])];
        }
        if (added) [back addObject:WQDiffRow('+', 0, from + (NSUInteger)py + 1, [b objectAtIndex:from + (NSUInteger)py])];
        else [back addObject:WQDiffRow('-', from + (NSUInteger)px + 1, 0, [a objectAtIndex:from + (NSUInteger)px])];
        x = px; y = py;
    }
    while (x > 0) {
        x--; y--;
        [back addObject:WQDiffRow(' ', from + (NSUInteger)x + 1, from + (NSUInteger)y + 1, [a objectAtIndex:from + (NSUInteger)x])];
    }
    for (NSDictionary *row in [back reverseObjectEnumerator]) [rows addObject:row];
    return YES;
}

// The changed lines with `context` unchanged lines around them. Longer
// unchanged stretches become one note. Empty when no line differs.
static inline NSArray *WQDiffLines(NSString *oldText, NSString *newText, NSUInteger context)
{
    NSArray *a = WQPatchLines(oldText), *b = WQPatchLines(newText);
    NSUInteger head = 0, tail = 0;
    while (head < a.count && head < b.count && [[a objectAtIndex:head] isEqualToString:[b objectAtIndex:head]]) head++;
    while (tail < a.count - head && tail < b.count - head
           && [[a objectAtIndex:a.count - 1 - tail] isEqualToString:[b objectAtIndex:b.count - 1 - tail]]) tail++;
    NSMutableArray *all = [NSMutableArray array];
    for (NSUInteger i = 0; i < head; i++) [all addObject:WQDiffRow(' ', i + 1, i + 1, [a objectAtIndex:i])];
    NSUInteger n = a.count - head - tail, m = b.count - head - tail;
    if (!WQDiffMiddle(a, b, head, (NSInteger)n, (NSInteger)m, all)) {
        for (NSUInteger i = 0; i < n; i++) [all addObject:WQDiffRow('-', head + i + 1, 0, [a objectAtIndex:head + i])];
        for (NSUInteger i = 0; i < m; i++) [all addObject:WQDiffRow('+', 0, head + i + 1, [b objectAtIndex:head + i])];
    }
    for (NSUInteger i = tail; i > 0; i--)
        [all addObject:WQDiffRow(' ', a.count - i + 1, b.count - i + 1, [a objectAtIndex:a.count - i])];

    NSMutableIndexSet *keep = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < all.count; i++) {
        if ([[[all objectAtIndex:i] objectForKey:@"kind"] isEqualToString:@" "]) continue;
        NSUInteger first = i > context ? i - context : 0;
        [keep addIndexesInRange:NSMakeRange(first, MIN(all.count, i + context + 1) - first)];
    }
    if (!keep.count) return [NSArray array];
    NSMutableArray *rows = [NSMutableArray array];
    NSUInteger hidden = 0;
    for (NSUInteger i = 0; i < all.count; i++) {
        if (![keep containsIndex:i]) { hidden++; continue; }
        if (hidden) [rows addObject:WQDiffRow('@', 0, 0, [NSString stringWithFormat:@"%lu unchanged lines", (unsigned long)hidden])];
        hidden = 0;
        [rows addObject:[all objectAtIndex:i]];
    }
    if (hidden) [rows addObject:WQDiffRow('@', 0, 0, [NSString stringWithFormat:@"%lu unchanged lines", (unsigned long)hidden])];
    return rows;
}

// What a diff of lines cannot show: the end of the file.
static inline NSString *WQDiffEndNote(NSString *oldText, NSString *newText)
{
    if (!oldText.length || !newText.length) return nil;
    BOOL was = [oldText characterAtIndex:oldText.length - 1] == '\n';
    BOOL is = [newText characterAtIndex:newText.length - 1] == '\n';
    if (was == is) return nil;
    return is ? @"A newline is added at the end of the file." : @"The newline at the end of the file is removed.";
}

// One row as shown: both line numbers, the mark, the text. A carriage return
// is made visible, and a very long line is cut and says so.
static inline NSString *WQDiffShown(NSDictionary *row)
{
    NSString *kind = [row objectForKey:@"kind"], *text = [row objectForKey:@"text"];
    if ([kind isEqualToString:@"@"]) return [NSString stringWithFormat:@"@@ %@", text];
    if (text.length > 2000)
        text = [NSString stringWithFormat:@"%@ [cut: %lu more characters]",
            [text substringToIndex:2000], (unsigned long)(text.length - 2000)];
    text = [text stringByReplacingOccurrencesOfString:@"\r" withString:@"\u240D"];
    NSUInteger old = [[row objectForKey:@"old"] unsignedIntegerValue], new_ = [[row objectForKey:@"new"] unsignedIntegerValue];
    // Padded here: Apple ignores a width on %@.
    return [NSString stringWithFormat:@"%@ %@ %@ %@", old ? [NSString stringWithFormat:@"%5lu", (unsigned long)old] : @"     ",
        new_ ? [NSString stringWithFormat:@"%5lu", (unsigned long)new_] : @"     ", kind, text];
}
