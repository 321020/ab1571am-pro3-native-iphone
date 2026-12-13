import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {setImmediate as next} from 'node:timers/promises'
import {newReport} from '../dist/diagnostic.mjs'
import {fault,programMap} from '../dist/evidence.mjs'
import {inspect} from '../dist/fota.mjs'
import {Link} from '../dist/serial.mjs'
import {frame} from '../dist/reader.mjs'
import {sha256,fetchRelease,ORIGINAL,PATCHED} from '../dist/firmware.mjs'
import {area} from './fixture-config.mjs'

function response(id,body,type=91) {
  const b=frame(id,body)
  b[1]=type
  return b
}
function wire(log,onWrite) {
  let rx
  const port={readable:new ReadableStream({start(c){rx=c}}),
    writable:new WritableStream({write(b){return onWrite(Buffer.from(b),x=>rx.enqueue(x))}}),
    async close(){}}
  return new Link(port,()=>{},log.evidence)
}
test('partial preflight keeps the two observed versions or actual MCU digests on early exit',async()=>{
  for(const differentVersion of [true,false]){
    const log=newReport('web');log.step('inspect')
    const link=wire(log,(q,send)=>{
      const id=q.readUInt16LE(4),role=q[6]
      if(id===0xcd4)return send(response(id,[0,0]))
      const v=differentVersion&&role?'V310.1.865.10':'V310.1.865.11'
      const payload={0xcd6:[role,92-role],0x1c07:[role,v.length,...Buffer.from(v)],
        0x1c12:[255,255,255,255],0x1c14:Buffer.from('000000104b0000e033000000104b0000e03300','hex'),
        0x431:[...q.subarray(6),...Buffer.from(q[7]?PATCHED:ORIGINAL,'hex')]}[id]
      assert.ok(payload)
      send(response(id,[0]));send(response(id,[0,...payload],93))
    })
    try{
      await assert.rejects(inspect(link,{readOnly:true}),e=>{
        const r=log.snapshot(e)
        assert.equal(r.issue,'D111')
        assert.equal(r.debug.cause.why,differentVersion?'version-pair':'mcu-pair')
        assert.deepEqual([r.a.level,r.b.level],[92,91])
        assert.equal(r.debug.ears[1].version,differentVersion?'V310.1.865.10':'V310.1.865.11')
        assert.deepEqual([r.a.mcu,r.b.mcu],differentVersion?['-','-']:[ORIGINAL,PATCHED])
        return true
      })
    }finally{link.close()}
  }
})
test('relay ACK is separate from a page result; a timeout has an inner role and offset',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  try{
    for(const ack of [false,true]){
      const log=newReport('web');log.step('backup')
      const link=wire(log,(_,send)=>{if(ack)send(response(0xd01,[0]))})
      const q=frame(0xd01,[5,32,...frame(0x403,[0,1,0,131,127,8])])
      const done=assert.rejects(link.request(q,()=>false,10000),e=>{
        const r=log.snapshot(e)
        assert.equal(r.issue,'D104');assert.equal(r.command,'0403')
        const x=r.debug.events.at(-1)
        assert.equal(x.ear,1);assert.equal(x.relay,true);assert.equal(x.interim,ack)
        assert.equal(x.at,0x7f8300);assert.equal(x.out,'timeout')
        assert.deepEqual(r.debug.pages,[0,0])
        return true
      })
      await next()
      t.mock.timers.tick(10001)
      await done
      assert.ok(link.closed)
    }
  }finally{t.mock.timers.reset()}
})
test('a generic relay refusal does not identify one of several pending pages',async()=>{
  const log=newReport('web')
  let writes=0
  const link=wire(log,(_,send)=>{
    if(++writes===2){
      send(response(0xd01,[0]))
      send(response(0xd01,[15]))
    }
  })
  const read=i=>link.request(frame(0xd01,[5,22,...frame(0x403,[0,1,0,i,127,8])]),r=>r[6]!==0)
  const first=read(1),second=read(2)
  try{
    await first
    const d=log.snapshot().debug
    assert.equal(d.relayed,1)
    assert.equal(d.events[0].out,'refused')
    assert.equal(d.events[0].at,-1)
    assert.equal(d.events[0].interim,false)
    assert.equal(d.events[0].status,15)
  }finally{
    link.close()
    await assert.rejects(second)
  }
})
test('configuration integrity stops are attributed without keeping corrupt bytes or record names',async()=>{
  const a=area(9),b=area(17)
  b[45]^=1
  const log=newReport('zip');log.step('config')
  await assert.rejects(log.areas([a,b]),e=>{
    const r=log.snapshot(e)
    assert.deepEqual(r.debug.cause,{why:'nvdm-crc',ear:1,at:12,detail:-1})
    assert.doesNotMatch(JSON.stringify(r),/AB15|F33[EF]|111111111111/i)
    return true
  })
})
test('a refused command and an acknowledged commit are distinguishable without replaying either',async()=>{
  for(const rejected of [true,false]){
    const log=newReport('web');log.step('sent')
    const link=wire(log,(_,send)=>send(response(0x1c11,[rejected?15:0])))
    const request=link.request(frame(0x1c11),r=>{
      if(r[6])throw fault(new Error('secret MAC 70:12:88:00:11:22'),'status')
      return true
    })
    let err
    try{await request}catch(e){err=e}
    const report=log.snapshot(err)
    assert.equal(report.debug.commit,rejected?'refused':'ack')
    assert.equal(report.debug.count,1)
    assert.equal(report.debug.events[0].status,rejected?15:0)
    assert.equal(report.issue,'D402')
    assert.doesNotMatch(JSON.stringify(report),/secret|70:12/)
    link.close()
  }
})
test('response metadata never copies opaque key bytes, device routes or serial identity strings',async()=>{
  const log=newReport('web');log.step('model')
  const secret='UNIQUE_USER_MARK'
  const res=response(0xa00,[16,0,...Buffer.from(secret)])
  const link=wire(log,(_,send)=>send(response(0xd01,[5,222,...res],93)))
  await link.request(frame(0xd01,[5,222,...frame(0xa00,[62,243,232,3])]),()=>true)
  log.evidence.observe('profile',0,{model:secret,sdk:secret,build:secret})
  log.evidence.observe('version',1,secret)
  log.evidence.observe('mcu',1,secret)
  const report=log.snapshot(new Error(secret))
  assert.equal(report.debug.events[0].status,-1)
  assert.equal(report.debug.events[0].key,1)
  const serialized=JSON.stringify(report)
  for(const s of [secret,Buffer.from(secret).toString('hex'),Buffer.from(secret).toString('base64'),'F33E'])
    assert.equal(serialized.includes(s),false)
  link.close()
})
test('bounded ring and worst-case contact stay within the 8 KiB ingest cap',async()=>{
  const log=newReport('web')
  for(let i=0;i<50;i++)log.step(i%2?'committing':'hardware')
  log.device({levels:[100,100],state:[65535,65535],version:'V310.1.865.11',hash:ORIGINAL})
  for(const i of [0,1]){
    for(const k of ['mcu','boot','dsp'])log.evidence.observe(k,i,PATCHED)
    log.evidence.observe('blocks',i,'?'.repeat(36))
    log.evidence.observe('profile',i,{build:'2026/10/12 15:44:12 GMT +08:00',model:'A3065',sdk:'IoT_SDK_for_BT_Audio_V3.10.0'})
    log.region(i,ORIGINAL,PATCHED)
  }
  for(let i=0;i<150;i++){
    const req=log.evidence.send(frame(0x431,[0,0,0,160,28,0,0,224,35,0]),4)
    log.evidence.finish(req,'interrupted')
  }
  const report=log.snapshot(fault(new Error('x'),'timeout'))
  assert.equal(report.debug.events.length,18)
  assert.equal(report.debug.events[0].seq,133)
  assert.ok(JSON.stringify({v:3,ticket:'f'.repeat(64),contact:'a'.repeat(120),report}).length<8192)
})
test('download status, invalid length and failed hash are distinct; no URL leaks',async t=>{
  for(const reason of ['http','length','packet']){
    const log=newReport('web');log.step('download')
    const f=t.mock.method(globalThis,'fetch',async url=>({
      status:reason==='http'?503:200,ok:reason!=='http',url,
      headers:{get:()=>reason==='length'?'2':'2355200'},arrayBuffer:async()=>new ArrayBuffer(2355200)
    }))
    await assert.rejects(fetchRelease('upgrade'),e=>{
      const report=log.snapshot(e)
      assert.equal(report.debug.cause.why,reason)
      assert.doesNotMatch(JSON.stringify(report),/https:|\.bin/)
      return true
    })
    f.mock.restore()
  }
})
test('public firmware program block comparisons localize a same-name change without its bytes',
  {skip:!process.env.PRO3_ROLLBACK||!process.env.PRO3_UPGRADE},async()=>{
  for(const [name,c] of [['PRO3_ROLLBACK','o'],['PRO3_UPGRADE','p']]){
    const image=new Uint8Array(0x800000)
    image.set(readFileSync(process.env[name]).subarray(4096),0x1ca000)
    const signature=await programMap(image,sha256)
    assert.equal(signature,'='.repeat(9)+c+'='.repeat(26))
    image[0x1ca000+65536*14+1024]^=1
    image[0x7f8300]^=1
    const map=await programMap(image,sha256)
    assert.equal(map,signature.slice(0,14)+'?'+signature.slice(15))
  }
})
