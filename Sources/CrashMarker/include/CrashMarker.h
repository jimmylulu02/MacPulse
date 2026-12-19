// 界面进程（MacPulseUI）的崩溃标记：和 agent 用的是同一段 C 代码（Agent/AgentCore.h），只是类型是「MPCU」、文件是 ui.crash。
// 界面被强制退出（kill -9、活动监视器的「强制退出」）时没有这个标记，agent 当作用户让 MacPulse 退出，自己也退出；
// 崩溃时（SEGV / BUS / ILL / FPE / ABRT / TRAP / SYS）留下签过名的标记，agent 照旧留着、菜单栏图标不消失。

#ifndef MACPULSE_CRASH_MARKER_H
#define MACPULSE_CRASH_MARKER_H

/// 准备好标记（「MPCU」+ pid + HMAC-SHA256(key)）和写到哪里（dir 里的 ui.crash）。dir：缓存目录描述符，之后一直开着。
/// keyLength 必须是 32。
void MPUICrashMarkerPrepare(int dir, const unsigned char *key, int keyLength, int pid);

/// 准备好标记并登记崩溃信号的处理函数（处理函数写完标记后照常崩溃，系统照样生成崩溃报告）。
void MPUICrashMarkerInstall(int dir, const unsigned char *key, int keyLength);

/// 测试用：现在就按崩溃时的写法写一次。
void MPUICrashMarkerWriteNow(void);

#endif
