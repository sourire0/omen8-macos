#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <launch.h>
#include <libproc.h>
#include <signal.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#define SOCK "/var/run/local.omen.xe.sock"
#define BIN "/Library/PrivilegedHelperTools/local.omen.xe"
#define KEY CFSTR("omen-xe-mode")
static io_service_t match(const char *n) {
    return IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching(n));
}
static int number(io_service_t s,CFStringRef k) {
    int x=-1;
    CFTypeRef v=IORegistryEntryCreateCFProperty(s,k,0,0);
    if(v){if(CFGetTypeID(v)==CFNumberGetTypeID())CFNumberGetValue(v,kCFNumberIntType,&x);CFRelease(v);}
    return x;
}
static io_service_t muxService(void) {
    io_iterator_t it=IO_OBJECT_NULL;
    if(IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("OmenMuxProbe"),&it)!=KERN_SUCCESS)return 0;
    io_service_t selected=0,s;
    while((s=IOIteratorNext(it))){
        CFTypeRef method=IORegistryEntryCreateCFProperty(s,CFSTR("OmenMuxMethod"),0,0);
        int ok=method && CFEqual(method,CFSTR("WMAA")) && number(s,CFSTR("OmenMuxModeByte"))>=0;
        if(method)CFRelease(method);
        if(!ok){IOObjectRelease(s);continue;}
        if(selected){IOObjectRelease(s);IOObjectRelease(selected);selected=0;break;}
        selected=s;
    }
    IOObjectRelease(it);
    return selected;
}
static int state(io_registry_entry_t options) {
    CFTypeRef v=IORegistryEntryCreateCFProperty(options,KEY,0,0);
    if(!v)return 0;
    int r=-1;
    if(CFGetTypeID(v)==CFDataGetTypeID()&&CFDataGetLength(v)==3){
        const UInt8 *p=CFDataGetBytePtr(v);
        if(!memcmp(p,"XE1",3))r=1;
        if(!memcmp(p,"OFF",3))r=0;
    }
    CFRelease(v);return r;
}
static int change(char c) {
    if(c!='0' && c!='1' && c!='?')return 1;
    io_registry_entry_t opts=IORegistryEntryFromPath(kIOMainPortDefault,"IODeviceTree:/options");
    if(!opts)return 2;
    int old=state(opts),result=0;
    if(old<0)result=3;
    else if(c=='1'){
        io_service_t mux=muxService(), xe=match("IntelAccelerator");
        int mode=mux?number(mux,CFSTR("OmenMuxModeByte")):-1;
        if(!xe || mode<0 || (mode&127)!=0 || number(mux,CFSTR("OmenMuxPendingMode"))>0 ||
           access("/Library/NullMoth/update-pending",F_OK)==0)result=4;
        if(mux)IOObjectRelease(mux);
        if(xe)IOObjectRelease(xe);
        if(!result && !old) {
            io_service_t nv=match("NVAccel");
            if(!nv)result=4;
            if(nv)IOObjectRelease(nv);
        }
    }
    if(!result && c!='?' && old!=c-'0'){
        CFDataRef v=CFDataCreate(NULL,(const UInt8 *)(c=='1'?"XE1":"OFF"),3);
        if(!v || IORegistryEntrySetCFProperty(opts,KEY,v)!=KERN_SUCCESS || state(opts)!=c-'0')result=5;
        if(v)CFRelease(v);
    }
    IOObjectRelease(opts);return result;
}
static void limits(int fd){
    struct timeval t={3,0};
    setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&t,sizeof t);
    setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&t,sizeof t);
}
static int serve(void){
    int *fds=NULL;size_t count=0;
    if(launch_activate_socket("Control",&fds,&count)||count!=1)return 8;
    for(;;){
        int fd=accept(fds[0],NULL,NULL);
        if(fd<0){if(errno==EINTR)continue;return 9;}
        limits(fd);
        uid_t uid;gid_t gid;struct stat console;
        pid_t pid=0;socklen_t size=sizeof pid;
        char path[PROC_PIDPATHINFO_MAXSIZE]={0},cmd=0,reply=6;
        if(!getpeereid(fd,&uid,&gid) && uid==OMEN_UID && !stat("/dev/console",&console) && console.st_uid==uid &&
           !getsockopt(fd,SOL_LOCAL,LOCAL_PEERPID,&pid,&size) && pid>0 &&
           proc_pidpath(pid,path,sizeof path)>0 && !strcmp(path,BIN) && read(fd,&cmd,1)==1)
            reply=(char)change(cmd);
        write(fd,&reply,1);close(fd);
    }
}
int main(int argc,char **argv){
    signal(SIGPIPE,SIG_IGN);
    if(geteuid()==0)return argc==1?serve():7;
    if(argc!=2 || strlen(argv[1])!=1 || !strchr("?01",argv[1][0]))return 7;
    int fd=socket(AF_UNIX,SOCK_STREAM,0);
    if(fd<0)return 8;
    limits(fd);
    struct sockaddr_un addr={0};addr.sun_family=AF_UNIX;
    strlcpy(addr.sun_path,SOCK,sizeof addr.sun_path);
    char r=9;
    if(connect(fd,(void*)&addr,sizeof addr)||write(fd,argv[1],1)!=1||read(fd,&r,1)!=1)return 9;
    close(fd);
    if(r)fprintf(stderr,"OMEN GPU service: %d\n",r);
    return r;
}
