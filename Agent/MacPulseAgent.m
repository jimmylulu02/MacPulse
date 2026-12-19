// MacPulse 菜单栏常驻进程（agent）。只用 Objective-C + AppKit，不用 Swift / SwiftUI。
//
// 平时只有它在跑：画菜单栏图标（和以前 SwiftUI 的 MenuBarExtra 一样的 SF 符号、可选的 CPU / 内存百分比），
// 每 5 秒自己读一次 CPU、内存、网络、磁盘读写、GPU 和「需要注意」的几项，并记下最近 150 个读数
// （和界面里 AppModel.history 一样的字段、一样的节奏），界面打开时交给它，图表是连着的。
// 点图标、打开主窗口、从程序坞点 MacPulse、在它的菜单里选「设置…」时，才把完整的 SwiftUI 界面
// （Contents/MacOS/MacPulseUI）拉起来；界面没有窗口和面板、没有长任务时自己保存状态后退出，内存还给系统。
//
// 两个进程之间用分布式通知说话，通知名都以「<bundle id>.split.」开头：
//   界面 → agent：ready、state（菜单栏要显示的数和设置）、panel（面板开/关）、dock（谁占程序坞图标）、
//                 exiting（闲着要退出了，程序坞和前台交回 agent）、quitAll（用户选了退出）、relaunch（换语言后重新打开）
//   agent → 界面：toggle（点了图标）、showMain、showSettings、activate、run（agent 菜单里的扫描、页面、帮助命令）、
//                 quit、ack（收到了 quitAll / relaunch）
// 分布式通知谁都能发、谁都能看：每条消息带发送方进程号、序号和 HMAC-SHA256。收到后核对：进程号是对方、
// 这个进程的程序文件就在本应用包里、HMAC 对得上、序号比上一条大。命令也只有打开 / 关上界面这一类，伪造不出删除、卸载之类的操作。
// 两把密钥，都只经过管道交给子进程，不落盘：
//   存储密钥（_key）：agent 启动时随机生成，签界面存下的 session.state、history.bin 和 agent 的退出标记；
//   消息密钥（_skey）：每次拉起界面都重新生成，只签这一次界面会话的通知。上一次会话录下的消息换了密钥，对不上，
//   新的界面序号从 0 开始也不会被重放。界面把 agent 重新拉起来（--adopt-ui）时也换一把新的。
// 只允许一个 agent：缓存目录里的 agent.lock 用 flock 锁住；第二个 agent 请第一个打开主窗口，自己退出，不碰任何文件。
//
// 「需要注意」的计数和界面里 AppModel.issues 一样（只数 warning / critical，不数 info）：
// 启动磁盘可用 < 15%、内存紧张、电池最大容量 < 80%、过热、SIP / Gatekeeper / FileVault / 防火墙关闭、
// 有需要检查的启动项（这一项只有界面扫描过才知道，agent 记住最后一次）。垃圾文件和完全磁盘访问是 info，不算。

#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <CommonCrypto/CommonHMAC.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <sys/sysctl.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <net/if.h>
#include <net/route.h>
#include <math.h>
#include <unistd.h>
#include <poll.h>
#include <fcntl.h>
#include <libproc.h>
#include <sys/proc.h>
#include <sys/file.h>
#include <malloc/malloc.h>
#include <mach-o/dyld.h>
#include <limits.h>
#include "AgentCore.h"

#define HISTORY_LIMIT 150          // 和 AppModel.historyLimit 一样
#define SAMPLE_INTERVAL 5.0        // 没有看得见的窗口时 AppModel 的采样间隔（max(5, 刷新间隔)）
#define KEY_BYTES 32
#define UI_EXIT_GRACE 0.75         // 界面没说一声就退出时，等晚到的 exiting 多久（秒）

static double NowMs(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec * 1000.0 + tv.tv_usec / 1000.0;
}

/// 和界面里 Fmt.percent 一样：0...1 显示成整数百分比，四舍五入（.5 远离 0），非有限数按 0。
static NSString *Percent(double fraction) {
    double v = isfinite(fraction) ? fmin(fmax(0, fraction), 1000000) : 0;
    return [NSString stringWithFormat:@"%ld%%", (long)round(v * 100)];
}

/// 菜单文字跟界面语言走（和 Prefs.applyLanguage 一样的判断）。
static BOOL gChinese = YES;
#define L(zh, en) (gChinese ? (zh) : (en))

typedef struct { uint32_t user, system, idle, nice; } Ticks;

/// 一个历史读数：和 HistoryPoint 的字段一一对应（gpu 读不到时是 NaN）。文件和管道里也是这个顺序的 10 个 double。
typedef struct { double date, cpu, user, sys, mem, down, up, dread, dwrite, gpu; } HistPoint;

static NSString *Hex(const unsigned char *bytes, size_t n) {
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%02x", bytes[i]];
    return s;
}

/// 定长比较，避免按时间猜出 HMAC。
static BOOL SameBytes(const unsigned char *a, const unsigned char *b, size_t n) {
    unsigned char d = 0;
    for (size_t i = 0; i < n; i++) d |= a[i] ^ b[i];
    return d == 0;
}

/// 缓存目录：不存在就建；打开时不跟随符号链接，确认是自己的目录后每次都设回 0700。返回目录描述符（调用方关），失败 -1。
static int OpenCacheDir(NSString *dir) {
    if (!dir) return -1;
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                             attributes:@{NSFilePosixPermissions: @0700} error:nil];
    int fd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != getuid() || fchmod(fd, 0700) != 0) { close(fd); return -1; }
    return fd;
}

static NSString *CacheDirFor(NSString *bid) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
        ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches"];
    return [caches stringByAppendingPathComponent:bid];
}

static NSString *RealPath(NSString *path) {
    if (!path) return nil;
    char buf[PATH_MAX];
    return realpath(path.fileSystemRepresentation, buf) ? [NSString stringWithUTF8String:buf] : nil;
}

/// 这个进程的程序文件（解析过符号链接）。读不到（进程已退出、没有权限）返回 nil。
static NSString *PathOfPid(pid_t pid) {
    char buf[PROC_PIDPATHINFO_MAXSIZE];
    if (pid <= 1 || proc_pidpath(pid, buf, sizeof(buf)) <= 0) return nil;
    return RealPath([NSString stringWithUTF8String:buf]);
}

/// 从管道读到结束（或超时）。
static NSData *ReadAll(int fd, int timeoutMs, size_t limit) {
    NSMutableData *d = [NSMutableData data];
    double deadline = NowMs() + timeoutMs;
    char buf[16384];
    while (d.length < limit) {
        int left = (int)(deadline - NowMs());
        if (left <= 0) break;
        struct pollfd p = { fd, POLLIN, 0 };
        int r = poll(&p, 1, left);
        if (r <= 0) break;
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n <= 0) break;
        [d appendBytes:buf length:(NSUInteger)n];
    }
    return d;
}

@interface Agent : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation Agent {
    NSStatusItem *_item;
    NSString *_prefix;
    NSString *_cacheDir;
    NSString *_uiPath;            // 应用包里 MacPulseUI 的真实路径
    NSDistributedNotificationCenter *_center;
    unsigned char _key[KEY_BYTES];     // 存储密钥：agent 的整个生命周期不变（界面把 agent 拉回来时交回同一把）
    unsigned char _skey[KEY_BYTES];    // 消息密钥：每次界面会话一把
    uint64_t _sendSeq;
    uint64_t _recvSeq;            // 当前界面进程发来的最后一个序号
    uint64_t _verifiedSeq;        // 刚核对通过的那条消息的序号（回 ack 用）
    // 刚退出的那个界面会话：它在退出前发的 quitAll / relaunch 可能比「进程已退出」晚到，宽限几秒仍然认
    pid_t _lastPid;
    unsigned char _lastSkey[KEY_BYTES];
    uint64_t _lastRecvSeq;
    double _lastUntil;
    double _lastSecondInstance;

    // 设置（和界面共用同一个偏好设置域）
    BOOL _show;
    int _metric;            // 0 仅图标，1 CPU，2 内存
    double _interval;       // 窗口打开时的刷新间隔（只用来转交，agent 自己总是 5 秒）

    // 自己采样
    Ticks *_prev;
    natural_t _prevCount;
    double _cpu, _cpuUser, _cpuSys, _mem;
    uint64_t _memTotal;
    BOOL _haveNet, _haveDisk;
    uint64_t _netIn, _netOut, _netTime;
    NSDictionary<NSString *, NSArray<NSNumber *> *> *_netByIf;
    uint64_t _diskRead, _diskWrite, _diskTime;
    int _dynamicIssues;     // 磁盘、内存、过热、电池
    int _securityIssues;    // -1：还不知道
    int _risky;             // 需要检查的启动项个数；-1：界面还没扫描过
    NSTimer *_timer;
    BOOL _diskLow;
    HistPoint _ring[HISTORY_LIMIT];
    int _ringCount, _ringStart;

