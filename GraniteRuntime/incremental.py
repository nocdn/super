"""Rolling full-context transcription with exact embedding-prefix KV reuse.

Every accepted draft token is verified against the target LLM's greedy output.
Audio is re-encoded when it changes; no causal-encoder assumption is made.
"""
import time
from dataclasses import dataclass,field
import mlx.core as mx
from mlx_audio.lm.generate import generation_stream
from mlx_audio.stt.models.granite_speech.speculative import collapse_bpe_tokens,posterior_weighted_pool

class Cancelled(RuntimeError):pass

class Drafts:
    """Prefer the longest history alignment across prior LLM and CTC drafts."""
    def __init__(self,previous,ctc):
        self.sources=[];self.chosen=None;self.pending=0
        self.ctc_factory=ctc if callable(ctc) else None
        if self.ctc_factory is not None:ctc=[]
        for name,tokens in [('previous',previous),('ctc',ctc)]:
            positions={}
            for i,t in enumerate(tokens):positions.setdefault(t,[]).append(i)
            self.sources.append({'name':name,'tokens':tokens,'positions':positions,'cursor':0})
    def propose(self,history,count,previous_count=None):
        self.chosen=None
        if not history or not count:return []
        candidates=[]
        for priority,s in enumerate(self.sources):
            for size in range(min(8,len(history)),0,-1):
                matches=[]
                for end in s['positions'].get(history[-1],[]):
                    start=end+1-size
                    if start>=0 and s['tokens'][start:end+1]==history[-size:] and end+1<len(s['tokens']):
                        matches.append(end+1)
                if matches:
                    cursor=min(matches,key=lambda n:abs(n-s['cursor']))
                    candidates.append((size,-priority,s,cursor));break
        # If previous history has the longest possible match, CTC cannot
        # outrank it (ties prefer previous). Defer CTC until it can matter.
        if self.ctc_factory is not None and (not candidates or max(c[0] for c in candidates)<min(8,len(history))):
            tokens=self.ctc_factory();self.ctc_factory=None
            positions={}
            for i,t in enumerate(tokens):positions.setdefault(t,[]).append(i)
            self.sources[1].update(tokens=tokens,positions=positions)
            return self.propose(history,count,previous_count)
        if not candidates:return []
        _,_,s,cursor=max(candidates,key=lambda x:x[:2]);self.pending=cursor;self.chosen=s
        limit=previous_count if s['name']=='previous' and previous_count is not None else count
        return s['tokens'][cursor:cursor+limit]
    def accept(self,count):
        # An unverified alignment is only a hint. A newly inserted comma may
        # match punctuation much later in the draft; don't commit that jump.
        if self.chosen and count:self.chosen['cursor']=self.pending+count

@dataclass
class Result:
    text:str
    tokens:list[int]
    seconds:float
    audio_seconds:float
    stats:dict=field(default_factory=dict)

