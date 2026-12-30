static uint32_t rs=12345; static uint32_t rnd(void){ rs^=rs<<13; rs^=rs>>17; rs^=rs<<5; return rs; }
/* The RGB565 path (photos): its NEON rows against its C rows on random
 * registers, then what the taps mean: 1:1 keeps a picture, taps that add a
 * half of the next pixel or row to a half of this one give their mean. */
static uint32_t tap(int a,int b){ return (uint32_t)(a&0x1ff)<<16|(b&0x1ff); }
/* RetailOS's own: for 1:1 and larger, for half as large */
static const uint32_t os_taps[2][54]={
  {0,0x80,0,0,0x01ff0002,0x01fa007f,0x000701fe,0x00010000,0x01ff0004,0x01f4007d,0x001001fb,0x00010000,0x01ff0005,0x01f10078,0x001901f8,0x00020000,
   0x01ff0006,0x01ee0072,0x002301f6,0x000301ff,0x01ff0006,0x01ec006b,0x002e01f3,0x000401ff,0x01fe0007,0x01eb0063,0x003901f0,0x000501ff,
   0x01ff0006,0x01ec0059,0x004401ee,0x000501ff,0x01ff0006,0x01ec004f,0x004f01ec,0x000601ff,0x80,0,0x01fc007f,0x00050000,0x01fa007c,0x000b01ff,
   0x01f80076,0x001301ff,0x01f8006f,0x001b01fe,0x01f80066,0x002501fd,0x01f8005c,0x003001fc,0x01f90051,0x003b01fb,0x01fa0046,0x004601fa},
  {0x1fd0000,0x230040,0x230000,0x1fd0000,0x1fd01ff,0x200040,0x260001,0x1fd0000,0x1fe01fe,0x1d003f,0x290002,0x1fd0000,0x1fe01fd,0x1b003f,0x2b0004,0x1fc0000,
   0x1fe01fd,0x18003d,0x2e0006,0x1fc0000,0x1fe01fd,0x15003c,0x310007,0x1fc0000,0x1ff01fc,0x13003b,0x330009,0x1fc01ff,0x1ff01fc,0x100039,0x35000c,0x1fc01ff,
   0x1ff01fc,0xe0037,0x37000e,0x1fc01ff,0x1a004c,0x1a0000,0x16004c,0x1e0000,0x13004b,0x220000,0x100049,0x260001,0xd0047,0x2b0001,0xa0045,0x2f0002,
   0x80042,0x330003,0x6003f,0x370004,0x5003b,0x3b0005}};
