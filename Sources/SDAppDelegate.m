/*
 *  SDAppDelegate.m
 */

#import "SDAppDelegate.h"
#import "SDDisplayInfo.h"
#import "SDDisplayDDC.h"
#import "SDVirtualScreen.h"
#import "SDProbeCache.h"

#import <ServiceManagement/ServiceManagement.h>

#include <stdlib.h>
#include <unistd.h>
#include <spawn.h>
#include <sys/wait.h>
#include <signal.h>
#include <fcntl.h>
#include <string.h>
#include <errno.h>

extern BOOL gSDRequestSelfTest;   // 定义在 main.m
extern BOOL gSDRequestDumpMenu;   // 定义在 main.m

/*
 * 在后台探测当前显示器的全部候选尺寸。
 *
 * 探测在子进程中执行：
 *  1. 建屏为同步调用，单档 1~2 秒，置于主线程会阻塞菜单；
 *  2. 探测需反复创建与销毁虚拟屏，置于子进程可隔离失败，不影响正在使用的显示器。
 */
static void SDRunProbeAll(CGDirectDisplayID did,
                          void (^onLine)(unsigned w, unsigned h, int result),
                          void (^onDone)(void)) {
    NSString *exePath = [NSBundle mainBundle].executablePath;
    if (exePath.length == 0) { onDone(); return; }
    const char *exe = exePath.fileSystemRepresentation;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int fds[2];
        if (pipe(fds) != 0) { onDone(); return; }

        char idbuf[24];
        snprintf(idbuf, sizeof idbuf, "%u", did);

        /*
         * 用 posix_spawn 而非 fork：本进程是 AppKit 多线程进程，fork 只复制调用线程，
         * 其余线程持有的锁在子进程中可能仍处于被占用状态，存在死锁风险。
         * posix_spawn 由系统完成 fork+exec，规避该问题。
         */
        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_addclose(&actions, fds[0]);
        posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
        posix_spawn_file_actions_addclose(&actions, fds[1]);

        char *argv[] = { (char *)exe, "--probe-all", idbuf, "--no-cache", NULL };
        pid_t pid = -1;
        int sp = posix_spawn(&pid, exe, &actions, NULL, argv, NULL);
        posix_spawn_file_actions_destroy(&actions);
        close(fds[1]);

        if (sp != 0) { close(fds[0]); onDone(); return; }

        FILE *f = fdopen(fds[0], "r");
        if (f) {
            char buf[256];
            while (fgets(buf, sizeof buf, f)) {
                unsigned w = 0, h = 0;
                int r = -1;
                if (sscanf(buf, "%u %u %d", &w, &h, &r) == 3) {
                    dispatch_async(dispatch_get_main_queue(), ^{ onLine(w, h, r); });
                }
            }
            fclose(f);
        } else {
            close(fds[0]);
        }

        int status = 0;
        waitpid(pid, &status, 0);
        dispatch_async(dispatch_get_main_queue(), ^{ onDone(); });
    });
}

/*
 * 退出兜底：只解除指向本工具虚拟屏的镜像。
 *
 * 强杀与崩溃不经过任何清理路径，物理屏会继续镜像一台已销毁的显示器。
 * 用户自行配置的多屏镜像不在此列，不得一并解除。
 */
static void SDRestoreAtExit(void) {
    NSUInteger n = [SDVirtualScreen releaseOurMirrors];
    if (n > 0) {
        fprintf(stderr, "[SimpleDisplay] 退出兜底：解除 %lu 处指向虚拟屏的镜像\n", (unsigned long)n);
    }
}

/*
 * 信号到主队列的桥接。
 *
 * 信号处理函数中不能调用 CG API（非异步信号安全），
 * 只能向管道写入一个字节，由主队列上的 dispatch source 接收后再执行实际还原。
 */
static int sSDSignalPipe[2] = { -1, -1 };

static void SDSignalHandler(int sig) {
    unsigned char b = (unsigned char)sig;
    ssize_t ignored = write(sSDSignalPipe[1], &b, 1);
    (void)ignored;
}

static void SDReconfigCallback(CGDirectDisplayID did, CGDisplayChangeSummaryFlags flags, void *ctx);

@interface SDAppDelegate ()
- (void)rebuildMenu;
- (void)restoreLastConfiguration;
@end

@implementation SDAppDelegate {
    NSStatusItem *_statusItem;

    SDDisplayInfo *_info;
    SDVirtualScreen *_screen;
    NSValue *_prefSize;
    double   _prefHz;
    BOOL     _probing;
    BOOL     _rebuilding;
    BOOL     _restoring;          // 正在按上次记录自动应用
    BOOL     _restoreAttempted;   // 本次启动已开始自动应用
    NSInteger _restoreRetries;    // 显示器尚未枚举时的重试次数
    NSString *_restoreFailure;    // 自动应用失败的原因，显示于状态行

    CGSize   _lastGoodSize;       // 最近一次成功应用的点尺寸，唤醒后据此重建
    double   _lastGoodHz;
    CGDirectDisplayID _lastGoodPhysID;
    BOOL     _wakeRecovering;     // 正在按记录配置恢复，失败不弹窗
    BOOL     _wakeRecoveryPending; // 已排入一次唤醒自检，避免重复触发
    BOOL     _rebuildOnWake;      // 显示睡眠后的重建标志
    NSInteger _wakeBuildRetries;  // 唤醒建屏失败后的重试次数

    SDDisplayDDC *_ddc;
    NSSlider    *_volumeSlider;
    NSTextField *_volumeLabel;
    dispatch_queue_t _volumeQueue;
    BOOL _volumeWriting;
    BOOL _volumeMuted;
    unsigned _volumeSavedBeforeMute;
    unsigned _pendingVolume;

    dispatch_source_t _signalSource;  // SIGTERM/SIGINT/SIGHUP → 主队列还原
    BOOL _terminating;                // 已进入退出流程，避免重复还原
    NSString *_notice;                // 最近一次操作的失败提示，显示在菜单顶部
}

