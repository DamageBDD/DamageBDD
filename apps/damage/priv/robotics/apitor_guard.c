/* Native BlueZ D-Bus one-pulse commissioning helper. No shell, HTTP or wallet.
 * Protocol reference: https://github.com/kaxpur/apitor-ble/blob/main/docs/PROTOCOL.md
 * A successful D-Bus write is NOT a physical observation.
 */
#define _POSIX_C_SOURCE 200809L
#include <systemd/sd-bus.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <poll.h>

#define DEST "org.bluez"
#define DEV "org.bluez.Device1"
#define CHAR "org.bluez.GattCharacteristic1"
#define SERVICE "org.bluez.GattService1"
#define F001 "0000f001-0000-1000-8000-00805f9b34fb"
#define F002 "0000f002-0000-1000-8000-00805f9b34fb"
#define F0FF "0000f0ff-0000-1000-8000-00805f9b34fb"
static volatile sig_atomic_t interrupted;
static void on_signal(int sig) { (void)sig; interrupted=1; }
static int method(sd_bus *b,const char *path,const char *iface,const char *name) {
    return sd_bus_call_method(b,DEST,path,iface,name,NULL,NULL,"");
}
static int strprop(sd_bus *b,const char *p,const char *iface,const char *prop,char type,
                   const char *expected) {
    sd_bus_message *m=NULL; const char *value=NULL;
    char sig[2]={type,0};
    int r=sd_bus_get_property(b,DEST,p,iface,prop,NULL,&m,sig);
    if(r>=0) r=sd_bus_message_read_basic(m,type,&value);
    int ok=r>0 && value && strcmp(value,expected)==0;
    sd_bus_message_unref(m); return ok;
}
static int jname(sd_bus *b,const char *p) {
    sd_bus_message *m=NULL; const char *s=NULL;
    int r=sd_bus_get_property(b,DEST,p,DEV,"Name",NULL,&m,"s");
    if(r>=0) r=sd_bus_message_read_basic(m,'s',&s);
    int ok=r>0 && s && strncmp(s,"ApitorTJ",8)==0;
    sd_bus_message_unref(m);return ok;
}
static int resolved(sd_bus *b,const char *p) {
    int v=0;
    return sd_bus_get_property_trivial(b,DEST,p,DEV,"ServicesResolved",NULL,'b',&v)>=0 && v;
}
static int delay_ms(unsigned ms) {
    struct timespec t={ms/1000,(long)(ms%1000)*1000000L};
    while(!interrupted && nanosleep(&t,&t)<0) if(errno!=EINTR) return -1;
    return interrupted?-1:0;
}
static int write_frame(sd_bus *b,const char *path,const uint8_t *p,size_t n) {
    sd_bus_message *m=NULL; int r=sd_bus_message_new_method_call(b,&m,DEST,path,CHAR,"WriteValue");
    if(r>=0) r=sd_bus_message_append_array(m,'y',p,n);
    if(r>=0) r=sd_bus_message_open_container(m,'a',"{sv}");
    if(r>=0) r=sd_bus_message_append(m,"{sv}","type","s","command");
    if(r>=0) r=sd_bus_message_close_container(m);
    if(r>=0) r=sd_bus_call(b,m,500000,NULL,NULL);
    sd_bus_message_unref(m);
    return r;
}
static int num(const char *s,int lo,int hi) {
    char *end=NULL; errno=0; long x=strtol(s,&end,10);
    return !errno && end!=s && *end==0 && x>=lo && x<=hi?(int)x:-1;
}
static int child(const char *parent,const char *path) {
    size_t n=strlen(parent);
    return strncmp(parent,path,n)==0 && path[n]=='/';
}
int main(int argc,char **argv) {
    if(argc!=9 || strcmp(argv[1],"ADULT-WHEELS-LIFTED")!=0) {
        fputs("Usage: apitor_guard ADULT-WHEELS-LIFTED DEVICE SERVICE TX RX MOTOR DIRECTION SPEED\n"
              "Robot J only; one 500 ms pulse; keep power switch within reach.\n",stderr);
        return 2;
    }
    const char *dev=argv[2], *svc=argv[3], *tx=argv[4], *rx=argv[5];
    int motor=num(argv[6],1,2), direction=num(argv[7],1,2), speed=num(argv[8],1,3);
    if(strncmp(dev,"/org/bluez/",11)!=0 || !child(dev,svc) || !child(svc,tx) ||
       !child(svc,rx) || strcmp(tx,rx)==0 || motor<0 || direction<0 || speed<0) return 2;
    if(!isatty(STDIN_FILENO)) {fputs("Interactive adult commissioning only.\n",stderr);return 2;}
    sd_bus *bus=NULL; int rc=1, connected=0, notified=0, ready=0;
    const uint8_t stop[]={0x55,0xaa,3,0x10,0,0};
    const uint8_t auth[]={0x55,0xaa,0x11,0x20,'C','n','5','A','t','g','Z','L','J','v','q','r','8','c','D','z'};
    uint8_t move[]={0x55,0xaa,3,(uint8_t)(5+motor),(uint8_t)direction,(uint8_t)speed};
    struct sigaction sa={0};sa.sa_handler=on_signal;sigemptyset(&sa.sa_mask);
    sigaction(SIGINT,&sa,NULL);sigaction(SIGTERM,&sa,NULL);sigaction(SIGHUP,&sa,NULL);
    if(sd_bus_open_system(&bus)<0) goto done;
    sd_bus_set_method_call_timeout(bus,2000000);
    if(!jname(bus,dev) || interrupted) goto done;
    if(method(bus,dev,DEV,"Connect")<0 && !resolved(bus,dev)) goto done;
    connected=1;
    for(int i=0;i<15 && !resolved(bus,dev);i++) if(delay_ms(200)<0) goto done;
    if(!resolved(bus,dev) || interrupted) goto done;
    if(!strprop(bus,svc,SERVICE,"Device",'o',dev) || !strprop(bus,svc,SERVICE,"UUID",'s',F0FF) ||
       !strprop(bus,tx,CHAR,"Service",'o',svc) || !strprop(bus,rx,CHAR,"Service",'o',svc) ||
       !strprop(bus,tx,CHAR,"UUID",'s',F001) || !strprop(bus,rx,CHAR,"UUID",'s',F002)) goto done;
    if(method(bus,rx,CHAR,"StartNotify")<0) goto done;
    notified=1;
    if(write_frame(bus,tx,auth,sizeof auth)<0 || delay_ms(500)<0) goto done;
    ready=1;
    if(write_frame(bus,tx,stop,sizeof stop)<0 || delay_ms(500)<0) goto done;
    if(interrupted) goto done;
    /* No motion before explicit confirmation on the adult's terminal. */
    fprintf(stderr,"Check lifted wheels and accessible power switch. Type y then Enter within 15 seconds: ");
    fflush(stderr);
    struct pollfd input={.fd=STDIN_FILENO,.events=POLLIN};
    if(poll(&input,1,15000)<=0 || interrupted) goto done;
    char confirm[8]; if(!fgets(confirm,sizeof confirm,stdin)||strcmp(confirm,"y\n")!=0 || interrupted) goto done;
    if(write_frame(bus,tx,move,sizeof move)<0) goto done;
    if(delay_ms(500)<0) goto done;
    if(write_frame(bus,tx,stop,sizeof stop)<0) goto done;
    ready=0; rc=0;
done:
    if(ready && write_frame(bus,tx,stop,sizeof stop)<0)
        fputs("STOP WRITE FAILED: use physical power switch NOW.\n",stderr);
    if(notified) (void)method(bus,rx,CHAR,"StopNotify");
    if(connected) (void)method(bus,dev,DEV,"Disconnect");
    sd_bus_unref(bus);
    if(rc==0) puts("TRANSPORT_ONLY: pulse and stop writes accepted; physical behavior unverified.");
    else fputs("Commissioning failed or interrupted. Check robot physically; switch power off.\n",stderr);
    return rc;
}
