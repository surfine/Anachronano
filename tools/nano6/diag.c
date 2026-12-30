// SPDX-License-Identifier: MIT
/* EFI driver for the local 8723 diagnostic FV. Start when BDS first opens
 * the volume, after the initial DXE dispatch has completed. */
typedef unsigned int U;
typedef unsigned char B;
typedef U (*Call)();
static U host, *bs, *st, handle, ran;
static U guid[]={0x964e5b22,0x11d26459,0xa000398e,0x3b7269c9};
static U dxe[]={0x05ad34ba,0x42146f02,0x4dda2e95,0xfc8e032e};
static int sh(int op, const void *args) {
    register int r0 asm("r0")=op;
    register const void *r1 asm("r1")=args;
    asm volatile("svc #0xab":"+r"(r0):"r"(r1):"memory");
    return r0;
}
static void trace(char *msg,U x) {
    char v[10];
    for(int i=7;i>=0;i--,x>>=4)v[i]="0123456789abcdef"[x&15];
    v[8]='\n';v[9]=0;sh(4,msg);sh(4,v);
}
static U sz(B *a) { return a[0]+(a[1]<<8)+(a[2]<<16); }
static U gopGuid[]={0x9042a9de,0x4a3823dc,0xde7afb96,0x6a5180d0};
/* The service firmware consumes the EFI Graphics Output Protocol, not
 * RetailOS's display windows. Back a 240 x 240 BGRX mode with panel GRAM. */
static U *fb;
static U info[]={0,240,240,1,0,0,0,0,240};
static U mode[]={1,0,(U)info,sizeof(info),0,0,240*240*4,0};
static U query(U self,U index,U *n,U **out){
    if(index||!n||!out)return 0x80000002;
    if(((Call)bs[11])(4,sizeof(info),out))return 0x80000009;
    for(U i=0;i<9;i++)(*out)[i]=info[i];
    *n=sizeof(info);return 0;
}
static void flush(void){
    volatile U *d=(U*)0x38900000, *lcd=(U*)0x38300000;
    d[1]=0x10; d[8]=0x400700; d[9]=(U)fb; d[10]=240;
    d[11]=0; d[12]=0x00f000f0; d[13]=0;
    lcd[32]=0; lcd[32]=1;
}
static U setmode(U self,U index){
    if(index)return 0x80000003;
    for(U i=0;i<57600;i++)fb[i]=0;
    flush();return 0;
}
static U blt(U self,U *buf,U op,U sx,U sy,U dx,U dy,U w,U h,U pitch){
    if(!w||!h||w>240||h>240||op>3||(!buf&&op!=3)||
       (op!=1&&(dx>240-w||dy>240-h))||
       ((op==1||op==3)&&(sx>240-w||sy>240-h)))return 0x80000002;
    pitch=pitch?pitch/4:w;
    for(U i=0;i<h;i++){
        U y=op==3&&dy>sy?h-1-i:i;
        for(U j=0;j<w;j++){
            U x=op==3&&dx>sx?w-1-j:j;
            U a=op==0?*buf:op==2?buf[(sy+y)*pitch+sx+x]:fb[(sy+y)*240+sx+x];
            if(op==1)buf[(dy+y)*pitch+dx+x]=a;
            else fb[(dy+y)*240+dx+x]=a;
        }
    }
    if(op!=1)flush();
    return 0;
}
static U gopApi[]={(U)query,(U)setmode,(U)blt,(U)mode};
static U screenHandle;
static void launch(void) {
    U *dx=0, *ct=(U*)st[17], h=0, child=0, address[2]={0}, status;
    for(U i=0;i<st[16];i++,ct+=5) {
        if(ct[0]==dxe[0]&&ct[1]==dxe[1]) dx=(U*)ct[4];
    }
    trace("dxe ",(U)dx);
    if(!dx)return;
    U op[]={(U)"diag.dec",0,8};
    int fd=sh(1,op);
    if(fd<0)return;
    if(((Call)bs[8])(0,4,384,address))return;
    B *fv=(B*)address[0];
    U seek[]={fd,1024};
    if(sh(10,seek))return;
    for(U i=0;i<0x180000;i+=65536){
        U read[]={fd,(U)fv+i,65536};
        if(sh(6,read))return;
    }
    if(((U*)fv)[10]!=0x4856465f)return;
    if(((Call)bs[11])(4,240*240*4,&fb))return;
    mode[4]=(U)fb;
    trace("install ",((Call)bs[19])(&screenHandle,gopGuid,0,gopApi));
    status=((Call)dx[22])(fv,0x180000,&h);
    trace("fv ",status);
    if(status)return;
    trace("dispatch ",((Call)dx[19])());
    /* BDS normally lights the panel after selecting a boot target. */
    volatile U *i2c=(U*)0x3c600000;
    U con=i2c[0]&~16u;
    i2c[3]=0xe6; i2c[1]=0xf0;
    i2c[3]=0x26; i2c[0]=con;
    i2c[3]=3; i2c[0]=con;
    i2c[1]=0xd0; i2c[0]=con;
    for(U i=fv[48];i+24<0x180000;){
        U n=sz(fv+i+20);
        if(n<24 || n>0x180000-i)break;
        if(fv[i+18]==9) {
            for(U p=i+24;p+4<=i+n;){
                U k=sz(fv+p);
                if(k<4||k>i+n-p)break;
                if(fv[p+3]==16){
                    status=((Call)bs[28])(0,host,0,fv+p+4,k-4,&child);
                    trace("load shell ",status);
                    if(!status)trace("shell exit ",((Call)bs[29])(child,0,0));
                    return;
                }
                p+=(k+3)&~3;
            }
        }
        i+=(n+7)&~7;
    }
}
static U openVolume(U self,U *root) {
    if(!ran){ ran=1;launch(); }
    return 0x8000000e;
}
static U fs[]={0x10000,0,(U)openVolume};
U DriverEntry(U image,U *system) {
    st=system;host=image;bs=(U*)system[15];
    return ((Call)bs[19])(&handle,guid,0,fs);
}
void *memset(void *p,int v,U n){B *b=p;while(n--)*b++=v;return p;}