#pragma mark - 生命周期

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    _prefHz = 0;
    _volumeQueue = dispatch_queue_create("pro.simpledisplay.volume", DISPATCH_QUEUE_SERIAL);
    _ddc = [[SDDisplayDDC alloc] init];

    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.image = [self statusBarIconActive:NO];
    _statusItem.button.imagePosition = NSImageOnly;
    _statusItem.button.imageScaling = NSImageScaleNone;
    _statusItem.button.toolTip = @"Simple Display";

    CGDisplayRegisterReconfigurationCallback(SDReconfigCallback, (__bridge void *)self);

    /*
     * 启动兜底：上次若被强杀或崩溃，物理屏可能仍在镜像一台已不存在的显示器，
     * 整个显示配置处于半失效状态。先解除这类残留，再执行建屏。
     */
    NSUInteger dangling = [SDVirtualScreen releaseDanglingMirrors];
    if (dangling > 0) {
        fprintf(stderr, "[SimpleDisplay] 启动兜底：解除 %lu 处悬空镜像\n", (unsigned long)dangling);
    }

    [self installSignalHandlers];

    /*
     * 显示器休眠会切断 DP 链路，唤醒后系统重建镜像关系，可能改掉虚拟屏的身份或时序。
     * 唤醒与屏幕唤醒两个通知均接收，按标志去重。
     */
    NSNotificationCenter *wsnc = [NSWorkspace sharedWorkspace].notificationCenter;
    [wsnc addObserver:self selector:@selector(screensDidSleep:)
                 name:NSWorkspaceScreensDidSleepNotification object:nil];
    [wsnc addObserver:self selector:@selector(screensDidWake:)
                 name:NSWorkspaceScreensDidWakeNotification object:nil];
    [wsnc addObserver:self selector:@selector(screensDidWake:)
                 name:NSWorkspaceDidWakeNotification object:nil];

    atexit(SDRestoreAtExit);

    [self rescan];

    if (_ddc.isAvailable) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSError *err = nil;
            BOOL ok = [self->_ddc reloadVolume:&err];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ok) [self syncVolumeUI];
            });
        });
    }

    if (self.hasStartupRequest) {
        CGDirectDisplayID did = self.startupDisplayID;
        if (did == kCGNullDirectDisplay) did = CGMainDisplayID();
        double hz = self.startupHz > 1.0 ? self.startupHz : [self preferredHz];
        [self applyToDisplay:did size:self.startupSize refreshRate:hz];
    } else if (!gSDRequestSelfTest && !gSDRequestDumpMenu) {
        [self restoreLastConfiguration];
    }

    if (gSDRequestSelfTest) [self runSelfTest];
    if (gSDRequestDumpMenu) { [self dumpMenu]; exit(0); }
}

/*
 * 注册 SIGTERM / SIGINT / SIGHUP。
 *
 * 系统默认动作会直接结束进程，atexit 与 applicationWillTerminate 均不执行，
 * 虚拟屏随进程销毁而消失，物理屏却仍在镜像已失效的 displayID，
 * 系统随即在线重配显示，画面变黑。pkill 与注销均触发此路径。
 */
- (void)installSignalHandlers {
    if (pipe(sSDSignalPipe) != 0) {
        fprintf(stderr, "[SimpleDisplay] 信号管道创建失败：%s\n", strerror(errno));
        return;
    }
    for (int i = 0; i < 2; i++) {
        fcntl(sSDSignalPipe[i], F_SETFL, fcntl(sSDSignalPipe[i], F_GETFL) | O_NONBLOCK);
        fcntl(sSDSignalPipe[i], F_SETFD, FD_CLOEXEC);   // 避免子进程继承，否则读端无法收到 EOF
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = SDSignalHandler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);

    __weak typeof(self) weakSelf = self;
    _signalSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                           (uintptr_t)sSDSignalPipe[0], 0,
                                           dispatch_get_main_queue());
    if (!_signalSource) return;
    dispatch_source_set_event_handler(_signalSource, ^{
        unsigned char buf[32];
        // 读取至无数据即可，内容仅为信号编号，处理方式统一
        while (read(sSDSignalPipe[0], buf, sizeof buf) > 0) {}
        [weakSelf shutdownFromSignal];
    });
    dispatch_resume(_signalSource);
}

// 收到终止信号：交给正常退出流程，由 applicationShouldTerminate 决定能否退出。
- (void)shutdownFromSignal {
    if (_terminating) return;
    _terminating = YES;
    fprintf(stderr, "[SimpleDisplay] 收到终止信号，正在还原显示配置\n");
    [NSApp terminate:nil];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    /*
     * 退出会销毁虚拟屏。镜像未解除时物理屏随即悬空，WindowServer 在随后的显示重配中
     * 停滞，直到看门狗终止进程（表现为全屏黑、会话注销、只能硬重启）。
     * 因此退出前先完成还原；显示服务已无响应或镜像无法解除时取消退出，保持进程运行。
     */
    if (_screen && ![_screen teardown]) {
        _terminating = NO;
        fprintf(stderr, "[SimpleDisplay] 镜像未能解除，取消退出\n");
        _notice = [SDVirtualScreen isDisplayServiceStalled]
                ? @"WindowServer 已无响应，已取消退出。请直接重启电脑。"
                : @"镜像未能解除，已取消退出。稍后可再次尝试退出。";
        [self rebuildMenu];
        return NSTerminateCancel;
    }
    return NSTerminateNow;
}

- (void)applicationWillTerminate:(NSNotification *)note {
    /*
     * 显示配置的还原已在 applicationShouldTerminate 中完成，此处不再提交事务：
     * 此时虚拟屏已拆除，重复提交只会重新同步一次显示链路。
     */
    CGDisplayRemoveReconfigurationCallback(SDReconfigCallback, (__bridge void *)self);
    [[NSWorkspace sharedWorkspace].notificationCenter removeObserver:self];
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)app { return YES; }

#pragma mark - 显示器

// 当前操作对象。虚拟屏启用时主屏即虚拟屏，此时应继续指向原物理屏。
- (CGDirectDisplayID)targetDisplay {
    if (_screen.active) return _screen.physicalDisplayID;
    return CGMainDisplayID();
}

- (void)rescan {
    if (_rebuilding) return;
    _rebuilding = YES;

    CGDirectDisplayID did = [self targetDisplay];

    // 该显示器正被虚拟屏镜像时，模式表不代表其自身，使用激活前记录的原生尺寸
    CGSize override = _screen.active ? _screen.originalNativePixelSize : CGSizeZero;
    _info = [SDDisplayInfo infoWithDisplayID:did nativePixelSize:override];

    _rebuilding = NO;
    // 重配后旧的 DDC 通道会失效，丢弃后由下次读写重新枚举
    [_ddc refreshChannel];
    [self rebuildMenu];
}

