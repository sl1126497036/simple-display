/*
 *  SDVirtualScreen.m
 */

#import "SDVirtualScreen.h"
#import "SDDisplayInfo.h"
#import "CGVirtualDisplayPrivate.h"

#include <unistd.h>
#include <spawn.h>
#include <sys/wait.h>
#include <signal.h>
#include <stdlib.h>
#include <stdio.h>

static NSString * const SDVDErrorDomain = @"SimpleDisplay";

// 本工具创建的虚拟屏使用该 vendorID（'SD'），重扫时据此排除。
static const unsigned int kSDVendorID = 0x5344;

// 本进程当前持有的虚拟屏。兜底清理仅解除指向该虚拟屏的镜像，不涉及其他显示器。
static CGDirectDisplayID sSDOwnedVirtualDisplayID = 0;

/*
 * 显示服务停摆或镜像未解除时泄漏的虚拟屏，进程退出后由 OS 回收内存。
 * 销毁虚拟屏会让物理屏指向已销毁的 displayID，WindowServer 在随后的显示重配中
 * 卡在 fence 上直至被看门狗终止；因此停摆时不触发 CGVirtualDisplay 析构。
 */
static CGVirtualDisplay *sSDLeakedVirtualDisplays[8];
static int sSDLeakedVirtualDisplayCount = 0;

/*
 * 单次显示配置事务的等待上限（秒）。正常事务在 1 秒内完成（实测 0.3~0.9 秒）；
 * 超过该值说明 WindowServer 的显示线程已停滞，继续等待不会得到结果，
 * 因此按显示服务无响应处理，并停止后续全部显示配置操作。
 */
static const NSTimeInterval kSDConfigTimeout = 4.0;

// 显示配置事务超时，不是 CGError 的合法取值，仅用于内部分支。
static const CGError kSDConfigTimeoutError = (CGError)1009;

// applyPointSize 返回该错误码表示显示服务无响应，调用方应提示重启而不是重试。
static const NSInteger kSDDisplayServiceStalledCode = 8;

static dispatch_queue_t sSDConfigQueue;
static BOOL sSDDisplayServiceStalled = NO;

static void SDEnsureConfigQueue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sSDConfigQueue = dispatch_queue_create("pro.simpledisplay.displayconfig", DISPATCH_QUEUE_SERIAL);
    });
}

static NSError *SDDisplayStalledError(void) {
    return [NSError errorWithDomain:SDVDErrorDomain code:kSDDisplayServiceStalledCode
                           userInfo:@{NSLocalizedDescriptionKey:
        @"WindowServer 已无响应，已停止全部显示配置操作。请勿退出本应用，直接重启电脑。"}];
}

/*
 * 在专用串行队列上执行一次显示配置事务，并限时等待结果。
 *
 * WindowServer 显示线程停滞时 CGCompleteDisplayConfiguration 永不返回。
 * 事务在专用队列上执行，调用方最多等待 kSDConfigTimeout 秒；超时后置位
 * sSDDisplayServiceStalled，此后所有配置调用直接返回超时错误，不再提交新事务。
 * configure 返回 kCGErrorSuccess 时提交事务，其余返回值取消事务并原样返回。
 */
static CGError SDCommitDisplayConfig(CGError (^configure)(CGDisplayConfigRef cfg)) {
    if (sSDDisplayServiceStalled) return kSDConfigTimeoutError;
    SDEnsureConfigQueue();

    __block CGError result = kCGErrorFailure;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(sSDConfigQueue, ^{
        CGDisplayConfigRef cfg = NULL;
        CGError e = CGBeginDisplayConfiguration(&cfg);
        if (e == kCGErrorSuccess) {
            e = configure(cfg);
            if (e == kCGErrorSuccess) {
                e = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
            } else {
                CGCancelDisplayConfiguration(cfg);
            }
        }
        result = e;
        dispatch_semaphore_signal(done);
    });

    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
                                                    (int64_t)(kSDConfigTimeout * NSEC_PER_SEC))) != 0) {
        sSDDisplayServiceStalled = YES;
        fprintf(stderr, "[SimpleDisplay] 显示配置事务 %.0f 秒未返回，判定 WindowServer 无响应，"
                        "停止全部显示配置操作\n", kSDConfigTimeout);
        return kSDConfigTimeoutError;
    }
    return result;
}

/*
 * 处理主线程上挂起的显示变更通知，等待 seconds 秒。
 *
 * 显示变更通知处理器负责刷新进程内的显示器列表。事务移到专用队列后，主线程只做限时等待，
 * 通知得不到处理：新建的虚拟屏不会进入该列表，CGConfigureDisplayMirrorOfDisplay
 * 提交的主屏 ID 会被解析为 0，WindowServer 以 kCGErrorFailure 拒绝整个事务。
 * 提交镜像事务前调用本函数，让通知先完成刷新。非主线程调用时改为休眠。
 */
static void SDDrainDisplayNotifications(NSTimeInterval seconds) {
    if ([NSThread isMainThread]) {
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
    } else {
        usleep((useconds_t)(seconds * 1000000.0));
    }
}

#pragma mark - 自身可执行路径 / 子进程

