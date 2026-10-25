"""Resident JSONL worker: live PCM in, full-context verified text out.

begin -> append(pcm base64 float32 little-endian, 16 kHz mono) -> finish.
Append contains only audio already recorded. A final request cancels old work
at an encoder layer, prefill block, or draft verification boundary.
"""
import argparse,base64,json,sys,threading,time,resource
import numpy as np
import mlx.core as mx
from incremental import Session,Cancelled
from runtime import load_model
from keywords import validate_keywords,keyword_prompt

def pause_cut(audio,minimum=100,maximum=115):
    """Use the quietest 100 ms window in a bounded, already available prefix."""
    low=int(minimum*16000);high=min(len(audio),int(maximum*16000));width=1600
    if high-low<width:return min(len(audio),int(maximum*16000))
    region=audio[low:high];n=len(region)//width
    energy=np.mean(region[:n*width].reshape(n,width).astype(np.float64)**2,axis=1)
    return low+int(np.argmin(energy))*width+width//2

class LiveWorker:
    def __init__(self,model,emit,interval=4,keep_warm=0,draft_size=32,segment_seconds=120,warm_kind='small'):
        self.model=model;self.emit=emit;self.interval=interval;self.keep_warm=keep_warm
        self.segment_seconds=segment_seconds
        self.warm_kind=warm_kind;self.last_activity=time.perf_counter();self.warm_ticks=0;self.warm_work_s=0
        self.session=Session(model,draft_size=draft_size)
        self.keywords=();self.cached_keywords=None;self.keyword_meta={}
        self.cv=threading.Condition();self.closed=False;self.active=False;self.epoch=0
        self.parts=[];self.samples=0;self.seen=0;self.committed=[];self.finish_time=None;self.tag=None
        self.last_verified=None;self.inflight_cut=None
        self.warm_x=mx.ones((1,256));self.warm_w=mx.eye(256);mx.eval(self.warm_x,self.warm_w)
    def request(self,r):
        with self.cv:
            op=r['op']
            if op=='begin':
                if self.active:raise ValueError('Finish or abort the current recording first')
                keywords=validate_keywords(r.get('keywords',[]))
                self.epoch+=1;self.active=True;self.parts=[];self.samples=0;self.seen=0
                self.committed=[];self.finish_time=None;self.tag=r.get('id');self.session_reset=True
                self.keywords=keywords;self.last_verified=None;self.inflight_cut=None
                self.warm_ticks=0;self.warm_work_s=0
                self.emit({'event':'begun','id':self.tag})
            elif op=='append':
                if not self.active or self.finish_time is not None:raise ValueError('No open recording')
                raw=base64.b64decode(r['pcm'],validate=True)
                if len(raw)%4:raise ValueError('PCM must contain complete float32 samples')
                x=np.frombuffer(raw,dtype='<f4').copy()
                if len(x)>16000*10:raise ValueError('Send PCM in packets of at most 10 seconds')
                if not np.all(np.isfinite(x)):raise ValueError('PCM contains nonfinite samples')
                # Fail instead of accepting an unbounded queue if a producer is
                # faster than real-time and the worker cannot keep up.
                if self.samples+len(x)>330*16000:raise ValueError('Audio queue exceeded 330 seconds')
                self.parts.append(x);self.samples+=len(x)
            elif op=='finish':
                if not self.active or self.finish_time is not None:raise ValueError('No open recording')
                # An in-flight pass already holding every sample can become
                # the final pass. Only cancel it when newer PCM is pending.
                if self.seen!=self.samples and self.inflight_cut is None:self.epoch+=1
                self.finish_time=time.perf_counter()
            elif op=='abort':
                self.epoch+=1;self.active=False;self.parts=[];self.samples=0;self.last_verified=None;self.inflight_cut=None
            elif op=='shutdown':self.epoch+=1;self.closed=True
            else:raise ValueError('Unknown operation: '+str(op))
            self.cv.notify_all()
    def run(self):
        while True:
            with self.cv:
                while not self.closed and not (self.active and (self.finish_time is not None or self.samples-self.seen>=self.interval*16000)):
                    enabled=self.keep_warm and self.active
                    timeout=max(0,self.last_activity+self.keep_warm-time.perf_counter()) if enabled else None
                    self.cv.wait(timeout=timeout)
                    ready=self.active and (self.finish_time is not None or self.samples-self.seen>=self.interval*16000)
                    if enabled and self.active and not ready and time.perf_counter()-self.last_activity>=self.keep_warm:
                        start=time.perf_counter()
                        if self.warm_kind=='decoder':
                            logits=self.model(mx.array([[self.model._tokenizer.eos_token_id]]),cache=self.model.make_cache())
                            mx.eval(mx.argmax(logits,axis=-1))
                        else:mx.eval(self.warm_x@self.warm_w)
                        self.warm_ticks+=1;self.warm_work_s+=time.perf_counter()-start
                        self.last_activity=time.perf_counter()
                if self.closed:return
                if getattr(self,'session_reset',False):
                    self.session.reset();self.session_reset=False
                    if self.keywords!=self.cached_keywords:
                        prompt,count,tokens=keyword_prompt(self.model._tokenizer,self.keywords)
                        self.session.prompt=prompt;self.cached_keywords=self.keywords
                        self.keyword_meta={'keyword_count':count,'prompt_text_tokens':tokens}
                epoch=self.epoch;tag=self.tag;finished=self.finish_time is not None
                audio=np.concatenate(self.parts) if self.parts else np.empty(0,dtype=np.float32)
                self.seen=len(audio)
                # A committed segment's prefix cannot change when more PCM
                # is appended; finishing need not discard that valid work.
                cut=pause_cut(audio,minimum=self.segment_seconds*.83,maximum=self.segment_seconds*.96) if len(audio)>self.segment_seconds*16000 else None
                self.inflight_cut=cut
            segment=audio[:cut] if cut else audio
            try:
                cached=self.last_verified
                reused=bool(finished and not cut and cached is not None and cached[0]==epoch and cached[1]==len(audio))
                if reused:
                    text,stats=cached[2].text,dict(cached[2].stats)
                    stats['reused_complete_preview']=True;seconds=0
                elif len(segment)<512:
                    if not finished:continue
                    text='';stats={};seconds=0
                else:
                    # Short/quiet previews must not spend a full utterance's
                    # token budget repeating guesses. A capped preview is
                    # discarded; committed segments and finals keep the full
                    # budget and receive every sample.
                    budget=2048 if finished or cut else min(2048,32+int(len(segment)/16000*24))
                    result=self.session.transcribe(segment,cancel=lambda:self.closed or self.epoch!=epoch,max_tokens=budget)
                    if result.stats['token_cap_hit'] and not finished and not cut:
                        with self.cv:
                            if self.epoch!=epoch:continue
                            self.last_verified=None;self.inflight_cut=None
                            self.session.reset()
                        self.last_activity=time.perf_counter();continue
                    if result.stats['token_cap_hit']:raise RuntimeError('Decode reached its token limit; use shorter segments')
                    text=result.text;stats=result.stats;seconds=result.seconds
                self.last_activity=time.perf_counter()
                with self.cv:
                    if self.epoch!=epoch:continue
                    self.inflight_cut=None
                    # finish may have arrived during this exact-input pass.
                    if not finished and self.finish_time is not None:
                        stats=dict(stats);stats['promoted_complete_preview']=True
                    finished=self.finish_time is not None
                    if not reused and not cut and len(segment)>=512:
                        self.last_verified=(epoch,len(audio),result)
                    if cut:
                        self.committed.append(text)
                        # Preserve packets appended while this segment decoded.
                        latest=np.concatenate(self.parts)
                        self.parts=[latest[cut:]];self.samples=len(latest)-cut;self.seen=0;self.last_verified=None
                        self.session.reset()
                        self.emit({'event':'segment','id':tag,'text':text,'audio_seconds':cut/16000,'seconds':seconds,'stats':stats})
                        self.cv.notify_all();continue
                    combined=' '.join([*self.committed,text]).strip()
                    if finished:
                        latency=time.perf_counter()-self.finish_time
                        self.active=False;self.parts=[];self.samples=0
                        self.emit({'event':'final','id':tag,'text':combined,'release_s':latency,'seconds':seconds,'stats':stats,'peak_mlx_bytes':mx.get_peak_memory(),'warm_ticks':self.warm_ticks,'warm_work_s':self.warm_work_s,**self.keyword_meta})
                    else:self.emit({'event':'partial','id':tag,'text':combined,'audio_seconds':len(audio)/16000,'seconds':seconds,'stats':stats})
            except Cancelled:
                with self.cv:self.inflight_cut=None
                self.last_activity=time.perf_counter();continue
            except Exception as e:
                with self.cv:
                    if self.epoch!=epoch:continue
                    self.active=False;self.epoch+=1;self.parts=[];self.samples=0
                self.session.reset();self.emit({'event':'error','id':tag,'error':type(e).__name__+': '+str(e)})