static void SDReconfigCallback(CGDirectDisplayID did, CGDisplayChangeSummaryFlags flags, void *ctx) {
    SDAppDelegate *delegate = (__bridge SDAppDelegate *)ctx;
    BOOL added = (flags & kCGDisplayAddFlag) != 0;
    if (flags & (kCGDisplayAddFlag | kCGDisplayRemoveFlag | kCGDisplayEnabledFlag |
                 kCGDisplayDisabledFlag | kCGDisplayMovedFlag)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate rescan];
            // 目标显示器晚于进程启动才枚举时，在此补做一次自动恢复。
            if (added) [delegate restoreLastConfiguration];
        });
    }
}

#pragma mark - 休眠与唤醒

// 把一次唤醒自检的结论写入偏好设置。
static void SDRecordWakeCheck(NSString *verdict) {
    [[NSUserDefaults standardUserDefaults] setObject:
        [NSString stringWithFormat:@"%@ %@", [NSDate date], verdict]
                                              forKey:@"SDLastWakeCheck"];
}

// 唤醒后的状态时间线。登录界面的闪烁可能持续数秒，单次采样会遗漏中途的变化。
static void SDAppendWakeTimeline(NSString *line) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    NSMutableArray *a = [[u arrayForKey:@"SDWakeTimeline"] mutableCopy];
    if (!a) a = [NSMutableArray array];
    [a addObject:[NSString stringWithFormat:@"%@ %@", [NSDate date], line]];
    while (a.count > 8) [a removeObjectAtIndex:0];
    [u setObject:a forKey:@"SDWakeTimeline"];
}

- (void)recordWakeState:(NSString *)tag {
    SDAppendWakeTimeline([NSString stringWithFormat:@"%@ %@", tag,
                          [_screen configurationDiagnostic]]);
}

- (void)screensDidSleep:(NSNotification *)note {
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"SDWakeTimeline"];
    [self recordWakeState:@"sleep"];

    /*
     * 睡眠期间不修改显示配置：CGBeginDisplayConfiguration 会挂起，
     * 直到唤醒才返回，屏幕可能停在半完成的配置上。
     * 此处仅做标记，建屏留到唤醒之后。
     */
    _rebuildOnWake = YES;
}

/*
 * 显示器休眠会切断 DP 链路，唤醒后系统重新建立镜像，虚拟屏的身份、点尺寸或
 * 镜像关系都可能被改动，画面表现为周期性闪烁。唤醒后按记录值重建一次。
 */
- (void)screensDidWake:(NSNotification *)note {
    SDRecordWakeCheck([NSString stringWithFormat:@"wake: %@", [_screen configurationDiagnostic]]);
    [self recordWakeState:@"t+0s"];
    if (_wakeRecoveryPending) return;
    _wakeRecoveryPending = YES;

    __weak typeof(self) weakSelf = self;
    // 唤醒后系统尚在重建镜像关系，立即检查会读到过渡态，因此稍后执行。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) s = weakSelf;
        if (!s) return;
        s->_wakeRecoveryPending = NO;
        [s recoverAfterWake];
    });

    // 登录界面会停留一段时间，继续采样以覆盖途中可能发生的变化。
    for (NSNumber *delay in @[@5, @10]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(self) s = weakSelf;
            if (!s) return;
            [s recordWakeState:[NSString stringWithFormat:@"t+%ds", delay.intValue]];
        });
    }
}

- (void)recoverAfterWake {
    // 本次运行未成功应用过配置时无法恢复，交由启动恢复处理。
    if (_lastGoodSize.width < 320) return;

    [self recordWakeState:@"wake+1.2s"];

    /*
     * 唤醒后直接建屏，不等待登录完成。此时屏幕上只有登录界面，重建表现为一次切换；
     * 若等桌面布局完成后再建屏，窗口会随整体重排，幅度明显大于一次切换。
     */
    _wakeBuildRetries = 0;
    [self buildForCurrentSession];
}

// 按记录值建屏。
- (void)buildForCurrentSession {
    if (_lastGoodSize.width < 320) return;

    /*
     * 刚经历过显示睡眠：系统重建过显示管线，此时虚拟屏的时序已不可信，
     * 即使自检通过也重建一次，重建过程即恢复手段。
     */
    BOOL forced = _rebuildOnWake;
    _rebuildOnWake = NO;

    if (!forced && _screen.active && [_screen isConfigurationIntact]) {
        SDRecordWakeCheck([NSString stringWithFormat:@"wake ok %ux%u@%.2f (%@)",
                           (unsigned)_lastGoodSize.width, (unsigned)_lastGoodSize.height,
                           _lastGoodHz, [_screen configurationDiagnostic]]);
        return;
    }

    /*
     * 虚拟屏本身正常、仅镜像关系丢失：补建一次镜像即可，无需销毁重建。
     * 重建耗时超过 5 秒，期间物理屏没有同步源。唤醒路径仍按原设计整块重建，
     * 该路径需要一次完整的显示管线重建，补建镜像不覆盖刷新率对齐。
     */
    if (!forced && _screen.active && [_screen repairMirror]) {
        SDRecordWakeCheck([NSString stringWithFormat:@"wake remirror %ux%u@%.2f (%@)",
                           (unsigned)_lastGoodSize.width, (unsigned)_lastGoodSize.height,
                           _lastGoodHz, [_screen configurationDiagnostic]]);
        _wakeBuildRetries = 0;
        return;
    }

    CGDirectDisplayID phys = _lastGoodPhysID ?: (_info ? _info.displayID : kCGNullDirectDisplay);
    if (phys == kCGNullDirectDisplay) return;

    SDRecordWakeCheck([NSString stringWithFormat:@"wake rebuild (%@) -> %ux%u@%.2f",
                       [_screen configurationDiagnostic],
                       (unsigned)_lastGoodSize.width, (unsigned)_lastGoodSize.height, _lastGoodHz]);

    // 按记录值重建，不重新探测：唤醒路径的目标是恢复原状态，而非重新选型。
    NSTimeInterval buildStart = [NSDate timeIntervalSinceReferenceDate];

    _wakeRecovering = YES;
    [self applyToDisplay:phys size:_lastGoodSize refreshRate:_lastGoodHz];
    _wakeRecovering = NO;

    SDAppendWakeTimeline([NSString stringWithFormat:@"rebuilt cost=%.1fs active=%d",
                          [NSDate timeIntervalSinceReferenceDate] - buildStart,
                          _screen.active]);

    /*
     * 唤醒后链路尚未就绪时建屏会失败，此时画面停留在原生分辨率。
     * 稍后重试，最多两次。
     */
    if (!_screen.active && _wakeBuildRetries < 2) {
        _wakeBuildRetries++;
        [self recordWakeState:@"rebuild-retry"];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(self) s = weakSelf;
            if (!s) return;
            [s buildForCurrentSession];
        });
    }
}

