#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN
/// Towa 5K 屏的厂商编号，用来与真正接着的显示器区分。
static const uint32_t TowaDisplayVendor = 0x5457;

// 使用系统未公开的显示器接口，集中在这一个文件。创建失败时返回空，观看端改看主屏。
@interface TowaDisplay : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
+ (nullable instancetype)createWithRefresh:(NSUInteger)refresh;
@end
NS_ASSUME_NONNULL_END
