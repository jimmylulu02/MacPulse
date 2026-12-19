// agent 里不依赖 AppKit 的几段 C 代码，单独放在这里，测试（Tests/MacPulseTests/AgentCoreTests.swift）直接用 clang 编译、运行它们。
// 只在 MacPulseAgent.m 里 #include 一次。

#ifndef MACPULSE_AGENT_CORE_H
#define MACPULSE_AGENT_CORE_H

#include <CommonCrypto/CommonHMAC.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define CORE_KEY_BYTES 32

#pragma mark 只读自己的普通文件

/// 在已核对过的目录里打开一个只读的普通文件：不跟随符号链接；带 O_NONBLOCK 打开，
/// 换成 FIFO（命名管道）的不会卡在 open 上（没有写端时阻塞 open 会一直等下去），打开后再核对类型。
/// 必须是自己的普通文件、不超过 limit 字节；否则返回 -1。返回的描述符已经去掉了 O_NONBLOCK。
static __attribute__((unused)) int OpenOwnedRegularFileAt(int dir, const char *name, off_t limit) {
    int fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid() || st.st_size > limit) { close(fd); return -1; }
    int flags = fcntl(fd, F_GETFL);
    if (flags >= 0) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
    return fd;
}

#pragma mark 崩溃标记

/// 进程崩溃时（不是被强制退出、不是正常退出）在缓存目录里留下的标记：4 字节的类型 + 进程号（4 字节，小端）+
/// HMAC-SHA256（存储密钥）。agent 用「MPC1」写 agent.crash：界面的看门狗只在看到它时才把 agent 拉回来；
/// 界面进程用「MPCU」写 ui.crash（Sources/CrashMarker 编进界面，用的就是这里的代码）：agent 只在看到它时才当作界面崩溃、
/// 自己留着；没有标记的（kill -9、活动监视器的「强制退出」）都当作用户让它退出，另一个进程也跟着退出。
/// 格式和 AgentLink.crashMarker / uiCrashMarker 一样（有测试核对）。
///
/// 信号处理函数里只能调用异步信号安全的函数，所以内容、临时文件名、目录描述符都在启动时准备好，崩溃时只做
/// unlinkat / openat / write / close / renameat：先写一个只有自己知道名字的临时文件（O_CREAT | O_EXCL | O_NOFOLLOW |
/// O_NONBLOCK，0600），再改名盖到标记文件上。不打开标记文件本身：它被换成硬链接时不会改写链接到的文件，
/// 换成 FIFO（命名管道）时不会卡住，换成符号链接时不跟随（改名只替换目录里的这个名字）。
#define CRASH_MARKER_BYTES (8 + CC_SHA256_DIGEST_LENGTH)
static unsigned char gCrashMarker[CRASH_MARKER_BYTES];
static volatile sig_atomic_t gCrashMarkerReady = 0;
static int gCrashDir = -1;
static char gCrashTemp[64];          // 「.crash-<进程号>-<随机数>」：启动时定好
static char gCrashName[32] = "agent.crash";
static const int kCrashSignals[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGSYS };

/// 用当前的存储密钥和进程号算好标记（启动时、界面把 agent 拉回来换了密钥后各调用一次）。magic：4 个字符。
static __attribute__((unused)) void PrepareCrashMarkerWithMagic(const char *magic, const unsigned char key[CORE_KEY_BYTES], int32_t pid) {
    unsigned char buf[CRASH_MARKER_BYTES];
    memcpy(buf, magic, 4);
    memcpy(buf + 4, &pid, 4);
    CCHmac(kCCHmacAlgSHA256, key, CORE_KEY_BYTES, buf, 8, buf + 8);
    gCrashMarkerReady = 0;
    memcpy(gCrashMarker, buf, sizeof(buf));
    gCrashMarkerReady = 1;
}

/// agent 的标记（MPC1）。
static __attribute__((unused)) void PrepareCrashMarker(const unsigned char key[CORE_KEY_BYTES], int32_t pid) {
    PrepareCrashMarkerWithMagic("MPC1", key, pid);
}

/// 定下写到哪里：dir 是已核对过的缓存目录描述符（进程结束前一直开着），name 是标记文件名。
/// 临时文件名带进程号和随机数，崩溃时不用再算。
static __attribute__((unused)) void SetCrashMarkerFile(int dir, const char *name) {
    gCrashDir = dir;
    strlcpy(gCrashName, name, sizeof(gCrashName));
    snprintf(gCrashTemp, sizeof(gCrashTemp), ".crash-%d-%08x%08x", (int)getpid(), arc4random(), arc4random());
}

