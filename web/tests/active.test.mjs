// Offline only. No serial picker and no real updater calls outside a mock port.
import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {createHash} from 'node:crypto'
import {setImmediate as turn} from 'node:timers/promises'
import {Link} from '../dist/serial.mjs'
import {stage,allowsActive,backupEligible} from '../dist/fota.mjs'
import {releaseFor,prepareRelease,releaseURL} from '../dist/firmware.mjs'

const {PRO3_CONNECTED,PRO3_PEER,PRO3_UPGRADE,PRO3_ROLLBACK}=process.env
const skip=![PRO3_CONNECTED,PRO3_PEER,PRO3_UPGRADE,PRO3_ROLLBACK].every(Boolean)
const packages={upgrade:PRO3_UPGRADE,rollback:PRO3_ROLLBACK,popup:process.env.PRO3_POPUP}
const base=0x4b1000,N=2355200
const digest=bytes=>createHash('sha256').update(bytes).digest()
const le=x=>[x&255,x>>>8]
const buffer=n=>Buffer.alloc(n,255)
const erasedBlock=buffer(4096)
const fail=()=>{throw new Error('unexpected I/O')}
test('Active never accepts an arbitrary image, disabled source, existing staged recovery, or unknown mode',async()=>{
 const source={hash:releaseFor('rollback').hash,version:'V310.1.865.11',state:[257,257],channel:1}
 const other=new Uint8Array(N)
 assert.equal(allowsActive(other,source,'upgrade'),false)
 for(const [mode,stored] of [['active',false],['active',true],['adaptive',false],[1,false]]){
  await assert.rejects(stage({request:fail},'upgrade',other,source,fail,fail,stored,mode),/Active|不支持/)
 }
})

async function issue(t,target='upgrade',profilePatch={},stored=false,levels=[92,89],origin=target==='rollback'?'upgrade':'rollback') {
 const pair=[PRO3_CONNECTED,PRO3_PEER].map(fn=>new Uint8Array(readFileSync(fn)))
 const pkg=readFileSync(packages[target])
 if(origin!=='rollback')for(const b of pair)b.set(readFileSync(packages[origin]).subarray(4096),0x1ca000)
 if(stored)for(const b of pair)b.set(pkg,base)
 const profile={model:'A3065',peer:new Uint8Array([5,6]),knownBuild:true,sdk:'test',build:'verified',
  hardware:{boot:true,dsp:true},...profilePatch}
 const state=stored?65535:257
 const source={hash:releaseFor(origin).hash,channel:1,version:'V310.1.865.11',state:[state,state],levels}
 const mock=t.mock.method(globalThis,'fetch',async (url,opts)=>{
  assert.equal(url,releaseURL(target));assert.equal(opts.method,'GET')
  return {ok:true,status:200,url,headers:{get:()=>String(pkg.length)},arrayBuffer:async()=>Uint8Array.from(pkg).buffer}
 })
 try{
  const image=await prepareRelease(pair,source,profile,target)
  assert.deepEqual(Buffer.from(image),pkg)
  return {target,source,image,pkg}
 }finally{mock.mock.restore()}
}
test('public minimum charge is 60 percent per ear, including Active restoration',{skip},async t=>{
 for(const levels of [[59,80],[80,59],[50,50]]){
  assert.throws(()=>backupEligible({state:[257,257],levels}),/60%/)
  await assert.rejects(issue(t,'upgrade',{},false,levels),/电量/)
 }
 const {image,source,target}=await issue(t,'upgrade',{},false,[60,60])
 assert.doesNotThrow(()=>backupEligible(source))
 assert.equal(allowsActive(image,source,target),true)
})
test('Active is bound to the approved build, hardware, original session and blank storage',{skip},async t=>{
 const {image,source,target}=await issue(t)
 assert.equal(allowsActive(image,source,target),true)
 assert.equal(allowsActive(image.slice(),source,target),false)
 assert.equal(allowsActive(image,{...source},target),false)
 assert.equal(allowsActive(image,source,'rollback'),false)
 await assert.rejects(stage({request:fail},target,image,source,fail,fail,true,'active'),/Active/)
 await assert.rejects(issue(t,'upgrade',{hardware:{dsp:false,boot:true}}),/仅可备份/)
 for(const [profile,stored] of [[{knownBuild:false},false],[{},true]]){
  const x=await issue(t,'upgrade',profile,stored)
  assert.equal(allowsActive(x.image,x.source,x.target),false)
 }
 image[38]^=1
 await assert.rejects(stage({request:fail},target,image,source,fail,fail,false,'active'),/校验失败/)
})
test('background staging requires the exact approved bytes, source object and stored status before I/O',{skip},async t=>{
 const {image,source,target}=await issue(t)
 for(const [bytes,device,stored] of [[image.slice(),source,false],[image,{...source},false],[image,source,true]]){
  await assert.rejects(stage({request:fail},target,bytes,device,fail,fail,stored,'background'),/匹配记录/)
 }
 const saved=await issue(t,'upgrade',{},true)
 await assert.rejects(stage({request:fail},saved.target,saved.image,saved.source,fail,fail,false),/匹配记录/)
})
// Independent reference bit order, storage model and exact-byte comparison.
function reverse(v){let r=0;for(let i=0;i<8;i++){r=(r<<1)|(v&1);v>>>=1}return r}
const table=Array.from({length:256},(_,i)=>{
 for(let n=0;n<8;n++)i=(i&1)?(i>>>1)^0x8c:i>>>1
 return i
})
function crc(data){return data.reduce((c,b)=>table[c^reverse(b)],0)}

