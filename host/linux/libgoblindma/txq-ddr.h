/* TXQ VERSION 2 segmented DDR job runner. No device is opened by --txq-ddr-check. */
#include <glob.h>
#include <limits.h>

struct txq_segment {
 uint32_t width, height, type, blocks, il, ol;
 size_t input_bytes, output_bytes;
 unsigned char *input, *expected, *mask;
 char *writes;
};
static void txq_free(struct txq_segment *s)
{
 free(s->input); free(s->expected); free(s->mask); free(s->writes);
 memset(s, 0, sizeof(*s));
}
static unsigned char *txq_file(const char *path, size_t *bytes)
{
 FILE *f = fopen(path, "rb");
 if (!f) return NULL;
 long length;
 if (fseek(f, 0, SEEK_END) || (length = ftell(f)) < 0 || length > (64L<<20) || fseek(f,0,SEEK_SET)) {
  fclose(f); return NULL;
 }
 unsigned char *p = calloc((size_t)length+1,1);
 if (!p || fread(p,1,(size_t)length,f)!=(size_t)length) { free(p); fclose(f); return NULL; }
 fclose(f); *bytes=(size_t)length; return p;
}
static int txq_number(const char *json, const char *key, uint32_t *v)
{
 char needle[80]; snprintf(needle,sizeof(needle),"\"%s\"",key);
 const char *p=strstr(json,needle);
 if(!p || strstr(p+strlen(needle),needle)) return -1;
 p+=strlen(needle); while(*p==' ' || *p=='\n')p++;
 if(*p++!=':')return -1;
 while(*p==' ' || *p=='\n')p++;
 if(*p<'0'||*p>'9')return -1;
 char *end; errno=0; unsigned long long x=strtoull(p,&end,10);
 if(errno || x>UINT32_MAX)return -1;
 while(*end==' ' || *end=='\n')end++;
 if(*end!=',' && *end!='}')return -1;
 *v=(uint32_t)x;return 0;
}
static uint32_t txq_le32(const unsigned char *p)
{
 return (uint32_t)p[0] | (uint32_t)p[1]<<8 | (uint32_t)p[2]<<16 | (uint32_t)p[3]<<24;
}
static int txq_writes(struct goblindma *v, const struct txq_segment *s)
{
 const char *p=s->writes;
 while(*p) {
  unsigned a,d; int n=0;
  if(sscanf(p,"W %x %x%n",&a,&d,&n)!=2 || !n)return -1;
  p+=n; if(*p!='\n')return -1; p++;
  if(!((a==3 && d==256) || a==8 || a==9 ||
       (a>=16 && a<16+s->width/4) || (a>=24 && a<24+s->width/4)))return -1;
  if(v && goblindma_role_wr(v,a,d)<0)return -1;
 }
 return 0;
}
static int txq_load(const char *path, struct txq_segment *s)
{
 size_t len=0; unsigned char *json=txq_file(path,&len);
 if(!json || !len) {free(json);return -1;}
 int bad=txq_number((char *)json,"width",&s->width) || txq_number((char *)json,"height",&s->height) ||
  txq_number((char *)json,"type",&s->type) || txq_number((char *)json,"blocks",&s->blocks) ||
  txq_number((char *)json,"input_lines_per_block",&s->il) || txq_number((char *)json,"output_lines_per_block",&s->ol);
 free(json);
 if(bad || (s->width!=8 && s->width!=16) || s->height!=s->width || s->type>3 || !s->blocks ||
    s->il!=1+s->width*s->height/32 || s->ol!=1+5*s->width*s->height/32)return -1;
 uint64_t ib=(uint64_t)s->blocks*s->il*64,ob=(uint64_t)s->blocks*s->ol*64;
 if(ib>(64U<<20) || ob>(64U<<20))return -1;
 s->input_bytes=(size_t)ib;s->output_bytes=(size_t)ob;
 size_t plen=strlen(path);if(plen<5 || strcmp(path+plen-5,".json"))return -1;
 char *file=malloc(plen+32);if(!file)return -1;
 memcpy(file,path,plen-5);
 const char *suffix[]={".input.bin",".expected.bin",".mask.bin",".writes.txt"};
 unsigned char **ptr[]={&s->input,&s->expected,&s->mask,(unsigned char **)&s->writes};
 for(unsigned k=0;k<4;k++) {
  strcpy(file+plen-5,suffix[k]);*ptr[k]=txq_file(file,&len);
  if(!*ptr[k] || (k<3 && len!=(k==0?s->input_bytes:s->output_bytes))) {free(file);return -1;}
 }
 free(file);
 if(txq_writes(NULL,s))return -1;
 for(uint32_t b=0;b<s->blocks;b++)for(uint32_t w=0;w<s->ol*16;w++) {
  size_t off=((size_t)b*s->ol*16+w)*4;
  if(txq_le32(s->mask+off)!=((w==12||w==13)?0:UINT32_MAX))return -1;
  if(w==14 && txq_le32(s->expected+off)!=b)return -1;
  if(w==15 && txq_le32(s->expected+off)!=0x54585132)return -1;
 }
 return 0;
}
static int txq_segment_run(struct goblindma *v,const struct txq_segment *s,unsigned repeat,
                          uint64_t *cycles,uint64_t *elapsed)
{
 uint32_t ni=(uint32_t)((s->input_bytes+4095)/4096), no=(uint32_t)((s->output_bytes+4095)/4096);
 uint32_t *ip=calloc(ni,sizeof(*ip)),*op=calloc(no,sizeof(*op));int ic=0,oc=0,ok=0;
 struct goblindma_buf src={0},dst={0};struct goblindma_completion bad={0};
 if(!ip||!op||goblindma_card_alloc(v,ip,ni,&ic)<0||!ic||goblindma_card_alloc(v,op,no,&oc)<0||!oc ||
    goblindma_buf_alloc(v,ni*4096U,GOBLINDMA_DEV_READ,&src)<0 ||
    goblindma_buf_alloc(v,no*4096U,GOBLINDMA_DEV_WRITE,&dst)<0)goto out;
 memset(src.va,0,src.len);memcpy(src.va,s->input,s->input_bytes);
 if(run_channel(v,GOBLINDMA_H2C,src.iova,(uint64_t)ip[0]*4096,ni*4096U,4096,live_wait,NULL,&bad) ||
    txq_writes(v,s))goto out;
 for(unsigned r=0;r<repeat;r++) {
  if(goblindma_role_rd(v,0)!=0x54585131 || goblindma_role_rd(v,1)!=2 ||
     goblindma_role_rd(v,2)!=(s->width|(s->height<<8)|(s->type<<16)) ||
     goblindma_role_rd(v,6) || (goblindma_role_rd(v,4)&1) || (goblindma_role_rd(v,0x44)&1)) {
   /* Register 2 is the persona's built geometry (TW, TH, TYPE parameters). */
   fprintf(stderr,"TXQ DDR not ready: id 0x%08x version %u geometry 0x%06x (segment wants 0x%06x) error 0x%x status 0x%x job 0x%x\n",
    goblindma_role_rd(v,0),goblindma_role_rd(v,1),goblindma_role_rd(v,2),s->width|(s->height<<8)|(s->type<<16),
    goblindma_role_rd(v,6),goblindma_role_rd(v,4),goblindma_role_rd(v,0x44));
   goto out;
  }
  if(goblindma_role_wr(v,0x40,ip[0]*64U)<0 || goblindma_role_wr(v,0x41,op[0]*64U)<0 ||
     goblindma_role_wr(v,0x42,s->blocks)<0)goto out;
  uint64_t start=now_ns(),deadline=start+30000000000ULL;
  if(goblindma_role_wr(v,0x43,1)<0)goto out;
  uint32_t st;
  do {st=goblindma_role_rd(v,0x44);if(now_ns()>deadline)quarantine("TXQ job timeout: retain card regions until the role is drained or isolated");}while(st&1U);
  uint64_t duration=now_ns()-start;
  if(st!=2 || goblindma_role_rd(v,6) || goblindma_role_rd(v,0x45)!=s->blocks || goblindma_role_rd(v,0x47)) {
   fprintf(stderr,"TXQ DDR job failed: status 0x%x error 0x%x blocks %u of %u fault 0x%x\n",st,goblindma_role_rd(v,6),
    goblindma_role_rd(v,0x45),s->blocks,goblindma_role_rd(v,0x47));
   goto out;
  }
  *elapsed+=duration;*cycles+=goblindma_role_rd(v,0x46);
  if(run_channel(v,GOBLINDMA_C2H,dst.iova,(uint64_t)op[0]*4096,no*4096U,4096,live_wait,NULL,&bad))goto out;
  for(size_t k=0;k<s->output_bytes;k++)if((((unsigned char *)dst.va)[k]^s->expected[k])&s->mask[k]) {
   fprintf(stderr,"TXQ DDR mismatch byte %zu got=%02x expected=%02x\n",k,((unsigned char *)dst.va)[k],s->expected[k]);goto out;
  }
 }
 ok=1;
out:
 /* Role never sees a host address. Card pages are retained by the allocator. */
 if(src.va && goblindma_buf_free(v,&src)<0)ok=0;
 if(dst.va && goblindma_buf_free(v,&dst)<0)ok=0;
 free(ip);free(op);return ok?0:-1;
}
static int txq_ddr_cmd(const char *bdf,const char *dir,unsigned repeat)
{
 if(!repeat || repeat>1000000)return 2;
 char *pattern=malloc(strlen(dir)+32);if(!pattern)return 2;
 sprintf(pattern,"%s/segment-*.json",dir);glob_t paths={0};
 int g=glob(pattern,0,NULL,&paths);free(pattern);
 if(g || !paths.gl_pathc) {fprintf(stderr,"TXQ_DDR_FAIL no segment metadata\n");globfree(&paths);return 1;}
 struct txq_segment *seg=calloc(paths.gl_pathc,sizeof(*seg));
 if(!seg){globfree(&paths);return 2;}
 int ok=1;uint64_t blocks=0,cycles=0,elapsed=0;
 for(size_t i=0;i<paths.gl_pathc;i++) {
  if(txq_load(paths.gl_pathv[i],&seg[i])) {fprintf(stderr,"TXQ_DDR_FAIL invalid segment %s\n",paths.gl_pathv[i]);ok=0;break;}
  blocks+=seg[i].blocks;
 }
 struct goblindma *v=NULL;
 /* Card blocks/s use the role clock the shell measured (VERSION 5 and up);
  * older shells run the role at 200 MHz. */
 double role_hz=200e6;
 if(ok && bdf) {
  if(goblindma_open_vfio(&v,bdf)<0 || goblindma_attach(v)<0 || !goblindma_pr_present(v) ||
     goblindma_role_rd(v,0)!=0x54585131 || goblindma_role_rd(v,1)!=2 ||
     (goblindma_role_rd(v,4)&1) || (goblindma_role_rd(v,0x44)&1) ||
     goblindma_channel_setup(v,0,6,6,-1)<0 || goblindma_channel_setup(v,1,6,6,-1)<0 || goblindma_start(v)<0)ok=0;
  if(ok && (goblindma_bar0(v,GOBLINDMA_PR_VERSION)>>16)>=5U) {
   uint32_t st=goblindma_bar0(v,GOBLINDMA_PR_ROLE_CLK_STATUS);
   if((st&19U)==17U && (st>>12))role_hz=(double)(st>>12)*1e3; else ok=0;
  }
  for(size_t i=0;ok && i<paths.gl_pathc;i++)if(txq_segment_run(v,&seg[i],repeat,&cycles,&elapsed))ok=0;
  if(v && (goblindma_stop(v)<0 || goblindma_close(v)<0))quarantine(goblindma_error(v));
 }
 if(bdf)printf("TXQ_DDR_%s blocks=%llu role_mhz=%.3f mean_card_cycles=%.3f card_blocks_per_second=%.3f host_blocks_per_second=%.3f\n",
  ok?"PASS":"FAIL",(unsigned long long)(blocks*repeat),role_hz/1e6,blocks?(double)cycles/(double)(blocks*repeat):0.,
  cycles?(double)(blocks*repeat)*role_hz/(double)cycles:0.,elapsed?(double)(blocks*repeat)*1e9/(double)elapsed:0.);
 else printf("TXQ_DDR_CHECK_%s segments=%zu blocks=%llu\n",ok?"PASS":"FAIL",paths.gl_pathc,(unsigned long long)blocks);
 for(size_t i=0;i<paths.gl_pathc;i++)txq_free(&seg[i]);
 free(seg);globfree(&paths);return ok?0:1;
}
