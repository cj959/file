//
//  WQGitHub.h
//  WQ Files
//
//  My Repos: browse and change your GitHub repositories; each change is a commit.
//

#import <UIKit/UIKit.h>

// A navigation controller to present: sign in, repositories, folders, files.
UIViewController *_Nonnull wq_github_controller(void);
// Shows what a .patch or .diff file would change and offers to commit it.
void wq_github_open_patch(UIViewController *_Nullable from, NSURL *_Nonnull url);
