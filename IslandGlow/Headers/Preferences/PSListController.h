#import <UIKit/UIKit.h>

// 编译期桩头：真实实现由系统 Preferences 框架在运行时提供。
@interface PSListController : UIViewController {
    NSMutableArray *_specifiers;
}
- (id)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
- (id)specifierForID:(NSString *)identifier;
@end