    // 界面进程
    NSTask *_uiTask;                 // 自己拉起的界面（nil：界面重新拉起了 agent，见 --adopt-ui）
    pid_t _uiPid;
    dispatch_source_t _uiWatch;      // 不是自己拉起的界面：用它看界面什么时候退出
    BOOL _uiReady;
    BOOL _quitAfterUI, _relaunchAfterUI, _terminating;
    double _uiLaunchedAt;
    double _lastQuickCrash;
    int _uiState;           // 界面推来的计数（界面在跑时以它为准）
    double _uiCPU, _uiMem;
    BOOL _haveUIAttention;  // 界面报过「需要注意」的项数了（它第一次完整采样、安全检查都有结果后才报）
    BOOL _haveUIValues;
    BOOL _panelOpen;
    BOOL _pendingMain, _pendingActivate, _pendingSettings;
    NSString *_pendingToggle;
    NSString *_pendingRun;          // 菜单命令（见 runCommand:），界面准备好后交过去
    BOOL _testHooks;
    BOOL _menuChinese;
    // 交接（见 AgentLink.Stamp）：界面闲着退出 / 换语言重新打开前存下 session.state、history.bin，两个文件带同一个戳
    // （界面进程号 + 第几次存），存好后在 exiting / relaunch 消息里报来戳，等于「交接完成」。
    pid_t _exitingPid;      // 报来戳的界面进程（0：这个界面还没完成交接，或交接被取消了）
    uint64_t _exitingGen;
    pid_t _stampPid;        // 收下的上一次交接，交给下一个界面核对 session.state（0：没有）
    uint64_t _stampGen;
    // 界面退出了却还没说一声（exiting 可能比「进程已退出」晚到，例如 agent 正好被暂停了一下）：先等一会儿再定
    // 交接收不收、是不是被强制退出（见 uiExited:signal:）。等的期间要拉起界面的，等定了再拉（晚到的消息只认刚退出的那个会话）
    BOOL _exitPending;
    pid_t _pendingPid;
    BOOL _pendingQuit;      // 等不到 exiting 时：当作被强制退出，整个应用一起退出
    NSTimer *_exitTimer;
    NSArray<NSString *> *_deferredLaunch;
    BOOL _smartScanRunning; // 界面报来的：正在智能扫描（agent 菜单里的「智能扫描」变灰）
}