static const char *SDExecutablePath(void) {
    static char *resolved = NULL;
    if (resolved) return resolved;
    NSString *p = [NSBundle mainBundle].executablePath;
    if (p.length == 0) {
        NSArray<NSString *> *args = [NSProcessInfo processInfo].arguments;
        if (args.count > 0) p = args.firstObject;
    }
    if (p.length == 0) return NULL;
    resolved = realpath(p.fileSystemRepresentation, NULL);
    return resolved;
}

/*
 * fork + exec 本进程，执行只读子命令并收取全部 stdout。
 *
 * 读取真实模式的调用一律走子进程。创建虚拟屏的进程内，
 * CGDisplayCopyAllDisplayModes / CGDisplayCopyDisplayMode 返回 NULL 或陈旧值，
 * CGDisplayPixelsWide 首帧返回点宽、重建时返回 0，均不可作为判断依据。
 */
static NSData *SDRunSelf(NSString *a1, NSString *a2) {
    const char *exe = SDExecutablePath();
    if (!exe) return nil;

    int fds[2];
    if (pipe(fds) != 0) return nil;

    /*
     * 用 posix_spawn 而非 fork：本进程是 AppKit 多线程进程，fork 只复制调用线程，
     * 其余线程持有的锁在子进程中可能仍处于被占用状态，fork 后到 exec 前的窗口期
     * 存在死锁与状态不一致风险。posix_spawn 由系统完成 fork+exec，规避该问题。
     */
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addclose(&actions, fds[0]);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, fds[1]);

    char *argv[] = { (char *)exe, (char *)a1.UTF8String, (char *)a2.UTF8String, NULL };
    pid_t pid = -1;
    int sp = posix_spawn(&pid, exe, &actions, NULL, argv, NULL);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[1]);

    if (sp != 0) { close(fds[0]); return nil; }

    NSMutableData *buf = [NSMutableData data];
    char tmp[8192];
    ssize_t n;
    while ((n = read(fds[0], tmp, sizeof tmp)) > 0) [buf appendBytes:tmp length:(NSUInteger)n];
    close(fds[0]);

    int status = 0;
    waitpid(pid, &status, 0);
    return buf.length ? buf : nil;
}

// 读取指定显示器的当前模式：点宽、像素宽、刷新率。用于自检 2× 背板与刷新率。
static BOOL SDProbeCurrentMode(CGDirectDisplayID vid, size_t *pointW, size_t *pixelW, double *hz) {
    NSData *d = SDRunSelf(@"--probe", [NSString stringWithFormat:@"%u", vid]);
    if (!d) return NO;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s) return NO;

    size_t mw = 0, pw = 0;
    double mhz = 0;
    // 刷新率为新增的第三列，旧版本子进程只输出两列，按实际读到的列数判断
    int got = sscanf(s.UTF8String, "%zu %zu %lf", &mw, &pw, &mhz);
    if (got < 2 || mw == 0) return NO;
    if (pointW) *pointW = mw;
    if (pixelW) *pixelW = pw;
    if (hz) *hz = got >= 3 ? mhz : 0;
    return YES;
}

#pragma mark - 物理屏模式对齐

/*
 * 在物理屏的模式表里找与目标刷新率最接近、且像素尺寸为面板原生的模式。
 * 硬件镜像不同步 slave 的刷新率，需先手动对齐，否则 master 与 slave 按不同频率刷新。
 *
 * 比对使用像素尺寸，原生像素由 SDDisplayInfo 推断。
 * 以 CGDisplayPixelsWide 作为原生值会在两种情况下失配：
 *   1. 系统缩放或其它 HiDPI 工具生效时，该值等于当前模式的像素宽，非面板原生；
 *   2. HiDPI 生效时，该值为背板宽（2×），无法匹配任何 1× 模式。
 * 失配导致 master 与 slave 刷新率不一致，画面周期性抖动。
 */
static CGDisplayModeRef SDCopyAlignedMode(CGDirectDisplayID did, double wantHz) {
    NSDictionary *opts = @{ (__bridge NSString *)CFSTR("kCGDisplayShowDuplicateLowResolutionModes"): @YES };
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, (__bridge CFDictionaryRef)opts);
    if (!modes) return NULL;

    CGSize native = [SDDisplayInfo nativePixelSizeForDisplay:did];
    size_t nativeW = (size_t)llround(native.width);
    size_t nativeH = (size_t)llround(native.height);
    if (nativeW == 0 || nativeH == 0) { CFRelease(modes); return NULL; }

    CGDisplayModeRef best = NULL;
    double bestDiff = 1e9;
    CFIndex n = CFArrayGetCount(modes);
    for (CFIndex i = 0; i < n; i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        size_t pw = CGDisplayModeGetPixelWidth(m);
        size_t ph = CGDisplayModeGetPixelHeight(m);
        if (pw == 0 || ph == 0) { pw = CGDisplayModeGetWidth(m); ph = CGDisplayModeGetHeight(m); }
        if (pw != nativeW || ph != nativeH) continue;
        double r = CGDisplayModeGetRefreshRate(m);
        if (r <= 1.0) continue;
        double diff = fabs(r - wantHz);
        if (diff < bestDiff) { bestDiff = diff; best = m; }
    }
    CFRelease(modes);
    if (!best) return NULL;
    return (CGDisplayModeRef)CFRetain(best);
}

