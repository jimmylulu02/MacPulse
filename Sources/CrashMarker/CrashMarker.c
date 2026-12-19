// 见 include/CrashMarker.h。代码在 Agent/AgentCore.h 里，和 agent 共用一份（同样的异步信号安全写法、同样的测试）。
#include "../../Agent/AgentCore.h"
#include "CrashMarker.h"

#define UI_CRASH_NAME "ui.crash"

void MPUICrashMarkerPrepare(int dir, const unsigned char *key, int keyLength, int pid) {
    if (dir < 0 || !key || keyLength != CORE_KEY_BYTES) return;
    PrepareCrashMarkerWithMagic("MPCU", key, (int32_t)pid);
    SetCrashMarkerFile(dir, UI_CRASH_NAME);
}

void MPUICrashMarkerInstall(int dir, const unsigned char *key, int keyLength) {
    if (dir < 0 || !key || keyLength != CORE_KEY_BYTES) return;
    PrepareCrashMarkerWithMagic("MPCU", key, (int32_t)getpid());
    InstallCrashHandlersNamed(dir, UI_CRASH_NAME);
}

void MPUICrashMarkerWriteNow(void) { WriteCrashMarker(); }
