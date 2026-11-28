#!/usr/bin/env python3
"""Run the actual bounded SMAP observer with read-only register seams.
Does not validate the real EE DEV9 mapping, physical link or IOP scheduling.
"""
from pathlib import Path
import os,shutil,subprocess,tempfile
root=Path(__file__).resolve().parents[1]
s=(root/'src/net.c').read_text(encoding='utf-8')
body=s.split('/* SMAP_OBSERVE_BEGIN */',1)[1].split('/* SMAP_OBSERVE_END */',1)[0]
code=r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "diagnostics.h"
static int g_nmIsInitialized,privileged,reads,enters;
static unsigned frames=10,mode=0x18000000;
static void ee_kmode_enter(void){assert(!privileged);privileged=1;enters++;}
static void ee_kmode_exit(void){assert(privileged);privileged=0;}
/* Match SDK access widths and split EMAC mode read, but map every read to
 * a checked function. The seam is deliberately not an lvalue: writes fail
 * compilation. Only the observed safe offsets are accepted. */
#define USE_SPD_REGS unsigned spd_regbase=0
#define USE_SMAP_REGS unsigned smap_regbase=0x100
#define USE_SMAP_EMAC3_REGS unsigned emac3_regbase=0x2000
#define SMAP_R_RXFIFO_FRAME_CNT 0xf3c
#define SMAP_R_TXFIFO_FRAME_CNT 0xf0c
#define SMAP_R_RXFIFO_CTRL 0xf30
#define SMAP_R_TXFIFO_CTRL 0xf00
#define SPD_R_INTR_STAT 0x28
#define SPD_R_INTR_MASK 0x2a
#define SMAP_R_EMAC3_MODE0 0
static unsigned rd8(unsigned addr){
 assert(privileged);reads++;
 switch(addr){case 0x103c:return frames;case 0x100c:return 2;case 0x1030:case 0x1000:return 0;default:assert(!"forbidden register read");return 0;}
}
static unsigned rd16(unsigned addr){
 assert(privileged);reads++;
 switch(addr){case 0x28:return 0x20;case 0x2a:return 0x7c;case 0x2000:return mode>>16;case 0x2002:return mode&0xffff;default:assert(!"forbidden register read");return 0;}
}
#define SMAP_REG8(o) rd8(smap_regbase+(o))
#define SPD_REG16(o) rd16(spd_regbase+(o))
#define SMAP_EMAC3_GET(o) ((rd16(emac3_regbase+(o))<<16)|rd16(emac3_regbase+(o)+2))
''' + body+r'''
int main(void){
 ApaDiagnostics s;memset(&s,0xff,sizeof(s));pfsnetObserveSmap(&s);
 assert(!s.smapValid&&!reads&&!enters&&!s.smapRxFrames&&!s.smapTxFrames&&!s.smapIrq&&!s.smapMask&&!s.smapMode&&!s.smapRxCtrl&&!s.smapTxCtrl);
 g_nmIsInitialized=1;pfsnetObserveSmap(&s);
 assert(s.smapValid&&s.smapRxFrames==10&&s.smapTxFrames==2&&s.smapIrq==0x20&&s.smapMask==0x7c&&s.smapMode==0x18000000);
 assert(reads==8&&enters==1&&!privileged);
 for(int i=0;i<1000;i++)pfsnetObserveSmap(&s);
 assert(reads==8008&&enters==1001&&!privileged);
 frames=0;mode=0;pfsnetObserveSmap(&s);assert(s.smapValid&&!s.smapRxFrames&&!s.smapMode);
 g_nmIsInitialized=0;int before=reads;pfsnetObserveSmap(&s);assert(!s.smapValid&&!s.smapTxFrames&&reads==before);
 puts("PASS actual SMAP observer: initialization guard, 8 read-only register accesses per sample, mode decoding, bounded repeated samples; not PS2 hardware validation");
}
'''
cc=os.environ.get('CC') or shutil.which('cc')
if not cc:raise SystemExit('A native C compiler is required')
with tempfile.TemporaryDirectory(prefix='apa-smap-observe-') as d:
 p=Path(d);(p/'test.c').write_text(code,encoding='utf-8')
 subprocess.run([cc,'-std=c99','-Wall','-Wextra','-Werror','-I'+str(root/'include'),str(p/'test.c'),'-o',str(p/'test')],check=True)
 subprocess.run([str(p/'test')],check=True,timeout=3)