- (instancetype)init {
    if ((self = [super init])) {
        NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"com.macpulse.app";
        _prefix = [bid stringByAppendingString:@".split."];
        _center = NSDistributedNotificationCenter.defaultCenter;
        _securityIssues = -1;
        _risky = -1;
        uint64_t mem = 0; size_t size = sizeof(mem);
        if (sysctlbyname("hw.memsize", &mem, &size, NULL, 0) == 0) _memTotal = mem;
        _testHooks = [NSProcessInfo.processInfo.environment[@"MACPULSE_TEST_HOOKS"] isEqualToString:@"1"];
        arc4random_buf(_key, KEY_BYTES);
        arc4random_buf(_skey, KEY_BYTES);
        NSString *ui = [NSBundle.mainBundle pathForAuxiliaryExecutable:@"MacPulseUI"];
        if (!ui) ui = [[NSProcessInfo.processInfo.arguments[0] stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"MacPulseUI"];
        _uiPath = RealPath(ui) ?: ui;
        _cacheDir = CacheDirFor(bid);
    }
    return self;
}

#pragma mark 设置

- (void)readPrefs {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    id show = [d objectForKey:@"showMenuBarExtra"];
    _show = [show isKindOfClass:NSNumber.class] ? [show boolValue] : YES;
    NSString *m = [d stringForKey:@"menuBarMetric"];
    _metric = [m isEqualToString:@"none"] ? 0 : [m isEqualToString:@"memory"] ? 2 : 1;
    double i = [d doubleForKey:@"refreshInterval"];
    _interval = (i == 1 || i == 2 || i == 5) ? i : 2;
    NSString *lang = [d stringForKey:@"language"];
    if ([lang isEqualToString:@"chinese"]) gChinese = YES;
    else if ([lang isEqualToString:@"english"]) gChinese = NO;
    else {
        NSArray *global = [d persistentDomainForName:NSGlobalDomain][@"AppleLanguages"];
        NSString *first = [global isKindOfClass:NSArray.class] ? global.firstObject : nil;
        if (![first isKindOfClass:NSString.class]) first = NSLocale.preferredLanguages.firstObject ?: @"en";
        gChinese = [first hasPrefix:@"zh"];
    }
}

#pragma mark 启动

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [self readPrefs];
    [self buildMenu];
    [self observe:@"ready" sel:@selector(uiReady:)];
    [self observe:@"state" sel:@selector(uiStateMessage:)];
    [self observe:@"panel" sel:@selector(uiPanel:)];
    [self observe:@"quitAll" sel:@selector(uiQuitAll:)];
    [self observe:@"relaunch" sel:@selector(uiRelaunch:)];
    [self observe:@"dock" sel:@selector(uiDock:)];
    [self observe:@"exiting" sel:@selector(uiExiting:)];
    // 有人直接又运行了一个 agent：它拿不到锁，请这个打开主窗口后自己退出（和在访达里再打开一次一样，不带内容，伪造也只能开窗口）
    [self observe:@"secondInstance" sel:@selector(secondInstance:)];
    if (_testHooks) {
        [_center addObserver:self selector:@selector(testClick:) name:[_prefix stringByAppendingString:@"test.click"] object:nil
          suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
        [_center addObserver:self selector:@selector(testDump:) name:[_prefix stringByAppendingString:@"test.dump"] object:nil
          suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
        [_center addObserver:self selector:@selector(testQuit:) name:[_prefix stringByAppendingString:@"test.quit"] object:nil
          suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
        // 只让 agent 退出（和在程序坞里对它选「退出」一样），界面不听这个
        [_center addObserver:self selector:@selector(testQuit:) name:[_prefix stringByAppendingString:@"test.agentQuit"] object:nil
          suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
        [_center addObserver:self selector:@selector(menuMain:) name:[_prefix stringByAppendingString:@"test.agentMain"] object:nil
          suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
        [_center addObserver:self selector:@selector(menuSettings:) name:[_prefix stringByAppendingString:@"test.agentSettings"] object:nil
          suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    }

    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *b = _item.button;
    b.imagePosition = NSImageLeading;
    b.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize weight:NSFontWeightRegular];
    b.target = self;
    b.action = @selector(clicked:);
    [b sendActionOn:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown];

    [self sampleNow];
    [self render];
    [self reschedule];
    [self checkSecurity];
    // 崩溃时留下签过名的标记，界面的看门狗只在看到它时才把 agent 拉回来（被强制退出时不拉）。
    // 目录描述符一直开着到进程结束，崩溃时不用再找目录
    int crashDir = OpenCacheDir(_cacheDir);
    if (crashDir >= 0) {
        PrepareCrashMarker(_key, getpid());
        InstallCrashHandlers(crashDir);
    }

    NSArray *args = NSProcessInfo.processInfo.arguments;
    NSUInteger adopt = [args indexOfObject:@"--adopt-ui"];
    if (adopt != NSNotFound && adopt + 1 < args.count) {
        // 界面进程发现 agent 不在了，把它重新拉了起来：接着为这个界面服务，不再开新的
        [self adoptUI:(pid_t)[args[adopt + 1] intValue]];
        return;
    }
    // 新的一次启动（拿到了锁，只有这一个 agent）：密钥是新的，以前存下的界面状态、历史读数、退出标记都核对不了，清掉
    [self removeSessionFiles];
    [self removeQuitMarker];
    // 以前启动 MacPulse 会打开主窗口（包括登录时自动打开）；现在一样，由界面进程打开。测速度、量内存时可以关掉。
    if (![NSProcessInfo.processInfo.environment[@"MACPULSE_NO_INITIAL_WINDOW"] isEqualToString:@"1"]) {
        [self launchUI:@[@"--main"]];
    }
}

/// 和界面里 AppSection 一样的页面（顺序、名字一样，有测试核对），菜单「显示」里 ⌘1…⌘9 切换。
static const struct { const char *raw; const char *zh; const char *en; } kSections[] = {
    { "overview", "概览", "Overview" },
    { "monitor", "实时监控", "Monitor" },
    { "speedTest", "网速测试", "Speed Test" },
    { "junk", "系统垃圾", "System Junk" },
    { "largeFiles", "大文件", "Large Files" },
    { "spaceLens", "空间透镜", "Space Lens" },
    { "uninstaller", "应用卸载", "Uninstaller" },
    { "launchItems", "启动项", "Startup Items" },
    { "security", "安全", "Security" },
    { "maintenance", "维护", "Maintenance" },
};

/// 加一个把命令交给界面的菜单项（命令名和界面的 MenuCommand 一样）。
- (NSMenuItem *)add:(NSMenu *)menu title:(NSString *)title command:(NSString *)command key:(NSString *)key {
    NSMenuItem *item = [menu addItemWithTitle:title action:@selector(runCommand:) keyEquivalent:key];
    item.target = self;
    item.representedObject = command;
    return item;
}

/// 只在 agent 自己在前台时看得到的菜单（界面闲着退出后菜单栏上只剩它）：和界面的菜单一样有扫描、切换页面、帮助，
/// 选了就把命令交给界面（没在跑就拉起来）；另有打开主窗口、设置、隐藏、退出。
- (void)buildMenu {
    _menuChinese = gChinese;
    NSMenu *main = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"MacPulse" action:nil keyEquivalent:@""];
    NSMenu *app = [[NSMenu alloc] initWithTitle:@"MacPulse"];
    [app addItemWithTitle:L(@"关于 MacPulse", @"About MacPulse") action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    NSMenuItem *settings = [app addItemWithTitle:L(@"设置…", @"Settings…") action:@selector(menuSettings:) keyEquivalent:@","];
    settings.target = self;
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:L(@"隐藏 MacPulse", @"Hide MacPulse") action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *others = [app addItemWithTitle:L(@"隐藏其他", @"Hide Others") action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    others.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
    [app addItemWithTitle:L(@"全部显示", @"Show All") action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:L(@"退出 MacPulse", @"Quit MacPulse") action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = app;
    [main addItem:appItem];

    NSMenuItem *scanItem = [[NSMenuItem alloc] initWithTitle:L(@"扫描", @"Scan") action:nil keyEquivalent:@""];
    NSMenu *scan = [[NSMenu alloc] initWithTitle:L(@"扫描", @"Scan")];
    [self add:scan title:L(@"智能扫描", @"Smart Scan") command:@"smartScan" key:@"r"];
    [scan addItem:NSMenuItem.separatorItem];
    [self add:scan title:L(@"扫描系统垃圾", @"Scan System Junk") command:@"scanJunk" key:@""];
    [self add:scan title:L(@"查找大文件", @"Find Large Files") command:@"findLarge" key:@""];
    scanItem.submenu = scan;
    [main addItem:scanItem];

    NSMenuItem *viewItem = [[NSMenuItem alloc] initWithTitle:L(@"显示", @"View") action:nil keyEquivalent:@""];
    NSMenu *view = [[NSMenu alloc] initWithTitle:L(@"显示", @"View")];
    for (size_t i = 0; i < sizeof(kSections) / sizeof(kSections[0]); i++) {
        NSString *key = i < 9 ? [NSString stringWithFormat:@"%zu", i + 1] : @"";
        [self add:view title:L(@(kSections[i].zh), @(kSections[i].en))
          command:[@"section." stringByAppendingString:@(kSections[i].raw)] key:key];
    }
    viewItem.submenu = view;
    [main addItem:viewItem];

    NSMenuItem *winItem = [[NSMenuItem alloc] initWithTitle:L(@"窗口", @"Window") action:nil keyEquivalent:@""];
    NSMenu *win = [[NSMenu alloc] initWithTitle:L(@"窗口", @"Window")];
    NSMenuItem *mainWindow = [win addItemWithTitle:L(@"主窗口", @"Main Window") action:@selector(menuMain:) keyEquivalent:@"0"];
    mainWindow.target = self;
    winItem.submenu = win;
    [main addItem:winItem];

    NSMenuItem *helpItem = [[NSMenuItem alloc] initWithTitle:L(@"帮助", @"Help") action:nil keyEquivalent:@""];
    NSMenu *help = [[NSMenu alloc] initWithTitle:L(@"帮助", @"Help")];
    [self add:help title:L(@"报告问题…", @"Report a Problem…") command:@"feedback.bug" key:@""];
    [self add:help title:L(@"建议新功能…", @"Suggest a Feature…") command:@"feedback.feature" key:@""];
    [help addItem:NSMenuItem.separatorItem];
    [self add:help title:L(@"在 GitHub 上查看反馈", @"View Feedback on GitHub") command:@"feedback.all" key:@""];
    helpItem.submenu = help;
    [main addItem:helpItem];
    NSApp.mainMenu = main;
    NSApp.windowsMenu = win;
    NSApp.helpMenu = help;
}

/// 菜单里的扫描、页面、帮助命令：交给界面去做（界面没在跑就带着 --run 拉起来；反馈命令只开网页，不开主窗口）。
- (void)runCommand:(NSMenuItem *)sender {
    NSString *command = sender.representedObject;
    if (![command isKindOfClass:NSString.class]) return;
    BOOL feedback = [command hasPrefix:@"feedback."];
    if (!feedback) [self yieldToUI];
    if (!_uiPid) {
        [self launchUI:feedback ? @[@"--run", command] : @[@"--main", @"--run", command]];
    } else if (!_uiReady) {
        _pendingRun = command;
    } else {
        [self post:@"run" body:@{@"command": command}];
    }
}

- (void)menuMain:(id)sender { [self openMain]; }

/// 智能扫描正在跑时，菜单里的「智能扫描」变灰（和界面自己的菜单一样，.disabled(model.smartScan == .running)）。
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(runCommand:) && [item.representedObject isEqual:@"smartScan"]) return ![self smartScanBusy];
    return YES;
}

- (BOOL)smartScanBusy { return _uiPid && _smartScanRunning; }

- (void)menuSettings:(id)sender {
    [self yieldToUI];
    if (!_uiPid) [self launchUI:@[@"--settings"]];
    else if (!_uiReady) _pendingSettings = YES;
    else [self post:@"showSettings" body:nil];
}

#pragma mark 消息

- (void)observe:(NSString *)name sel:(SEL)sel {
    [_center addObserver:self selector:sel name:[_prefix stringByAppendingString:name] object:nil
      suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
}

static NSString *MacFor(const unsigned char *key, NSString *name, long long pid, unsigned long long seq, NSString *body) {
    NSString *message = [NSString stringWithFormat:@"%@\n%lld\n%llu\n%@", name, pid, seq, body];
    NSData *d = [message dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, key, KEY_BYTES, d.bytes, d.length, mac);
    return Hex(mac, sizeof(mac));
}

/// 用这次界面会话的消息密钥签名发出。
- (void)post:(NSString *)name body:(NSDictionary *)body {
    NSData *json = [NSJSONSerialization dataWithJSONObject:body ?: @{} options:0 error:nil];
    NSString *text = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
    unsigned long long seq = ++_sendSeq;
    NSDictionary *info = @{ @"pid": @(getpid()), @"seq": @(seq), @"body": text,
                            @"mac": MacFor(_skey, name, getpid(), seq, text) };
    [_center postNotificationName:[_prefix stringByAppendingString:name] object:nil userInfo:info deliverImmediately:YES];
}

/// 核对一条通知：进程号是 pid、HMAC 用 key 对得上、序号比 lastSeq 大、内容是 JSON 对象。
/// 那个进程还在时，程序文件必须是本应用包里的 MacPulseUI；已经退出了（读不到程序文件）就只看签名：
/// 消息密钥只交给过那一个界面进程，签得出来就是它发的（例如退出前发出的 quitAll 比退出晚到）。
- (NSDictionary *)check:(NSNotification *)n pid:(pid_t)expected key:(const unsigned char *)key lastSeq:(uint64_t)lastSeq {
    NSDictionary *u = n.userInfo;
    id pidValue = u[@"pid"], seqValue = u[@"seq"], body = u[@"body"], mac = u[@"mac"];
    if (![pidValue isKindOfClass:NSNumber.class] || ![seqValue isKindOfClass:NSNumber.class]
        || ![body isKindOfClass:NSString.class] || ![mac isKindOfClass:NSString.class]) return nil;
    pid_t pid = [pidValue intValue];
    unsigned long long seq = [seqValue unsignedLongLongValue];
    if (!expected || pid != expected || seq <= lastSeq) return nil;
    NSString *path = PathOfPid(pid);
    if (path && ![path isEqualToString:_uiPath]) return nil;
    if (!path) {
        // 读不到程序文件：进程已经退出（或正在退出）时只看签名；还好好开着却读不到，不认
        struct proc_bsdinfo info;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info)
            && info.pbi_status != SZOMB && !(info.pbi_flags & PROC_FLAG_INEXIT)) return nil;
    }
    NSString *name = [n.name substringFromIndex:_prefix.length];
    NSString *want = MacFor(key, name, pid, seq, body);
    if (want.length != [mac length] || !SameBytes((const unsigned char *)want.UTF8String, (const unsigned char *)[mac UTF8String], want.length)) return nil;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:[body dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![d isKindOfClass:NSDictionary.class]) return nil;
    _verifiedSeq = seq;
    return d;
}

/// 核对一条界面发来的消息：是当前界面进程、程序文件是本应用包里的 MacPulseUI、用这次会话的消息密钥签的、序号往前走。
/// 通过时返回消息内容，否则 nil。
- (NSDictionary *)verified:(NSNotification *)n {
    NSDictionary *d = [self check:n pid:_uiPid key:_skey lastSeq:_recvSeq];
    if (d) _recvSeq = _verifiedSeq;
    return d;
}

/// 刚退出的那个界面会话发来、比「进程已退出」晚到的消息（只给 quitAll、relaunch 用，宽限 3 秒）。
- (NSDictionary *)verifiedLate:(NSNotification *)n {
    if (_uiPid || !_lastPid || NowMs() > _lastUntil) return nil;
    NSDictionary *d = [self check:n pid:_lastPid key:_lastSkey lastSeq:_lastRecvSeq];
    if (d) _lastRecvSeq = _verifiedSeq;
    return d;
}

/// 告诉界面：收到了（界面退出前最多等 0.5 秒，确认 agent 已经知道要一起退出 / 重新打开）。
- (void)ack {
    [self post:@"ack" body:@{@"seq": @(_verifiedSeq)}];
}

- (void)secondInstance:(NSNotification *)n {
    if (NowMs() - _lastSecondInstance < 1000) return;
    _lastSecondInstance = NowMs();
    [self openMain];
}

#pragma mark 菜单栏图标

- (int)attention {
    if (_uiPid && _haveUIAttention) return _uiState;
    return _dynamicIssues + (_securityIssues > 0 ? _securityIssues : 0) + (_risky > 0 ? 1 : 0);
}

- (void)render {
    _item.visible = _show;
    if (!_show) return;
    NSStatusBarButton *b = _item.button;
    BOOL attention = [self attention] > 0;
    NSString *symbol = attention ? @"gauge.with.dots.needle.67percent" : @"gauge.with.dots.needle.33percent";
    NSString *desc = _metric == 0 ? @"MacPulse" : nil;
    static NSString *lastSymbol; static NSString *lastDesc; static BOOL had;
    if (!had || ![symbol isEqualToString:lastSymbol] || !((desc == nil && lastDesc == nil) || [desc isEqualToString:lastDesc])) {
        NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:desc];
        img.template = YES;
        b.image = img;
        lastSymbol = symbol; lastDesc = desc; had = YES;
    }
    BOOL fromUI = _uiPid && _haveUIValues;
    double cpu = fromUI ? _uiCPU : _cpu, mem = fromUI ? _uiMem : _mem;
    NSString *title = _metric == 1 ? Percent(cpu) : _metric == 2 ? Percent(mem) : @"";
    if (![b.title isEqualToString:title]) b.title = title;
    b.accessibilityLabel = _metric == 0 ? @"MacPulse" : nil;
}

#pragma mark 采样（和 PulseCore 的算法一致）

- (void)reschedule {
    [_timer invalidate];
    // AppModel 在没有看得见的窗口时按 max(5, 刷新间隔) 采样；设置里最长就是 5 秒
    _timer = [NSTimer scheduledTimerWithTimeInterval:SAMPLE_INTERVAL target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    _timer.tolerance = 0.4;
}

- (void)tick:(NSTimer *)t {
    // 界面在跑时也照样记历史：界面意外退出时图表不断；菜单栏上的数以界面推来的为准
    [self sampleNow];
    [self render];
}

- (void)sampleNow {
    @autoreleasepool {
        host_t host = mach_host_self();
        [self sampleCPU:host];
        BOOL strained = [self sampleMemory:host];
        mach_port_deallocate(mach_task_self(), host);
        uint64_t now = mach_continuous_time();
        double down = 0, up = 0, dread = 0, dwrite = 0;
        [self sampleNetwork:now down:&down up:&up];
        [self sampleDisk:now read:&dread write:&dwrite];
        double gpu = [self gpuUtilization];
        int issues = 0;
        _diskLow = [self diskIsLow];
        if (_diskLow) issues++;
        if (strained) issues++;
        if ([self batteryHealthLow]) issues++;
        NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
        if (thermal == NSProcessInfoThermalStateSerious || thermal == NSProcessInfoThermalStateCritical) issues++;
        _dynamicIssues = issues;
        HistPoint p = { NSDate.date.timeIntervalSince1970, _cpu, _cpuUser, _cpuSys, _mem, down, up, dread, dwrite, gpu };
        [self appendHistory:p];
    }
}

- (void)appendHistory:(HistPoint)p {
    int index = (_ringStart + _ringCount) % HISTORY_LIMIT;
    _ring[index] = p;
    if (_ringCount < HISTORY_LIMIT) _ringCount++;
    else _ringStart = (_ringStart + 1) % HISTORY_LIMIT;
}

static double TicksToSeconds(uint64_t ticks) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return tb.denom ? (double)ticks * tb.numer / tb.denom / 1e9 : 0;
}

- (void)sampleCPU:(host_t)host {
    natural_t count = 0;
    processor_info_array_t data = NULL;
    mach_msg_type_number_t valueCount = 0;
    if (host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &data, &valueCount) != KERN_SUCCESS || !data) return;
    if ((size_t)count * CPU_STATE_MAX > valueCount) {
        vm_deallocate(mach_task_self(), (vm_address_t)data, valueCount * sizeof(integer_t));
        return;
    }
    Ticks *cur = malloc(sizeof(Ticks) * count);
    for (natural_t i = 0; i < count; i++) {
        integer_t *base = data + i * CPU_STATE_MAX;
        cur[i] = (Ticks){ (uint32_t)base[CPU_STATE_USER], (uint32_t)base[CPU_STATE_SYSTEM],
                          (uint32_t)base[CPU_STATE_IDLE], (uint32_t)base[CPU_STATE_NICE] };
    }
    vm_deallocate(mach_task_self(), (vm_address_t)data, valueCount * sizeof(integer_t));
    if (_prev && _prevCount == count) {
        uint64_t u = 0, s = 0, idle = 0;
        for (natural_t i = 0; i < count; i++) {
            u += (uint64_t)(uint32_t)(cur[i].user - _prev[i].user) + (uint64_t)(uint32_t)(cur[i].nice - _prev[i].nice);
            s += (uint64_t)(uint32_t)(cur[i].system - _prev[i].system);
            idle += (uint64_t)(uint32_t)(cur[i].idle - _prev[i].idle);
        }
        double total = (double)(u + s + idle);
        _cpuUser = total > 0 ? u / total : 0;
        _cpuSys = total > 0 ? s / total : 0;
        _cpu = fmin(1, fmax(0, _cpuUser + _cpuSys));
    } else {
        _cpu = _cpuUser = _cpuSys = 0;
    }
    free(_prev);
    _prev = cur;
    _prevCount = count;
}

/// 内存占用比例：(internal - purgeable) + wired + compressor，和 PulseCore 的 used 一样（活动监视器口径）。
/// 返回是否「内存紧张」（压力不是正常，或交换用量超过内存的四分之一），和 AppModel.memoryIsStrained 一样。
- (BOOL)sampleMemory:(host_t)host {
    vm_statistics64_data_t st = {0};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&st, &count) != KERN_SUCCESS) memset(&st, 0, sizeof(st));
    uint64_t page = vm_kernel_page_size;
    uint64_t pages = st.internal_page_count, purgeable = st.purgeable_count;
    uint64_t used = (pages - MIN(pages, purgeable)) * page + (uint64_t)st.wire_count * page
        + (uint64_t)st.compressor_page_count * page;
    _mem = _memTotal > 0 ? (double)used / (double)_memTotal : 0;

    struct xsw_usage swap = {0}; size_t size = sizeof(swap);
    uint64_t swapUsed = sysctlbyname("vm.swapusage", &swap, &size, NULL, 0) == 0 && size == sizeof(swap) ? swap.xsu_used : 0;
    int32_t level = 0; size = sizeof(level);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, NULL, 0) != 0 || size != sizeof(level)) level = 0;
    BOOL pressure = level == 2 || level == 4;
    return pressure || swapUsed > _memTotal / 4;
}

