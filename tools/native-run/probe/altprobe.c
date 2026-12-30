// SPDX-License-Identifier: MIT
#include <stdio.h>
#include <stdlib.h>
#include <signal.h>
#include <pthread.h>
#include <unistd.h>
#include <string.h>
static unsigned base, size; static volatile unsigned hsp, isp; static volatile int got;
static void h(int sig, siginfo_t *si, void *ucv){ ucontext_t *uc = ucv; unsigned here=(unsigned)&here; hsp=here; isp=uc->uc_mcontext->__ss.__sp; got=sig; }
static pthread_t target;
static void *killer(void *a){ usleep(200000); pthread_kill(target, (int)(long)a); return 0; }
static void *th(void *arg){
  stack_t ss, cur; struct sigaction sa; pthread_t k; int r;
  ss.ss_sp = malloc(256*1024); ss.ss_size = 256*1024; ss.ss_flags = 0;
  r = sigaltstack(&ss, NULL); base=(unsigned)ss.ss_sp; size=ss.ss_size;
  sigaltstack(NULL,&cur);
  printf("%s: sigaltstack ret %d; now %p+0x%x flags 0x%x\n", (char*)arg, r, cur.ss_sp,(unsigned)cur.ss_size,cur.ss_flags);
  memset(&sa,0,sizeof sa); sa.sa_sigaction=h; sa.sa_flags=SA_SIGINFO|SA_ONSTACK; sigfillset(&sa.sa_mask);
  sigaction(SIGPROF,&sa,0); sigaction(SIGXCPU,&sa,0); sigaction(SIGSEGV,&sa,0); sigaction(SIGILL,&sa,0);
  target = pthread_self();
  int sigs[] = {SIGPROF, SIGXCPU};
  for (int i=0;i<2;i++){ got=0; pthread_create(&k,0,killer,(void*)(long)sigs[i]); while(!got) ; pthread_join(k,0);
    printf("  pthread_kill sig %d: handler sp 0x%x interrupted sp 0x%x -> %s\n", got,hsp,isp,(hsp-base<size)?"ALT":"CURRENT STACK"); }
  got=0; raise(SIGXCPU); printf("  raise: %s\n",(hsp-base<size)?"ALT":"CURRENT STACK");
  got=0; pthread_kill(pthread_self(), SIGPROF); printf("  self pthread_kill: %s\n",(hsp-base<size)?"ALT":"CURRENT STACK");
  got=0; kill(getpid(), SIGPROF); while(!got); printf("  kill(getpid): %s\n",(hsp-base<size)?"ALT":"CURRENT STACK");
  return 0; }
int main(void){ pthread_t t; setvbuf(stdout,0,_IONBF,0); th("main thread"); pthread_create(&t,0,th,"second thread"); pthread_join(t,0); return 0; }
