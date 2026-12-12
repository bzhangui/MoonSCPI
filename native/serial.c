// Native byte I/O only. Deadlines, framing and policy live in MoonBit.
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE 1
#endif
#include <moonbit.h>
#include <stdint.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#include <stdio.h>

MOONBIT_FFI_EXPORT int64_t msc_open(const char *path, int baud, int bits,
                                   int stops, int parity, int flow) {
    if (strncmp(path,"COM",3) && strncmp(path,"pipe\\moonscpi-",14)) return -1;
    char name[128];
    snprintf(name, sizeof name, "\\\\.\\%s", path);
    HANDLE h = CreateFileA(name, GENERIC_READ | GENERIC_WRITE, 0, NULL,
                           OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) return -1;
    if (GetFileType(h) == FILE_TYPE_PIPE) return (intptr_t)h;
    DCB d = {0};
    d.DCBlength = sizeof d;
    d.BaudRate = baud;
    d.ByteSize = bits;
    d.StopBits = stops == 2 ? TWOSTOPBITS : ONESTOPBIT;
    d.Parity = parity;
    d.fBinary = TRUE;
    d.fParity = parity != 0;
    d.fOutxCtsFlow = flow == 2;
    d.fRtsControl = flow == 2 ? RTS_CONTROL_HANDSHAKE : RTS_CONTROL_ENABLE;
    d.fOutX = d.fInX = flow == 1;
    d.XonChar = 17;
    d.XoffChar = 19;
    d.XonLim = d.XoffLim = 32;
    COMMTIMEOUTS t = {MAXDWORD,0,0,0,10};
    if (!SetCommState(h,&d) || !SetCommTimeouts(h,&t) ||
        !PurgeComm(h,PURGE_RXCLEAR)) {
        CloseHandle(h);
        return -1;
    }
    return (intptr_t)h;
}
MOONBIT_FFI_EXPORT int msc_io(int64_t fd, uint8_t *buf, int offset, int n, int send) {
    HANDLE h = (HANDLE)(intptr_t)fd;
    DWORD count = 0;
    if (send) return WriteFile(h,buf+offset,n,&count,NULL) ? (int)count : -1;
    if (GetFileType(h) == FILE_TYPE_PIPE) {
        if (!PeekNamedPipe(h,NULL,0,NULL,&count,NULL)) return -1;
        if (!count) return 0;
    }
    return ReadFile(h,buf+offset,n,&count,NULL) ? (int)count : -1;
}
MOONBIT_FFI_EXPORT void msc_close(int64_t fd) { CloseHandle((HANDLE)(intptr_t)fd); }
#else
#include <termios.h>
#include <unistd.h>
#include <sys/file.h>
#include <fcntl.h>
#include <errno.h>
MOONBIT_FFI_EXPORT int64_t msc_open(const char *path, int baud, int bits,
                                   int stops, int parity, int flow) {
    if (strncmp(path,"/dev/",5)) return -1;
    speed_t speed;
    switch (baud) {
    case 1200: speed=B1200; break;
    case 2400: speed=B2400; break;
    case 4800: speed=B4800; break;
    case 9600: speed=B9600; break;
    case 19200: speed=B19200; break;
    case 38400: speed=B38400; break;
    case 57600: speed=B57600; break;
    case 115200: speed=B115200; break;
    default: return -1;
    }
    int fd=open(path,O_RDWR|O_NOCTTY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC);
    if (fd<0) return -1;
    struct termios t;
    if (flock(fd,LOCK_EX|LOCK_NB) || tcgetattr(fd,&t)) goto fail;
    cfmakeraw(&t);
    t.c_cflag &= ~(CSIZE|PARENB|PARODD|CSTOPB|CRTSCTS);
    t.c_cflag |= CLOCAL|CREAD|(bits==7 ? CS7 : CS8);
    if (parity) t.c_cflag |= PARENB|(parity==1 ? PARODD : 0);
    if (stops==2) t.c_cflag |= CSTOPB;
    if (flow==2) t.c_cflag |= CRTSCTS;
    t.c_iflag &= ~(IXON|IXOFF|IXANY);
    if (flow==1) t.c_iflag |= IXON|IXOFF;
    t.c_cc[VMIN]=1;
    if (cfsetispeed(&t,speed) || cfsetospeed(&t,speed) ||
        tcsetattr(fd,TCSAFLUSH,&t)) goto fail;
    return fd;
fail:
    close(fd);
    return -1;
}
MOONBIT_FFI_EXPORT int msc_io(int64_t fd, uint8_t *buf, int offset, int n, int send) {
    int count=send ? write(fd,buf+offset,n) : read(fd,buf+offset,n);
    if (count<0 && (errno==EAGAIN || errno==EINTR)) return 0;
    return count==0 ? -1 : count;
}
MOONBIT_FFI_EXPORT void msc_close(int64_t fd) { close(fd); }
#endif
