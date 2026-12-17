#define _GNU_SOURCE
#include "../../shim/tcpout.h"
#include <stdlib.h>
#include <sys/wait.h>
/* 25 s smoke: shim-side tcpout.h -> a model plugin (rcvbuf 4096, ring target 250 ms, 40 ms reads at +-PPM) */
#define BPS 176400
static long long us(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1000000LL+t.tv_nsec/1000;}
int main(int argc,char**argv){
  setvbuf(stdout,0,_IONBF,0); double ppm=argc>1?atof(argv[1]):0; int secs=argc>2?atoi(argv[2]):12;
  int ls=socket(AF_INET,SOCK_STREAM,0),one=1; setsockopt(ls,SOL_SOCKET,SO_REUSEADDR,&one,4);
  struct sockaddr_in a={0}; a.sin_family=AF_INET; a.sin_addr.s_addr=htonl(0x7f000001); bind(ls,(void*)&a,sizeof a); listen(ls,4);
  socklen_t al=sizeof a; getsockname(ls,(void*)&a,&al); int port=ntohs(a.sin_port);
  if(!fork()){ /* writer: soloist-like, polls every 10 ms, writes all the room */
    static struct tcpout t; to_init(&t,300,TO_SNDBUF); to_format(&t,44100,2);
    unsigned short buf[65536]; unsigned smp=0; long long end=to_now_ms()+secs*1000+2000;
    while(to_now_ms()<end){ long long now=to_now_ms();
      if(to_service(&t,htonl(0x7f000001),port,now)){ size_t r=to_room(&t)/4*4; if(r>sizeof buf) r=sizeof buf/4*4;
        for(size_t i=0;i<r/2;i++) buf[i]=(unsigned short)(smp++); if(r) to_audio(&t,buf,r,now);}
      if(t.changed){t.changed=0;fprintf(stderr,"writer: %s\n",t.why);}
      usleep(10000);}
    _exit(0);}
  int fd=accept(ls,0,0); int rb=argc>3?atoi(argv[3]):4096; if(rb) setsockopt(fd,SOL_SOCKET,SO_RCVBUF,&rb,4); fcntl(fd,F_SETFL,O_NONBLOCK);
  static unsigned char ib[20000]; size_t il=0; double ring=0; long long t0=us(),last=t0,first=0; unsigned short exp=0; int known=0;
  unsigned und=0,gaps=0; double rmin=1e9,rmax=0; long long consumed=0,started=0; double total=0;
  while(us()-t0<(long long)secs*1000000){
    long long n0=us();
    /* the speaker: 40 ms at a time at its clock */
    if(started && n0-last>=40000){ last+=40000; double want=BPS*0.040*(1+ppm/1e6); if(ring<want){und++;ring=0;} else ring-=want; consumed++;
      if(n0-first>3000000){ if(ring<rmin)rmin=ring; if(ring>rmax)rmax=ring; } }
    /* the plugin: read only while ring+4096 <= 250 ms */
    while(ring+4096<=BPS*0.25){ ssize_t n=recv(fd,ib+il,sizeof ib-il,0); if(n<=0)break; il+=n; size_t k=0;
      while(il-k>=12){ size_t len=ib[k+10]|ib[k+11]<<8; if(ib[k]!='S'||ib[k+1]!='T'){printf("BAD FRAMING\n");return 1;} if(il-k<12+len)break;
        unsigned short*s=(void*)(ib+k+12); for(size_t i=0;i<len/2;i++){ if(known&&s[i]!=exp)gaps++; exp=s[i]+1; known=1;}
        ring+=len; total+=len; k+=12+len;}
      memmove(ib,ib+k,il-k); il-=k;
      if(!started && ring>=BPS*0.2){started=1;first=last=us();printf("start after %.0f ms\n",(us()-t0)/1000.0);} }
    usleep(2000);
  }
  printf("ppm %+.0f: underruns %u, sample gaps %u, ring %.0f..%.0f ms (after 3 s), received %.1f s audio\n",ppm,und,gaps,rmin*1000/BPS,rmax*1000/BPS,total/BPS);
  close(fd); wait(0); return 0;}