/// 写标记：只用异步信号安全的函数。临时文件名事先没人知道；万一已经有同名的东西（上一个同进程号的进程留下的、
/// 有人放的硬链接 / FIFO），先只删掉这个名字（不碰它指向的内容）再独占地新建。
static void WriteCrashMarker(void) {
    if (!gCrashMarkerReady || gCrashDir < 0 || !gCrashTemp[0]) return;
    unlinkat(gCrashDir, gCrashTemp, 0);
    int fd = openat(gCrashDir, gCrashTemp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
    if (fd < 0) return;
    ssize_t n = write(fd, gCrashMarker, sizeof(gCrashMarker));
    close(fd);
    if (n != (ssize_t)sizeof(gCrashMarker) || renameat(gCrashDir, gCrashTemp, gCrashDir, gCrashName) != 0)
        unlinkat(gCrashDir, gCrashTemp, 0);
}

static void CrashSignalHandler(int sig) {
    WriteCrashMarker();
#ifdef AGENT_CORE_TEST
    // 测试里不真的崩溃（免得每跑一次测试就多一份崩溃报告），用退出码报告收到的信号
    _exit(100 + sig);
#endif
    // 照常崩溃（系统照样生成崩溃报告）
    signal(sig, SIG_DFL);
    raise(sig);
}

/// 登记崩溃信号的处理函数，标记写到 dir 里的 name。栈溢出时原来的栈用不了，处理函数在单独的栈上运行。
/// 限制：sigaltstack 是按线程的，这里只给调用它的线程（主线程）装了备用栈。别的线程（GCD 的工作线程等）栈溢出时，
/// 处理函数没有栈可用，进程直接死掉、留不下标记。所以标记只是「确实崩溃了」的证据，不是唯一的判断：
/// agent 拿得到界面的退出状态时（自己拉起的界面看 NSTask，--adopt-ui 时用 kqueue 的 NOTE_EXITSTATUS），
/// 被 SIGKILL 以外的信号结束一律当作崩溃（见 ClassifyUIExit）；只有拿不到退出状态时才只看标记。
/// 不给每个线程都装：GCD 的线程不经过我们的代码创建，每个线程再多 64 KB 也不值得。
static __attribute__((unused)) void InstallCrashHandlersNamed(int dir, const char *name) {
    SetCrashMarkerFile(dir, name);
    static char altStack[64 * 1024];
    stack_t ss = { .ss_sp = altStack, .ss_size = sizeof(altStack), .ss_flags = 0 };
    sigaltstack(&ss, NULL);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = CrashSignalHandler;
    sa.sa_flags = SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    for (size_t i = 0; i < sizeof(kCrashSignals) / sizeof(kCrashSignals[0]); i++) sigaction(kCrashSignals[i], &sa, NULL);
}

/// agent：写 agent.crash。
static __attribute__((unused)) void InstallCrashHandlers(int dir) { InstallCrashHandlersNamed(dir, "agent.crash"); }

#pragma mark 界面怎么退出的

/// 界面进程退出后 agent 怎么做。
typedef enum {
    UIExitClean = 0,        // 好好退出的（闲着退出、换语言、用户选了退出）：照常
    UIExitCrashed,          // 崩溃了：agent 留着（菜单栏图标不消失），状态不收
    UIExitForceQuit,        // 被强制退出（活动监视器的「强制退出」、kill -9）：整个应用一起退出
    UIExitWaitThenClean,    // 正常退出了却还没说一声：交接消息可能比「进程已退出」晚到，等一会儿再定交接；等不到也照常
    UIExitWaitThenQuit,     // 不知道怎么退出的、也没说一声、没有崩溃标记：等一会儿晚到的 exiting；等不到当作被强制退出
} UIExitKind;

/// exitSignal：界面被哪个信号结束（0：正常退出；-1：拿不到退出状态）。announced：退出前说过（exiting 带戳、quitAll、relaunch）。
/// hasMarker：留下了对得上的 ui.crash。
/// 拿得到退出状态时不只看标记：栈溢出在别的线程上时留不下标记（见 InstallCrashHandlersNamed）。
/// SIGKILL 是「强制退出」用的信号，进程自己收不到，只有带着标记时才算崩溃。
static __attribute__((unused)) UIExitKind ClassifyUIExit(int exitSignal, int announced, int hasMarker) {
    if (exitSignal > 0) {
        if (hasMarker) return UIExitCrashed;
        // 用户或系统叫它结束的信号（强制退出、kill、Ctrl-C、终端关掉）：和以前单进程时一样，整个应用一起退出。
        // 其他信号（SEGV、BUS、栈溢出等）没写下标记也算崩溃：agent 留着
        if (exitSignal == SIGKILL || exitSignal == SIGTERM || exitSignal == SIGINT || exitSignal == SIGHUP || exitSignal == SIGQUIT)
            return UIExitForceQuit;
        return UIExitCrashed;
    }
    if (exitSignal == 0) return announced ? UIExitClean : UIExitWaitThenClean;
    if (hasMarker) return UIExitCrashed;
    return announced ? UIExitClean : UIExitWaitThenQuit;
}

/// 用 kqueue 等一个进程退出并拿到退出状态（NOTE_EXITSTATUS；不是它的父进程时，同一个用户、能给它发信号也拿得到）。
/// 返回 kqueue 描述符（O_CLOEXEC），进程已经不在了或系统不给时返回 -1（调用方退回不带退出状态的办法）。
static __attribute__((unused)) int WatchExitStatus(pid_t pid) {
    int kq = kqueue();
    if (kq < 0) return -1;
    fcntl(kq, F_SETFD, FD_CLOEXEC);
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT | NOTE_EXITSTATUS, 0, NULL);
    if (kevent(kq, &ev, 1, NULL, 0, NULL) != 0) { close(kq); return -1; }
    return kq;
}

/// 从 WatchExitStatus 的 kqueue 里取退出事件（不等）：返回 1 并填好 exitSignal（0：正常退出；被信号结束时是信号；
/// 系统没给退出状态时 -1）；还没有事件时返回 0。
static __attribute__((unused)) int ReadExitSignal(int kq, int *exitSignal) {
    struct kevent out;
    struct timespec zero = { 0, 0 };
    if (kevent(kq, NULL, 0, &out, 1, &zero) != 1 || out.filter != EVFILT_PROC || !(out.fflags & NOTE_EXIT)) return 0;
    if (!(out.fflags & NOTE_EXITSTATUS)) { *exitSignal = -1; return 1; }
    int status = (int)out.data;
    *exitSignal = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
    return 1;
}

#endif
