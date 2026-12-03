#import <AppKit/AppKit.h>
#import <util.h>
#import <termios.h>
#import <poll.h>
#import <sys/wait.h>
#import <signal.h>
#import <time.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import "APAVirtualFS.h"
static NSArray *retainedWriters;
static NSInteger ownedChange = -1;
static double monotonic_seconds(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec+t.tv_nsec/1e9; }
int apa_mount_readonly(uint16_t port, const char *username, const char *password, const char *path) {
    // Use the OS's mount client. The credential is delivered solely to its
    // private, no-echo terminal; it never enters argv, environment or a file.
    char url[256]; snprintf(url,sizeof(url),"//%s@127.0.0.1:%u/APA",username,port);
    struct termios terminal; memset(&terminal,0,sizeof(terminal));
    terminal.c_iflag=ICRNL; terminal.c_oflag=OPOST|ONLCR;
    terminal.c_cflag=CS8|CREAD; terminal.c_lflag=ICANON|ISIG;
    terminal.c_cc[VEOF]=4; terminal.c_cc[VMIN]=1;
    int master=-1; pid_t child=forkpty(&master,NULL,&terminal,NULL);
    if(child<0) return errno;
    if(!child) {
        execl("/sbin/mount_smbfs","mount_smbfs","-o","ro,nobrowse,nosuid,nodev,noexec,forcenewsession",url,path,(char *)NULL);
        _exit(127);
    }
    int status=0, sent=0, result=ETIMEDOUT;
    char output[512], tail[128]={0}; size_t kept=0;
    double until=monotonic_seconds()+30;
    while(monotonic_seconds()<until) {
        struct pollfd event={master,POLLIN,0};
        int ready=poll(&event,1,100);
        if(ready>0) {
            ssize_t n=read(master,output,sizeof(output)-1);
            if(n>0) {
                output[n]=0;
                size_t take=(size_t)n<sizeof(tail)-1?(size_t)n:sizeof(tail)-1;
                if(kept+take>=sizeof(tail)) { size_t drop=kept+take-(sizeof(tail)-1); memmove(tail,tail+drop,kept-drop); kept-=drop; }
                memcpy(tail+kept,output+n-take,take); kept+=take; tail[kept]=0;
                if(!sent && (strstr(tail,"Password") || strstr(tail,"password"))) {
                    size_t length=strlen(password), at=0;
                    while(at<length) { ssize_t w=write(master,password+at,length-at); if(w<=0) break; at+=w; }
                    if(at==length) write(master,"\n",1);
                    sent=1;
                }
            }
        }
        if(waitpid(child,&status,WNOHANG)==child) { result=WIFEXITED(status)&&WEXITSTATUS(status)==0?0:EIO; child=-1; break; }
    }
    if(child>0) { kill(child,SIGKILL); waitpid(child,&status,0); }
    close(master); memset(output,0,sizeof(output)); return result;
}
int apa_unmount_readonly(const char *path) { return unmount(path,MNT_FORCE) == 0 ? 0 : errno; }
int apa_publish_files(CFArrayRef paths) {
    @autoreleasepool {
        NSMutableArray *writers = [NSMutableArray array];
        for (NSString *path in (__bridge NSArray *)paths) {
            // GUI read access, but do not read file content or prefetch it.
            int fd = open(path.fileSystemRepresentation,O_RDONLY|O_NOFOLLOW);
            if (fd < 0) return errno;
            close(fd);
            CFURLRef url = CFURLCreateWithFileSystemPath(NULL,(__bridge CFStringRef)path,kCFURLPOSIXPathStyle,false);
            CFErrorRef error = NULL;
            CFURLRef reference = CFURLCreateFileReferenceURL(NULL,url,&error);
            CFRelease(url);
            if (!reference) { if(error) CFRelease(error); return EIO; }
            // Preserve NSURL's native file-reference representation. No Swift URL roundtrip.
            [writers addObject:(__bridge id)reference]; CFRelease(reference);
        }
        NSPasteboard *board = NSPasteboard.generalPasteboard;
        [board clearContents];
        if (![board writeObjects:writers]) return EIO;
#if !__has_feature(objc_arc)
        [retainedWriters release];
#endif
        retainedWriters = [writers copy]; ownedChange = board.changeCount;
        return 0;
    }
}
void apa_release_clipboard(void) {
    if (NSPasteboard.generalPasteboard.changeCount == ownedChange) [NSPasteboard.generalPasteboard clearContents];
#if !__has_feature(objc_arc)
    [retainedWriters release];
#endif
    retainedWriters = nil; ownedChange = -1;
}

int apa_owns_clipboard(void) { return ownedChange>=0 && NSPasteboard.generalPasteboard.changeCount==ownedChange; }

int apa_cleanup_stale_mount(const char *path) {
    struct stat st; struct statfs fs;
    if(lstat(path,&st) || !S_ISDIR(st.st_mode) || st.st_uid!=getuid()) return EPERM;
    if(statfs(path,&fs)) return errno;
    if(strcmp(fs.f_mntonname,path)) return 0; // Just an unmounted empty directory.
    if(strcmp(fs.f_fstypename,"smbfs") || !strstr(fs.f_mntfromname,"@127.0.0.1:") ||
        !strstr(fs.f_mntfromname,"/APA")) return EPERM;
    return apa_unmount_readonly(path);
}