static int fir(int cases){
  uint8_t *base=malloc(MEM), *m1=malloc(MEM), *m2=malloc(MEM); int bad=0;
  static const uint32_t st[]={0x10000,0x20000,0x8000,0x18000,0x23456,0x38000,0x40000,0xfd12};
  for(uint32_t i=0;i<MEM;i++) base[i]=rnd();
  map_fail=0;
  for(int t=0;t<cases;t++){
    Nano7DispState a; memset(&a,0,sizeof a);
    a.regs[0x10/4]=rnd()%8?4:rnd()&1?6:15; a.regs[0x30/4]=rnd()%4?4:6;
    if(a.regs[0x30/4]==6) a.regs[0x10/4]=4;
    a.regs[0x14/4]=rnd()%(MEM/4); a.regs[0x34/4]=MEM/2+rnd()%(MEM/4);
    if(rnd()%5){ a.regs[0x14/4]&=~1u; a.regs[0x34/4]&=~3u; }
    a.regs[0x24/4]=((1+rnd()%200)<<16)|(1+rnd()%100); a.regs[0x1c/4]=(a.regs[0x24/4]>>16)+rnd()%20;
    a.regs[0x40/4]=((1+rnd()%130)<<16)|(1+rnd()%60); a.regs[0x3c/4]=(a.regs[0x40/4]>>16)+rnd()%20;
    a.regs[0x20/4]=rnd()&0x000f000f; a.regs[0x44/4]=rnd()&0x00070007;
    a.regs[0x50/4]=st[rnd()%8]; a.regs[0x54/4]=st[rnd()%8]; a.regs[0x290/4]=rnd();
    for(int p=0;p<9;p++){                       /* any taps with the sum 128 */
      int h[8],v[4],s=0; for(int k=0;k<8;k++) if(k!=3) s+=h[k]=(int)(rnd()%60)-25; h[3]=128-s; if(h[3]>255) h[2]+=h[3]-255,h[3]=255; if(h[3]< -256) h[2]+=h[3]+256,h[3]=-256;
      s=0; for(int k=0;k<4;k++) if(k!=1) s+=v[k]=(int)(rnd()%90)-30; v[1]=128-s;
      if(rnd()%4==0) v[0]=v[2]=v[3]=0,v[1]=128;
      if(t%4==3){                               /* small ones: a faster way */
        s=0; for(int k=0;k<8;k++) if(k!=3) s+=h[k]=(int)(rnd()%39)-15; h[3]=128-s;
        s=0; for(int k=0;k<4;k++) if(k!=1) s+=v[k]=(int)(rnd()%61)-20; v[1]=128-s;
        if(!p&&t%8==3){ memset(h,0,sizeof h); h[3]=128; v[0]=v[2]=v[3]=0; v[1]=128; }
      }
      for(int k=0;k<4;k++) a.regs[(0x60+16*p)/4+k]=tap(h[2*k],h[2*k+1]);
      for(int k=0;k<2;k++) a.regs[(0xf0+8*p)/4+k]=tap(v[2*k],v[2*k+1]);
    }
    uint32_t w[4]={rnd()&1?0x20000000:0x21000000,rnd()&1?0xff:0x27000000|(rnd()&255),0x31000000,0x310000ff};
    for(int k=0;k<4;k++) a.regs[0x280/4+k]=w[k];
    if(a.regs[0x30/4]==6 && a.regs[0x50/4]==0x10000) a.regs[0x50/4]=0x20000;    /* else not this path */
    if(t%4==1){                                 /* RetailOS's taps: half as large, and others */
      for(int k=0;k<54;k++) a.regs[0x60/4+k]=os_taps[t%8==5][k];
      if(t%16<8){
        a.regs[0x10/4]=a.regs[0x30/4]=4; a.regs[0x50/4]=a.regs[0x54/4]=0x20000;
        a.regs[0x24/4]=(a.regs[0x40/4]<<1)+(rnd()%3<<16|rnd()%3); a.regs[0x1c/4]=(a.regs[0x24/4]>>16)+rnd()%20;
      }
    }
    uint32_t ctl=(rnd()%3)<<24; Nano7DispState b=a;
    memcpy(m1,base,MEM); mem=m1; new_blit(&a,ctl);
    memcpy(m2,base,MEM); mem=m2; ref_blit(&b,ctl);
    if(memcmp(m1,m2,MEM)||a.blit_px!=b.blit_px){ if(bad++<5) printf("fir mismatch t=%d ctl=%08x\n",t,ctl); }
  }
  /* what the taps mean */
  enum { W=40, H=24 }; uint16_t *p=(uint16_t*)m1, *q=(uint16_t*)(m1+MEM/2); mem=m1;
  for(int t=0;t<3;t++){
    Nano7DispState a; memset(&a,0,sizeof a);
    a.regs[0x10/4]=a.regs[0x30/4]=4; a.regs[0x34/4]=MEM/2; a.regs[0x1c/4]=W; a.regs[0x24/4]=W<<16|H;
    a.regs[0x50/4]=t==1?0x20000:0x10000; a.regs[0x54/4]=t==2?0x20000:0x10000;
    int w=t==1?W/2:W, h=t==2?H/2:H; a.regs[0x3c/4]=w; a.regs[0x40/4]=(uint32_t)w<<16|h;
    a.regs[0x64/4]=tap(0,t==1?64:128); a.regs[0x68/4]=tap(t==1?64:0,0);       /* the fourth of eight, the fifth */
    a.regs[0xf0/4]=tap(0,t==2?64:128); a.regs[0xf4/4]=tap(t==2?64:0,0);       /* the second of four, the third */
    for(int i=0;i<W*H;i++) p[i]=(i*7%32)<<11|(i*5%64)<<5|(i*3%32);
    new_blit(&a,0);
    for(int y=0;y<h;y++) for(int x=0;x<w;x++){
      int i=(t==2?2*y:y)*W+(t==1?2*x:x), k=i+(t==1?1:t==2?W:0), e=0;
#define UP5(v) ((v)<<3|(v)>>2)
#define UP6(v) ((v)<<2|(v)>>4)
      int A=p[i], B=p[k];
      e|=(UP5(A>>11)+UP5(B>>11)+1)/2>>3<<11; e|=(UP6(A>>5&63)+UP6(B>>5&63)+1)/2>>2<<5; e|=(UP5(A&31)+UP5(B&31)+1)/2>>3;
      if(q[y*w+x]!=e){ if(bad++<5) printf("taps: way %d, pixel %d,%d is %04x, not %04x\n",t,x,y,q[y*w+x],e); }
    }
  }
  free(base); free(m1); free(m2);
  return bad;
}
/* Fills of whole rows that are put off (may_wait): a few operations on one
 * picture, as the OS draws it, and one that is elsewhere now and then. What
 * counts is the memory after the last one, when its event says it is over. */