#pragma mark - 上次组合

static NSString *const kSDLastDisplayKey = @"SDLastDisplayKey";
static NSString *const kSDLastWidth      = @"SDLastPointWidth";
static NSString *const kSDLastHeight     = @"SDLastPointHeight";
static NSString *const kSDLastHz         = @"SDLastRefreshRate";

/*
 * 记录一组已生效的尺寸与刷新率，供下次启动恢复。
 * 一并记录显示器身份：更换显示器后旧尺寸不再适用。
 */
- (void)rememberConfigurationForDisplay:(CGDirectDisplayID)physID size:(CGSize)size hz:(double)hz {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:[SDProbeCache displayKeyForDisplay:physID] forKey:kSDLastDisplayKey];
    [u setDouble:llround(size.width) forKey:kSDLastWidth];
    [u setDouble:llround(size.height) forKey:kSDLastHeight];
    [u setDouble:hz forKey:kSDLastHz];
}

- (void)forgetConfiguration {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u removeObjectForKey:kSDLastDisplayKey];
    [u removeObjectForKey:kSDLastWidth];
    [u removeObjectForKey:kSDLastHeight];
    [u removeObjectForKey:kSDLastHz];
}

/*
 * 启动时重建上次成功的组合。
 * 显示器枚举在启动阶段尚未稳定，延迟 1.2 秒再建屏。
 */
- (void)restoreLastConfiguration {
    if (_restoreAttempted) return;
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    NSString *key = [u stringForKey:kSDLastDisplayKey];
    double w = [u doubleForKey:kSDLastWidth];
    double h = [u doubleForKey:kSDLastHeight];
    double hz = [u doubleForKey:kSDLastHz];
    if (!key || w < 320 || h < 200) return;
    if (!_info) {
        // 显示器枚举可能晚于进程启动完成，重试三次后放弃，避免反复建屏。
        if (_restoreRetries < 3) {
            _restoreRetries++;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf restoreLastConfiguration];
            });
        }
        return;
    }
    /*
     * 目标显示器尚未枚举（开机时外接显示器可能晚于进程启动）时直接返回，
     * 由显示器接入回调再次触发。
     */
    if (![key isEqualToString:[SDProbeCache displayKeyForDisplay:_info.displayID]]) return;
    _restoreAttempted = YES;

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) s = weakSelf;
        if (!s || s->_screen.active || !s->_info) return;
        s->_restoring = YES;
        s->_restoreFailure = nil;
        [s applyToDisplay:s->_info.displayID size:CGSizeMake(w, h) refreshRate:hz];
        s->_restoring = NO;
        [s rebuildMenu];
    });
}

#pragma mark - 应用

- (CGSize)preferredSize {
    if (_screen.active && _screen.pointSize.width > 0) return _screen.pointSize;
    if (_prefSize) return _prefSize.sizeValue;
    return _info ? _info.defaultPointSize : CGSizeMake(1280, 720);
}

- (double)preferredHz {
    if (_screen.active && _screen.refreshRate > 0) return _screen.refreshRate;
    if (_prefHz > 1.0) return _prefHz;
    if (_info.refreshRates.count) return _info.refreshRates.lastObject.doubleValue;
    return 60.0;
}

- (void)applyToDisplay:(CGDirectDisplayID)physID size:(CGSize)size refreshRate:(double)hz {
    if (!_screen) _screen = [[SDVirtualScreen alloc] initWithPhysicalDisplay:physID];
    _prefSize = [NSValue valueWithSize:size];
    _prefHz = hz;

    NSError *err = nil;
    /*
     * 唤醒恢复使用强制重建：休眠后即使自检通过，系统也已重建过显示管线，
     * 重建过程本身即恢复手段。
     */
    if (![_screen applyPointSize:size refreshRate:hz force:_wakeRecovering error:&err]) {
        fprintf(stderr, "APPLY FAIL: %s\n", err.localizedDescription.UTF8String);
        /*
         * code 4 = 未获得 2× 背板。该结论对「该显示器 + 该尺寸」成立，
         * 记录后该尺寸不再列出。
         */
        if (err.code == 4) {
            [[SDProbeCache shared] setResult:SDProbeResultDegraded forDisplay:physID size:size];
        }
        if (err.code == 8) {
            // 显示服务已无响应：不再重试，不弹出对话框，只在菜单里提示重启。
            [self showAlert:err.localizedDescription info:@""];
        } else if (_restoring || _wakeRecovering) {
            // 自动恢复与唤醒恢复失败均不弹窗，仅在状态行提示。
            _restoreFailure = _wakeRecovering ? @"唤醒后恢复失败，请手动选择"
                                              : @"上次的尺寸无法应用，请手动选择";
            if (_restoring) [self forgetConfiguration];
        } else {
            [self showError:err.localizedDescription];
        }
    } else {
        fprintf(stderr, "APPLY OK: %ux%u @%.2fHz\n",
                (unsigned)size.width, (unsigned)size.height, _screen.refreshRate);
        [[SDProbeCache shared] setResult:SDProbeResultHiDPI forDisplay:physID size:size];
        [self rememberConfigurationForDisplay:physID size:size hz:_screen.refreshRate];
        _lastGoodSize = _screen.pointSize;
        _lastGoodHz = _screen.refreshRate;
        _lastGoodPhysID = physID;
        _restoreFailure = nil;
        _notice = nil;
        // 虚拟屏已重建，本次唤醒不再重试。
        _rebuildOnWake = NO;
        _wakeBuildRetries = 0;
    }
    [self rescan];
}