/*
 * 两个模式是否表示同一像素尺寸与刷新率。
 *
 * 模式引用不同、画面参数一致时，切换没有视觉收益，链路却要重新同步一次，
 * 表现为一次黑屏或闪烁。重建与还原路径都以该判定跳过这类无效切换。
 */
static BOOL SDModesEquivalent(CGDisplayModeRef a, CGDisplayModeRef b) {
    if (!a || !b) return NO;

    size_t aw = CGDisplayModeGetPixelWidth(a), ah = CGDisplayModeGetPixelHeight(a);
    size_t bw = CGDisplayModeGetPixelWidth(b), bh = CGDisplayModeGetPixelHeight(b);
    if (aw == 0 || ah == 0) { aw = CGDisplayModeGetWidth(a); ah = CGDisplayModeGetHeight(a); }
    if (bw == 0 || bh == 0) { bw = CGDisplayModeGetWidth(b); bh = CGDisplayModeGetHeight(b); }
    if (aw != bw || ah != bh) return NO;

    return fabs(CGDisplayModeGetRefreshRate(a) - CGDisplayModeGetRefreshRate(b)) < 0.6;
}

#pragma mark - 建屏 / 等待

/*
 * 创建一块虚拟屏并申请一组点尺寸（统一 hiDPI）。
 *
 * 像素上限按候选中的最大尺寸计算：5K 屏点宽 5120 需要 10240 背板，
 * 6K 点宽 6016 需要 12032。
 */
static CGVirtualDisplay *SDMakeVirtualDisplay(CGDirectDisplayID physID,
                                              NSArray<NSValue *> *pointSizes,
                                              double hz,
                                              NSError **error) {
    unsigned maxPtW = 0, maxPtH = 0;
    NSMutableArray<CGVirtualDisplayMode *> *modes = [NSMutableArray array];

    for (NSValue *v in pointSizes) {
        CGSize s = v.sizeValue;
        unsigned w = (unsigned)llround(s.width);
        unsigned h = (unsigned)llround(s.height);
        if (w < 320 || h < 200) continue;
        if (w > maxPtW) maxPtW = w;
        if (h > maxPtH) maxPtH = h;
        [modes addObject:[[CGVirtualDisplayMode alloc] initWithWidth:w height:h refreshRate:hz]];
    }
    if (modes.count == 0) return nil;

    CGVirtualDisplayDescriptor *d = [[CGVirtualDisplayDescriptor alloc] init];
    d.name = [NSString stringWithFormat:@"SimpleDisplay %u", physID];

    unsigned needW = (unsigned)MAX((double)maxPtW * 2.0 + 64.0, 1024.0);
    unsigned needH = (unsigned)MAX((double)maxPtH * 2.0 + 64.0, 768.0);
    // 环境变量 SD_MIN_MAXPIXELS 可抬高 maxPixels 下限，用于核对降级与像素上限的关系
    const char *env = getenv("SD_MIN_MAXPIXELS");
    if (env) {
        unsigned floorPx = (unsigned)atoi(env);
        needW = MAX(needW, floorPx);
        needH = MAX(needH, floorPx);
    }
    d.maxPixelsWide = needW;
    d.maxPixelsHigh = needH;
    d.sizeInMillimeters = CGDisplayScreenSize(physID);
    d.vendorID = kSDVendorID;             // 'SD'：标识本工具创建的屏
    d.productID = physID;                 // 取物理屏 ID，多屏时互不冲突
    d.serialNum = physID;
    d.queue = dispatch_get_main_queue();

    CGVirtualDisplay *vd = [[CGVirtualDisplay alloc] initWithDescriptor:d];
    if (!vd) {
        if (error) *error = [NSError errorWithDomain:SDVDErrorDomain code:2
                                            userInfo:@{NSLocalizedDescriptionKey:
                          @"虚拟屏初始化返回 nil。"}];
        return nil;
    }

    CGVirtualDisplaySettings *st = [[CGVirtualDisplaySettings alloc] init];
    st.hiDPI = 1;
    st.modes = modes;
    if (![vd applySettings:st]) {
        if (error) *error = [NSError errorWithDomain:SDVDErrorDomain code:3
                                            userInfo:@{NSLocalizedDescriptionKey:
                          @"applySettings 返回 NO，系统拒绝该组模式。"}];
        return nil;
    }
    return vd;
}

static void SDWaitVirtualOnline(CGDirectDisplayID vid, int tries) {
    for (int i = 0; i < tries; i++) {
        uint32_t n = 0;
        CGDirectDisplayID ids[32];
        CGGetOnlineDisplayList(32, ids, &n);
        BOOL found = NO;
        for (uint32_t k = 0; k < n; k++) if (ids[k] == vid) { found = YES; break; }
        if (found && CGDisplayIsActive(vid)) return;
        usleep(50 * 1000);
    }
}

#pragma mark -

@implementation SDVirtualScreen {
    CGVirtualDisplay *_vd;
    CGDirectDisplayID _virtualDisplayID;
    BOOL _active;
    CGSize _pointSize;
    double _refreshRate;
    CGSize _originalNative;            // 被镜像前的原生像素尺寸
    CGDisplayModeRef _savedPhysMode;   // 对齐刷新率前的物理屏模式，还原时恢复
}

- (instancetype)initWithPhysicalDisplay:(CGDirectDisplayID)did {
    if ((self = [super init])) {
        _physicalDisplayID = did;
        _virtualDisplayID = 0;
        _active = NO;
        _pointSize = CGSizeZero;
        _refreshRate = 0;
    }
    return self;
}