/// 网络速率：和 MonitorNetwork 一样只算 en* 网卡，按网卡分别相减（新插上的网卡这一次不算）。
- (void)sampleNetwork:(uint64_t)now down:(double *)down up:(double *)up {
    int mib[] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t len = 0;
    if (sysctl(mib, 6, NULL, &len, NULL, 0) != 0 || len == 0) { _netByIf = nil; return; }
    len += 1024;
    char *buf = malloc(len);
    if (sysctl(mib, 6, buf, &len, NULL, 0) != 0) { free(buf); _netByIf = nil; return; }
    NSMutableDictionary *cur = [NSMutableDictionary dictionary];
    char name[IFNAMSIZ];
    for (size_t off = 0; off + 4 <= len;) {
        struct if_msghdr *h = (struct if_msghdr *)(buf + off);
        size_t ml = h->ifm_msglen;
        if (ml < 4 || ml > len - off) break;
        if (h->ifm_version == RTM_VERSION && h->ifm_type == RTM_IFINFO2 && ml >= sizeof(struct if_msghdr2)) {
            struct if_msghdr2 *m = (struct if_msghdr2 *)h;
            if (if_indextoname(m->ifm_index, name) && strncmp(name, "en", 2) == 0) {
                cur[[NSString stringWithUTF8String:name]] = @[@(m->ifm_data.ifi_ibytes), @(m->ifm_data.ifi_obytes)];
            }
        }
        off += ml;
    }
    free(buf);
    if (_netByIf) {
        double seconds = now >= _netTime ? TicksToSeconds(now - _netTime) : 0;
        if (seconds > 0) {
            for (NSString *k in cur) {
                NSArray *was = _netByIf[k];
                if (!was) continue;
                uint64_t i0 = [was[0] unsignedLongLongValue], o0 = [was[1] unsignedLongLongValue];
                uint64_t i1 = [cur[k][0] unsignedLongLongValue], o1 = [cur[k][1] unsignedLongLongValue];
                if (i1 >= i0) *down += (double)(i1 - i0) / seconds;
                if (o1 >= o0) *up += (double)(o1 - o0) / seconds;
            }
        }
    }
    _netByIf = cur;
    _netTime = now;
}

static CFTypeRef CopyProperty(io_registry_entry_t e, const char *key) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFTypeRef v = IORegistryEntryCreateCFProperty(e, k, kCFAllocatorDefault, 0);
    CFRelease(k);
    return v;
}

/// 磁盘读写速率：所有 IOBlockStorageDriver 的 Statistics 合计，和 MonitorHardware.diskCounters 一样。
- (void)sampleDisk:(uint64_t)now read:(double *)rd write:(double *)wr {
    io_iterator_t it = 0;
    BOOL found = NO;
    uint64_t r = 0, w = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) == KERN_SUCCESS) {
        io_service_t s;
        while ((s = IOIteratorNext(it))) {
            NSDictionary *stats = CFBridgingRelease(CopyProperty(s, "Statistics"));
            if ([stats isKindOfClass:NSDictionary.class]) {
                id br = stats[@"Bytes (Read)"], bw = stats[@"Bytes (Write)"];
                if ([br isKindOfClass:NSNumber.class] && [bw isKindOfClass:NSNumber.class]) {
                    r += [br unsignedLongLongValue]; w += [bw unsignedLongLongValue]; found = YES;
                }
            }
            IOObjectRelease(s);
        }
        IOObjectRelease(it);
    }
    if (!found) { _haveDisk = NO; return; }
    if (_haveDisk) {
        double seconds = now >= _diskTime ? TicksToSeconds(now - _diskTime) : 0;
        if (seconds > 0) {
            *rd = r >= _diskRead ? (double)(r - _diskRead) / seconds : 0;
            *wr = w >= _diskWrite ? (double)(w - _diskWrite) / seconds : 0;
        }
    }
    _diskRead = r; _diskWrite = w; _diskTime = now; _haveDisk = YES;
}

/// GPU 占用：第一个带「Device Utilization %」的 IOAccelerator，和 MonitorHardware.gpu 一样；读不到是 NaN。
- (double)gpuUtilization {
    io_iterator_t it = 0;
    double value = NAN;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) != KERN_SUCCESS) return value;
    io_service_t s;
    while ((s = IOIteratorNext(it))) {
        if (isnan(value)) {
            NSDictionary *stats = CFBridgingRelease(CopyProperty(s, "PerformanceStatistics"));
            id pct = [stats isKindOfClass:NSDictionary.class] ? stats[@"Device Utilization %"] : nil;
            if ([pct isKindOfClass:NSNumber.class] && isfinite([pct doubleValue])) value = fmin(1, fmax(0, [pct doubleValue] / 100));
        }
        IOObjectRelease(s);
    }
    IOObjectRelease(it);
    return value;
}