static int late(int cases){
  static const uint32_t w[][4]={{0x21000000,0x010000ff,0x31000000,0x310000ff},{0x27000000,0x070000e5,0x37000000,0x370000e5},
    {0x20000000,0x000000ff,0x30000000,0x100000ff},{0x27000000,0x07000080,0x20000000,0x20000000},{0x21000000,0x210000ff,0x31000000,0x310000ff}};
  uint8_t *base=malloc(MEM), *m1=malloc(MEM), *m2=malloc(MEM); int bad=0;
  for(uint32_t i=0;i<MEM/4;){                   /* alpha in runs, as in icons */
    uint32_t n=1+rnd()%(rnd()%3?300:9), k=rnd()%4;
    for(;n&&i<MEM/4;n--,i++) ((uint32_t*)base)[i]=k==0?0:k==1?rnd()|0xff000000:k==2?rnd()&0xffffff:rnd();
  }
  map_fail=0;
  for(int t=0;t<cases;t++){
    Nano7DispState a, b; memset(&a,0,sizeof a); memset(&b,0,sizeof b); b.may_wait=true;
    uint32_t line=rnd()%3?240:rnd()%3?8*(1+rnd()%16):1+rnd()%130, high=MIN(MEM/2/(line*4),500u);
    uint32_t dst=MEM/2-rnd()%64*4, colour[3]={0xff000000,rnd(),rnd()};
    int n=2+rnd()%6;
    memcpy(m1,base,MEM); memcpy(m2,base,MEM);
    for(int k=0;k<n;k++){
      uint32_t ctl, mode=rnd()%5<2?1:rnd()%5?2:0, all=rnd()%5, x=all?0:rnd()%line, dw=all?line:1+rnd()%(line-x);
      uint32_t y=rnd()%2?0:rnd()%high, h=rnd()%2?high-y:1+rnd()%(high-y), sl=rnd()%2?dw:dw+rnd()%9, o=rnd()%5;
      memset(a.regs,0,sizeof a.regs);
      a.regs[0x10/4]=rnd()%12?6:4; a.regs[0x30/4]=6;
      a.regs[0x14/4]=rnd()%9?rnd()%(MEM/16)&~3u:dst+rnd()%(line*high)*4;
      a.regs[0x1c/4]=sl; a.regs[0x24/4]=(dw<<16)|h;
      a.regs[0x34/4]=rnd()%12?dst:dst-4*(1+rnd()%5000); a.regs[0x3c/4]=line;
      a.regs[0x40/4]=(dw<<16)|h; a.regs[0x44/4]=(x<<16)|y;
      a.regs[0x50/4]=a.regs[0x54/4]=0x10000;
      if(a.regs[0x10/4]==6&&rnd()%9==0) a.regs[0x54/4]=0x8000;
      for(int i=0;i<4;i++) a.regs[0x280/4+i]=w[o][i];
      a.regs[0x290/4]=colour[rnd()%3];
      ctl=(mode<<24)|((rnd()&1)<<17)|1; a.bit17=b.bit17=rnd()&1;
      memcpy(b.regs,a.regs,sizeof a.regs);
      mem=m1; old_blit(&a,ctl);
      mem=m2; new_blit(&b,ctl);
    }
    new_late_end(&b);
    if(memcmp(m1,m2,MEM)||a.blit_px!=b.blit_px||b.late.n){ if(bad++<5) printf("late fills: mismatch t=%d\n",t); }
  }
  free(base); free(m1); free(m2);
  return bad;
}
int main(int argc, char **argv){
  uint8_t *base=malloc(MEM), *m1=malloc(MEM), *m2=malloc(MEM);
  for(uint32_t i=0;i<MEM;i++) base[i]=rnd();
  uint32_t ws[]={0x00000000,0x20000000,0x21000000,0x31000000,0x27000000,0x37000000,0x30000000,0x00ff8040,0x10203040,0x40000000};
  /* the presets the OS was seen using (NANO7_DISP_TRACE): over, the same with
   * a constant colour word, cross-fades by a constant, solid covers */
  uint32_t os[][4]={{0x21000000,0x010000ff,0x31000000,0x310000ff},{0x21ffffff,0x010000ff,0x31000000,0x310000ff},
    {0x21000000,0x210000ff,0x31000000,0x310000ff},{0x27000000,0x070000e5,0x37000000,0x370000e5},{0x27000000,0x2700004c,0x37000000,0x3700004c},
    {0x65000000,0x0500009a,0x35000000,0x3500009a},{0x20000000,0x000000ff,0x30000000,0x100000ff},{0x27000000,0x07000000,0x37000000,0x37000000},
    {0x27000000,0x07000080,0x20000000,0x20000000},{0x31000000,0x310000ff,0x21000000,0x210000ff}};
  int bad=0, nblend=0;
  const int cases=argc>1?atoi(argv[1]):15000;
  for(int t=0;t<cases;t++){
    Nano7DispState a; memset(&a,0,sizeof a);
    a.regs[0x10/4]= (rnd()&1)?6:4; a.regs[0x30/4]=6;
    a.regs[0x14/4]=rnd()%(MEM/2); a.regs[0x1c/4]=1+rnd()%400;
    a.regs[0x20/4]=((rnd()%64)<<16)|(rnd()%64); a.regs[0x24/4]=((rnd()%300)<<16)|(rnd()%300);
    a.regs[0x34/4]=1+rnd()%(MEM/2); a.regs[0x3c/4]=1+rnd()%400;
    a.regs[0x40/4]=((1+rnd()%120)<<16)|(1+rnd()%80); a.regs[0x44/4]=((rnd()%50)<<16)|(rnd()%50);
    uint32_t st[]={0,0x10000,0x8000,0x18000,0x23456};
    a.regs[0x50/4]=st[rnd()%5]; a.regs[0x54/4]=st[rnd()%5];
    for(int k=0;k<4;k++) a.regs[0x280/4+k]= (rnd()&3)? (ws[rnd()%10]|(rnd()&0x00ffffff)) : rnd();
    a.regs[0x290/4]=rnd(); a.bit17=rnd()&1;
    uint32_t ctl=((rnd()%3)<<24)|((rnd()&1)<<17)|1;
    /* a scaled RGB565 picture goes through the scaler taps now: see fir() */
    if(a.regs[0x10/4]==4) a.regs[0x50/4]=a.regs[0x54/4]=rnd()&1?0:0x10000;
    /* Keep the original random stream, then force the exact compositor
     * words that uniform random generation almost never covers. Include
     * odd row lengths, overlap, unaligned pixels and failed mappings. */
    if(t>=3000){
      a.regs[0x10/4]=6;
      a.regs[0x50/4]=0x10000;
      a.regs[0x24/4]=(240u<<16)|432;
      a.regs[0x280/4]=t%3==0?0x21ffffff:0x21000000;
      a.regs[0x284/4]=0x010000ff;
      a.regs[0x288/4]=0x31000000;
      a.regs[0x28c/4]=0x310000ff;
      if(t%5==1 || t%5==2){
        a.regs[0x34/4]=a.regs[0x14/4]+(t%5==1?4:3);
        a.regs[0x44/4]=a.regs[0x20/4]=0;
      }
      if(t%5==3){
        a.regs[0x280/4]=0x20000000;
        a.regs[0x284/4]=255;
        a.regs[0x288/4]=0x30000000;
        a.regs[0x28c/4]=0x100000ff;
      }
      ctl=((t%6==0?0u:2u)<<24)|((rnd()&1)<<17)|1;
      a.bit17=1;
    }
    /* Aligned pixels whose alpha comes in runs (clear, clear with colour,
     * opaque, mixed), as in icons and text, under the OS's own presets */
    if(t==6000){
      uint32_t *w=(uint32_t*)base;
      for(uint32_t i=0;i<MEM/8;){
        uint32_t n=1+rnd()%(rnd()%3?40:7), k=rnd()%5;
        for(;n&&i<MEM/8;n--,i++) w[i]= k==0?0: k==1?w[i]&0xffffff: k==2?w[i]|0xff000000: k==3?(w[i]&0x7f7f7f)|0x80000000: w[i];
      }
    }
    if(t>=6000){
      a.regs[0x10/4]=6; a.regs[0x14/4]&=~3u; a.regs[0x34/4]=(a.regs[0x34/4]&~3u)+4;
      if(t&1){ a.regs[0x50/4]=a.regs[0x54/4]=0x10000; a.regs[0x24/4]=(240u<<16)|432; }
      if(t%7==1){ a.regs[0x34/4]=a.regs[0x14/4]+4*(rnd()%9); a.regs[0x3c/4]=a.regs[0x1c/4]; a.regs[0x44/4]=a.regs[0x20/4]=0; }
      if(t%11){ int o=rnd()%10; for(int k=0;k<4;k++) a.regs[0x280/4+k]=os[o][k]; if(os[o][1]>>24==7) a.regs[0x284/4]=(a.regs[0x284/4]&~0xffu)|(rnd()&255); }
      ctl=((t%9?2u:0u)<<24)|((rnd()&1)<<17)|1;
    }
    /* Strips without a gap between their rows (the compositor's), which are
     * blitted as one long row: at and off a cache line, in place,
     * overlapping by less than their size, and at odd addresses */
    if(t>=12000){
      uint32_t w=rnd()%3?240:1+rnd()%130, h=1+rnd()%60, big=rnd()%5==0;
      a.regs[0x1c/4]=a.regs[0x3c/4]=w; a.regs[0x20/4]=a.regs[0x44/4]=0;
      a.regs[0x24/4]=((w+(rnd()%4?0:7))<<16)|(rnd()%6?h+rnd()%3:h/2); a.regs[0x40/4]=(w<<16)|h;
      a.regs[0x50/4]=rnd()%9?0x10000:0x8000; a.regs[0x54/4]=rnd()%9?0x10000:0x18000;
      if(rnd()%4) a.regs[0x14/4]&=~63u; if(rnd()%4) a.regs[0x34/4]=(a.regs[0x34/4]&~63u)+64;
      if(rnd()%6==0) a.regs[0x34/4]=a.regs[0x14/4]+(big?0:4*(rnd()%(w*h)));
      if(t%8==3) a.regs[0x14/4]+=1+rnd()%3;     /* pixels off their alignment */
      if(t%8==5) a.regs[0x34/4]+=1+rnd()%3;
      ctl=((t%5==0?0u:t%5==1?1u:2u)<<24)|((rnd()&1)<<17)|1;
    }
    if(((ctl>>24)&3)==2) nblend++;
    Nano7DispState b=a; b.may_wait=t&1;
    memcpy(m1,base,MEM); mem=m1; old_blit(&a,ctl);
    map_fail=(t%4)==3 && (t<12000 || t%3==0);
    memcpy(m2,base,MEM); mem=m2; new_blit(&b,ctl); new_late_end(&b);
    if(memcmp(m1,m2,MEM)||a.blit_px!=b.blit_px){ bad++; if(bad<5) printf("mismatch t=%d ctl=%08x\n",t,ctl); }
  }
  int f=fir(cases/2), l=late(cases/5);
  printf("%d cases (%d blend), %d mismatches; %d with RGB565, %d mismatches; %d pictures with late fills, %d mismatches\n",
    cases,nblend,bad,cases/2,f,cases/5,l);
  bad+=f+l;
  return bad!=0;
}