+ (BOOL)isDisplayServiceStalled { return sSDDisplayServiceStalled; }

- (CGDirectDisplayID)virtualDisplayID { return _virtualDisplayID; }
- (BOOL)active { return _active; }
- (CGSize)pointSize { return _pointSize; }
- (double)refreshRate { return _refreshRate; }
- (CGSize)originalNativePixelSize { return _originalNative; }

#pragma mark - 能力检测

+ (BOOL)isPrivateAPIAvailable {
    static int cached = -1;
    if (cached >= 0) return cached == 1;

    /*
     * CGVirtualDisplay 是私有类。系统移除或版本不支持时，alloc/init 会抛出
     * unrecognized selector 导致崩溃，因此先检查类与方法是否存在。
     */
    Class desc = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class vd   = NSClassFromString(@"CGVirtualDisplay");
    Class st   = NSClassFromString(@"CGVirtualDisplaySettings");
    Class md   = NSClassFromString(@"CGVirtualDisplayMode");

    BOOL ok = (desc && vd && st && md)
           && [vd instancesRespondToSelector:@selector(initWithDescriptor:)]
           && [vd instancesRespondToSelector:@selector(applySettings:)]
           && [st instancesRespondToSelector:@selector(setHiDPI:)]
           && [md instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)];

    cached = ok ? 1 : 0;
    return ok;
}

+ (BOOL)isOurVirtualDisplay:(CGDirectDisplayID)did {
    if (did == kCGNullDirectDisplay) return NO;
    return CGDisplayVendorNumber(did) == kSDVendorID;
}

#pragma mark - 探测可用尺寸

+ (int)probeSizeIsHiDPI:(CGSize)size
     forPhysicalDisplay:(CGDirectDisplayID)physID
            refreshRate:(double)hz {
    unsigned w = (unsigned)llround(size.width);
    unsigned h = (unsigned)llround(size.height);
    if (![self isPrivateAPIAvailable] || w < 320 || h < 200) return -1;

    // 探测屏不镜像，短暂存在后即销毁，不改变当前画面。
    CGVirtualDisplay *vd = SDMakeVirtualDisplay(physID,
                                               @[[NSValue valueWithSize:CGSizeMake(w, h)]],
                                               hz, NULL);
    if (!vd) return -1;

    CGDirectDisplayID vid = vd.displayID;
    SDWaitVirtualOnline(vid, 40);

    int result = -1;
    for (int i = 0; i < 12; i++) {
        size_t pointW = 0, pixelW = 0;
        if (SDProbeCurrentMode(vid, &pointW, &pixelW, NULL)) {
            result = (pointW == (size_t)w && pixelW == (size_t)w * 2) ? 1 : 0;
            break;
        }
        usleep(120 * 1000);
    }

    (void)vd;              // 出作用域即释放，虚拟屏随之销毁
    usleep(200 * 1000);    // 留出销毁间隔，避免下次建屏处于过渡态
    return result;
}

+ (NSArray<NSValue *> *)probeHiDPISizesForPhysicalDisplay:(CGDirectDisplayID)physID
                                              pointSizes:(NSArray<NSValue *> *)candidates
                                             refreshRate:(double)hz {
    if (![self isPrivateAPIAvailable] || candidates.count == 0) return @[];

    /*
     * 逐档建屏探测：虚拟屏的模式表无法枚举（CGDisplayCopyAllDisplayModes 返回空），
     * 只能读取「当前模式」判断该尺寸是否获得 2× 背板。
     * 单档耗时约 1~2 秒，仅在主动检测时全量执行，其余情况读取缓存。
     */
    NSMutableArray<NSValue *> *ok = [NSMutableArray array];
    for (NSValue *v in candidates) {
        if ([self probeSizeIsHiDPI:v.sizeValue forPhysicalDisplay:physID refreshRate:hz] == 1) {
            [ok addObject:v];
        }
    }
    return ok;
}

#pragma mark - 应用