/// 启动磁盘可用空间 < 15%，和 AppModel.snapshotIssues 一样：可用 = 「重要用途」可用容量（含可清除空间），
/// 读不到时依次退回「可用容量」和 statfs。和以前的 AppModel 一样每次采样（5 秒）都精确地问一次：
/// 用 statfs 的变化来估算会在「系统清掉可清除空间」和「写入新文件」互相抵消时漏掉磁盘快满（实测精确查询不多占内存，
/// 每次只多几毫秒 CPU）。
- (BOOL)diskIsLow {
    return [self exactDiskIsLow];
}

- (BOOL)exactDiskIsLow {
    NSURL *root = [NSURL fileURLWithPath:@"/" isDirectory:YES];
    NSDictionary *v = [root resourceValuesForKeys:@[NSURLVolumeTotalCapacityKey, NSURLVolumeAvailableCapacityKey,
                                                    NSURLVolumeAvailableCapacityForImportantUsageKey] error:nil];
    long long total = [v[NSURLVolumeTotalCapacityKey] longLongValue];
    if (total <= 0) return NO;
    long long important = [v[NSURLVolumeAvailableCapacityForImportantUsageKey] longLongValue];
    long long standard = [v[NSURLVolumeAvailableCapacityKey] longLongValue];
    unsigned long long avail;
    struct statfs fs;
    BOOL haveFS = statfs("/", &fs) == 0;
    unsigned long long raw = haveFS ? (unsigned long long)fs.f_bavail * fs.f_bsize : 0;
    if (important > 0) avail = important;
    else if (standard > 0) avail = standard;
    else avail = raw;
    if (avail > (unsigned long long)total) avail = total;
    return (double)avail / (double)total < 0.15;
}

static long PositiveInt(id v) {
    if (![v isKindOfClass:NSNumber.class]) return 0;
    long n = [v longValue];
    return n > 0 ? n : 0;
}

/// 电池最大容量 < 80%（设计容量和实际满充容量之比，读法和 MonitorHardware.battery 一样）。
/// 只读需要的几项，不把整个电池信息都读出来。
- (BOOL)batteryHealthLow {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
    NSDictionary *data = nil;
    id installed = nil, design0 = nil, raw0 = nil, full0 = nil, nominal0 = nil;
    if (service) {
        data = CFBridgingRelease(CopyProperty(service, "BatteryData"));
        installed = CFBridgingRelease(CopyProperty(service, "BatteryInstalled"));
        design0 = CFBridgingRelease(CopyProperty(service, "DesignCapacity"));
        raw0 = CFBridgingRelease(CopyProperty(service, "AppleRawMaxCapacity"));
        full0 = CFBridgingRelease(CopyProperty(service, "FullChargeCapacity"));
        nominal0 = CFBridgingRelease(CopyProperty(service, "NominalChargeCapacity"));
        IOObjectRelease(service);
    }
    BOOL registryBattery = service && ![installed isEqual:@NO];
    if (!registryBattery && ![self hasInternalPowerSource]) return NO;
    if (![data isKindOfClass:NSDictionary.class]) data = nil;
    long design = PositiveInt(data[@"DesignCapacity"]) ?: PositiveInt(design0);
    long full = PositiveInt(data[@"AppleRawMaxCapacity"]) ?: PositiveInt(data[@"FullChargeCapacity"])
        ?: PositiveInt(data[@"NominalChargeCapacity"]) ?: PositiveInt(raw0) ?: PositiveInt(full0) ?: PositiveInt(nominal0);
    if (design <= 0 || full <= 0) return NO;
    return (double)full / (double)design < 0.8;
}

- (BOOL)hasInternalPowerSource {
    BOOL found = NO;
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return NO;
    CFArrayRef list = IOPSCopyPowerSourcesList(info);
    if (list) {
        for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
            NSDictionary *d = (__bridge NSDictionary *)IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
            if ([d[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType] && ![d[@kIOPSIsPresentKey] isEqual:@NO]) { found = YES; break; }
        }
        CFRelease(list);
    }
    CFRelease(info);
    return found;
}

/// SIP、Gatekeeper、FileVault、防火墙（和界面一样只在启动时查一次，同样的命令、英文输出、5 秒超时；
/// 判断和 SecurityChecks.parse 一样：先看「开」的字样，再看「关」的字样，都没有算不知道）。
- (void)checkSecurity {
    NSArray *queries = @[
        @[@"/usr/bin/csrutil", @"status", @"system integrity protection status: enabled", @"system integrity protection status: disabled"],
        @[@"/usr/sbin/spctl", @"--status", @"assessments enabled", @"assessments disabled"],
        @[@"/usr/bin/fdesetup", @"status", @"filevault is on", @"filevault is off"],
        @[@"/usr/libexec/ApplicationFirewall/socketfilterfw", @"--getglobalstate", @"firewall is enabled", @"firewall is disabled"],
    ];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int off = 0;
        for (NSArray *q in queries) {
            @autoreleasepool {
                NSTask *t = [NSTask new];
                t.executableURL = [NSURL fileURLWithPath:q[0]];
                t.arguments = @[q[1]];
                NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
                env[@"LC_ALL"] = @"C";
                env[@"LANG"] = @"C";
                t.environment = env;
                NSPipe *pipe = [NSPipe pipe];
                t.standardOutput = pipe;
                t.standardError = pipe;
                t.standardInput = [NSFileHandle fileHandleWithNullDevice];
                if (![t launchAndReturnError:nil]) continue;
                NSData *out = ReadAll(pipe.fileHandleForReading.fileDescriptor, 5000, 1 << 20);
                if (t.isRunning) [t terminate];
                [t waitUntilExit];
                NSString *s = [[[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] lowercaseString];
                if (![s containsString:q[2]] && [s containsString:q[3]]) off++;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_securityIssues < 0) self->_securityIssues = off;
            [self render];
            [self trimSoon];
        });
    });
}

/// 启动时的一次性工作和界面进程退出后，把用完的堆内存还给系统。
- (void)trimSoon {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        malloc_zone_pressure_relief(NULL, 0);
    });
}

/// agent 在前台（点了程序坞图标、⌘Tab 切过来）时，把到前台的许可让给界面进程，界面才能接着到前台。
- (void)yieldToUI {
    if (!NSApp.isActive) return;
    NSRunningApplication *ui = _uiPid ? [NSRunningApplication runningApplicationWithProcessIdentifier:_uiPid] : nil;
    if (ui) [NSApp yieldActivationToApplication:ui];
    else if (NSBundle.mainBundle.bundleIdentifier)
        [NSApp yieldActivationToApplicationWithBundleIdentifier:NSBundle.mainBundle.bundleIdentifier];
}

#pragma mark 点击

- (void)clicked:(id)sender {
    NSString *frame = NSStringFromRect(_item.button.window.frame);
    double t0 = NowMs();
    if (!_uiPid) {
        [self launchUI:@[@"--panel", frame, @"--t0", [NSString stringWithFormat:@"%.1f", t0]]];
        _item.button.highlighted = YES;
        return;
    }
    if (!_uiReady) { _pendingToggle = frame; return; }
    [self post:@"toggle" body:@{@"frame": frame, @"t0": @(t0)}];
}

- (void)testClick:(NSNotification *)n { [self clicked:nil]; }

- (void)testQuit:(NSNotification *)n { [NSApp performSelector:@selector(terminate:) withObject:nil afterDelay:0]; }

- (void)testDump:(NSNotification *)n {
    NSStatusBarButton *b = _item.button;
    fprintf(stderr, "[agent] visible=%d title=\"%s\" image=%s template=%d highlighted=%d ax=\"%s\" attention=%d dynamic=%d security=%d risky=%d diskLow=%d fromUI=%d uiAttention=%d policy=%ld ui=%d ready=%d history=%d smartScanEnabled=%d menu=%s\n",
            _item.visible, b.title.UTF8String, b.image.accessibilityDescription.UTF8String ?: "-",
            b.image.template, b.highlighted, (b.accessibilityLabel ?: @"-").UTF8String, [self attention], _dynamicIssues, _securityIssues, _risky, _diskLow,
            _uiPid && _haveUIValues, _uiPid && _haveUIAttention, (long)NSApp.activationPolicy, _uiPid, _uiReady, _ringCount,
            ![self smartScanBusy], NSApp.mainMenu.itemArray.firstObject.submenu.itemArray.lastObject.title.UTF8String);
}

#pragma mark 交给界面的历史读数

static void AppendPoints(NSMutableData *d, const HistPoint *ring, int start, int count) {
    uint32_t n = (uint32_t)count;
    [d appendBytes:&n length:4];
    for (int i = 0; i < count; i++) [d appendBytes:&ring[(start + i) % HISTORY_LIMIT] length:sizeof(HistPoint)];
}

/// 拉起界面时经管道交过去：「MPS3」、存储密钥、这次会话的消息密钥、上一次完成交接的戳（进程号 + 第几次，没有时都是 0）、
/// 历史读数。只有这个子进程读得到。戳只交一次：界面读 session.state 时核对它（见 AgentLink.parseHandoff）。
- (NSData *)handoff {
    NSMutableData *d = [NSMutableData dataWithBytes:"MPS3" length:4];
    [d appendBytes:_key length:KEY_BYTES];
    [d appendBytes:_skey length:KEY_BYTES];
    int32_t pid = _stampPid;
    uint64_t gen = _stampPid ? _stampGen : 0;
    [d appendBytes:&pid length:4];
    [d appendBytes:&gen length:8];
    _stampPid = 0; _stampGen = 0;
    AppendPoints(d, _ring, _ringStart, _ringCount);
    return d;
}