class Pair {
 constructor(fixture,fault){
  Object.assign(this,fixture,{fault,swaps:0,commits:0,starts:[],written:[0,0],checked:[0,0],readyChecks:0,
   states:[257,257],parts:[buffer(N),buffer(N)],seen:[new Set(),new Set()],acks:[],peak:0,order:[],errors:[],delays:[],progress:[]})
 }
 port(){
  return {readable:new ReadableStream({start:c=>this.rx=c}),
   writable:new WritableStream({write:q=>{try{this.respond(Buffer.from(q))}catch(e){this.errors.push(e);throw e}}}),close:async()=>{}}
 }
 respond(q){
  const cmd=q.readUInt16LE(4),p=q.subarray(6),pass=this.swaps
  assert.equal(q[1],90);assert.equal(q.length,q.readUInt16LE(2)+4)
  const make=(type,payload,status=0)=>Buffer.from([q[0],type,...le(3+payload.length),...q.subarray(4,6),status,...payload])
  const send=(...parts)=>this.rx.enqueue(new Uint8Array(Buffer.concat(parts)))
  const ack=(data=[])=>send(make(91,data))
  const done=(data=[])=>send(make(91,[]),make(93,data))
  const fault=this.fault
  switch(cmd) {
   case 0xcd4:return ack([1-pass])
   case 0xcd6:return done([p[0],(fault==='low-after-switch'&&pass===1 || fault==='low-at-commit'&&q[0]===21)?59:90])
   case 0x1c07:return done([p[0],13,...Buffer.from(this.source.version)])
   case 0x1c12:return done([...le(this.states[pass]),...le(this.states[1-pass])])
   case 0x1c14:return done(Buffer.from('000000104b0000e033000000104b0000e03300','hex'))
   case 0x431:{
    const off=p.readUInt32LE(2),size=p.readUInt32LE(6)
    if(off===0x1ca000){
     assert.equal(size,0x23e000)
     return done([...p,...Buffer.from(this.source.hash,'hex')])
    }
    assert.equal(size,N);assert.equal(off,base)
    const index=p[1]^pass
    ++this.checked[index]
    const hash=digest(this.parts[index])
    if(fault==='first-digest' || (fault==='last-digest' && index===1) ||
      (fault==='commit-digest' && index===1 && this.checked[index]===2)) hash[3]^=1
    return done([...p,...hash])
   }
   case 0x1c08:{
    assert.equal(q[0],21)
    this.starts.push(p[1]);assert.equal(p[0],3)
    if(fault==='reject'||(fault==='reject-2'&&pass))return send(make(91,[],15))
    if(fault==='mode-mismatch'||(fault==='mode-mismatch-2'&&pass))return done([3,0])
    if(fault==='mode-role')return done([1,1])
    if(fault==='mode-channel'){const bad=make(93,p);bad[0]=5;return send(bad)}
    return done(p)
   }
   case 0x1c1c:return done([1,0,fault==='wrong-interval'?199:200,0])
   case 0x433:{
    assert.equal(p.length,10)
    const index=p[1]^pass,off=p.readUInt32LE(2)-base,n=p.readUInt32LE(6)
    assert.ok(off>=0&&off+n<=N&&!(n%4096))
    const bits=Buffer.alloc(Math.ceil(n/32768))
    for(let bit=0; bit<n/4096;bit++){
     const start=off+bit*4096
     if(this.parts[index].subarray(start,start+4096).equals(erasedBlock))bits[bit>>3]|=128>>(bit&7)
    }
    if(fault==='nonblank')bits[0]^=128
    return done([...p,...le(bits.length),...bits])
   }
   case 0x1c0a:return ack()
   case 0x1c06:{
    const n=p.readUInt16LE()
    if(n===784)assert.equal(this.states[pass],257)
    else {assert.equal(n,785);assert.equal(this.states[pass],784);assert.equal(this.integrity,pass)}
    this.states[pass]=n
    return ack(p)
   }
   case 0x402:{
    assert.equal(this.states[pass],784);assert.equal(p.length,524)
    assert.equal(p.readUInt16LE(),512);assert.equal(q[0],21)
    const addresses=[]
    for(const k of [2,263]) {
     const offset=p.readUInt32LE(k+1)-base,page=p.subarray(k+5,k+261)
     assert.ok(offset>=0&&offset+256<=N&&offset%256===0)
     assert.equal(this.seen[pass].has(offset),false)
     this.seen[pass].add(offset)
     assert.equal(crc(page),p[k]);assert.ok(page.equals(this.pkg.subarray(offset,offset+256)))
     assert.ok(page.some(v=>v!==255))
     page.copy(this.parts[pass],offset);addresses.push(...p.subarray(k+1,k+5))
    }
    ++this.written[pass]
    const reply=make(91,[0,2,...addresses])
    if(pass===0&&this.written[0]===1) {
     if(fault==='status')reply[6]=1
     if(fault==='busy')reply[6]=128
     if(fault==='channel')reply[0]=5
     if(fault==='address')reply[9]^=1
     if(fault==='type')reply[1]=93
     if(fault==='duplicate')return send(reply,reply)
     if(fault==='lost')return this.rx.close()
     if(fault==='cancel')return send(Buffer.from([21,93,3,0,21,28,0]))
     if(fault==='missing')return
    }
    if(fault==='shuffled'&&this.written[pass]<=4){
     this.acks.push(reply)
     if(this.acks.length===4){
      const [first,second,third,last]=this.acks.splice(0)
      send(last,third,second)
      setImmediate(()=>{
       this.order.push(this.written[pass])
       send(first.subarray(0,2));send(first.subarray(2))
      })
     }
     return
    }
    return send(reply)
   }
   case 0x1c01:
    assert.ok(this.parts[pass].equals(this.pkg));assert.equal(this.written[pass],3304)
    assert.equal(this.seen[pass].size,6608)
    this.integrity=pass;return done([1,0,0])
   case 0xcd7:
    assert.equal(pass,0);assert.equal(this.states[0],785);this.swaps++
    return send(make(91,[]),make(93,[]),Buffer.from([5,90,6,0,0,9,20,0,0,fault==='switch'?1:0]))
   case 0x1c1b:return done([1,1])
   case 0x1c11:
    assert.equal(++this.commits,1)
    assert.deepEqual(this.states,[785,785])
    assert.ok(this.checked.every(n=>n>=2))
    return ack()
   default:throw new Error('Unexpected mock operation '+cmd.toString(16))
  }
 }
 async run(mode='active',beforeBegin){
  const link=this.link=new Link(this.port())
  // Observe enqueue, not the stream's asynchronous physical write callback.
  // Immediate simulated responses can arrive before that callback runs.
  const request=link.request.bind(link)
  link.request=(bytes,...args)=>{
   const response=request(bytes,...args)
   if(bytes[4]===2 && bytes[5]===4)this.peak=Math.max(this.peak,link.pending.size)
   return response
  }
  this.task=await stage(link,this.target,this.image,this.source,(n,total,label)=>{
   assert.equal(total,13216);assert.ok(label)
   assert.ok(n>=(this.progress.at(-1)??0));this.progress.push(n)
  },ms=>{this.delays.push(ms)},false,mode,beforeBegin)
 }
 release(){
  this.task?.stop()
  this.link?.close()
  if(this.errors.length)throw this.errors[0]
 }
}
test('Active handles both directions, ordered and shuffled responses, exact bytes, no automatic commit',{skip},async t=>{
 for(const target of ['upgrade','rollback']){
  const fixture=await issue(t,target)
  const pair=new Pair(fixture,'shuffled')
  try{
   await pair.run()
   assert.deepEqual(pair.starts,[1,1]);assert.equal(pair.commits,0)
   assert.equal(pair.swaps,1);assert.deepEqual(pair.order,[4,4])
   assert.equal(pair.peak,4);assert.equal(pair.progress.at(-1),13216)
   assert.equal(pair.delays.includes(210),false)
   await pair.task.commit(()=>{})
   assert.equal(pair.commits,1)
   await assert.rejects(pair.task.commit(fail),/已使用/)
  }finally{pair.release()}
 }
})
test('popup to and from both prior releases stages exact bytes, requires explicit commit and rejects a second commit',
 {skip:skip||!packages.popup},async t=>{
 for(const origin of Object.keys(packages))for(const target of Object.keys(packages)){
  if(target===origin||![target,origin].includes('popup'))continue
  const fixture=await issue(t,target,{},false,[81,80],origin)
  assert.equal(allowsActive(fixture.image,fixture.source,target),true)
  const pair=new Pair(fixture,'shuffled')
  try{
   await pair.run()
   assert.equal(pair.commits,0)
   assert.equal(pair.swaps,1)
   for(const part of pair.parts)assert.deepEqual(part,fixture.pkg)
   await pair.task.commit(()=>{})
   assert.equal(pair.commits,1)
   await assert.rejects(pair.task.commit(fail),/已使用/)
  }finally{pair.release()}
 }
})
test('standard writes still use both background sessions with 2,204 waits',{skip},async t=>{
 const p=new Pair(await issue(t))
 try{
  await p.run('background')
  assert.deepEqual(p.starts,[0,0])
  assert.equal(p.delays.filter(d=>d===210).length,2204)
  assert.equal(p.peak,3);assert.equal(p.commits,0)
 }finally{p.release()}
})
test('bad Active handshake or page feedback never falls back or submits',{skip},async t=>{
 const fixture=await issue(t)
 for(const fault of ['reject','mode-mismatch','mode-role','mode-channel','wrong-interval','nonblank',
     'status','busy','channel','address','type','duplicate','lost','cancel']){
  const p=new Pair(fixture,fault)
  try{
   await assert.rejects(p.run(),e=>{
    assert.equal(!!e.noPagesSent,['reject','mode-mismatch','mode-role','mode-channel'].includes(fault))
    return true
   },fault)
   assert.deepEqual(p.starts,[1])
   assert.equal(p.swaps,0);assert.equal(p.commits,0)
   assert.ok(p.written[0]<=4)
   if(['reject','mode-mismatch','mode-role','mode-channel','wrong-interval','nonblank'].includes(fault))
    assert.equal(p.written[0],0)
  }finally{p.release()}
 }
})
test('lost foreground before handshake prevents both mode negotiation and page writes',{skip},async t=>{
 const p=new Pair(await issue(t))
 try {
  await assert.rejects(p.run('active',()=>{throw new Error('not visible')}),e=>e.noPagesSent===true)
  assert.deepEqual(p.starts,[])
  assert.deepEqual(p.written,[0,0])
  assert.equal(p.commits,0)
 }finally{p.release()}
})
test('the oldest missing ACK freezes the window, and timeout never retransmits',{skip},async t=>{
 const p=new Pair(await issue(t),'missing')
 t.mock.timers.enable({apis:['setTimeout']})
 try{
  const pending=assert.rejects(p.run(),/超时/)
  for(let i=0;i<200 && p.written[0]!==4;i++)await turn()
  await turn()
  assert.equal(p.written[0],4);assert.equal(p.link.pending.size,1)
  t.mock.timers.tick(15001)
  await pending
  assert.deepEqual(p.written,[4,0]);assert.equal(p.commits,0);assert.equal(p.link.pending.size,0)
 }finally{t.mock.timers.reset();p.release()}
})
test('role, charge, second mode, or either digest failure cannot advance to commit',{skip},async t=>{
 const fixture=await issue(t,'rollback')
 for(const fault of ['switch','low-after-switch','reject-2','mode-mismatch-2','first-digest','last-digest',
    'commit-digest','low-at-commit']){
  const p=new Pair(fixture,fault)
  try{
   if(['commit-digest','low-at-commit'].includes(fault)){
    await p.run()
    await assert.rejects(p.task.commit(fail),/校验失败|电量/)
   }else await assert.rejects(p.run())
   assert.equal(p.commits,0)
   assert.ok(p.starts.every(v=>v===1))
   if(!['last-digest','commit-digest','low-at-commit'].includes(fault))assert.equal(p.written[1],0)
  }finally{p.release()}
 }
})