- (void)turnOff {
    if ([SDVirtualScreen isDisplayServiceStalled]) {
        fprintf(stderr, "[SimpleDisplay] 显示服务无响应，跳过解除镜像\n");
        return;
    }
    if (![_screen teardown] && _screen.active) {
        /*
         * 镜像未解除。保留当前状态，待后续时机重试；此处不能视为已关闭，
         * 否则后续重建会在仍处于镜像状态的物理屏上继续操作。
         */
        fprintf(stderr, "[SimpleDisplay] 解除镜像失败，显示配置仍指向虚拟屏\n");
        return;
    }
    _restoreFailure = nil;
    // 用户主动关闭虚拟屏：不再自动重建。
    _rebuildOnWake = NO;
    _wakeBuildRetries = 0;
    [self rescan];
}

#pragma mark - 提示

/*
 * 提示写入 stderr 并显示在菜单顶部，不弹出模态对话框。
 * 显示配置失败时 WindowServer 可能已无响应：NSAlert 加载图标会触发 IconServices 失效，
 * runModal 还会阻塞主线程。
 */
- (void)showAlert:(NSString *)title info:(NSString *)info {
    fprintf(stderr, "ALERT: %s%s%s\n", title.UTF8String,
            info.length ? " | " : "", info.length ? info.UTF8String : "");
    _notice = info.length ? [NSString stringWithFormat:@"%@：%@", title, info] : title;
    [self rebuildMenu];
}

- (void)showError:(NSString *)msg {
    [self showAlert:@"无法应用该组合"
               info:[NSString stringWithFormat:@"%@\n\n屏幕已还原，请更换尺寸或刷新率后重试。", msg]];
}

#pragma mark - 音量

// 将控件状态同步为 DDC 读取值。
- (void)syncVolumeUI {
    unsigned v = _ddc.volume;
    unsigned max = _ddc.maximum ? _ddc.maximum : 100;
    _volumeMuted = (v == 0);
    if (_volumeSlider) {
        _volumeSlider.maxValue = max;
        _volumeSlider.doubleValue = v;
    }
    if (_volumeLabel) {
        _volumeLabel.stringValue = [NSString stringWithFormat:@"%u", v];
    }
    [self rebuildMenu];
}

/*
 * 拖动期间只保留最新落点：写队列空闲时立即下发，写入进行中到达的落点不逐个下发，
 * 待本次写入结束后取最新值继续。
 *
 * 完成标志在写队列内复位，回显经主队列执行；回显执行时机不影响后续写入。
 */
- (void)scheduleVolumeWrite:(unsigned)target {
    unsigned max = _ddc.maximum ? _ddc.maximum : 100;
    if (target > max) target = max;

    BOOL start = NO;
    @synchronized (self) {
        _pendingVolume = target;
        _volumeMuted = (target == 0);
        if (!_volumeWriting) {
            _volumeWriting = YES;
            start = YES;
        }
    }
    if (!start) return;

    __weak typeof(self) weakSelf = self;
    dispatch_async(_volumeQueue, ^{
        __strong typeof(self) self = weakSelf;
        if (!self) return;

        for (;;) {
            unsigned want;
            @synchronized (self) { want = self->_pendingVolume; }

            [self->_ddc setVolume:want error:NULL];

            BOOL settled = NO;
            @synchronized (self) {
                if (self->_pendingVolume == want) {
                    self->_volumeWriting = NO;
                    settled = YES;
                }
            }
            if (settled) break;
        }

        unsigned landed;
        @synchronized (self) { landed = self->_pendingVolume; }
        // 回显经主队列执行，不影响写入结果
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(self) s = weakSelf;
            if (!s || !s->_volumeLabel) return;
            s->_volumeLabel.stringValue = [NSString stringWithFormat:@"%u", landed];
        });
    });
}

- (void)volumeSliderChanged:(NSSlider *)slider {
    unsigned v = (unsigned)llround(slider.doubleValue);
    if (_volumeLabel) _volumeLabel.stringValue = [NSString stringWithFormat:@"%u", v];
    [self scheduleVolumeWrite:v];
}

- (void)toggleMute:(NSMenuItem *)item {
    // 静音状态由 scheduleVolumeWrite 依落点同步维护，此处仅决定目标值
    unsigned fallback = _ddc.maximum ? (_ddc.maximum / 2) : 50;
    unsigned target;
    if (_volumeMuted) {
        target = _volumeSavedBeforeMute ?: fallback;
    } else {
        _volumeSavedBeforeMute = _ddc.volume ?: fallback;
        target = 0;
    }

    [self scheduleVolumeWrite:target];
    // DDC 写入是异步的，先按预期刷新界面
    if (_volumeSlider) _volumeSlider.doubleValue = target;
    if (_volumeLabel) _volumeLabel.stringValue = [NSString stringWithFormat:@"%u", target];
}

#pragma mark - 开机启动

- (BOOL)launchAtLoginSupported {
    if (@available(macOS 13.0, *)) return YES;
    return NO;
}

- (BOOL)launchAtLoginEnabled {
    if (@available(macOS 13.0, *)) {
        return SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
    }
    return NO;
}

/*
 * 登录项记录 app 当前所在路径，仅在应用程序目录内注册。
 * 从 build/ 或临时目录注册时，该目录被清理后登录项指向不存在的路径。
 */
- (BOOL)isInApplicationsFolder {
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    NSString *userApps = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"];
    return [bundle hasPrefix:@"/Applications/"] ||
           [bundle hasPrefix:[userApps stringByAppendingString:@"/"]];
}

- (void)toggleLaunchAtLogin:(NSMenuItem *)item {
    if (![self launchAtLoginSupported]) return;

    if (![self isInApplicationsFolder]) {
        [self showAlert:@"需要先安装"
                   info:@"请将 app 移入「应用程序」文件夹后再开启开机启动。"];
        return;
    }

    if (@available(macOS 13.0, *)) {
        SMAppService *service = SMAppService.mainAppService;
        NSError *err = nil;
        BOOL ok;
        if (service.status == SMAppServiceStatusEnabled) {
            ok = [service unregisterAndReturnError:&err];
        } else {
            ok = [service registerAndReturnError:&err];
        }

        if (!ok) {
            [self showAlert:@"无法修改登录项"
                       info:err.localizedDescription ?: @"系统拒绝该操作。"];
        } else if (service.status == SMAppServiceStatusRequiresApproval) {
            [self showAlert:@"需要批准"
                       info:@"请在 系统设置 → 通用 → 登录项 中允许 Simple Display。"];
        }
        [self rebuildMenu];
    }
}

