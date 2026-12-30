static uint32_t rs=777; static uint32_t rnd(void){ rs^=rs<<13; rs^=rs>>17; rs^=rs<<5; return rs; }
static float rf(float a,float b){ return a+(b-a)*(rnd()/4294967296.0f); }
int main(void){
  static uint32_t texel[1<<16];
  for(int i=0;i<(1<<16);i++) texel[i]=rnd();
  long n=0,bad=0,mipcases=0;
  for(int t=0;t<20000;t++){
    MbxTri tri; memset(&tri,0,sizeof tri);
    for(int k=0;k<3;k++){ MbxVtx *v=&tri.v[k];
      v->x=(rnd()&3)?(float)(rnd()%241):rf(-50,300); v->y=(rnd()&3)?(float)(rnd()%433):rf(-50,500);
      v->iw=(rnd()&1)?1.0f:rf(0.1f,3); v->u=rf(-2,3)*v->iw; v->v=rf(-2,3)*v->iw; v->u1=rf(0,1)*v->iw; v->v1=rf(0,1)*v->iw; }
    if(rnd()%10==0){ tri.v[2]=tri.v[1]; }
    HostTex tx; memset(&tx,0,sizeof tx); tx.texel=texel;
    unsigned lw=rnd()%8, lh=rnd()%8; tx.w=1u<<lw; tx.h=1u<<lh;
    tx.linear=rnd()&1; tx.clamp_s=rnd()&1; tx.clamp_t=rnd()&1; tx.mip=rnd()&1; tx.mip_linear=rnd()&1;
    tx.nlev=(rnd()&1)?1:1+MIN(lw,lh); unsigned off=0;
    for(unsigned l=0;l<tx.nlev;l++){ tx.lw[l]=lw>l?lw-l:0; tx.lh[l]=lh>l?lh-l:0; tx.off[l]=off; off+=(1u<<tx.lw[l])*(1u<<tx.lh[l]); }
    if(tx.mip && tx.nlev==1) mipcases++;
    new_UvPre p; new_uv_pre(&tri,&p);
    for(int k=0;k<40;k++){
      float px=(rnd()%240)+0.5f, py=(rnd()%432)+0.5f; int unit=rnd()&1;
      uint32_t a=old_tex_fetch(&tri,&tx,unit,1.0f,px,py);
      uint32_t b=new_tex_fetch(&tri,&p,&tx,unit,px,py);
      n++; if(a!=b){ bad++; if(bad<5) printf("mismatch t=%d %08x %08x\n",t,a,b); }
    }
  }
  printf("%ld samples (%ld single-level mip triangles), %ld mismatches\n",n,mipcases,bad);
  return bad!=0;
}
