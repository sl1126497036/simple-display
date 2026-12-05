//
//  SDProbeCache.h
//  记录该显示器上各点尺寸能否获得 2× 背板。
//
//  系统对哪些尺寸降级为 1× 无公开规则，边界随面板、GPU 与系统版本变化。
//  检测结果按显示器身份缓存，避免每次启动重新探测。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SDProbeResult) {
    SDProbeResultUnknown = -1,   // 未探测
    SDProbeResultDegraded = 0,   // 已探测，系统降级为 1×
    SDProbeResultHiDPI = 1,      // 已探测，获得 2× 背板
};

@interface SDProbeCache : NSObject

+ (instancetype)shared;

/// 显示器身份标识（vendor-model-原生像素）。displayID 随插拔与重启变化，
/// 跨进程判断是否为同一台显示器时以此为准。
+ (NSString *)displayKeyForDisplay:(CGDirectDisplayID)did;

/// 该尺寸在该显示器上的已知结果。键包含显示器身份，不同显示器互不影响。
- (SDProbeResult)resultForDisplay:(CGDirectDisplayID)did size:(CGSize)size;
- (void)setResult:(SDProbeResult)result forDisplay:(CGDirectDisplayID)did size:(CGSize)size;

/// 该显示器是否已有探测记录
- (BOOL)hasAnyResultForDisplay:(CGDirectDisplayID)did;
/// 该显示器已知可用的尺寸个数
- (NSUInteger)hiDPICountForDisplay:(CGDirectDisplayID)did;

/// 清除该显示器的记录（更换线材或系统版本后重新检测）
- (void)forgetDisplay:(CGDirectDisplayID)did;

- (void)flush;
/// 同步写入。命令行进程退出前使用。
- (void)flushSync;

@end

NS_ASSUME_NONNULL_END