- (BOOL)applyPointSize:(CGSize)size refreshRate:(double)hz force:(BOOL)force error:(NSError **)error {
    unsigned wantW = (unsigned)llround(size.width);
    unsigned wantH = (unsigned)llround(size.height);

    if (![SDVirtualScreen isPrivateAPIAvailable]) {
        if (error) *error = [NSError errorWithDomain:SDVDErrorDomain code:6
                                            userInfo:@{NSLocalizedDescriptionKey:
                          @"当前系统缺少 CGVirtualDisplay 私有 API（需要 macOS 11 及以上）。"}];
        return NO;
    }

    if (wantW < 320 || wantH < 200) {
        if (error) *error = [NSError errorWithDomain:SDVDErrorDomain code:1
                                            userInfo:@{NSLocalizedDescriptionKey: @"请求的尺寸过小。"}];
        return NO;
    }

    if (sSDDisplayServiceStalled) {
        if (error) *error = SDDisplayStalledError();
        return NO;
    }

    /*
     * 已是目标配置且状态完整时跳过整轮拆除重建：重建需要提交 4~5 次显示配置事务，
     * 每次都会重新同步显示链路，重复选择同一档位不应触发。
     */
    if (!force && _active && _vd &&
        (unsigned)llround(_pointSize.width) == wantW &&
        (unsigned)llround(_pointSize.height) == wantH &&
        fabs(_refreshRate - hz) < 0.6 &&
        [self isConfigurationIntact]) {
        return YES;
    }

    /*
     * 上一套配置必须先彻底解除。镜像未解除即建屏，物理屏会先后指向两台虚拟屏，
     * 显示配置事务在此状态下更容易失败，失败后画面会停留在不确定的模式上。
     */
    if (![self teardown]) {
        if (error) *error = sSDDisplayServiceStalled ? SDDisplayStalledError()
            : [NSError errorWithDomain:SDVDErrorDomain code:7
                              userInfo:@{NSLocalizedDescriptionKey:
                          @"旧的镜像未能解除，显示配置仍处于过渡态，请稍后重试。"}];
        return NO;
    }
    usleep(150 * 1000);

    // 等待物理屏从上次镜像中完全恢复（过渡态中立即重新镜像会返回 kCGErrorFailure / 1001）
    for (int i = 0; i < 25; i++) {
        if (CGDisplayIsActive(_physicalDisplayID) &&
            CGDisplayMirrorsDisplay(_physicalDisplayID) == kCGNullDirectDisplay) break;
        usleep(80 * 1000);
    }
    usleep(200 * 1000);

    /*
     * 记录被镜像前的原生像素尺寸。
     * 成为 mirror slave 后模式表不再代表该显示器自身，重扫时读取会得到虚拟屏的尺寸。
     * 首次应用时记录，后续沿用。
     */
    if (_originalNative.width <= 0 || _originalNative.height <= 0) {
        _originalNative = [SDDisplayInfo nativePixelSizeForDisplay:_physicalDisplayID];
    }

    // 记录物理屏当前的原生模式（首次应用时）。对齐刷新率会修改该模式，还原时需要恢复。
    if (!_savedPhysMode) {
        _savedPhysMode = CGDisplayCopyDisplayMode(_physicalDisplayID);
    }

    /*
     * 先将物理屏切换到目标刷新率。硬件镜像不同步 slave 的刷新率，
     * 未对齐时 master 与 slave 各自刷新，画面周期性抖动。
     */
    CGDisplayModeRef aligned = SDCopyAlignedMode(_physicalDisplayID, hz);
    if (aligned) {
        double exact = CGDisplayModeGetRefreshRate(aligned);
        /*
         * 只在与目标刷新率接近时采用模式里的精确值，消除 99.86 与 100.00 之间的累积偏差。
         * 无条件采用会将唤醒过渡态中的默认档（60Hz）当作目标值写入记录，
         * 导致 100Hz 被静默降档且无法恢复。
         */
        if (exact > 1.0 && fabs(exact - hz) < 1.0) hz = exact;

        /*
         * 物理屏已处于同一像素尺寸与刷新率时跳过设置：重建期间这次切换没有收益，
         * 只会让链路多同步一次。
         */
        CGDisplayModeRef cur = CGDisplayCopyDisplayMode(_physicalDisplayID);
        BOOL equivalent = SDModesEquivalent(cur, aligned);
        if (cur) CGDisplayModeRelease(cur);

        if (!equivalent) {
            // 事务超时后 block 仍会留在队列中执行，模式引用由 block 自行释放，避免悬空。
            CGDirectDisplayID phys = _physicalDisplayID;
            CGDisplayModeRef target = (CGDisplayModeRef)CFRetain(aligned);
            CGError me = SDCommitDisplayConfig(^CGError(CGDisplayConfigRef cfg) {
                CGError r = CGConfigureDisplayWithDisplayMode(cfg, phys, target, NULL);
                CFRelease(target);
                return r;
            });
            if (me == kSDConfigTimeoutError) {
                CGDisplayModeRelease(aligned);
                if (error) *error = SDDisplayStalledError();
                return NO;
            }
            if (me != kCGErrorSuccess) {
                fprintf(stderr, "[SimpleDisplay] 对齐物理屏刷新率失败：%d\n", me);
            }
            usleep(200 * 1000);
        }
        CGDisplayModeRelease(aligned);
    }

    CGVirtualDisplay *vd = SDMakeVirtualDisplay(_physicalDisplayID,
                                               @[[NSValue valueWithSize:CGSizeMake(wantW, wantH)]],
                                               hz, error);
    if (!vd) return NO;

    _vd = vd;
    _virtualDisplayID = vd.displayID;
    sSDOwnedVirtualDisplayID = _virtualDisplayID;

    /*
     * 上线注册与模式生效均为异步，合并为一次等待：读到期望的 2× 模式即视为就绪。
     * 自检：2× 背板是否存在
     */
    if (![self verifyHiDPIExpectWidth:wantW]) {
        if (sSDDisplayServiceStalled) {
            // 显示服务已无响应：保留虚拟屏，不再提交任何拆除事务。
            if (error) *error = SDDisplayStalledError();
            return NO;
        }
        if (error) *error = [NSError errorWithDomain:SDVDErrorDomain code:4
                                            userInfo:@{NSLocalizedDescriptionKey:
                          [NSString stringWithFormat:@"%u × %u 未能生成 2× 背板，系统会按 1× 满屏显示。",
                           wantW, wantH]}];
        [self teardown];
        return NO;
    }

    /*
     * 系统可能不接受请求的刷新率而改用可用档位。记录实际生效值：记录与实测不一致时，
     * isConfigurationIntact 会持续判定为失效，唤醒后进入重建循环。
     */
    double actualHz = 0;
    if (SDProbeCurrentMode(_virtualDisplayID, NULL, NULL, &actualHz) && actualHz > 1.0) {
        hz = actualHz;
    }

    // 镜像（带重试）
    CGError e = kCGErrorFailure;
    for (int attempt = 0; attempt < 5; attempt++) {
        // 先处理显示变更通知，使新建虚拟屏进入进程内显示器列表，镜像命令才能解析主屏 ID。
        SDDrainDisplayNotifications(0.05);
        CGDirectDisplayID phys = _physicalDisplayID;
        CGDirectDisplayID vid = _virtualDisplayID;
        e = SDCommitDisplayConfig(^CGError(CGDisplayConfigRef cfg) {
            return CGConfigureDisplayMirrorOfDisplay(cfg, phys, vid);
        });
        if (e == kCGErrorSuccess || e == kSDConfigTimeoutError) break;
        usleep(700 * 1000);
    }

    if (e != kCGErrorSuccess) {
        if (e == kSDConfigTimeoutError) {
            // 显示服务已无响应：保留虚拟屏，不再提交拆除事务（同样会阻塞）。
            if (error) *error = SDDisplayStalledError();
            return NO;
        }
        if (error) *error = [NSError errorWithDomain:SDVDErrorDomain code:5
                                            userInfo:@{NSLocalizedDescriptionKey:
                          [NSString stringWithFormat:@"镜像失败（错误码 %d）。", e]}];
        [self teardown];
        return NO;
    }

    _active = YES;
    _pointSize = CGSizeMake(wantW, wantH);
    _refreshRate = hz;
    return YES;
}