/// 界面退出前把自己的历史写进缓存目录：「MPH2」+ 戳（进程号 4 字节 + 第几次 8 字节）+ 读数 + HMAC（存储密钥），
/// 格式和 HistoryCodec.signedFile 一样（有测试核对）。agent 读回来接着记，下次再交给界面。
/// 只收这次交接的那一份：戳必须就是那个界面在 exiting / relaunch 消息里报来的（pid、gen）。签名对得上（确实是这一个 agent 的
/// 界面写的）才删文件：戳对不上的是旧的（例如闲着退出被取消后没删掉的），删掉不用；别的 agent、别的程序放的文件不动。
/// 收下了返回 YES。
- (BOOL)takeHistoryBackFrom:(pid_t)expectedPid generation:(uint64_t)expectedGen {
    int dir = OpenCacheDir(_cacheDir);
    if (dir < 0) return NO;
    // 不跟随符号链接；换成 FIFO 的不会卡住（见 OpenOwnedRegularFileAt）
    int fd = OpenOwnedRegularFileAt(dir, "history.bin", 64 * 1024);
    if (fd < 0) { close(dir); return NO; }
    NSData *d = ReadAll(fd, 1000, 64 * 1024);
    close(fd);
    size_t head = 16, mac = CC_SHA256_DIGEST_LENGTH;
    if (d.length < head + 4 + mac || memcmp(d.bytes, "MPH2", 4) != 0) { close(dir); return NO; }
    const unsigned char *b = d.bytes;
    unsigned char want[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, _key, KEY_BYTES, b, d.length - mac, want);
    if (!SameBytes(want, b + d.length - mac, mac)) { close(dir); return NO; }
    unlinkat(dir, "history.bin", 0);
    close(dir);
    int32_t pid; uint64_t gen;
    memcpy(&pid, b + 4, 4);
    memcpy(&gen, b + 8, 8);
    if (!expectedPid || pid != expectedPid || gen == 0 || gen != expectedGen) return NO;
    uint32_t n; memcpy(&n, b + head, 4);
    if (n > HISTORY_LIMIT || head + 4 + (size_t)n * sizeof(HistPoint) + mac != d.length) return NO;
    HistPoint pts[HISTORY_LIMIT];
    memcpy(pts, b + head + 4, n * sizeof(HistPoint));
    for (uint32_t i = 0; i < n; i++) {
        HistPoint p = pts[i];
        double *f = (double *)&p;
        for (int k = 0; k < 9; k++) if (!isfinite(f[k])) return NO;
    }
    memcpy(_ring, pts, n * sizeof(HistPoint));
    _ringStart = 0;
    _ringCount = (int)n;
    return YES;
}

/// 界面崩溃时（不是被强制退出）它的崩溃信号处理函数留下的 ui.crash：「MPCU」+ 进程号 + HMAC（存储密钥），
/// 格式和 AgentLink.uiCrashMarker 一样（有测试核对）。对得上就删掉并返回 YES。
- (BOOL)takeUICrashMarker:(pid_t)pid {
    int dir = OpenCacheDir(_cacheDir);
    if (dir < 0) return NO;
    int fd = OpenOwnedRegularFileAt(dir, "ui.crash", 64);
    if (fd < 0) { close(dir); return NO; }
    NSData *d = ReadAll(fd, 1000, 64);
    close(fd);
    unsigned char want[8 + CC_SHA256_DIGEST_LENGTH];
    memcpy(want, "MPCU", 4);
    int32_t p = pid;
    memcpy(want + 4, &p, 4);
    CCHmac(kCCHmacAlgSHA256, _key, KEY_BYTES, want, 8, want + 8);
    BOOL ok = d.length == sizeof(want) && SameBytes(want, d.bytes, sizeof(want));
    if (ok) unlinkat(dir, "ui.crash", 0);
    close(dir);
    return ok;
}

#pragma mark 界面进程

- (void)launchUI:(NSArray<NSString *> *)args {
    if (_uiPid || _terminating) return;
    // 上一个界面刚退出、还在等它晚到的 exiting：等定了再拉（见 resolvePendingExit:announced:）
    if (_exitPending) { _deferredLaunch = args; return; }
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:_uiPath];
    NSMutableArray *a = [NSMutableArray arrayWithObjects:@"--agent-pid", [NSString stringWithFormat:@"%d", getpid()], nil];
    if (_risky >= 0) [a addObjectsFromArray:@[@"--risky", [NSString stringWithFormat:@"%d", _risky]]];
    [a addObjectsFromArray:args];
    t.arguments = a;
    // 省空间的分配方式只给常驻进程用；界面进程要流畅的动画，用默认方式
    NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
    if (env[@"MACPULSE_AGENT_REEXEC"]) [env removeObjectForKey:@"MallocSpaceEfficient"];
    [env removeObjectForKey:@"MACPULSE_AGENT_REEXEC"];
    t.environment = env;
    NSPipe *pipe = [NSPipe pipe];
    t.standardInput = pipe;
    __weak Agent *weak = self;
    // 退出状态：被哪个信号结束（0：正常退出）。见 ClassifyUIExit
    t.terminationHandler = ^(NSTask *task) {
        int sig = task.terminationReason == NSTaskTerminationReasonUncaughtSignal ? task.terminationStatus : 0;
        [weak onMain:@[@(task.processIdentifier), @(sig)]];
    };
    _uiReady = NO;
    _haveUIAttention = NO;
    _haveUIValues = NO;
    _exitingPid = 0; _exitingGen = 0;
    _recvSeq = 0;
    // 每个界面会话一把新的消息密钥：以前的会话录下的消息（序号从 0 重新开始）在这里对不上
    arc4random_buf(_skey, KEY_BYTES);
    _uiLaunchedAt = NowMs();
    NSError *err = nil;
    if (![t launchAndReturnError:&err]) {
        NSLog(@"MacPulse: could not start the window process: %@", err);
        _item.button.highlighted = NO;
        return;
    }
    _uiTask = t;
    _uiPid = t.processIdentifier;
    // 管道的缓冲区（64 KB）放得下：密钥 + 150 个读数约 12 KB，写完就关，不会卡住
    NSData *d = [self handoff];
    int fd = pipe.fileHandleForWriting.fileDescriptor;
    const char *p = d.bytes; size_t left = d.length;
    while (left > 0) { ssize_t w = write(fd, p, left); if (w <= 0) break; p += w; left -= (size_t)w; }
    [pipe.fileHandleForWriting closeFile];
}

/// 界面把 agent 重新拉起来了：存储密钥和新的消息密钥从管道读，接着为这个界面服务。
/// 只认真正拉起自己的那个界面：父进程就是 --adopt-ui 给的进程号，它的程序文件是本应用包里的 MacPulseUI。
- (void)adoptUI:(pid_t)pid {
    NSData *d = ReadAll(STDIN_FILENO, 2000, 4 + 2 * KEY_BYTES);
    NSString *path = PathOfPid(pid);
    if (getppid() != pid || d.length != 4 + 2 * KEY_BYTES || memcmp(d.bytes, "MPA2", 4) != 0
        || !path || ![path isEqualToString:_uiPath]) {
        // 这个 agent 只是为那个界面拉起来的（没有初始窗口）：界面已经不在了（例如刚被强制退出）或请求不对，
        // 留下来就成了没人要的进程，直接退出（单实例锁跟着释放）
        NSLog(@"MacPulse: invalid --adopt-ui request, quitting");
        [self removeSessionFiles];
        exit(0);
    }
    memcpy(_key, (const char *)d.bytes + 4, KEY_BYTES);
    memcpy(_skey, (const char *)d.bytes + 4 + KEY_BYTES, KEY_BYTES);
    // 存储密钥换成了界面交回的那把：崩溃标记用它重新算（界面用这把核对）
    PrepareCrashMarker(_key, getpid());
    _uiPid = pid;
    _uiReady = YES;
    _uiLaunchedAt = NowMs();
    // 界面收到后重新报一遍 ready 和菜单栏要显示的数
    [self post:@"hello" body:nil];
    [self watchAdoptedUI:pid];
}

/// 不是自己拉起的界面（没有 NSTask）：用 kqueue 的 NOTE_EXITSTATUS 等它退出，拿到退出状态（被哪个信号结束）。
/// 系统不给（或登记前它就退出了）时退回只知道「退出了」的办法，这时只能看崩溃标记（见 ClassifyUIExit）。
- (void)watchAdoptedUI:(pid_t)pid {
    __weak Agent *weak = self;
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    int kq = WatchExitStatus(pid);
    if (kq >= 0) {
        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)kq, 0, q);
        __block BOOL fired = NO;
        dispatch_source_set_event_handler(src, ^{
            int sig = -1;
            if (fired || !ReadExitSignal(kq, &sig)) return;
            fired = YES;
            [weak onMain:@[@(pid), @(sig)]];
        });
        dispatch_source_set_cancel_handler(src, ^{ close(kq); });
        dispatch_resume(src);
        _uiWatch = src;
        return;
    }
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, q);
    dispatch_source_set_event_handler(src, ^{ [weak onMain:@[@(pid), @(-1)]]; });
    dispatch_resume(src);
    _uiWatch = src;
    // 进程可能在登记之前就已经退出了
    if (kill(pid, 0) != 0 && errno == ESRCH) [self uiExited:pid signal:-1];
}

