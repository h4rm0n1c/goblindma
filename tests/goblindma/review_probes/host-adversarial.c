/* Offline adversarial probes, including internal access to emulate a faulty card. */
#include "../../../host/linux/libgoblindma/goblindma.c"
#include "../../../host/linux/libgoblindma/goblindma_model.h"
#include <assert.h>
#include <sys/eventfd.h>

static struct goblindma *setup(struct model **m, struct goblindma_buf *b, uint64_t *card, int vector)
{
    struct goblindma *v; uint32_t page; int contiguous;
    *m = model_new(); assert(*m);
    assert(!goblindma_open_ops(&v, model_ops(), *m)); assert(!goblindma_attach(v));
    assert(!goblindma_card_alloc(v, &page, 1, &contiguous)); *card = (uint64_t)page * 4096;
    assert(!goblindma_buf_alloc(v, 4096, 3, b));
    assert(!goblindma_channel_setup(v, 0, 3, 3, vector)); assert(!goblindma_start(v));
    return v;
}
int main(void)
{
    struct model *m; struct goblindma_buf b; uint64_t card; struct goblindma_completion c;
    struct goblindma *v = setup(&m,&b,&card,-1);
    assert(goblindma_submit(v,0,UINT64_C(0xfffffffffffff000),card,8192,0,1,0)==-EINVAL);
    assert(goblindma_submit(v,0,b.iova,UINT64_C(0xfffffffffffff000),8192,0,1,0)==-EINVAL);
    assert(goblindma_submit(v,0,b.iova,UINT64_C(0x100000000)-4096,8192,0,1,0)==-EINVAL);
    assert(goblindma_submit(v,0,b.iova,card+4096,4096,0,1,0)==-EINVAL);
    assert(goblindma_submit(v,0,b.iova+0x100000,card,4096,0,1,0)==-EINVAL);
    assert(!goblindma_submit(v,0,b.iova,card,4096,0,42,0));
    uint8_t *cq=v->ch[0].cq.va;
    put32(cq,0xffffffffU); put32(cq+4,999); put32(cq+8,0x10002); put32(cq+12,0xdeadbeef);
    assert(goblindma_poll(v,0,&c,1)==-EPROTO && goblindma_uncertain(v));
    assert(goblindma_sq_space(v,0)==6 && goblindma_buf_free(v,&b)==-EBUSY);
    /* The uncertain handle and mappings deliberately remain live. */
    v=setup(&m,&b,&card,-1);
    cq=v->ch[0].cq.va; put32(cq+8,0x10001);
    assert(goblindma_poll(v,0,&c,1)==-EPROTO && goblindma_uncertain(v));
    v=setup(&m,&b,&card,-1); assert(!goblindma_stop(v)); unsigned before=model_mapped(m);
    model_fail_unmap(m); assert(goblindma_buf_free(v,&b)==-EIO && b.va && model_mapped(m)==before);
    assert(!goblindma_buf_free(v,&b) && !b.va && model_mapped(m)==before-1);
    assert(!goblindma_close(v)); model_free(m);
    /* An unmap fails, then the card becomes uncertain (a reset is never
     * acknowledged). Retrying the unmap must not clear the card's
     * uncertainty: the handle stays uncertain and keeps its other mappings. */
    v=setup(&m,&b,&card,-1); assert(!goblindma_stop(v)); before=model_mapped(m);
    model_fail_unmap(m); assert(goblindma_buf_free(v,&b)==-EIO && goblindma_uncertain(v));
    v->uncertain = v->card_uncertain = 1;   /* card uncertainty from any source */
    assert(goblindma_buf_free(v,&b)==-EBUSY && goblindma_uncertain(v) && model_mapped(m)==before);
    assert(goblindma_close(v)==-EBUSY && model_mapped(m)==before);
    puts("GOBLINDMA_ADVERSARIAL_PASS forged_cq host_wrap card_wrap unmap_retry unmap_then_card_uncertain");
    return 0;
}
