// Measures the candidate mechanisms. Usage: see bench/run.sh. Touches only the paths it is given.
#include <CoreServices/CoreServices.h>
#include <copyfile.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <stdio.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/snapshot.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1e9;}
static long long freeb(const char*p){struct statfs s;sync();usleep(700000);statfs(p,&s);return (long long)s.f_bfree*s.f_bsize;}
static CFMutableSetRef seen; static long nev,nmust,ndrop; static double lastev;
static void cb(ConstFSEventStreamRef r,void*i,size_t n,void*paths,const FSEventStreamEventFlags f[],const FSEventStreamEventId id[]){
  CFArrayRef a=paths; for(size_t k=0;k<n;k++){nev++;CFSetAddValue(seen,CFArrayGetValueAtIndex(a,k));
    if(f[k]&kFSEventStreamEventFlagMustScanSubDirs)nmust++;
    if(f[k]&(kFSEventStreamEventFlagUserDropped|kFSEventStreamEventFlagKernelDropped))ndrop++;} lastev=now();}
int main(int c,char**v){
  if(c<3)return 2; const char*m=v[1];
  if(!strcmp(m,"snapshot")){int fd=open(v[2],O_RDONLY);int r=fs_snapshot_create(fd,"agent-undo-test",0);
    printf("fs_snapshot_create uid=%d: %s\n",getuid(),r?strerror(errno):"ok");return 0;}
  if(!strcmp(m,"dir")||!strcmp(m,"walk")){long long a=freeb(v[2]);double t=now();int r;
    if(m[0]=='d')r=clonefile(v[2],v[3],0);
    else r=copyfile(v[2],v[3],NULL,COPYFILE_ALL|COPYFILE_RECURSIVE|COPYFILE_CLONE);
    double e=now()-t; int er=errno; long long b=freeb(v[2]);
    printf("%s: %s %.3fs disk=%.1fMB\n",m[0]=='d'?"clonefile(dir)":"copyfile(recursive clone)",r?strerror(er):"ok",e,(a-b)/1e6);return 0;}
  if(!strcmp(m,"stat")){double t=now();long n=0;char*p[]={v[2],0};FTS*f=fts_open(p,FTS_PHYSICAL|FTS_NOCHDIR,0);while(fts_read(f))n++;
    printf("lstat walk: %ld entries %.3fs\n",n,now()-t);return 0;}
  if(!strcmp(m,"events")){ // events DIR CMD : run CMD while watching DIR
    seen=CFSetCreateMutable(0,0,&kCFTypeSetCallBacks);
    CFStringRef s=CFStringCreateWithCString(0,v[2],kCFStringEncodingUTF8);CFArrayRef a=CFArrayCreate(0,(const void**)&s,1,&kCFTypeArrayCallBacks);
    FSEventStreamRef st=FSEventStreamCreate(0,cb,0,a,kFSEventStreamEventIdSinceNow,0.1,kFSEventStreamCreateFlagFileEvents|kFSEventStreamCreateFlagUseCFTypes|kFSEventStreamCreateFlagNoDefer);
    dispatch_queue_t q=dispatch_queue_create("e",0);FSEventStreamSetDispatchQueue(st,q);
    if(!FSEventStreamStart(st)){puts("stream failed");return 1;}
    sleep(1);double t=now();int rc=system(v[3]);double w=now()-t;sleep(4);
    dispatch_sync(q,^{});
    printf("FSEvents: cmd rc=%d %.2fs, events=%ld unique paths=%ld mustScan=%ld dropped=%ld lag=%.2fs\n",WEXITSTATUS(rc),w,nev,CFSetGetCount(seen),nmust,ndrop,lastev-t-w);return 0;}
  return 2;}