- (BOOL)verifyHiDPIExpectWidth:(unsigned)wantW {
    for (int i = 0; i < 40; i++) {
        size_t pointW = 0, pixelW = 0;
        if (SDProbeCurrentMode(_virtualDisplayID, &pointW, &pixelW, NULL)) {
            return (pointW == (size_t)wantW) && (pixelW == (size_t)wantW * 2);
        }
        usleep(80 * 1000);
    }
    return NO;
}

#pragma mark - 自检

/*
 * 虚拟屏本身是否仍为创建时的状态：在线、点尺寸一致、背板 2×、刷新率一致。
 * 不检查镜像关系：唤醒后最常见的情形是虚拟屏仍在、镜像关系已丢失。
 */
- (BOOL)isVirtualDisplayIntact {
    if (!_active || _virtualDisplayID == kCGNullDirectDisplay) return NO;

    /*
     * 休眠期间系统可能把虚拟屏移出在线列表，唤醒时按新身份重新注册，
     * 此时旧 displayID 已成为悬空引用。
     */
    uint32_t n = 0;
    CGGetOnlineDisplayList(0, NULL, &n);
    CGDirectDisplayID ids[16] = {0};
    CGGetOnlineDisplayList(16, ids, &n);
    BOOL online = NO;
    for (uint32_t i = 0; i < n; i++) {
        if (ids[i] == _virtualDisplayID) { online = YES; break; }
    }
    if (!online) return NO;

    // 模式必须仍为记录的点尺寸，且背板为其两倍；回落到 1× 会使画面满屏显示而非 HiDPI。
    size_t pointW = 0, pixelW = 0;
    if (!SDProbeCurrentMode(_virtualDisplayID, &pointW, &pixelW, NULL)) return NO;
    if (pointW != (size_t)llround(_pointSize.width)) return NO;
    if (pixelW != pointW * 2) return NO;

    // 刷新率也必须仍为记录值；降档会使 master 与 slave 按不同频率刷新。
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(_virtualDisplayID);
    if (mode) {
        double measured = CGDisplayModeGetRefreshRate(mode);
        CGDisplayModeRelease(mode);
        if (measured > 1.0 && _refreshRate > 1.0 && fabs(measured - _refreshRate) > 0.6) return NO;
    }
    return YES;
}

- (BOOL)isConfigurationIntact {
    if (![self isVirtualDisplayIntact]) return NO;

    // 物理屏必须仍镜像该虚拟屏，否则它按自身模式输出，与虚拟屏不同步。
    return CGDisplayMirrorsDisplay(_physicalDisplayID) == _virtualDisplayID;
}

/*
 * 虚拟屏本身正常、仅镜像关系丢失时，补建一次镜像。
 *
 * 唤醒后系统重建显示管线时经常丢失镜像关系。此时整块重建耗时超过 5 秒，
 * 期间物理屏没有同步源，画面会短暂变黑，甚至停留在无效时序上；
 * 补建镜像仅涉及一次配置事务，耗时远低于重建。
 */
