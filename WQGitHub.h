//
//  WQGitHub.h
//  WQ Files
//
//  My Repos: browse and change your GitHub repositories; each change is a commit.
//

#import <UIKit/UIKit.h>

// The My Repos screen, to push: sign in, repositories, folders, files.
UIViewController *_Nonnull wq_github_controller(void);
// A file shared to the app: shows what a patch, ZIP or file would change in a
// repository and offers to commit it. A ZIP can be an inspector instead.
void wq_github_open_shared(UIViewController *_Nullable from, NSURL *_Nonnull url, void (^_Nonnull inspector)(void));
// The terminal sheet opened from Home.
UIViewController *_Nonnull wq_terminal_controller(void);
