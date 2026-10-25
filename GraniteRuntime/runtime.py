"""Shared resident runtime. Checkpoint is unchanged; overrides are process-local."""
from pathlib import Path
import os,time
import mlx.core as mx
import mlx.nn as nn
from mlx_audio.stt import load
from optimizations import apply,quantize_language,extra_optimizations,SuffixModel

ROOT=Path(__file__).parent

def load_model(*,bits=0,dtype='fp16',draft_bits=8,attention='sdpa',conv='metal',extras=True,buckets=False):
    mx.set_cache_limit(256<<20);mx.set_memory_limit(8<<30)
    start=time.perf_counter()
    directory=Path(os.environ.get('SUPER_GRANITE_MODEL_DIR',ROOT/'model'))
    model=load(str(directory),strict=True);mx.eval(model.parameters())
    apply(model,attention,conv,dtype,True)
    quantize_language(model,bits)
    head=model._load_bpe_head()
    if dtype=='fp16':head.set_dtype(mx.float16)
    if draft_bits:model._bpe_head=nn.QuantizedLinear.from_linear(head,group_size=64,bits=draft_bits)
    mx.eval(model._bpe_head.parameters());del head
    if extras:extra_optimizations(model,cached_relative=True,compiled_ff=True,fused_lm=not bits)
    if buckets:model.encoder._bucket_frames=200
    model._bucket_lm=buckets
    model.__class__=SuffixModel
    mx.clear_cache();mx.synchronize()
    return model,{'load_s':time.perf_counter()-start,'active_mlx_bytes':mx.get_active_memory()}
