import test from 'node:test'
import assert from 'node:assert/strict'
import {setImmediate as turn} from 'node:timers/promises'
import {readFileSync} from 'node:fs'
import {downloadPackage, retained, packageSize as N, idleLimit, forgetTransfer} from '../dist/download.mjs'
import {fetchRelease,releaseURL,sha256,UPGRADE} from '../dist/firmware.mjs'
import {newReport} from '../dist/diagnostic.mjs'

const url=releaseURL('upgrade'), rollback=releaseURL('rollback')
const fixture=Uint8Array.from({length:N},(_,i)=>(i*197+17)%251)
const exact=(a,b)=>assert.ok(Buffer.from(a).equals(Buffer.from(b)))
const response=(data,{start=0,code=start?206:200,tag='"sample"',end=N-1,total=N,
  length=N-start,loc=url,range=start?'bytes '+start+'-'+end+'/'+total:null}={})=>{
  const headers={'content-length':String(length),'etag':tag}
  if(range)headers['content-range']=range
  const r=new Response(data,{status:code,headers})
  Object.defineProperty(r,'url',{value:loc})
  return r
}
const req=(t,fn)=>{
  t.mock.timers.enable({apis:['setTimeout']})
  return t.mock.method(globalThis,'fetch',(uri,opts)=>{
    assert.equal(opts.method,'GET')
    assert.equal(opts.body,undefined)
    assert.equal(opts.referrerPolicy,'no-referrer')
    assert.equal(opts.credentials,'omit')
    assert.equal(opts.redirect,'error')
    return fn(uri,opts)
  })
}
function lost(bytes) {
  let first=true
  return new ReadableStream({pull(ctrl){
    if(first){first=false;ctrl.enqueue(bytes)}
    else ctrl.error(new TypeError('simulated network interruption'))
  }})
}
function stall(signal,observe){
  return new ReadableStream({start(ctrl){
    signal.addEventListener('abort',()=>ctrl.error(signal.reason),{once:true})
    observe(ctrl)
  }})
}
test('a slow, steadily advancing download has no 120-second wall clock',async t=>{
  let rx
  const f=req(t,(_,options)=>response(stall(options.signal,c=>{rx=c})))
  const events=[]
  const pending=downloadPackage(url,{progress:x=>events.push(x)})
  for(const [a,b] of [[0,1506828],[1506828,1572364],[1572364,2129420],[2129420,N]]){
    t.mock.timers.tick(idleLimit-1)
    rx.enqueue(fixture.slice(a,b))
    await turn()
    assert.equal(events.at(-1).bytes,b)
  }
  rx.close();exact(await pending,fixture)
  assert.equal(events.at(-1).phase,'checking')
  assert.equal(f.mock.callCount(),1)
})
test('actual interruption offsets request only the remaining bytes with the validator',async t=>{
  const cuts=[1506828,1572364,2129420,N],starts=[]
  const f=req(t,(_,options)=>{
    const start=starts.length?cuts[starts.length-1]:0
    starts.push(start)
    if(start){
      assert.equal(options.headers.Range,'bytes='+start+'-')
      assert.equal(options.headers['If-Range'],'"sample"')
    }
    const end=cuts[starts.length-1],data=fixture.slice(start,end)
    return response(end<N?lost(data):data,{start})
  })
  const key={},events=[]
  const pending=downloadPackage(url,{key,progress:x=>events.push(x)})
  for(const [i,time] of [2000,5000,10000].entries()){
    await turn()
    assert.equal(retained(key),cuts[i])
    t.mock.timers.tick(time)
  }
  exact(await pending,fixture)
  assert.equal(retained(key),0)
  assert.equal(f.mock.callCount(),4)
  assert.equal(events.at(-1).resumes,3)
  assert.deepEqual(events.filter(e=>e.phase==='retrying').map(e=>e.bytes),cuts.slice(0,3))
})
test('an idle connection resumes and a server ignoring Range safely replaces the prefix',async t=>{
  const events=[];let n=0
  req(t,(_,opt)=>{
    if(++n===1)return response(stall(opt.signal,c=>c.enqueue(new Uint8Array(10000))))
    assert.equal(opt.headers.Range,'bytes=10000-')
    return response(fixture,{tag:'"different"'})
  })
  const p=downloadPackage(url,{progress:x=>events.push(x)})
  await turn();t.mock.timers.tick(idleLimit);await turn()
  assert.equal(events.at(-1).reason,'idle')
  t.mock.timers.tick(2000)
  exact(await p,fixture)
  assert.ok(events.some(x=>x.phase==='restart'&&x.bytes===0))
  assert.equal(n,2)
})
test('failure budget preserves data for a manual retry, never across targets',async t=>{
  let n=0
  const key={},events=[]
  req(t,(uri,o)=>{
    if(uri===rollback){assert.equal(o.headers.Range,undefined);return response(fixture,{loc:uri})}
    if(n++===0)return response(fixture.slice(0,8500))
    assert.equal(o.headers.Range,'bytes=8500-')
    if(n<=4)throw new TypeError('temporarily offline')
    return response(fixture.slice(8500),{start:8500})
  })
  const p=assert.rejects(downloadPackage(url,{key,progress:x=>events.push(x)}),e=>e.name==='DownloadError')
  for(const d of [2000,5000,10000]){await turn();t.mock.timers.tick(d)}
  await p
  assert.equal(n,4);assert.equal(retained(key),8500)
  assert.equal(events.at(-1).phase,'failed')
  exact(await downloadPackage(url,{key}),fixture)
  assert.equal(n,5);assert.equal(retained(key),0)
  n=0
  const signal=new AbortController()
  const blocked=assert.rejects(downloadPackage(url,{key,signal:signal.signal}),e=>e.name==='AbortError')
  await turn();signal.abort();await blocked
  assert.equal(retained(key),8500)
  exact(await downloadPackage(rollback,{key}),fixture)
})
test('pause interrupts an in-flight body and cancels pending retries',async t=>{
  const key={},stop=new AbortController()
  const f=req(t,(_,o)=>response(stall(o.signal,c=>c.enqueue(fixture.slice(0,999)))))
  const p=assert.rejects(downloadPackage(url,{key,signal:stop.signal}),{name:'AbortError'})
  await turn();stop.abort();await p
  t.mock.timers.tick(400000);await turn()
  assert.equal(f.mock.callCount(),1)
  assert.equal(retained(key),999)
  forgetTransfer(key);assert.equal(retained(key),0)
})
test('reject unrequested ranges, changed validators, wrong sizes and bad offsets',async t=>{
  let reply
  const f=req(t,(_,o)=>o.headers.Range?response(fixture.slice(100),reply):response(fixture.slice(0,100)))
  for(const change of [{start:101},{end:N-2},{total:N+5},{length:1024},{tag:'"other"'},{loc:url+'?moved'}]){
    const key={}
    reply={start:100,...change}
    const p=assert.rejects(downloadPackage(url,{key}),e=>e.name==='DownloadError')
    await turn();t.mock.timers.tick(2000)
    await p;assert.equal(retained(key),0)
  }
  assert.equal(f.mock.callCount(),12)
  await assert.rejects(downloadPackage('https://example.invalid/firmware'))
  assert.equal(f.mock.callCount(),12)
})
test('no GET retries on permanent errors, capped transient retries and no accidental 100 percent on failure',async t=>{
  let status=404
  const log=newReport('web');log.step('download')
  const f=req(t,()=>response(null,{code:status}))
  await assert.rejects(downloadPackage(url,{progress:log.transferring}))
  assert.equal(f.mock.callCount(),1)
  status=503
  const p=assert.rejects(downloadPackage(url,{progress:log.transferring}),err=>{
    const report=log.snapshot(err)
    assert.equal(report.issue,'D304')
    assert.equal(report.percent,0)
    assert.equal(report.extra.transfer.tries,4)
    assert.equal(report.extra.transfer.status,503)
    assert.equal(report.extra.transfer.reason,'http')
    assert.doesNotMatch(JSON.stringify(report),/https:\/\/|\.bin|Range:|If-Range/)
    return true
  })
  for(const d of [2000,5000,10000]){await turn();t.mock.timers.tick(d)}
  await p;assert.equal(f.mock.callCount(),5)
})
test('complete length with corrupt content is never accepted, including after resume',async t=>{
  const bytes=process.env.PRO3_UPGRADE?readFileSync(process.env.PRO3_UPGRADE):Buffer.from(fixture)
  const key={}
  req(t,(_,o)=>o.headers.Range?response(bytes.slice(1000),{start:1000}):response(new Uint8Array(1000)))
  const p=assert.rejects(fetchRelease('upgrade',{key}),/禁止写入/)
  await turn();t.mock.timers.tick(2000);await p
  assert.equal(retained(key),0)
})
test('resuming an authorized package rechecks the real file and MCU hashes',
 {skip:!process.env.PRO3_UPGRADE},async t=>{
  const bytes=readFileSync(process.env.PRO3_UPGRADE)
  req(t,(_,o)=>o.headers.Range?response(bytes.slice(1506828),{start:1506828}):response(lost(bytes.slice(0,1506828))))
  const p=fetchRelease('upgrade')
  await turn();t.mock.timers.tick(2000)
  const buf=await p
  exact(buf,bytes);assert.equal(await sha256(buf),UPGRADE)
})
