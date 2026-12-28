#import <AppKit/AppKit.h>
#import "DisplayProvider.h"

// 运行时能力检查与所有非公开声明都限制在这个文件。
@interface NSObject (TowaDisplayExperiment)
- (instancetype)initWithDescriptor:(id)descriptor;
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)refresh;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
@end

@implementation TowaDisplay {
    id _owner;
}
+ (instancetype)createWithRefresh:(NSUInteger)refresh {
    @try {
        id descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
        id settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
        id mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:2560 height:1440 refreshRate:refresh];
        if (!descriptor || !settings || !mode) return nil;
        [descriptor setValuesForKeysWithDictionary:@{
            @"name": @"Towa 5K", @"vendorID": @(TowaDisplayVendor), @"productID": @0x5001,
            @"serialNum": @1, @"maxPixelsWide": @5120, @"maxPixelsHigh": @2880,
            @"sizeInMillimeters": [NSValue valueWithSize:NSMakeSize(597, 336)],
            @"queue": dispatch_get_main_queue()
        }];
        [settings setValue:@1 forKey:@"hiDPI"];
        [settings setValue:@[mode] forKey:@"modes"];
        id owner = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
        if (![owner applySettings:settings] || ![owner displayID]) return nil;
        TowaDisplay *result = [TowaDisplay new];
        result->_owner = owner;
        result->_displayID = [owner displayID];
        return result;
    } @catch (NSException *exception) {
        NSLog(@"Towa 5K: %@", exception.name);
        return nil;
    }
}
@end