- (void)uiReady:(NSNotification *)n {
    NSDictionary *u = [self verified:n];
    if (!u) return;
    _uiReady = YES;
    // 界面闲着退出又取消了（它重新报 ready）：那次交接作废，存下的文件它自己删掉，这里也不再收
    _exitingPid = 0; _exitingGen = 0;
    [self yieldToUI];
    // 程序坞里只留一个 MacPulse：界面进程有窗口、在前台时由它占程序坞图标，agent 退到后台；
    // 只为面板启动的界面进程不进程序坞，图标还是 agent 的
    if ([u[@"regular"] boolValue]) [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    if ([u[@"panel"] boolValue]) { _panelOpen = YES; _item.button.highlighted = YES; }
    if (_pendingToggle) { [self post:@"toggle" body:@{@"frame": _pendingToggle, @"t0": @(NowMs())}]; _pendingToggle = nil; }
    if (_pendingMain) { [self post:@"showMain" body:nil]; _pendingMain = NO; _pendingActivate = NO; }
    if (_pendingSettings) { [self post:@"showSettings" body:nil]; _pendingSettings = NO; _pendingActivate = NO; }
    if (_pendingActivate) { [self post:@"activate" body:nil]; _pendingActivate = NO; }
    if (_pendingRun) { [self post:@"run" body:@{@"command": _pendingRun}]; _pendingRun = nil; }
}

- (void)uiStateMessage:(NSNotification *)n {
    NSDictionary *u = [self verified:n];
    if (!u) return;
    if ([u[@"cpu"] isKindOfClass:NSNumber.class] && [u[@"mem"] isKindOfClass:NSNumber.class]) {
        _haveUIValues = YES;
        _uiCPU = [u[@"cpu"] doubleValue];
        _uiMem = [u[@"mem"] doubleValue];
    }
    // 界面第一次完整采样、安全检查有结果之前不报项数（见 AgentBridge.currentState）：这期间用自己算的，图标不会先闪回正常
    if ([u[@"attention"] isKindOfClass:NSNumber.class]) {
        _haveUIAttention = YES;
        _uiState = [u[@"attention"] intValue];
    }
    _smartScanRunning = [u[@"smartScan"] boolValue];
    if (u[@"risky"] && [u[@"risky"] intValue] >= 0) _risky = [u[@"risky"] intValue];
    if (u[@"security"] && [u[@"security"] intValue] >= 0) _securityIssues = [u[@"security"] intValue];
    _show = [u[@"show"] boolValue];
    int metric = [u[@"metric"] intValue];
    _metric = metric >= 0 && metric <= 2 ? metric : 1;
    double interval = [u[@"interval"] doubleValue];
    _interval = (interval == 1 || interval == 2 || interval == 5) ? interval : 2;
    [self render];
}

- (void)uiDock:(NSNotification *)n {
    NSDictionary *u = [self verified:n];
    if (!u) return;
    if ([u[@"regular"] boolValue]) [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
}

- (void)uiPanel:(NSNotification *)n {
    NSDictionary *u = [self verified:n];
    if (!u) return;
    _panelOpen = [u[@"open"] boolValue];
    _item.button.highlighted = _panelOpen;
}

/// 用户在界面里选了退出：界面退出后 agent 也退出。界面退出前等 ack；比界面退出晚到的也认（见 verifiedLate:）。
- (void)uiQuitAll:(NSNotification *)n {
    if ([self verified:n]) { _quitAfterUI = YES; [self ack]; return; }
    if (![self verifiedLate:n]) return;
    [self removeSessionFiles];
    [NSApp terminate:nil];
}

/// 换语言后重新打开：界面退出后由 agent 再拉起来。
- (void)uiRelaunch:(NSNotification *)n {
    NSDictionary *u = [self verified:n];
    if (u) {
        _relaunchAfterUI = YES;
        [self noteHandoff:u from:_uiPid];
        [self ack];
        return;
    }
    u = [self verifiedLate:n];
    if (!u || _terminating) return;
    // 比「界面已退出」晚到：交接在这里才算完成
    uint64_t gen = [self generationIn:u];
    if (_exitPending && _pendingPid == _lastPid) {
        // 还在等这个界面的消息：就当它退出前说过了（交接、重新打开都在 finishUIExit 里做）
        _relaunchAfterUI = YES;
        [self resolvePendingExit:gen announced:YES];
        return;
    }
    if (gen && [self takeHistoryBackFrom:_lastPid generation:gen]) { _stampPid = _lastPid; _stampGen = gen; }
    [self launchUI:@[@"--main"]];
}

- (uint64_t)generationIn:(NSDictionary *)u {
    return [u[@"gen"] isKindOfClass:NSNumber.class] ? [u[@"gen"] unsignedLongLongValue] : 0;
}

/// 界面在 exiting / relaunch 里报来交接的戳（两个文件都写好了）。
- (void)noteHandoff:(NSDictionary *)u from:(pid_t)pid {
    id gen = u[@"gen"];
    if (![gen isKindOfClass:NSNumber.class] || [gen unsignedLongLongValue] == 0) return;
    _exitingPid = pid;
    _exitingGen = [gen unsignedLongLongValue];
}

/// 界面闲着要退出了：程序坞图标马上交回 agent；界面在前台的话，前台也交给 agent（菜单换成 agent 的小菜单）。
- (void)uiExiting:(NSNotification *)n {
    NSDictionary *u = [self verified:n];
    if (u) {
        [self noteHandoff:u from:_uiPid];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        if ([u[@"active"] boolValue]) [NSApp activate];
        return;
    }
    // 比「界面已退出」晚到（和 relaunch、quitAll 一样宽限 3 秒，只认刚退出的那个会话）：交接在这里才算完成
    u = [self verifiedLate:n];
    if (!u || _terminating) return;
    uint64_t gen = [self generationIn:u];
    if (_exitPending && _pendingPid == _lastPid) {
        [self resolvePendingExit:gen announced:YES];
        if ([u[@"active"] boolValue]) [NSApp activate];
        return;
    }
    // 已经不等了（晚了半秒以上）：只要还没拉起新的界面，交接照收
    if (gen && !_stampPid && [self takeHistoryBackFrom:_lastPid generation:gen]) { _stampPid = _lastPid; _stampGen = gen; }
}

/// 界面退出的消息交给主线程。不经过主队列（dispatch main queue）：退出（⌘Q）可能是在主队列的回调里发起的，
/// 等界面退出期间主队列排不上，用主线程的 run loop 才收得到。
- (void)onMain:(NSArray *)args {
    [self performSelectorOnMainThread:@selector(uiExitedNote:) withObject:args waitUntilDone:NO
                                modes:@[NSRunLoopCommonModes, NSModalPanelRunLoopMode, NSDefaultRunLoopMode]];
}

- (void)uiExitedNote:(NSArray *)args {
    [self uiExited:[args[0] intValue] signal:[args[1] intValue]];
}

/// sig：界面被哪个信号结束（0：正常退出；-1：拿不到退出状态）。
- (void)uiExited:(pid_t)pid signal:(int)sig {
    if (!_uiPid || pid != _uiPid) return;
    // 交接完成了没有（界面报来了戳）：没完成的话存下的文件都不收，也不让下一个界面读 session.state
    BOOL handoffDone = _exitingPid == pid && _exitingGen > 0;
    uint64_t handoffGen = _exitingGen;
    _exitingPid = 0; _exitingGen = 0;
    _stampPid = 0; _stampGen = 0;
    // 界面怎么退出的（见 ClassifyUIExit）：拿得到退出状态时（自己拉起的看 NSTask，--adopt-ui 时看 kqueue），
    // 被 SIGKILL 以外的信号结束都算崩溃（栈溢出在别的线程上时留不下崩溃标记）；SIGKILL 又没有标记的是被强制退出
    // （活动监视器的「强制退出」、kill -9）：和以前强制退出 MacPulse 一样，整个应用都退出，存下的状态不留。
    // 拿不到退出状态时只看崩溃标记和它退出前说过没有（闲着退出、用户选了退出、换语言重新打开）。
    // 正常退出却还没说一声的：交接消息可能比「进程已退出」晚到（例如 agent 正好被暂停了一下），先等一会儿再定
    BOOL announced = handoffDone || _quitAfterUI || _relaunchAfterUI;
    BOOL marker = [self takeUICrashMarker:pid];
    UIExitKind kind = ClassifyUIExit(sig, announced, marker);
    if (_testHooks) fprintf(stderr, "[agent] ui %d exited: signal=%d announced=%d marker=%d kind=%d\n", pid, sig, announced, marker, (int)kind);
    if (kind == UIExitForceQuit) _quitAfterUI = YES;
    BOOL quickCrash = kind == UIExitCrashed && !_quitAfterUI && NowMs() - _uiLaunchedAt < 5000;
    if (quickCrash) _lastQuickCrash = NowMs();
    if (_uiWatch) { dispatch_source_cancel(_uiWatch); _uiWatch = nil; }
    // 记下这个会话：它退出前发的 exiting / quitAll / relaunch 可能还在路上
    _lastPid = _uiPid;
    memcpy(_lastSkey, _skey, KEY_BYTES);
    _lastRecvSeq = _recvSeq;
    _lastUntil = NowMs() + 3000;
    _uiTask = nil;
    _uiPid = 0;
    _uiReady = NO;
    _haveUIAttention = NO;
    _haveUIValues = NO;
    _smartScanRunning = NO;
    _panelOpen = NO;
    _pendingToggle = nil; _pendingMain = NO; _pendingActivate = NO; _pendingSettings = NO; _pendingRun = nil;
    _item.button.highlighted = NO;
    // 界面写到一半的状态文件（崩溃时）不留
    [self removeTempFiles];
    if (_quitAfterUI) {
        [self quitWithUI];
        return;
    }
    if (kind == UIExitWaitThenClean || kind == UIExitWaitThenQuit) {
        _exitPending = YES;
        _pendingPid = pid;
        _pendingQuit = kind == UIExitWaitThenQuit;
        // 用 run loop 的定时器，不用主队列（理由见 onMain:）
        __weak Agent *weak = self;
        _exitTimer = [NSTimer timerWithTimeInterval:UI_EXIT_GRACE repeats:NO block:^(NSTimer *timer) {
            [weak resolvePendingExit:0 announced:NO];
        }];
        for (NSRunLoopMode mode in @[NSRunLoopCommonModes, NSModalPanelRunLoopMode])
            [NSRunLoop.mainRunLoop addTimer:_exitTimer forMode:mode];
        return;
    }
    [self finishUIExit:pid generation:handoffDone ? handoffGen : 0 quickCrash:quickCrash];
}

/// 界面退出时没说一声，等到了晚到的 exiting / relaunch（announced，gen 是它报来的戳），或者等不到了。
/// 等不到、又拿不到退出状态时当作被强制退出：整个应用一起退出（等的期间要拉起的界面也不拉了）。
- (void)resolvePendingExit:(uint64_t)gen announced:(BOOL)announced {
    if (!_exitPending) return;
    if (_testHooks) fprintf(stderr, "[agent] pending exit resolved: announced=%d gen=%llu\n", announced, (unsigned long long)gen);
    _exitPending = NO;
    [_exitTimer invalidate];
    _exitTimer = nil;
    if (!announced && _pendingQuit) {
        _deferredLaunch = nil;
        _quitAfterUI = YES;
        [self quitWithUI];
        return;
    }
    [self finishUIExit:_pendingPid generation:gen quickCrash:NO];
}

/// 界面退出、要整个应用一起退出（用户选了退出、界面被强制退出）：存下的状态不留。
- (void)quitWithUI {
    [self removeSessionFiles];
    if (_terminating) [NSApp replyToApplicationShouldTerminate:YES];
    else [NSApp terminate:nil];
}

/// 界面退出后 agent 接着跑：收下交接（gen：界面报来的戳，0 表示没完成交接），程序坞图标、菜单、采样交回 agent。
- (void)finishUIExit:(pid_t)pid generation:(uint64_t)gen quickCrash:(BOOL)quickCrash {
    if (gen && [self takeHistoryBackFrom:pid generation:gen]) { _stampPid = pid; _stampGen = gen; }
    // 界面退出了，程序坞图标交回 agent（和以前一样，MacPulse 一直在程序坞里）
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    BOOL wasChinese = gChinese;
    [self readPrefs];
    if (wasChinese != gChinese || _menuChinese != gChinese) [self buildMenu];
    [self sampleNow];
    [self render];
    [self reschedule];
    [self trimSoon];
    if (_relaunchAfterUI) {
        _relaunchAfterUI = NO;
        if (!quickCrash) [self launchUI:@[@"--main"]];
    }
    // 等的期间点了图标、打开主窗口等：现在拉起来
    NSArray<NSString *> *deferred = _deferredLaunch;
    _deferredLaunch = nil;
    if (deferred) [self launchUI:deferred];
}

- (void)removeTempFiles {
    int dir = OpenCacheDir(_cacheDir);
    if (dir < 0) return;
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:_cacheDir error:nil];
    for (NSString *name in names) {
        if ([name hasPrefix:@".session-"] || [name hasPrefix:@".history-"] || [name hasPrefix:@".quit-"] || [name hasPrefix:@".crash-"])
            unlinkat(dir, name.fileSystemRepresentation, 0);
    }
    close(dir);
}

/// 用户选了退出：下次打开是全新的一次（和以前退出应用一样），保存的界面状态不留。
- (void)removeSessionFiles {
    [self removeTempFiles];
    int dir = OpenCacheDir(_cacheDir);
    if (dir < 0) return;
    for (NSString *name in @[@"session.state", @"history.bin"])
        unlinkat(dir, name.fileSystemRepresentation, 0);
    close(dir);
}

/// 退出标记和崩溃标记只在新的一次启动时清（退出时的 removeSessionFiles 不能删它们：界面的看门狗还要看）。
- (void)removeQuitMarker {
    int dir = OpenCacheDir(_cacheDir);
    if (dir < 0) return;
    unlinkat(dir, "agent.quit", 0);
    unlinkat(dir, "agent.crash", 0);
    unlinkat(dir, "ui.crash", 0);
    close(dir);
}

/// 用户让 agent 退出（⌘Q、程序坞菜单）时先留下「是故意退出的」标记：界面的看门狗看到它就不会把 agent 拉回来，
/// 而是自己也退出（界面卡住超过 4.5 秒、还没开始收消息时也一样）。
/// 这个标记写不成也没关系：看门狗只在看到崩溃标记（AgentCore.h 的 CrashSignalHandler 写的）时才拉回 agent，
/// 没有崩溃标记一律当作用户让它退出的（包括被强制退出）。
/// 内容：「MPQ1」+ 进程号（4 字节）+ 用存储密钥算的 HMAC-SHA256；文件 0600，先写临时文件再改名。
- (void)writeQuitMarker {
    int dir = OpenCacheDir(_cacheDir);
    if (dir < 0) return;
    unsigned char buf[8 + CC_SHA256_DIGEST_LENGTH];
    memcpy(buf, "MPQ1", 4);
    int32_t pid = getpid();
    memcpy(buf + 4, &pid, 4);
    CCHmac(kCCHmacAlgSHA256, _key, KEY_BYTES, buf, 8, buf + 8);
    char tmp[32];
    snprintf(tmp, sizeof(tmp), ".quit-%d", (int)pid);
    unlinkat(dir, tmp, 0);
    int fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd >= 0) {
        BOOL ok = write(fd, buf, sizeof(buf)) == (ssize_t)sizeof(buf);
        close(fd);
        if (!ok || renameat(dir, tmp, dir, "agent.quit") != 0) unlinkat(dir, tmp, 0);
    }
    close(dir);
}

