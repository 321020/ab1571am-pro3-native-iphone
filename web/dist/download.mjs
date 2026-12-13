// Only handles the HTTP transfer. Never receives a Bluetooth link, backup,
// contact or installation capability. The caller independently pins both hashes.
import {fault} from './evidence.mjs'

export const packageSize = 2355200
export const idleLimit = 180000
const pauses = [2000,5000,10000]
const temporary = new Set([408,425,429,500,502,503,504])
const cache = new WeakMap()
const allowed = new Set(['pro3-apple-popup','pro3-apple-native','pro3-original-rollback'].map(
  name=>'https://www.helious.xyz/pro3/packages/'+name+'.fota.bin'))

// One short-lived key per active selection. No IndexedDB, service worker,
// browser cache or local storage. A partial file never becomes an image.
export function retained(key) { return cache.get(key)?.used??0 }
export function forgetTransfer(key) { cache.delete(key) }

function interrupted(signal) {
  if(signal?.aborted)throw signal.reason??new DOMException('暂停下载','AbortError')
}
function wait(ms,signal){
  return new Promise((resolve,reject)=>{
    interrupted(signal)
    const cancel=()=>{clearTimeout(id);reject(signal.reason??new DOMException('暂停下载','AbortError'))}
    const id=setTimeout(()=>{signal?.removeEventListener('abort',cancel);resolve()},ms)
    signal?.addEventListener('abort',cancel,{once:true})
  })
}
function delay(response,attempt){
  const min=pauses[attempt-1]
  if(min===undefined)return 0
  if(!response||![429,503].includes(response.status))return min
  const value=response.headers?.get('retry-after')
  if(!value)return min
  const after=/^\d+$/.test(value)?Number(value)*1000:Date.parse(value)-Date.now()
  if(!Number.isFinite(after))return min
  // Respect a longer server quiet period rather than hammering the endpoint.
  return after>60000?0:Math.max(min,after)
}
function failure(kind,status,cause){
  const err=new Error('成品包下载未完成，尚未写入耳机。',{cause})
  err.name='DownloadError'
  return fault(err,kind,-1,-1,status)
}

export async function downloadPackage(url,{key={},signal,progress}={}){
  if(!allowed.has(url))throw failure('url',-1)
  interrupted(signal)
  let state=cache.get(key)
  if(state?.active)throw new Error('正在下载成品包，请等待。')
  if(!state||state.url!==url){
    state={url,buf:new Uint8Array(packageSize),used:0,etag:null,active:false}
    cache.set(key,state)
  }
  state.active=true
  let attempt=0,resumes=0,received=0,status=-1,last=performance.now()
  const start=last
  const notify=(phase,reason='-',retryMs=0)=>{
    const now=performance.now()
    progress?.({phase,reason,retryMs,bytes:state.used,total:packageSize,attempt,resumes,
      elapsed:now-start,idle:now-last,received,status})
  }
  try{
    for(;;){
      interrupted(signal)
      const offset=state.used
      const headers={}
      if(offset){
        headers.Range='bytes='+offset+'-'
        if(state.etag)headers['If-Range']=state.etag
      }
      attempt++
      status=-1
      let timer,reader,response,expired=false,why='network',retry=true,reason='network',sleepFor=0
      const ctrl=new AbortController()
      const cancel=()=>ctrl.abort(signal?.reason)
      const arm=()=>{
        clearTimeout(timer)
        timer=setTimeout(()=>{
          expired=true
          ctrl.abort(new DOMException('下载长时间没有收到数据','TimeoutError'))
        },idleLimit)
      }
      const protocol=(ok,field)=>{
        if(!ok){why=field;reason=field;retry=false;throw new Error('成品包响应不符合预期')}
      }
      signal?.addEventListener('abort',cancel,{once:true})
      try{
        arm()
        notify(offset?'resuming':'connecting')
        interrupted(signal)
        response=await fetch(url,{method:'GET',headers,credentials:'omit',redirect:'error',
          cache:'no-store',referrerPolicy:'no-referrer',signal:ctrl.signal})
        interrupted(signal)
        if(expired)throw ctrl.signal.reason
        status=response.status
        protocol(response.url===url&&!response.redirected,'url')
        if(!response.ok||![200,206].includes(status)){
          why='http';reason='http';retry=temporary.has(status)
          throw new Error('成品包响应状态异常')
        }
        const tag=response.headers.get('etag')
        const strong=typeof tag==='string'&&/^"[^"\r\n]*"$/.test(tag)?tag:null
        if(status===206){
          protocol(offset>0 && response.headers.get('content-range')===
            'bytes '+offset+'-'+(packageSize-1)+'/'+packageSize,'range')
          protocol(!state.etag||!strong||strong===state.etag,'range')
          protocol(response.headers.get('content-length')===String(packageSize-offset),'length')
          resumes++
        }else{
          protocol(!response.headers.has?.('content-range'),'range')
          protocol(response.headers.get('content-length')===String(packageSize),'length')
          // A proxy can ignore Range or If-Range. Never append a full response.
          state.used=0
          state.etag=strong
          if(offset)notify('restart')
        }
        why='content';reason='content'
        const accept=chunk=>{
          interrupted(signal)
          if(expired)throw ctrl.signal.reason
          if(!chunk?.byteLength)return
          protocol(chunk instanceof Uint8Array && chunk.byteLength<=packageSize-state.used,'length')
          state.buf.set(chunk,state.used)
          state.used+=chunk.byteLength
          received+=chunk.byteLength
          last=performance.now()
          arm()
          notify('reading')
        }
        if(response.body?.getReader){
          reader=response.body.getReader()
          for(;;){
            const {value,done}=await reader.read()
            if(done)break
            accept(value)
          }
        }else{
          // Non-streaming fetch implementations cannot expose intermediate bytes.
          accept(new Uint8Array(await response.arrayBuffer()))
        }
        interrupted(signal)
        if(expired)throw ctrl.signal.reason
        if(state.used!==packageSize){reason='short';throw new Error('成品包下载中断')}
        cache.delete(key)
        notify('checking')
        return state.buf
      }catch(error){
        if(!ctrl.signal.aborted)ctrl.abort()
        if(why==='network' && !expired && !['TypeError','NetworkError','TimeoutError','AbortError'].includes(error?.name))retry=false
        if(reader)reader.cancel().catch(()=>{})
        else response?.body?.cancel?.().catch(()=>{})
        // An unconfirmed end-of-stream must never turn into a range at EOF.
        if(!retry||state.used===packageSize){
          state.used=0
          state.etag=null
        }
        interrupted(signal)
        if(expired)reason='idle'
        sleepFor=retry?delay(response,attempt):0
        notify(sleepFor?'retrying':'failed',reason,sleepFor)
        if(!sleepFor)throw failure(why==='range'?'content':why,status,error)
      }finally{
        clearTimeout(timer)
        signal?.removeEventListener('abort',cancel)
        reader?.releaseLock()
      }
      await wait(sleepFor,signal)
    }
  }finally{state.active=false}
}
