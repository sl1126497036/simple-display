/*
 *  SDVirtualScreen.h
 *  一台物理显示器与一块虚拟屏的绑定。
 *  负责：建虚拟屏 → 自检 2× 背板 → 将物理屏硬件镜像到它 → 还原。
 *  每台物理显示器一个实例，互不影响。
 */

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface SDVirtualScreen : NSObject

@property (nonatomic, readonly) CGDirectDisplayID physicalDisplayID;
@property (nonatomic, readonly) CGDirectDisplayID virtualDisplayID;
@property (nonatomic, readonly) BOOL active;
// 生效中的点尺寸（active 时有效）
@property (nonatomic, readonly) CGSize pointSize;
@property (nonatomic, readonly) double refreshRate;

/*
 * 该物理屏镜像前的原生像素尺寸。
 * 成为 mirror slave 后模式表不再代表其自身，重扫时以此值兜底，
 * 避免菜单显示虚拟屏的尺寸。
 */
@property (nonatomic, readonly) CGSize originalNativePixelSize;

- (instancetype)initWithPhysicalDisplay:(CGDirectDisplayID)did;

/*
 * 当前系统的 CGVirtualDisplay 私有 API 是否可用。
 * 不可用时禁用相关菜单项并显示说明。
 */
+ (BOOL)isPrivateAPIAvailable;

// 该 displayID 是否为本工具创建的虚拟屏（重扫与选取默认显示器时排除）。
+ (BOOL)isOurVirtualDisplay:(CGDirectDisplayID)did;

/*
 * 单尺寸探测：1 = 能获得 2× 背板，0 = 系统降级为 1×，-1 = 建屏失败。
 * 不镜像，不改变用户当前画面；每档约 1~2 秒。
 */
+ (int)probeSizeIsHiDPI:(CGSize)size
     forPhysicalDisplay:(CGDirectDisplayID)physID
            refreshRate:(double)hz;

/*
 * 批量探测该显示器上哪些点尺寸能获得 2× 背板。
 *
 * 系统对哪些尺寸降级为 1× 无公开规则，结论随面板、GPU 与 macOS 版本变化，
 * 只能逐个建屏探测。单档约 1~2 秒，仅在主动检测时调用。
 */
+ (NSArray<NSValue *> *)probeHiDPISizesForPhysicalDisplay:(CGDirectDisplayID)physID
                                              pointSizes:(NSArray<NSValue *> *)candidates
                                             refreshRate:(double)hz;

/*
 * 应用一组点尺寸 + 刷新率。失败时返回 NO 并给出原因，屏幕状态保持原样。
 * 当前已是同一档位且配置完整时直接返回 YES，不重建；force 为 YES 时跳过该判断
 * （休眠唤醒后需要强制重建一次）。返回 NO 且 error.code == 8 表示显示服务已无响应，
 * 此后的配置操作都不会生效。
 */
- (BOOL)applyPointSize:(CGSize)size refreshRate:(double)hz force:(BOOL)force error:(NSError **)error;

/*
 * 显示配置事务超时后置位：WindowServer 的显示线程已无响应。
 * 置位期间不再提交任何显示配置事务，调用方也不应退出进程（退出会销毁虚拟屏，
 * 留下悬空镜像）；只能由用户重启电脑恢复。
 */
+ (BOOL)isDisplayServiceStalled;

/*
 * 解除镜像并销毁虚拟屏（幂等）。
 * 返回 NO 表示镜像未能解除，此时保留虚拟屏：先释放虚拟屏会使物理屏指向
 * 已销毁的 displayID，WindowServer 在随后的显示重配中会卡在 fence 上，直至被看门狗终止。
 */
- (BOOL)teardown;

/*
 * 解除「主屏已离线」的镜像，返回处理条数。
 * 进程被强杀或崩溃时不执行任何清理，物理屏会继续镜像一台已不存在的显示器；
 * 启动时先调用一次，避免在此状态下继续建屏。
 */
+ (NSUInteger)releaseDanglingMirrors;

/*
 * 解除指向本工具虚拟屏的镜像，返回处理条数。退出前兜底，仅解除本工具创建的镜像，
 * 用户自己配置的多屏镜像不受影响。
 */
+ (NSUInteger)releaseOurMirrors;

/*
 * 当前配置是否仍与建屏时一致：虚拟屏在线、模式仍为记录的点尺寸 + 2× 背板、
 * 物理屏仍镜像它。显示器休眠唤醒后系统会重建显示管线，任一项都可能改变。
 */
- (BOOL)isConfigurationIntact;

/*
 * 虚拟屏本身正常、仅镜像关系丢失时，补建一次镜像。
 * 返回 NO 表示虚拟屏本身也不正常（或补建镜像失败），调用方应改为整块重建。
 */
- (BOOL)repairMirror;

// 自检状态摘要，用于唤醒前后的对照记录。
- (NSString *)configurationDiagnostic;

@end

NS_ASSUME_NONNULL_END