#pragma mark - 菜单

- (NSString *)statusText {
    if ([SDVirtualScreen isDisplayServiceStalled]) return @"显示服务无响应，请重启电脑";
    if (_probing) return @"正在检测可用尺寸…";
    if (!_info) return @"未检测到显示器";
    if (!_screen.active) {
        return _restoreFailure ?: @"未启用";
    }
    return [NSString stringWithFormat:@"%u × %u  @ %.0fHz",
            (unsigned)_screen.pointSize.width,
            (unsigned)_screen.pointSize.height,
            _screen.refreshRate];
}

/*
 * 菜单栏图标：显示器轮廓；启用时轮廓内出现 2×2 像素块。
 * 以 template image 提供，由系统按菜单栏明暗着色。
 */
- (NSImage *)statusBarIconActive:(BOOL)active {
    NSImage *icon = [NSImage imageWithSize:NSMakeSize(20, 20)
                                   flipped:NO
                            drawingHandler:^BOOL(NSRect rect) {
        [[NSColor blackColor] set];

        // 屏幕面板：占满画布宽度，纵向拉高到与相邻菜单栏图标同高
        NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(1.8, 5.6, 16.4, 12.4)
                                                             xRadius:2.6
                                                             yRadius:2.6];
        frame.lineWidth = 1.5;
        [frame stroke];

        if (active) {
            for (NSInteger row = 0; row < 2; row++) {
                for (NSInteger col = 0; col < 2; col++) {
                    NSRect cell = NSMakeRect(6.6 + col * 4.4, 8.4 + row * 4.4, 2.4, 2.4);
                    [[NSBezierPath bezierPathWithRoundedRect:cell xRadius:0.7 yRadius:0.7] fill];
                }
            }
        }

        // 支架与底座
        NSBezierPath *stand = [NSBezierPath bezierPath];
        [stand moveToPoint:NSMakePoint(10, 5.6)];
        [stand lineToPoint:NSMakePoint(10, 3.6)];
        [stand moveToPoint:NSMakePoint(6.4, 2.6)];
        [stand lineToPoint:NSMakePoint(13.6, 2.6)];
        stand.lineWidth = 1.5;
        stand.lineCapStyle = NSLineCapStyleRound;
        [stand stroke];
        return YES;
    }];
    icon.template = YES;
    return icon;
}

// 音量行：标题 + 滑块 + 数值。菜单项用自定义视图承载，拖动即时生效。
- (NSMenuItem *)volumeMenuItem {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"音量" action:nil keyEquivalent:@""];

    CGFloat width = 250, height = 26;
    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];

    NSTextField *title = [[NSTextField alloc] initWithFrame:NSMakeRect(27, 4, 30, 18)];
    title.stringValue = @"音量";
    title.bezeled = NO;
    title.drawsBackground = NO;
    title.editable = NO;
    title.selectable = NO;
    title.font = [NSFont menuFontOfSize:13];
    [box addSubview:title];

    NSSlider *slider = [[NSSlider alloc] initWithFrame:NSMakeRect(60, 3, 150, 20)];
    slider.minValue = 0;
    slider.maxValue = _ddc.maximum ? _ddc.maximum : 100;
    slider.doubleValue = _ddc.volume;
    slider.continuous = YES;
    slider.target = self;
    slider.action = @selector(volumeSliderChanged:);
    [box addSubview:slider];
    _volumeSlider = slider;

    NSTextField *value = [[NSTextField alloc] initWithFrame:NSMakeRect(214, 4, 30, 18)];
    value.stringValue = [NSString stringWithFormat:@"%u", _ddc.volume];
    value.bezeled = NO;
    value.drawsBackground = NO;
    value.editable = NO;
    value.selectable = NO;
    value.alignment = NSTextAlignmentRight;
    value.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    [box addSubview:value];
    _volumeLabel = value;

    item.view = box;
    return item;
}

