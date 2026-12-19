// agent 里不依赖 AppKit 的几段 C 代码，单独放在这里，测试（Tests/MacPulseTests/AgentCoreTests.swift）直接用 clang 编译、运行它们。
// 只在 MacPulseAgent.m 里 #include 一次。

#ifndef MACPULSE_AGENT_CORE_H
#define MACPULSE_AGENT_CORE_H

#include <CommonCrypto/CommonHMAC.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CORE_KEY_BYTES 32

#pragma mark 只读自己的普通文件

/// 在已核对过的目录里打开一个只读的普通文件：不跟随符号链接；带 O_NONBLOCK 打开，
/// 换成 FIFO（命名管道）的不会卡在 open 上（没有写端时阻塞 open 会一直等下去），打开后再核对类型。
/// 必须是自己的普通文件、不超过 limit 字节；否则返回 -1。返回的描述符已经去掉了 O_NONBLOCK。
static int OpenOwnedRegularFileAt(int dir, const char *name, off_t limit) {
    int fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid() || st.st_size > limit) { close(fd); return -1; }
    int flags = fcntl(fd, F_GETFL);
    if (flags >= 0) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
    return fd;
}

#pragma mark 崩溃标记

/// agent 崩溃时（不是被强制退出、不是正常退出）在缓存目录里留下的标记：「MPC1」+ 进程号（4 字节，小端）+
/// HMAC-SHA256（存储密钥）。界面的看门狗只在看到它时才把 agent 拉回来；被强制退出（kill -9、活动监视器的「强制退出」）
/// 或正常退出时没有这个标记，界面不拉回来，自己也退出。格式和 AgentLink.crashMarker 一样（有测试核对）。
/// 信号处理函数里只能调用异步信号安全的函数，所以内容事先算好放在这里，崩溃时只做 openat / write / close。
#define CRASH_MARKER_BYTES (8 + CC_SHA256_DIGEST_LENGTH)
static unsigned char gCrashMarker[CRASH_MARKER_BYTES];
static volatile sig_atomic_t gCrashMarkerReady = 0;
static int gCrashDir = -1;
static const int kCrashSignals[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGSYS };

/// 用当前的存储密钥和进程号算好标记（启动时、界面把 agent 拉回来换了密钥后各调用一次）。
static void PrepareCrashMarker(const unsigned char key[CORE_KEY_BYTES], int32_t pid) {
    unsigned char buf[CRASH_MARKER_BYTES];
    memcpy(buf, "MPC1", 4);
    memcpy(buf + 4, &pid, 4);
    CCHmac(kCCHmacAlgSHA256, key, CORE_KEY_BYTES, buf, 8, buf + 8);
    gCrashMarkerReady = 0;
    memcpy(gCrashMarker, buf, sizeof(buf));
    gCrashMarkerReady = 1;
}

static void CrashSignalHandler(int sig) {
    if (gCrashMarkerReady && gCrashDir >= 0) {
        // 不跟随符号链接；只写一次，界面核对长度和签名
        int fd = openat(gCrashDir, "agent.crash", O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd >= 0) {
            (void)write(fd, gCrashMarker, sizeof(gCrashMarker));
            close(fd);
        }
    }
#ifdef AGENT_CORE_TEST
    // 测试里不真的崩溃（免得每跑一次测试就多一份崩溃报告），用退出码报告收到的信号
    _exit(100 + sig);
#endif
    // 照常崩溃（系统照样生成崩溃报告）
    signal(sig, SIG_DFL);
    raise(sig);
}

/// 登记崩溃信号的处理函数。dir：已核对过的缓存目录描述符（进程结束前一直开着）。
/// 栈溢出时原来的栈用不了，处理函数在单独的栈上运行。
static void InstallCrashHandlers(int dir) {
    gCrashDir = dir;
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

#pragma mark 磁盘可用空间的估算

/// 磁盘告警（可用 < 15%）用的「重要用途可用空间」估算。精确值（含可清除空间）要问 CacheDelete，比较慢；
/// statfs 很快，但不含可清除空间。所以用上次精确查询的结果，加上从那以后 statfs 量到的变化来估算。
///
/// rawNow：现在 statfs 的可用空间；exactAvail、exactRaw：上次精确查询时的结果和同一时刻 statfs 的可用空间；
/// sinceExactMs：距上次精确查询的毫秒数（还没查过、要求重新查时传负数）。返回估算值；返回负数表示这次要精确查询。
///
/// 不能用「statfs + 上次的可清除空间」：系统清掉可清除空间后 statfs 变多，而重要用途可用空间并没有变，
/// 会把同一块空间算两次（例如 13% 可用、其中 8% 可清除，清掉后算成 21%，告警被错误地撤掉）。
/// statfs 的变化分不清是删了文件（可用空间真的变多）还是清掉了可清除空间（不变），所以变化超过磁盘的 0.5% 就精确查一次；
/// 不到 0.5% 时估算误差也不到 0.5 个百分点，小于下面离 15% 不到 1.5 个百分点就精确查的安全带，告警判断不会错。
static double EstimateImportantFree(double rawNow, double exactAvail, double exactRaw, double total, double sinceExactMs) {
    if (!(total > 0) || sinceExactMs < 0 || sinceExactMs > 60 * 1000 || exactAvail < 0 || exactRaw < 0) return -1;
    double delta = rawNow - exactRaw;
    if (fabs(delta) > total * 0.005) return -1;
    double estimate = exactAvail + delta;
    if (estimate < 0) estimate = 0;
    if (fabs(estimate / total - 0.15) < 0.015) return -1;
    return estimate;
}

#endif
