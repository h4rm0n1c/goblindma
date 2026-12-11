#include "goblindma.h"
#include "goblindma_model.h"
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv)
{
    assert(argc == 2);
    unsigned mhz = 0;
    FILE *f = fopen(argv[1], "w"); assert(f);
    fputs("role_clock_mhz 350\nrole_pll_m 210\nrole_pll_n 25\nrole_pll_c 3\n", f); fclose(f);
    assert(goblindma_role_clock_manifest(argv[1], &mhz) == 0 && mhz == 350);
    f=fopen(argv[1],"a"); assert(f); fputs("role_clock_mhz 250\n",f); fclose(f);
    assert(goblindma_role_clock_manifest(argv[1], &mhz) == -EINVAL);
    f=fopen(argv[1],"w"); assert(f); fputs("role_clock_mhz 351\n",f); fclose(f);
    assert(goblindma_role_clock_manifest(argv[1], &mhz) == -EINVAL);
    f=fopen(argv[1],"w"); assert(f); fputs("pr_shell persona\n",f); fclose(f);
    assert(goblindma_role_clock_manifest(argv[1], &mhz) == -ENOENT);
    const char *bad_frequency[]={"4294967546", "-4294967046", "250x", "250 350"};
    for (unsigned i=0;i<sizeof(bad_frequency)/sizeof(bad_frequency[0]);i++) {
        f=fopen(argv[1],"w"); assert(f);
        fprintf(f,"role_clock_mhz %s\n",bad_frequency[i]); fclose(f);
        assert(goblindma_role_clock_manifest(argv[1], &mhz) == -EINVAL);
    }
    struct model *m=model_new(); assert(m);
    struct goblindma *v=NULL; assert(goblindma_open_ops(&v,model_ops(),m)==0);
    assert(goblindma_attach(v)==0);
    uint32_t rbf[4]={0xb0000000U,0xb0000001U,0xb0000002U,0xb0000003U};
    struct goblindma_pr_result result;
    model_pr_setup(m,4,0x524f4c42U,0,0);
    // Old base needs no metadata.
    assert(goblindma_pr_load_clock(v,rbf,sizeof(rbf),0,0,&result,NULL,NULL)==0);
    model_role_clock(m,0);
    assert(goblindma_pr_load(v,rbf,sizeof(rbf),&result)==-EINVAL);
    assert(goblindma_pr_load_clock(v,rbf,sizeof(rbf),0,0,&result,NULL,NULL)==-EINVAL);
    assert(goblindma_role_clock_set(v,250)==-EBUSY);
    assert(goblindma_pr_load_clock(v,NULL,sizeof(rbf),0,250,&result,NULL,NULL)==-EINVAL);
    assert(!(goblindma_bar0(v,0x8008)&1));
    const struct goblindma_ops *ops=model_ops();
    ops->wr(m,0,GOBLINDMA_PR_ROLE_CLK_CFG,350);
    assert(goblindma_bar0(v,GOBLINDMA_PR_ROLE_CLK_REJECT)==1);
    assert(goblindma_bar0(v,GOBLINDMA_PR_ROLE_CLK_CFG)==200);
    assert(goblindma_role_hold(v,1)==0);
    ops->wr(m,0,GOBLINDMA_PR_ROLE_CLK_CFG,200);
    ops->wr(m,0,GOBLINDMA_PR_ROLE_CLK_CTRL,3); // an existing apply is busy
    assert(goblindma_role_clock_set(v,250)==0);
    assert(goblindma_bar0(v,GOBLINDMA_PR_ROLE_CLK_REJECT)==1);
    assert(goblindma_role_hold(v,0)==0);
    for (unsigned freq=150;freq<=400;freq+=5) {
        model_pr_setup(m,4,0x524f4c42U,0,0);
        assert(goblindma_pr_load_clock(v,rbf,sizeof(rbf),0,freq,&result,NULL,NULL)==0);
        assert((goblindma_bar0(v,GOBLINDMA_PR_ROLE_CLK_STATUS)>>12)==freq*1000);
        assert(goblindma_pr_status(v)&0x40);
    }
    model_role_clock(m,1);
    assert(goblindma_pr_load_clock(v,rbf,sizeof(rbf),0,250,&result,NULL,NULL)==-ETIMEDOUT);
    assert(goblindma_bar0(v,0x8008)&1);
    assert(!(goblindma_pr_status(v)&0x40));
    model_role_clock(m,2);
    assert(goblindma_pr_load_clock(v,rbf,sizeof(rbf),0,350,&result,NULL,NULL)==-ERANGE);
    assert(goblindma_bar0(v,0x8008)&1);
    assert(!(goblindma_pr_status(v)&0x40));
    assert(model_errors(m)==0);
    assert(goblindma_close(v)==0); model_free(m);
    puts("ROLE_CLOCK_HOST_PASS frequencies=51 missing_metadata legacy lock_timeout measurement_error held_on_failure");
    return 0;
}