- (BOOL)repairMirror {
    if (sSDDisplayServiceStalled) return NO;
    if (![self isVirtualDisplayIntact]) return NO;
    if (CGDisplayMirrorsDisplay(_physicalDisplayID) == _virtualDisplayID) return YES;

    for (int attempt = 0; attempt < 3; attempt++) {
        // 与 applyPointSize 相同：镜像事务提交前先处理显示变更通知，刷新进程内显示器列表。
        SDDrainDisplayNotifications(0.05);
        CGDirectDisplayID phys = _physicalDisplayID;
        CGDirectDisplayID vid = _virtualDisplayID;
        CGError e = SDCommitDisplayConfig(^CGError(CGDisplayConfigRef cfg) {
            return CGConfigureDisplayMirrorOfDisplay(cfg, phys, vid);
        });
        if (e == kSDConfigTimeoutError) return NO;
        if (e == kCGErrorSuccess) {
            usleep(200 * 1000);
            if (CGDisplayMirrorsDisplay(_physicalDisplayID) == _virtualDisplayID) return YES;
        }
        usleep(400 * 1000);
    }
    return NO;
}

- (NSString *)configurationDiagnostic {
    size_t pointW = 0, pixelW = 0;
    BOOL gotMode = SDProbeCurrentMode(_virtualDisplayID, &pointW, &pixelW, NULL);

    uint32_t n = 0;
    CGGetOnlineDisplayList(0, NULL, &n);
    CGDirectDisplayID ids[16] = {0};
    CGGetOnlineDisplayList(16, ids, &n);
    BOOL online = NO;
    for (uint32_t i = 0; i < n; i++) {
        if (ids[i] == _virtualDisplayID) { online = YES; break; }
    }

    // 刷新率给出「实测/记录」两个值，便于区分是模式本身改变还是记录过期。
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(_virtualDisplayID);
    double measuredHz = mode ? CGDisplayModeGetRefreshRate(mode) : 0;
    if (mode) CGDisplayModeRelease(mode);

    return [NSString stringWithFormat:
            @"active=%d vid=%u online=%d pt=%zu px=%zu hz=%.2f/%.2f mirror=%u intact=%d",
            _active, _virtualDisplayID, online,
            gotMode ? pointW : 0, gotMode ? pixelW : 0,
            measuredHz, _refreshRate, CGDisplayMirrorsDisplay(_physicalDisplayID),
            [self isConfigurationIntact]];
}

#pragma mark - 还原

/*
 * 解除物理屏对本虚拟屏的镜像，失败时按次数重试。
 *
 * 显示配置事务在唤醒、切换分辨率等过渡态中会返回 kCGErrorFailure。
 * 此时不能视为已还原：紧接着释放虚拟屏会使物理屏指向已销毁的 displayID，
 * WindowServer 在随后的显示重配中会卡在 fence 上，直至被看门狗终止，画面全黑。
 */
- (BOOL)unmirrorVirtualDisplayWithRetries:(int)tries {
    if (sSDDisplayServiceStalled) return NO;
    for (int i = 0; i < tries; i++) {
        CGDirectDisplayID master = CGDisplayMirrorsDisplay(_physicalDisplayID);
        if (master == kCGNullDirectDisplay) return YES;        // 无镜像关系
        /*
         * 按 vendorID 判断而非比对缓存的 displayID：唤醒后系统可能更换虚拟屏的身份标识，
         * 缓存值随之失效，只有按 vendorID 才能识别为本工具创建的虚拟屏。
         */
        if (![SDVirtualScreen isOurVirtualDisplay:master]) return YES;   // 非本工具创建，不处理

        // 必须使用物理屏 ID：虚拟屏为主屏时 CGMainDisplayID() 返回虚拟屏，会解除错误的对象
        CGDirectDisplayID phys = _physicalDisplayID;
        CGError e = SDCommitDisplayConfig(^CGError(CGDisplayConfigRef cfg) {
            return CGConfigureDisplayMirrorOfDisplay(cfg, phys, kCGNullDirectDisplay);
        });
        if (e == kSDConfigTimeoutError) return NO;             // 显示服务无响应，保留虚拟屏
        if (e != kCGErrorSuccess) {
            usleep(250 * 1000);
            continue;                                          // 提交失败，重新尝试
        }

        /*
         * 提交成功后只轮询结果，不重复提交。过渡态中镜像关系的枚举可能滞后，
         * 此时再次提交会让显示配置反复重估，每次重估都会让画面重新同步一次，
         * 表现为连续闪烁。
         */
        for (int k = 0; k < 10; k++) {
            usleep(50 * 1000);
            CGDirectDisplayID now = CGDisplayMirrorsDisplay(_physicalDisplayID);
            if (now == kCGNullDirectDisplay || ![SDVirtualScreen isOurVirtualDisplay:now]) return YES;
        }
        // 轮询期内仍未生效，交由下一轮事务。
    }
    return ![SDVirtualScreen isOurVirtualDisplay:CGDisplayMirrorsDisplay(_physicalDisplayID)];
}

