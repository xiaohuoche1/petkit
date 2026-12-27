#import <UIKit/UIKit.h>

// 编译期桩头：真实实现由系统 Preferences 框架在运行时提供。
@interface PSSpecifier : NSObject
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end