def main():
    p=argparse.ArgumentParser();p.add_argument('--interval',type=float,default=4)
    p.add_argument('--keep-warm',type=float,default=0);p.add_argument('--draft',type=int,default=32)
    p.add_argument('--bits',type=int,choices=[0,4,6,8],default=0);p.add_argument('--dtype',choices=['fp16','fp32'],default='fp16')
    p.add_argument('--segment-seconds',type=float,default=120)
    p.add_argument('--buckets',action='store_true')
    p.add_argument('--warm-kind',choices=['small','decoder'],default='small')
    a=p.parse_args()
    if a.interval<.1 or a.keep_warm<0 or not 1<=a.draft<=128:p.error('interval >=0.1s, keep-warm >=0, draft in 1..128 required')
    if not 2<=a.segment_seconds<=120:p.error('segment-seconds must be between 2 and 120')
    lock=threading.Lock()
    def emit(r):
        with lock:print(json.dumps(r),flush=True)
    model,meta=load_model(bits=a.bits,dtype=a.dtype,buckets=a.buckets)
    warm_start=time.perf_counter()
    warm=Session(model,draft_size=a.draft)
    # Bounded warm-up: quiet input can hallucinate, so never permit an open-ended decode.
    warm.transcribe(np.zeros(16000,dtype=np.float32),max_tokens=8)
    if a.buckets:
        # All 4s encoder buckets up to the recording limit, and fixed-size LM
        # verification/prefill shapes. Warming is paid once at process startup.
        for n in range(200,int(a.segment_seconds*50)+200,200):
            hidden=model.encoder(mx.zeros((1,n,160),dtype=mx.float32))
            mx.eval(hidden)
        for n in [1,32,64,128,256]:
            cache=model.make_cache()
            logits=model(mx.zeros((1,n),dtype=mx.int32),cache=cache)
            mx.eval(mx.argmax(logits,axis=-1))
        del hidden,cache,logits
    meta['warm_s']=time.perf_counter()-warm_start
    warm.reset();del warm
    worker=LiveWorker(model,emit,interval=a.interval,keep_warm=a.keep_warm,draft_size=a.draft,segment_seconds=a.segment_seconds,warm_kind=a.warm_kind)
    def memory_watchdog():
        while not worker.closed:
            if resource.getrusage(resource.RUSAGE_SELF).ru_maxrss>8.5*2**30:
                emit({'event':'error','error':'Worker exceeded its 8.5 GiB process RSS budget'})
                worker.request({'op':'shutdown'});return
            time.sleep(.5)
    threading.Thread(target=memory_watchdog,daemon=True).start()
    def read():
        try:
            for line in sys.stdin:
                try:worker.request(json.loads(line))
                except Exception as e:emit({'event':'error','error':str(e)})
        finally:worker.request({'op':'shutdown'})
    threading.Thread(target=read,daemon=True).start()
    emit({'event':'ready',**meta,'warm':True,'interval':a.interval,'keep_warm':a.keep_warm,'segment_seconds':a.segment_seconds,'buckets':a.buckets,'warm_kind':a.warm_kind,'runtime_version':'live-v4-merged-verification'})
    worker.run()

if __name__=='__main__':main()
