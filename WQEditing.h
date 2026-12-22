//
//  WQEditing.h
//  WQ Files
//
//  GPL-3.0-or-later.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Editors implement this so Back, Home and the interactive edge swipe protect
// unsaved changes. Root plist editors prompt for a dirty document; child
// plist editors intentionally keep the shared document's edits.
@protocol WQUnsavedEditing <NSObject>
- (BOOL)wq_needsLeaveConfirmation;
- (void)confirmLeaveThen:(void (^)(void))proceed;
@end

// My Repos' first screen. It and the screens above it show the Windows button
// where Back would be; swiping goes back.
@protocol WQSwipeBackOnly <NSObject>
@end

NS_ASSUME_NONNULL_END