#pragma mark 程序坞、切换应用、退出

- (void)openMain {
    [self yieldToUI];
    if (!_uiPid) [self launchUI:@[@"--main"]];
    else if (!_uiReady) _pendingMain = YES;
    else [self post:@"showMain" body:nil];
}

/// 点程序坞图标、在访达里再次打开 MacPulse：打开主窗口（以前也是这样）。
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    if (!_uiPid && _lastQuickCrash > 0 && NowMs() - _lastQuickCrash < 2000) return NO;
    [self openMain];
    return NO;
}

/// ⌘Q、程序坞里的「退出」：界面在跑就请它退出（它会把 quitAll 发回来）。界面退出前最多等 3.5 秒收尾（测速、AI 额度查询），
/// 这里最多等 4.5 秒。
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (!_uiPid) {
        [self removeSessionFiles];
        return NSTerminateNow;
    }
    if (_terminating) return NSTerminateLater;
    _terminating = YES;
    _quitAfterUI = YES;
    [self writeQuitMarker];
    [self post:@"quit" body:nil];
    // 保险：用 run loop 的定时器，不用主队列（理由见 onMain:）
    NSTimer *fallback = [NSTimer timerWithTimeInterval:4.5 repeats:NO block:^(NSTimer *timer) {
        if (self->_uiPid) {
            [self removeSessionFiles];
            [NSApp replyToApplicationShouldTerminate:YES];
        }
    }];
    for (NSRunLoopMode mode in @[NSRunLoopCommonModes, NSModalPanelRunLoopMode])
        [NSRunLoop.mainRunLoop addTimer:fallback forMode:mode];
    return NSTerminateLater;
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)app { return YES; }

@end

/// 锁一直开着到进程结束（退出、崩溃时系统自动放开）。O_CLOEXEC：拉起的界面进程不继承，免得 agent 不在了锁还被占着。
static int gLockFd = -1;

static BOOL AcquireSingleInstanceLock(NSString *cacheDir, int waitMs) {
    int dir = OpenCacheDir(cacheDir);
    if (dir < 0) return YES;     // 缓存目录用不了：照常运行（也存不了状态，没有可保护的文件）
    // O_NONBLOCK：被换成 FIFO 的不会卡在 open 上；不是自己的普通文件就当作没有锁（照常运行）
    int fd = openat(dir, "agent.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
    close(dir);
    if (fd < 0) return YES;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid()) { close(fd); return YES; }
    double deadline = NowMs() + waitMs;
    while (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int err = errno;
        if (err != EWOULDBLOCK || NowMs() >= deadline) { close(fd); return err != EWOULDBLOCK; }
        usleep(50 * 1000);
    }
    gLockFd = fd;
    return YES;
}

int main(int argc, const char *argv[]) {
    // 让系统的内存分配器用省空间的方式（MallocSpaceEfficient）：常驻进程大部分时间在睡觉，
    // 不在乎分配快慢；实测常驻时占用从约 16 MB 降到约 11 MB。这个开关只在进程启动时读一次，
    // 所以没开时设好再把自己重新执行一遍（同一个进程号，在 NSApplication 起来之前，LaunchServices 不受影响）。
    if (!getenv("MallocSpaceEfficient") && !getenv("MACPULSE_AGENT_REEXEC")) {
        char path[PATH_MAX];
        uint32_t size = sizeof(path);
        if (_NSGetExecutablePath(path, &size) == 0) {
            setenv("MallocSpaceEfficient", "1", 1);
            setenv("MACPULSE_AGENT_REEXEC", "1", 1);
            execv(path, (char *const *)argv);
            // 执行失败就照常运行
            unsetenv("MallocSpaceEfficient");
        }
    }
    @autoreleasepool {
        // 只允许一个 agent（例如有人在已经开着时又直接运行了 Contents/MacOS/MacPulse）：拿不到锁就请正在跑的那个
        // 打开主窗口，自己什么文件都不碰就退出。界面把 agent 拉回来（--adopt-ui）时旧的刚退出，锁可能晚一点才放开，多等一会儿。
        BOOL adopting = NO;
        for (int i = 1; i < argc; i++) if (strcmp(argv[i], "--adopt-ui") == 0) adopting = YES;
        NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"com.macpulse.app";
        if (!AcquireSingleInstanceLock(CacheDirFor(bid), adopting ? 2000 : 0)) {
            if (!adopting) {
                [NSDistributedNotificationCenter.defaultCenter postNotificationName:[bid stringByAppendingString:@".split.secondInstance"]
                                                                             object:nil userInfo:nil deliverImmediately:YES];
            }
            return 0;
        }
        NSApplication *app = NSApplication.sharedApplication;
        Agent *agent = [Agent new];
        app.delegate = agent;
        [app run];
    }
    return 0;
}
