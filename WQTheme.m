//
//  WQTheme.m
//  WQ Files
//
//  One fixed minimal look: no color themes, the Minimal start screen only.
//

#import "WQTheme.h"

NSString *const WQThemeChangedNotification = @"WQPrismBackgroundChanged";
NSString *const WQThemeDefault = @"default";
NSString *const WQThemeCustomColor = @"color";

NSString *wq_active_theme_id(void) { return WQThemeDefault; }
WQTheme *wq_active_theme(void) { return nil; }
UIColor *wq_theme_accent(void) { return [UIColor colorWithRed:0.37 green:0.50 blue:1.0 alpha:1.0]; }
UIColor *wq_theme_card(void) { return nil; }
NSArray<UIColor *> *wq_theme_tile_colors(__unused NSString *tone) { return nil; }
BOOL wq_colored_cards(void) { return NO; }
UIColor *wq_card_color(void) { return nil; }
WQHomeLayout wq_home_layout(void) { return WQHomeLayoutMinimal; }