class Session:
    def __init__(self,model,*,draft_size=32,previous_draft_size=128,initial_draft_size=64,prefill_step_size=512,prompt='can you transcribe the speech into a written format?'):
        self.model=model;self.draft_size=draft_size;self.prompt=prompt
        self.previous_draft_size=previous_draft_size
        self.initial_draft_size=initial_draft_size;self.prefill_step_size=prefill_step_size
        self.cache=model.make_cache();self.prefix=None;self.previous=[]
    def reset(self):
        self.cache=self.model.make_cache();self.prefix=None;self.previous=[]
    def transcribe(self,audio,*,cancel=None,max_tokens=2048,reuse=True,previous_draft=True,ctc_draft=True):
        m=self.model;t0=time.perf_counter();stats={}
        if len(audio)<512:raise ValueError('At least 32 ms of 16 kHz mono audio is required')
        if len(audio)>120*16000:raise ValueError('Use bounded segments for audio longer than 120 seconds')
        def check():
            if cancel is not None and cancel():raise Cancelled()
        def trim_to(n):
            for c in self.cache:
                assert c.offset>=n,(c.offset,n)
                c.trim(c.offset-n)
        try:
            m.encoder._check_cancel=check
            check();t=time.perf_counter();features,n_audio=m._extract_features(audio);mx.eval(features)
            stats['frontend_s']=time.perf_counter()-t;t=time.perf_counter()
            hidden,importance=m.encoder(features,return_importance=True)
            projected=m.projector(hidden);mx.eval(hidden,projected)
            stats['encoder_projector_s']=time.perf_counter()-t;check()
            stats['ctc_s']=0.0;ctc=None
            def get_ctc():
                nonlocal ctc
                if ctc is not None:return ctc
                t=time.perf_counter()
                if ctc_draft:
                    pooled=posterior_weighted_pool(hidden,importance)
                    labels=mx.argmax(m._load_bpe_head()(pooled),axis=-1)[0].tolist()
                    ctc=collapse_bpe_tokens(labels);text=m._tokenizer.decode(ctc,skip_special_tokens=True).strip()
                    ctc=m._tokenizer.encode(text,add_special_tokens=False) if text else []
                else:ctc=[]
                stats['ctc_s']+=time.perf_counter()-t;check()
                return ctc
            ids=m._build_prompt(n_audio,self.prompt);host_ids=ids.tolist()
            audio_positions=[i for i,x in enumerate(host_ids) if x==m.audio_token_id]
            assert len(audio_positions)==projected.shape[1]
            end=audio_positions[-1]+1
            assert audio_positions==list(range(audio_positions[0],end))
            leading=m.language_model.model.embed_tokens(ids[:audio_positions[0]])
            trailing=m.language_model.model.embed_tokens(ids[end:])
            embedded=mx.concatenate([leading,projected[0].astype(leading.dtype),trailing],axis=0);mx.eval(embedded)
            new_prefix=embedded[:end];common=0;t=time.perf_counter()
            if reuse and self.prefix is not None:
                n=min(len(self.prefix),len(new_prefix),self.cache[0].offset)
                if n:
                    equal=mx.all(self.prefix[:n]==new_prefix[:n],axis=-1)
                    common=int(mx.sum(mx.cumprod(equal.astype(mx.int32))).item())
            trim_to(common);self.prefix=new_prefix[:common]
            stats['reused_prefix_tokens']=common;stats['audio_prefix_tokens']=end
            # Preserve only a causally valid audio prefix, never old instructions
            # or generated text. Record progress even if a preview is cancelled.
            # Previous text is a stronger hint than CTC; verify up to the
            # existing 128-token history limit in the first pass as well.
            initial=(self.previous if previous_draft else [])[:min(self.previous_draft_size,max_tokens-1)]
            initial_source='previous'
            if not initial:
                initial_source='ctc'
                text=m._tokenizer.decode(get_ctc(),skip_special_tokens=True).lstrip()
                if text:text=text[:1].upper()+text[1:]
                initial=m._tokenizer.encode(text,add_special_tokens=False)[:min(self.initial_draft_size,max_tokens-1)]
            # A proposal is only a hint; EOS itself is never emitted as text.
            eos=m._tokenizer.eos_token_id
            if eos in initial:initial=initial[:initial.index(eos)]
            prefill_step=self.prefill_step_size
            with mx.stream(generation_stream):
                offset=common
                while len(ids)-offset+len(initial)>prefill_step:
                    count=min(prefill_step,len(ids)-offset-1)
                    if count<=0:break
                    block=embedded[offset:offset+count]
                    m(mx.zeros((1,count),dtype=mx.int32),cache=self.cache,input_embeddings=block[None],logits_suffix=0)
                    mx.eval([c.state for c in self.cache]);offset+=count
                    self.prefix=new_prefix[:min(offset,end)];check()
                tail=embedded[offset:]
                if initial:tail=mx.concatenate([tail,m.language_model.model.embed_tokens(mx.array(initial))],axis=0)
                logits=m(mx.array([[*host_ids[offset:],*initial]]),cache=self.cache,input_embeddings=tail[None],logits_suffix=len(initial)+1)
                predictions=mx.argmax(logits[0],axis=-1).tolist()
                initial_accepted=0
                for proposal,prediction in zip(initial,predictions):
                    if proposal!=prediction:break
                    initial_accepted+=1
                for c in self.cache:c.trim(len(initial)-initial_accepted)
                seeded_history=initial[:initial_accepted]
                current=predictions[initial_accepted]
                self.prefix=new_prefix
            stats['prefill_s']=max(0,time.perf_counter()-t-stats['ctc_s'])
            history=seeded_history;eos=m._tokenizer.eos_token_id
            drafts=Drafts(self.previous if previous_draft else [],get_ctc)
            stats.update(previous_accepted=initial_accepted if initial_source=='previous' else 0,ctc_accepted=initial_accepted if initial_source=='ctc' else 0,proposed=len(initial),verification_steps=int(bool(initial)),ar_steps=0)
            t=time.perf_counter();ctc_at_decode=stats['ctc_s']
            while current!=eos and len(history)<max_tokens:
                history.append(current);check()
                if len(history)==max_tokens:break
                limit=max_tokens-len(history)-1
                proposed=drafts.propose(history,min(self.draft_size,limit),min(self.previous_draft_size,limit))
                with mx.stream(generation_stream):
                    inputs=[current,*proposed]
                    padded=(-len(inputs))%32 if proposed and getattr(m,'_bucket_lm',False) else 0
                    logits=m(mx.array([[*inputs,*([eos]*padded)]]),cache=self.cache)
                    predictions=mx.argmax(logits[0,:len(inputs)],axis=-1).tolist()
                if padded:
                    for c in self.cache:c.trim(padded)
                accepted=0
                for proposal,prediction in zip(proposed,predictions):
                    if proposal!=prediction:break
                    accepted+=1
                for c in self.cache:c.trim(len(proposed)-accepted)
                if drafts.chosen:stats[drafts.chosen['name']+'_accepted']+=accepted
                drafts.accept(accepted)
                stats['proposed']+=len(proposed)
                stats['verification_steps' if proposed else 'ar_steps']+=1
                # The final prediction is the correction/bonus and remains
                # uncached until the next iteration.
                for token in predictions[:accepted]:
                    if token==eos:
                        current=eos;break
                    history.append(token)
                else:current=predictions[accepted]
                check()
            stats['decode_s']=max(0,time.perf_counter()-t-(stats['ctc_s']-ctc_at_decode));stats['token_cap_hit']=current!=eos and len(history)>=max_tokens
            stats['generation_tokens']=len(history)
            self.previous=history
            return Result(m._tokenizer.decode(history,skip_special_tokens=True),history,time.perf_counter()-t0,len(audio)/16000,stats)
        finally:
            m.encoder._check_cancel=None
            # Cancelled speculative suffixes must never contaminate next input.
            valid=len(self.prefix) if self.prefix is not None else 0
            trim_to(min(valid,self.cache[0].offset))
