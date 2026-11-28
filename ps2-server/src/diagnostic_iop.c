/* DIAG-13: one read-only driver query AFTER a stall, never from the monitor.
 * This synchronous SDK RPC may not return. Let this worker remain blocked;
 * never retry, cancel its SDK state, reset IOP, or block the screen/transfer.
 * A pending request does not distinguish EE RPC wakeup, SIF or IOP failures.
 */
#include <string.h>
#include <errno.h>
#include <kernel.h>
#include <netman.h>
#include "diagnostics.h"

extern void *_gp;
static unsigned char g_statsStack[0x2000] __attribute__((aligned(16)));
static int g_statsSema = -1, g_statsStarted;

static void statsThread(void *arg)
{
    struct NetManEthStatus status;
    int result, old, noArgs = 0;
    (void)arg;
    for (;;) {
        WaitSema(g_statsSema);
        g_apaDiag.iopStatsCalls++;
        memset(&status, 0, sizeof(status));
        /* Owner SDK NetManIoctlResult has a fixed 64-byte output buffer. */
        if (sizeof(status) > 64)
            result = -EINVAL;
        else
            result = NetManIoctl(NETMAN_NETIF_IOCTL_ETH_GET_STATUS,
                                 &noArgs, 0, &status, sizeof(status));
        old = DIntr();
        g_apaDiag.iopStatsResult = result;
        if (result == 0) {
            /* Driver link/mode are cached, NOT fresh PHY reads. Runtime
             * counters are a driver copy, not an atomic hardware snapshot. */
            g_apaDiag.iopLink = status.LinkStatus;
            g_apaDiag.iopMode = status.LinkMode;
            g_apaDiag.iopRxDrop = status.stats.RxDroppedFrameCount;
            g_apaDiag.iopRxError = status.stats.RxErrorCount;
            g_apaDiag.iopRxOverrun = status.stats.RxFrameOverrunCount;
            g_apaDiag.iopRxFcs = status.stats.RxFrameBadFCSCount;
            g_apaDiag.iopRxAlign = status.stats.RxFrameBadAlignmentCount;
            g_apaDiag.iopRxAlloc = status.stats.RxAllocFail;
            g_apaDiag.iopTxError = status.stats.TxErrorCount;
            g_apaDiag.iopTxCollision = status.stats.TxFrameCollisionCount;
        }
        g_apaDiag.iopStatsDone++;
        if (old) EIntr();
    }
}

void apaDiagRequestIopStats(uint32_t at)
{
    /* Only monitor thread calls this. One query per ELF run, including errors
     * and intermittent recovery; normal transfers never schedule an RPC. */
    if (g_statsStarted && !g_apaDiag.iopStatsRequested) {
        g_apaDiag.iopStatsAt = at;
        g_apaDiag.iopStatsRequested = 1;
        SignalSema(g_statsSema);
    }
}

int apaDiagIopStatsStart(void)
{
    ee_thread_t th;
    ee_sema_t sema;
    int tid, result;
    if (g_statsStarted) return 0;
    memset(&sema, 0, sizeof(sema));
    sema.init_count = 0;
    sema.max_count = 1;
    g_statsSema = CreateSema(&sema);
    if (g_statsSema < 0) return g_statsSema;
    memset(&th, 0, sizeof(th));
    th.func = &statsThread;
    th.stack = g_statsStack;
    th.stack_size = sizeof(g_statsStack);
    th.gp_reg = &_gp;
    th.initial_priority = 0x79;
    tid = CreateThread(&th);
    result = tid;
    if (tid >= 0) {
        result = StartThread(tid, NULL);
        if (result >= 0) {
            g_statsStarted = 1;
            return 0;
        }
        DeleteThread(tid);
    }
    DeleteSema(g_statsSema);
    g_statsSema = -1;
    return result;
}