- (void)rebuildMenu {
    _volumeSlider = nil;
    _volumeLabel = nil;

    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = self;

    if ([SDVirtualScreen isDisplayServiceStalled]) {
        /*
         * 显示服务已无响应：不再提供任何会提交显示配置事务的入口，
         * 退出同样会在 applicationShouldTerminate 中取消，菜单只保留提示。
         */
        NSMenuItem *st = [[NSMenuItem alloc] initWithTitle:@"显示服务无响应，请重启电脑"
                                                    action:nil keyEquivalent:@""];
        st.enabled = NO;
        [menu addItem:st];
        NSMenuItem *hint = [[NSMenuItem alloc] initWithTitle:@"请勿退出本应用，直接重启电脑"
                                                      action:nil keyEquivalent:@""];
        hint.enabled = NO;
        [menu addItem:hint];
        _statusItem.menu = menu;
        _statusItem.button.image = [self statusBarIconActive:_screen.active];
        return;
    }

    NSMenuItem *st = [[NSMenuItem alloc] initWithTitle:[self statusText] action:nil keyEquivalent:@""];
    st.enabled = NO;
    [menu addItem:st];

    if (_notice.length > 0) {
        NSMenuItem *notice = [[NSMenuItem alloc] initWithTitle:_notice action:nil keyEquivalent:@""];
        notice.enabled = NO;
        [menu addItem:notice];
        [menu addItem:[NSMenuItem separatorItem]];
    }

    // 私有 API 缺失时在菜单中提示
    if (![SDVirtualScreen isPrivateAPIAvailable]) {
        NSMenuItem *warn = [[NSMenuItem alloc]
                            initWithTitle:@"缺少 CGVirtualDisplay，无法使用"
                                   action:nil keyEquivalent:@""];
        warn.enabled = NO;
        [menu addItem:warn];
    }

    [menu addItem:[NSMenuItem separatorItem]];

    if (!_info) {
        NSMenuItem *none = [[NSMenuItem alloc] initWithTitle:@"未检测到显示器" action:nil keyEquivalent:@""];
        none.enabled = NO;
        [menu addItem:none];
        [self finishMenu:menu];
        return;
    }

    BOOL on = _screen.active;

    // 分辨率
    NSMenuItem *resRoot = [[NSMenuItem alloc] initWithTitle:@"分辨率" action:nil keyEquivalent:@""];
    NSMenu *resMenu = [[NSMenu alloc] init];
    for (NSValue *v in _info.pointSizes) {
        CGSize s = v.sizeValue;
        // 已知会降级的尺寸不列出：菜单只保留可用的档位
        if ([[SDProbeCache shared] resultForDisplay:_info.displayID size:s] == SDProbeResultDegraded) {
            continue;
        }
        NSMenuItem *it = [[NSMenuItem alloc]
                          initWithTitle:[NSString stringWithFormat:@"%u × %u",
                                         (unsigned)s.width, (unsigned)s.height]
                               action:@selector(pickResolution:)
                        keyEquivalent:@""];
        it.representedObject = v;
        it.target = self;
        if (on && (unsigned)_screen.pointSize.width == (unsigned)s.width &&
                  (unsigned)_screen.pointSize.height == (unsigned)s.height) {
            it.state = NSControlStateValueOn;
        }
        [resMenu addItem:it];
    }
    if (resMenu.numberOfItems == 0) {
        NSMenuItem *none = [[NSMenuItem alloc] initWithTitle:@"无可列出的尺寸"
                                                      action:nil keyEquivalent:@""];
        none.enabled = NO;
        [resMenu addItem:none];
    }
    resRoot.submenu = resMenu;
    [menu addItem:resRoot];

    // 刷新率
    NSMenuItem *hzRoot = [[NSMenuItem alloc] initWithTitle:@"刷新率" action:nil keyEquivalent:@""];
    NSMenu *hzMenu = [[NSMenu alloc] init];
    for (NSNumber *n in _info.refreshRates) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:
                          [NSString stringWithFormat:@"%.1f Hz", n.doubleValue]
                                                    action:@selector(pickRefresh:)
                                             keyEquivalent:@""];
        it.representedObject = n;
        it.target = self;
        if (on && fabs(_screen.refreshRate - n.doubleValue) < 0.6) it.state = NSControlStateValueOn;
        [hzMenu addItem:it];
    }
    if (hzMenu.numberOfItems == 0) {
        NSMenuItem *none = [[NSMenuItem alloc] initWithTitle:@"无可用的刷新率"
                                                      action:nil keyEquivalent:@""];
        none.enabled = NO;
        [hzMenu addItem:none];
    }
    hzRoot.submenu = hzMenu;
    [menu addItem:hzRoot];

    [menu addItem:[NSMenuItem separatorItem]];

    // 音量
    if (_ddc.isAvailable) {
        [menu addItem:[self volumeMenuItem]];

        NSMenuItem *mute = [[NSMenuItem alloc] initWithTitle:@"静音"
                                                      action:@selector(toggleMute:)
                                               keyEquivalent:@""];
        mute.target = self;
        mute.state = _volumeMuted ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:mute];

        [menu addItem:[NSMenuItem separatorItem]];
    }

    // 尺寸检测
    BOOL probed = [[SDProbeCache shared] hasAnyResultForDisplay:_info.displayID];
    NSString *probeTitle = _probing ? @"正在检测…"
                                    : (probed ? @"重新检测尺寸"
                                              : @"检测可用尺寸");
    NSMenuItem *probe = [[NSMenuItem alloc] initWithTitle:probeTitle
                                                   action:@selector(probeAction:)
                                            keyEquivalent:@""];
    probe.target = self;
    probe.enabled = (!on && !_probing);
    [menu addItem:probe];

    // 清除检测记录后，已隐藏的尺寸将重新列出
    NSMenuItem *forget = [[NSMenuItem alloc] initWithTitle:@"恢复全部尺寸"
                                                    action:@selector(forgetAction:)
                                             keyEquivalent:@""];
    forget.target = self;
    forget.enabled = probed && !_probing && !on;
    [menu addItem:forget];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *off = [[NSMenuItem alloc] initWithTitle:@"关闭虚拟屏"
                                                 action:@selector(turnOffAction)
                                          keyEquivalent:@""];
    off.target = self;
    off.enabled = on;
    [menu addItem:off];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *login = [[NSMenuItem alloc] initWithTitle:@"开机启动"
                                                   action:@selector(toggleLaunchAtLogin:)
                                            keyEquivalent:@""];
    login.target = self;
    login.enabled = [self launchAtLoginSupported];
    login.state = [self launchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:login];

    [self finishMenu:menu];
}

- (void)finishMenu:(NSMenu *)menu {
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"退出"
                                                  action:@selector(quitAction)
                                           keyEquivalent:@"q"];
    quit.target = self;
    [menu addItem:quit];

    _statusItem.menu = menu;
    _statusItem.button.image = [self statusBarIconActive:_screen.active];
}

#pragma mark - 菜单代理

- (void)menuWillOpen:(NSMenu *)menu {
    if (!_ddc.isAvailable) return;

    // 读取 DDC 约需 100ms，置于后台执行，避免阻塞菜单
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        __strong typeof(self) reader = weakSelf;
        if (!reader) return;
        if (![reader->_ddc reloadVolume:NULL]) return;

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(self) s = weakSelf;
            if (!s) return;
            // 存在未完成的写入时不回填：此时滑块值来自拖动，DDC 回读值已过期
            @synchronized (s) {
                if (s->_volumeWriting) return;
                unsigned v = s->_ddc.volume;
                s->_volumeMuted = (v == 0);
                s->_volumeSlider.maxValue = s->_ddc.maximum ? s->_ddc.maximum : 100;
                s->_volumeSlider.doubleValue = v;
                s->_volumeLabel.stringValue = [NSString stringWithFormat:@"%u", v];
            }
        });
    });
}

#pragma mark - Actions

- (void)pickResolution:(NSMenuItem *)item {
    CGSize s = [item.representedObject sizeValue];
    [self applyToDisplay:_info.displayID size:s refreshRate:[self preferredHz]];
}

- (void)pickRefresh:(NSMenuItem *)item {
    double hz = [item.representedObject doubleValue];
    [self applyToDisplay:_info.displayID size:[self preferredSize] refreshRate:hz];
}

