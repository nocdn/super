"""Isolated inference overrides; original checkpoint and upstream stay intact."""
import math
import mlx.core as mx
import mlx.nn as nn
from mlx_audio.stt.models.granite_speech import granite_speech as g

class BoundedEncoder(g.CTCEncoder):
    def __call__(self,x,*,return_importance=False):
        if self._compute_dtype is not None:x=x.astype(self._compute_dtype)
        valid=x.shape[1];bucket=getattr(self,'_bucket_frames',0)
        if bucket and valid%bucket:x=mx.pad(x,[(0,0),(0,bucket-valid%bucket),(0,0)])
        x=self.input_linear(x)
        for idx,layer in enumerate(self.layers,start=1):
            layer.attn._valid_length=valid if bucket else None
            layer.conv._valid_length=valid if bucket else None
            x=layer(x,attention_dists=self._attention_dists)
            if idx==self.num_layers//2:
                logits=self.out(x)
                if return_importance:importance=1-mx.softmax(logits.astype(mx.float32),axis=-1)[:,:,0]
                x=x+self.out_mid(mx.softmax(logits,axis=-1))
            # Bound the lifetime of transient encoder graphs/broadcast buffers.
            mx.eval(x)
            check=getattr(self,'_check_cancel',None)
            if check is not None:check()
            if mx.get_peak_memory()>9*(1<<30):
                raise MemoryError('Encoder experiment exceeded the 9 GiB MLX peak budget')
        x=x[:,:valid]
        return (x,importance[:,:valid]) if return_importance else x

class MatrixAttention(g.ConformerAttention):
    def __call__(self,x,attention_dists):
        x=self.pre_norm(x);b,n,_=x.shape;c=self.context_size;nb=math.ceil(n/c)
        valid=getattr(self,'_valid_length',None)
        if valid is not None:x=mx.where((mx.arange(n)<valid)[None,:,None],x,0)
        remainder=(valid if valid is not None else n)%c
        if n%c:x=mx.pad(x,[(0,0),(0,c-n%c),(0,0)])
        q=self.to_q(x);k,v=mx.split(self.to_kv(x),2,axis=-1)
        def heads(a):return a.reshape(b,nb,c,self.num_heads,-1).transpose(0,1,3,2,4)
        q,k,v=map(heads,[q,k,v])
        # [query, head_dim, key], not a huge materialized q*relative product.
        r=getattr(self,'_relative_cache',None)
        if r is None:r=self.rel_pos_emb(attention_dists).transpose(0,2,1)
        pos=mx.squeeze(mx.matmul(q[...,None,:],r),axis=-2)*self.scale
        if remainder:
            valid=mx.arange(c)<remainder
            mask=~(valid[:,None]&valid[None,:])
            last=mx.where(mask[None,None,None],mx.array(mx.finfo(pos.dtype).min,dtype=pos.dtype),pos[:,-1:])
            pos=mx.concatenate([pos[:,:-1],last],axis=1)
        if self._use_sdpa:
            out=mx.fast.scaled_dot_product_attention(q.reshape(b*nb,self.num_heads,c,-1),k.reshape(b*nb,self.num_heads,c,-1),v.reshape(b*nb,self.num_heads,c,-1),scale=self.scale,mask=pos.reshape(b*nb,self.num_heads,c,c))
            out=out.reshape(b,nb,self.num_heads,c,-1)
        else:
            weights=mx.softmax((q@k.transpose(0,1,2,4,3))*self.scale+pos,axis=-1)
            out=weights@v
        out=out.transpose(0,1,3,2,4).reshape(b,-1,self.num_heads*self.dim_head)[:,:n]
        return self.to_out(out)

_depthwise=mx.fast.metal_kernel(name='granite_depthwise_bn_silu',input_names=['x','w','bias'],output_names=['out'],source=r'''
    uint i=thread_position_in_grid.x;
    uint C=x_shape[2], T=x_shape[1];
    if(i>=x_shape[0]*T*C)return;
    uint ch=i%C, t=(i/C)%T, batch=i/(T*C);
    float acc=(float)bias[ch];
    #pragma unroll
    for(int k=0;k<15;k++) {
      int s=(int)t+k-7;
      if(s>=0 && s<(int)T) acc=fma((float)x[(batch*T+(uint)s)*C+ch],(float)w[ch*15+k],acc);
    }
    out[i]=acc/(1.0f+metal::exp(-acc));
''')