- (BOOL)teardown {
    if (sSDDisplayServiceStalled) {
        /*
         * 显示服务已无响应：拆除事务同样会阻塞，保留现状，等待用户重启。
         * 未持有虚拟屏时视为已还原。
         */
        return _vd == nil;
    }
    /*
     * 以 _vd 是否存在为判据：镜像事务已完成、_active 尚未置位的窗口期内，
     * 仅依据 _active 会误判为从未建屏，直接释放虚拟屏将留下悬空镜像。
     */
    if (_vd && ![self unmirrorVirtualDisplayWithRetries:5]) {
        // 镜像仍存在：保留虚拟屏，待后续时机（再次应用、下次唤醒、退出前）重试
        return NO;
    }
    _active = NO;
    if (_vd) {
        _vd = nil;          // 释放即销毁虚拟屏
        _virtualDisplayID = 0;
        sSDOwnedVirtualDisplayID = 0;
    }

    /*
     * 恢复对齐前的物理屏模式。
     * 镜像解除后 WindowServer 已按持久化布局完成一次重配，当前模式通常已回到原生档位；
     * 此时再次设置会发生第二次模式切换，表现为关闭或意外退出后的闪烁。
     * 保存的是模式引用，长时间运行后可能失效，设置前按像素尺寸与刷新率重新解析。
     */
    if (_savedPhysMode) {
        CGDisplayModeRef cur = CGDisplayCopyDisplayMode(_physicalDisplayID);
        BOOL equivalent = SDModesEquivalent(cur, _savedPhysMode);
        if (cur) CGDisplayModeRelease(cur);

        if (!equivalent) {
            double wantHz = CGDisplayModeGetRefreshRate(_savedPhysMode);
            CGDisplayModeRef target = SDCopyAlignedMode(_physicalDisplayID, wantHz);
            if (target && SDModesEquivalent(target, _savedPhysMode)) {
                usleep(200 * 1000);
                CGDirectDisplayID phys = _physicalDisplayID;
                CGDisplayModeRef mode = (CGDisplayModeRef)CFRetain(target);
                CGError e = SDCommitDisplayConfig(^CGError(CGDisplayConfigRef cfg) {
                    CGError r = CGConfigureDisplayWithDisplayMode(cfg, phys, mode, NULL);
                    CFRelease(mode);
                    return r;
                });
                if (e != kCGErrorSuccess) {
                    fprintf(stderr, "[SimpleDisplay] 还原物理屏模式失败：%d\n", e);
                }
            }
            if (target) CGDisplayModeRelease(target);
        }
    }

    _pointSize = CGSizeZero;
    _refreshRate = 0;
    return YES;
}

- (void)dealloc {
    if (![self teardown]) {
        /*
         * 镜像未能解除（含显示服务停摆）：销毁虚拟屏会让物理屏指向已销毁的
         * displayID，WindowServer 在随后的显示重配中卡在 fence 上直至被看门狗终止。
         * 宁可泄漏对象（进程退出后由 OS 回收），也不触发 CGVirtualDisplay 析构；
         * 残留镜像由下次启动时的 releaseDanglingMirrors 兜底清理。
         */
        if (_vd && sSDLeakedVirtualDisplayCount < 8) {
            sSDLeakedVirtualDisplays[sSDLeakedVirtualDisplayCount++] = _vd;
        }
        _vd = nil;
        sSDOwnedVirtualDisplayID = 0;
    }
    if (_savedPhysMode) {
        CGDisplayModeRelease(_savedPhysMode);
        _savedPhysMode = NULL;
    }
}

#pragma mark - 残留镜像

// 一次性解除所有镜像到 master 的从属显示器，返回处理条数。
static NSUInteger SDUnmirrorSlavesOf(CGDirectDisplayID master) {
    if (master == kCGNullDirectDisplay) return 0;

    uint32_t n = 0;
    CGDirectDisplayID ids[32];
    CGGetOnlineDisplayList(32, ids, &n);
    if (n == 0) return 0;

    NSMutableArray<NSNumber *> *slaves = [NSMutableArray array];
    for (uint32_t i = 0; i < n; i++) {
        if (CGDisplayMirrorsDisplay(ids[i]) == master) [slaves addObject:@(ids[i])];
    }
    if (slaves.count == 0) return 0;

    NSArray<NSNumber *> *snapshot = [slaves copy];
    CGError e = SDCommitDisplayConfig(^CGError(CGDisplayConfigRef cfg) {
        for (NSNumber *slave in snapshot) {
            CGConfigureDisplayMirrorOfDisplay(cfg, slave.unsignedIntValue, kCGNullDirectDisplay);
        }
        return kCGErrorSuccess;
    });
    return e == kCGErrorSuccess ? slaves.count : 0;
}

+ (NSUInteger)releaseDanglingMirrors {
    // 主屏已离线：镜像指向的 displayID 不在在线列表中。强杀与崩溃后会残留此状态。
    uint32_t n = 0;
    CGDirectDisplayID ids[32];
    CGGetOnlineDisplayList(32, ids, &n);

    NSUInteger done = 0;
    NSMutableSet<NSNumber *> *handled = [NSMutableSet set];
    for (uint32_t i = 0; i < n; i++) {
        CGDirectDisplayID master = CGDisplayMirrorsDisplay(ids[i]);
        if (master == kCGNullDirectDisplay) continue;

        BOOL masterOnline = NO;
        for (uint32_t k = 0; k < n; k++) {
            if (ids[k] == master) { masterOnline = YES; break; }
        }
        if (masterOnline) continue;                       // 在线主屏的镜像可能是用户自行配置的
        if ([handled containsObject:@(master)]) continue; // 同一台离线主屏只处理一次
        [handled addObject:@(master)];
        done += SDUnmirrorSlavesOf(master);
    }
    return done;
}

+ (NSUInteger)releaseOurMirrors {
    CGDirectDisplayID mine = sSDOwnedVirtualDisplayID;
    if (mine == 0) return 0;
    return SDUnmirrorSlavesOf(mine);
}

@end