- (void)probeAction:(NSMenuItem *)item {
    if (_probing) return;
    if (_screen.active) {
        [self showError:@"请先关闭虚拟屏，再开始检测。"];
        return;
    }

    CGDirectDisplayID did = _info.displayID;
    _probing = YES;
    [self rebuildMenu];

    __weak typeof(self) weakSelf = self;
    SDRunProbeAll(did, ^(unsigned w, unsigned h, int result) {
        [[SDProbeCache shared] setResult:(SDProbeResult)result
                             forDisplay:did
                                    size:CGSizeMake(w, h)];
    }, ^{
        __strong typeof(self) s = weakSelf;
        if (!s) return;
        s->_probing = NO;
        [s rebuildMenu];
    });
}

- (void)forgetAction:(NSMenuItem *)item {
    [[SDProbeCache shared] forgetDisplay:_info.displayID];
    [self rebuildMenu];
}

// 关闭虚拟屏时一并清除自动恢复记录。
- (void)turnOffAction { [self forgetConfiguration]; [self turnOff]; }
- (void)quitAction { [NSApp terminate:nil]; }   // 还原统一在 applicationShouldTerminate 中执行，避免重复

- (void)dumpMenuLine:(NSString *)text depth:(int)depth {
    printf("%*s%s\n", depth * 2, "", text.UTF8String);
}

- (void)dumpMenu:(NSMenu *)menu depth:(int)depth {
    for (NSMenuItem *it in menu.itemArray) {
        if (it.isSeparatorItem) { [self dumpMenuLine:@"----" depth:depth]; continue; }
        NSString *line = it.title;
        if (it.view) {
            NSString *extra = @"";
            if (it.view.subviews.count >= 3) {
                NSSlider *sl = (NSSlider *)it.view.subviews[1];
                NSTextField *tf = (NSTextField *)it.view.subviews[2];
                if ([sl isKindOfClass:[NSSlider class]]) {
                    extra = [NSString stringWithFormat:@" [slider %.0f/%.0f -> %@]",
                             sl.doubleValue, sl.maxValue, tf.stringValue];
                }
            }
            line = [line stringByAppendingString:extra];
        }
        if (it.state == NSControlStateValueOn) line = [line stringByAppendingString:@" [选中]"];
        [self dumpMenuLine:line depth:depth];
        if (it.submenu && it.submenu.numberOfItems <= 24) {
            [self dumpMenu:it.submenu depth:depth + 1];
        } else if (it.submenu) {
            [self dumpMenuLine:[NSString stringWithFormat:@"… %ld 项",
                                (long)it.submenu.numberOfItems]
                         depth:depth + 1];
        }
    }
}

- (void)dumpMenu {
    // 触发一次 DDC 读取，确保音量值已就绪
    [_ddc reloadVolume:NULL];
    [self rebuildMenu];
    printf("STATUSBAR: icon=%.0fx%.0f position=%ld title=\"%s\"\n",
           _statusItem.button.image.size.width,
           _statusItem.button.image.size.height,
           (long)_statusItem.button.imagePosition,
           _statusItem.button.title.UTF8String);
    [self dumpMenu:_statusItem.menu depth:0];
}

#pragma mark - 自检

- (void)spin:(double)sec {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:sec]];
}

- (void)runSelfTest {
    gSDRequestSelfTest = YES;

    if (!_info) { printf("FAIL: %s\n", "未发现显示器"); exit(1); }
    printf("DISPLAY: %s  %zux%zu  %s\n", _info.name.UTF8String,
           _info.pixelWidth, _info.pixelHeight, _info.aspectLabel.UTF8String);
    printf("REFRESH: ");
    for (NSNumber *n in _info.refreshRates) printf("%.1f ", n.doubleValue);
    printf("\nSIZES(%lu): ", (unsigned long)_info.pointSizes.count);
    for (NSValue *v in _info.pointSizes) {
        CGSize s = v.sizeValue;
        printf("%ux%u ", (unsigned)s.width, (unsigned)s.height);
    }
    printf("\n");

    double hz = _info.refreshRates.count ? _info.refreshRates.lastObject.doubleValue : 60.0;
    CGSize def = _info.defaultPointSize;

    // 记录物理屏原始刷新率，用于验证还原
    double origHz = 0;
    CGDisplayModeRef orig = CGDisplayCopyDisplayMode(_info.displayID);
    if (orig) { origHz = CGDisplayModeGetRefreshRate(orig); CGDisplayModeRelease(orig); }

    [self applyToDisplay:_info.displayID size:def refreshRate:hz];
    printf("A apply %ux%u @%.0f -> active=%d\n", (unsigned)def.width, (unsigned)def.height, hz, _screen.active);
    [self spin:3.0];

    [self turnOff];
    usleep(600 * 1000);
    double afterHz = 0;
    CGDisplayModeRef after = CGDisplayCopyDisplayMode(_info.displayID);
    if (after) { afterHz = CGDisplayModeGetRefreshRate(after); CGDisplayModeRelease(after); }
    printf("B teardown -> active=%d  physHz=%.2f (原 %.2f) %s\n",
           _screen.active, afterHz, origHz,
           fabs(afterHz - origHz) < 0.6 ? "还原正常"
                                        : "还原失败");
    [self spin:2.0];

    // 用最低刷新率验证对齐与还原
    double lowHz = _info.refreshRates.count ? _info.refreshRates.firstObject.doubleValue : 60.0;
    [self applyToDisplay:_info.displayID size:def refreshRate:lowHz];
    double duringHz = 0;
    CGDisplayModeRef during = CGDisplayCopyDisplayMode(_info.displayID);
    if (during) { duringHz = CGDisplayModeGetRefreshRate(during); CGDisplayModeRelease(during); }
    printf("C apply %.0fHz -> active=%d  physHz=%.2f\n", lowHz, _screen.active, duringHz);
    [self spin:2.5];

    [self turnOff];
    usleep(600 * 1000);
    double finHz = 0;
    CGDisplayModeRef fin = CGDisplayCopyDisplayMode(_info.displayID);
    if (fin) { finHz = CGDisplayModeGetRefreshRate(fin); CGDisplayModeRelease(fin); }
    printf("D final -> active=%d  physHz=%.2f (原 %.2f) %s\n",
           _screen.active, finHz, origHz,
           fabs(finHz - origHz) < 0.6 ? "还原正常"
                                      : "还原失败");

    printf("DDC: available=%d volume=%u/%u\n", _ddc.isAvailable, _ddc.volume, _ddc.maximum);
    [self spin:1.0];
    exit(0);
}

@end