class FusedConv(g.ConformerConvModule):
    def __call__(self,x):
        x=self.norm(x)
        x=x@self.up_conv.weight[:,0,:].T+self.up_conv.bias
        a,z=mx.split(x,2,axis=-1);x=a*mx.sigmoid(z)
        valid=getattr(self,'_valid_length',None)
        if valid is not None:x=mx.where((mx.arange(x.shape[1])<valid)[None,:,None],x,0)
        if self._metal:
            x=_depthwise(inputs=[x,self._folded_weight,self._folded_bias],grid=(x.size,1,1),threadgroup=(256,1,1),output_shapes=[x.shape],output_dtypes=[x.dtype])[0]
        else:
            # Folding BN is avoided here so this variant isolates pointwise GEMM.
            x=nn.silu(self.batch_norm(self.depth_conv(x)))
        return x@self.down_conv.weight[:,0,:].T+self.down_conv.bias

def gpu_embeddings(self,input_ids,audio_features):
    mask=input_ids==self.audio_token_id
    ids=mx.where(mask,0,input_ids)
    embedded=self.language_model.model.embed_tokens(ids[None])
    indices=mx.cumsum(mask.astype(mx.int32))-1
    valid=mask&(indices<audio_features.shape[1])
    selected=audio_features[:,mx.clip(indices,0,audio_features.shape[1]-1),:].astype(embedded.dtype)
    return mx.where(valid[None,:,None],selected,embedded)

def apply(model,attention='original',conv='original',dtype='fp32',gpu_embed=False):
    model.encoder.__class__=BoundedEncoder
    model.encoder._compute_dtype=mx.float16 if dtype=='fp16' else None
    if dtype=='fp16':
        model.encoder.set_dtype(mx.float16);model.projector.set_dtype(mx.float16)
    for layer in model.encoder.layers:
        if attention!='original':
            layer.attn.__class__=MatrixAttention;layer.attn._use_sdpa=attention=='sdpa'
        if conv!='original':
            c=layer.conv;c.__class__=FusedConv;c._metal=conv=='metal'
            if c._metal:
                bn=c.batch_norm
                alpha=bn.weight.astype(mx.float32)/mx.sqrt(bn.running_var.astype(mx.float32)+bn.eps)
                c._folded_weight=(c.depth_conv.conv.weight[:,:,0].astype(mx.float32)*alpha[:,None]).astype(mx.float16 if dtype=='fp16' else mx.float32)
                c._folded_bias=(bn.bias.astype(mx.float32)-bn.running_mean.astype(mx.float32)*alpha).astype(mx.float16 if dtype=='fp16' else mx.float32)
                mx.eval(c._folded_weight,c._folded_bias)
    if gpu_embed:model.__class__._build_inputs_embeds=gpu_embeddings

def quantize_language(model,bits):
    if bits:
        nn.quantize(model.language_model,group_size=64,bits=bits)
        mx.eval(model.language_model.parameters());mx.clear_cache()

class CompiledFF(g.ConformerFeedForward):
    def __call__(self,x):return self._compiled(x)

def _ff_forward(x,ff):
    # nn.Linear's shape-dependent flatten/reshape cannot be compiled shapeless.
    # Direct matmul retains dynamic time dimensions in the compiled graph.
    x=mx.fast.layer_norm(x,ff.pre_norm.weight,ff.pre_norm.bias,ff.pre_norm.eps)
    x=mx.matmul(x,ff.up_proj.weight.T)+ff.up_proj.bias
    x=nn.silu(x)
    return mx.matmul(x,ff.down_proj.weight.T)+ff.down_proj.bias

