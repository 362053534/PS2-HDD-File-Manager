#!/usr/bin/env python3
"""Actual one-shot IOP stats worker with a controllable RPC boundary.
No real SIF/IOP/PHY emulation. A blocked mock models a call not returning.
"""
from pathlib import Path
import os,shutil,subprocess,tempfile
r=Path(__file__).resolve().parents[1]
main=(r/'src/main.c').read_text(encoding='utf-8')
entry=main[main.index('int main('):]
assert entry.index('pfsnetStartServer()') < entry.index('apaDiagIopStatsStart()') < entry.rindex('SleepThread()')
assert main.count('apaDiagIopStatsStart()')==1
monitor=(r/'src/diagnostics.c').read_text(encoding='utf-8')
assert 'if (s.active && rxAge >= 10000 && diskAge >= 10000 && !stallArmed)' in monitor
assert 'apaDiagRequestIopStats(now/1000);' in monitor
headers={'kernel.h':r'''
#ifndef TEST_KERNEL_H
#define TEST_KERNEL_H
#include <stdint.h>
typedef struct {void (*func)(void *);void *stack;int stack_size;void *gp_reg;int initial_priority;} ee_thread_t;
typedef struct {int init_count,max_count;} ee_sema_t;
int DIntr(void);void EIntr(void);int CreateSema(ee_sema_t *);int DeleteSema(int);
int CreateThread(ee_thread_t *);int StartThread(int,void *);int DeleteThread(int);int WaitSema(int);int SignalSema(int);
#endif
''','netman.h':r'''
#define NETMAN_NETIF_IOCTL_ETH_GET_STATUS 0x100a
struct NetManEthRuntimeStats {
 uint32_t RxDroppedFrameCount,RxErrorCount;
 uint16_t RxFrameOverrunCount,RxFrameBadLengthCount,RxFrameBadFCSCount,RxFrameBadAlignmentCount;
 uint32_t TxDroppedFrameCount,TxErrorCount;
 uint16_t TxFrameLOSSCRCount,TxFrameEDEFERCount,TxFrameCollisionCount,TxFrameUnderrunCount,RxAllocFail;
};
struct NetManEthStatus {uint8_t LinkStatus,LinkMode;struct NetManEthRuntimeStats stats;};
int NetManIoctl(unsigned,void *,unsigned,void *,unsigned);
'''}
code=r'''
#include <assert.h>
#include <setjmp.h>
#include <stdio.h>
#include "diagnostics.h"
volatile ApaDiagnostics g_apaDiag;
void *_gp;
'''+'#include "'+str(r/'src/diagnostic_iop.c')+'"\n'+r'''
static ee_thread_t th;
static int enabled=1,semResult=9,threadResult=4,startResult,tokens,signals,deletes,threadDeletes,creates,rpcCalls,rpcMode;
static jmp_buf paused;
int DIntr(void){int old=enabled;enabled=0;return old;}void EIntr(void){enabled=1;}
int CreateSema(ee_sema_t *s){assert(s->init_count==0&&s->max_count==1);creates++;return semResult;}
int DeleteSema(int id){assert(id==9);deletes++;return 0;}
int CreateThread(ee_thread_t *t){th=*t;return threadResult;}
int StartThread(int id,void *arg){assert(id==4&&!arg);return startResult;}
int DeleteThread(int id){assert(id==4);threadDeletes++;return 0;}
int WaitSema(int id){assert(id==9&&enabled);if(!tokens)longjmp(paused,1);tokens--;return id;}
int SignalSema(int id){assert(id==9&&enabled);assert(tokens==0);tokens++;signals++;return 0;}
int NetManIoctl(unsigned cmd,void *args,unsigned n,void *out,unsigned len){
 assert(enabled&&cmd==NETMAN_NETIF_IOCTL_ETH_GET_STATUS&&args&&n==0&&len==sizeof(struct NetManEthStatus)&&len<=64);
 rpcCalls++;
 if(rpcMode==1)longjmp(paused,1); /* Model pending RPC, not an error return. */
 if(rpcMode==2)return -5;
 struct NetManEthStatus *s=out;s->LinkStatus=1;s->LinkMode=0x44;
 s->stats.RxDroppedFrameCount=11;s->stats.RxErrorCount=12;s->stats.RxFrameOverrunCount=13;
 s->stats.RxFrameBadFCSCount=14;s->stats.RxFrameBadAlignmentCount=15;s->stats.RxAllocFail=16;
 s->stats.TxErrorCount=17;s->stats.TxFrameCollisionCount=18;return 0;
}
static void run(void){if(!setjmp(paused))th.func(NULL);assert(enabled);}
int main(void){setbuf(stdout,NULL);
 apaDiagRequestIopStats(123);assert(!signals&&!g_apaDiag.iopStatsRequested);
 semResult=-2;assert(apaDiagIopStatsStart()==-2&&!deletes);
 semResult=9;threadResult=-3;assert(apaDiagIopStatsStart()==-3&&deletes==1&&g_statsSema==-1);
 threadResult=4;startResult=-4;assert(apaDiagIopStatsStart()==-4&&deletes==2&&threadDeletes==1&&g_statsSema==-1);
 startResult=0;assert(apaDiagIopStatsStart()==0&&th.initial_priority==0x79&&th.stack_size>=0x2000);
 int old=creates;assert(apaDiagIopStatsStart()==0&&creates==old);
 run();assert(rpcCalls==0&&g_apaDiag.iopStatsCalls==0);
 apaDiagRequestIopStats(123);apaDiagRequestIopStats(123);assert(signals==1&&tokens==1&&g_apaDiag.iopStatsAt==123);
 run();assert(rpcCalls==1&&g_apaDiag.iopStatsCalls==1&&g_apaDiag.iopStatsDone==1&&g_apaDiag.iopStatsResult==0);
 assert(g_apaDiag.iopLink==1&&g_apaDiag.iopMode==0x44&&g_apaDiag.iopRxDrop==11&&g_apaDiag.iopRxError==12);
 assert(g_apaDiag.iopRxOverrun==13&&g_apaDiag.iopRxFcs==14&&g_apaDiag.iopRxAlign==15&&g_apaDiag.iopRxAlloc==16&&g_apaDiag.iopTxError==17&&g_apaDiag.iopTxCollision==18);
 apaDiagRequestIopStats(123);assert(signals==1);run();assert(rpcCalls==1);
 puts("PASS actual worker: no RPC before request, one-shot coalescing, exact copied counters, startup failure cleanup");
 /* Reset only the test fixture to simulate a fresh ELF run. */
 memset((void *)&g_apaDiag,0,sizeof(g_apaDiag));signals=tokens=rpcCalls=0;rpcMode=1;
 apaDiagRequestIopStats(123);run();assert(rpcCalls==1&&g_apaDiag.iopStatsCalls==1&&!g_apaDiag.iopStatsDone);
 apaDiagRequestIopStats(123);assert(signals==1&&!tokens);
 puts("PASS pending RPC leaves calls/done=1/0 and never queues another query");
 memset((void *)&g_apaDiag,0,sizeof(g_apaDiag));signals=tokens=rpcCalls=0;rpcMode=2;
 g_apaDiag.iopRxFcs=123;apaDiagRequestIopStats(123);run();
 assert(rpcCalls==1&&g_apaDiag.iopStatsDone==1&&g_apaDiag.iopStatsResult==-5&&g_apaDiag.iopRxFcs==123);
 apaDiagRequestIopStats(123);assert(signals==1);
 puts("PASS RPC error is retained without publishing zeroed counters or retrying; not a hardware test");
}
'''
cc=os.environ.get('CC') or shutil.which('cc')
if not cc:raise SystemExit('A native C compiler is required')
with tempfile.TemporaryDirectory(prefix='apa-iop-stats-') as d:
 p=Path(d)
 for name,text in headers.items():(p/name).write_text(text,encoding='utf-8')
 (p/'test.c').write_text(code,encoding='utf-8')
 subprocess.run([cc,'-std=c99','-Wall','-Wextra','-Werror','-I'+str(p),'-I'+str(r/'include'),str(p/'test.c'),'-o',str(p/'test')],check=True)
 subprocess.run([str(p/'test')],check=True,timeout=10)