def extra_optimizations(model,*,cached_relative=False,compiled_ff=False,fused_lm=False):
    if cached_relative:
        for layer in model.encoder.layers:
            layer.attn._relative_cache=layer.attn.rel_pos_emb(model.encoder._attention_dists).transpose(0,2,1)
            mx.eval(layer.attn._relative_cache)
    if compiled_ff:
        for layer in model.encoder.layers:
            for ff in [layer.ff1,layer.ff2]:
                ff.__class__=CompiledFF
                ff._compiled=mx.compile(lambda x,ff=ff:_ff_forward(x,ff),shapeless=True)
    if fused_lm:
        from mlx_audio.lm.models.granite import Attention,MLP
        for layer in model.language_model.model.layers:
            a=layer.self_attn
            assert not isinstance(a.q_proj,nn.QuantizedLinear)
            a._qsize=a.q_proj.weight.shape[0];a._ksize=a.k_proj.weight.shape[0]
            a.qkv_proj=nn.Linear(a.q_proj.weight.shape[1],a._qsize+2*a._ksize,bias=False)
            a.qkv_proj.weight=mx.concatenate([a.q_proj.weight,a.k_proj.weight,a.v_proj.weight])
            mx.eval(a.qkv_proj.weight)
            del a.q_proj,a.k_proj,a.v_proj
            a.__class__=FusedLMAttention
            m=layer.mlp;m.gate_up_proj=nn.Linear(m.gate_proj.weight.shape[1],2*m.gate_proj.weight.shape[0],bias=False)
            m.gate_up_proj.weight=mx.concatenate([m.gate_proj.weight,m.up_proj.weight]);mx.eval(m.gate_up_proj.weight)
            del m.gate_proj,m.up_proj
            m.__class__=FusedMLP
    mx.clear_cache()

from mlx_audio.lm.models.granite import Attention as _Attention,MLP as _MLP
from mlx_audio.lm.models.base import scaled_dot_product_attention
from mlx_audio.lm.models.activations import swiglu

class FusedLMAttention(_Attention):
    def __call__(self,x,mask=None,cache=None):
        b,n,_=x.shape
        q,k,v=mx.split(self.qkv_proj(x),[self._qsize,self._qsize+self._ksize],axis=-1)
        q=q.reshape(b,n,self.n_heads,-1).transpose(0,2,1,3)
        k=k.reshape(b,n,self.n_kv_heads,-1).transpose(0,2,1,3)
        v=v.reshape(b,n,self.n_kv_heads,-1).transpose(0,2,1,3)
        offset=cache.offset if cache is not None else 0
        q=self.rope(q,offset=offset);k=self.rope(k,offset=offset)
        if cache is not None:k,v=cache.update_and_fetch(k,v)
        out=scaled_dot_product_attention(q,k,v,cache=cache,scale=self.scale,mask=mask)
        return self.o_proj(out.transpose(0,2,1,3).reshape(b,n,-1))

class FusedMLP(_MLP):
    def __call__(self,x):
        gate,up=mx.split(self.gate_up_proj(x),2,axis=-1)
        return self.down_proj(swiglu(gate,up))


class SuffixModel(g.Model):
    """Run the target LM normally, projecting only rows needed for verification.

    Every projected row still covers the full target vocabulary. Prefill-only
    blocks need KV state, so their unused normalization/head graph is omitted.
    """
    def __call__(self,input_ids,cache=None,input_embeddings=None,logits_suffix=None):
        lm=self.language_model
        h=input_embeddings if input_embeddings is not None else lm.model.embed_tokens(input_ids)
        h=h*lm.model.embedding_multiplier
        if cache is None:cache=[None]*len(lm.model.layers)
        mask=g.create_attention_mask(h,cache[0])
        for layer,c in zip(lm.model.layers,cache):h=layer(h,mask,cache=c)
        if logits_suffix==0:return None
        if logits_suffix is not None:h=h[:,-logits_suffix:]
        h=lm.model.norm(h)
        logits=lm.model.embed_tokens.as_linear(h) if lm.args.tie_word_embeddings else lm.lm_head(h)
        return logits/lm.logits_scaling
