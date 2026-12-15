import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {BOOT,DSP,ORIGINAL,verifyObservedPrograms,programCatalog,programProfile,validDigest,describeProgramDifferences,verifyHardware} from '../dist/firmware.mjs'
import {frame,canCheckPair,canFastBackup} from '../dist/reader.mjs'
import {checkHardware,eligible} from '../dist/fota.mjs'
import {newReport} from '../dist/diagnostic.mjs'
import {userMessage} from '../dist/support.mjs'

function simulate(kind, role=1) {
  const counts=new Map()
  const link={async request(request,match){
    const q=Buffer.from(request), peer=q[7], start=q.readUInt32LE(8)
    assert.equal(q.readUInt16LE(4),0x431)
    assert.equal(q[0],5)
    const type=start===0x3000?'boot':'dsp'
    const key=type+peer, n=(counts.get(key)||0)+1
    counts.set(key,n)
    const value=Buffer.from(type==='boot'?BOOT:DSP,'hex')
    if(peer===role){
      if(kind===type||kind==='both'||(kind==='drift'&&n===1))value[2]^=0x10
      if(kind==='zero'||kind==='ff')value.fill(kind==='zero'?0:255)
    }
    const reply=frame(0x431,[0,...q.subarray(6),...value])
    reply[1]=93
    assert.ok(match(reply))
    return reply
  }}
  return {link,counts}
}
const rows=JSON.parse(readFileSync(new URL('./a3065-policy.json',import.meta.url),'utf8'))
test('diagnostic prefix hints distinguish tail-only differences and never authorize them',
 {skip:!process.env.PRO3_CONNECTED || !process.env.PRO3_PEER},async()=>{
  const images=[process.env.PRO3_CONNECTED,process.env.PRO3_PEER].map(file=>new Uint8Array(readFileSync(file)))
  assert.equal(await describeProgramDifferences(images),'')
  for(const [i,start,n,label] of [[0,0x3000,38128,'连接耳启动程序'],[1,0x14000,767420,'另一耳音频程序']]){
    const a=images[i]
    for(const [offset,suffix] of [[n,'仅在参考机的尾部空白范围内有差异'],[n-1,'在参考机尾部空白范围之前已有差异']]){
      a[start+offset]^=1
      assert.equal(await describeProgramDifferences(images),label+suffix)
      await assert.rejects(verifyHardware(images,ORIGINAL),new RegExp(label.slice(3)))
      a[start+offset]^=1
    }
  }
})
test('the iOS and browser program catalog admits only one complete row for both ears',()=>{
  assert.deepEqual(programCatalog,JSON.parse(readFileSync(new URL('./a3065-catalog.json',import.meta.url))))
  assert.ok(Object.isFrozen(programCatalog))
  assert.equal(new Set(programCatalog.map(x=>x.id)).size,programCatalog.length)
  assert.equal(new Set(programCatalog.map(x=>x.boot+x.dsp)).size,programCatalog.length)
  for(const row of programCatalog){
    assert.ok(Object.isFrozen(row) && validDigest(row.boot) && validDigest(row.dsp))
    const ear={boot:row.boot,dsp:row.dsp}, other={...ear,dsp:'ab'.repeat(32)}
    assert.equal(programProfile([ear,ear]),row)
    for(const bad of [[ear],Array(2),[ear,ear,ear],[ear,other],[other,other],[{...ear,boot:'0'.repeat(64)},ear]]){
      assert.equal(programProfile(bad),null)
    }
  }
})
test('shared A3065 policy: read-only pair proof, fast eligibility and installation are independent',async()=>{
 for(const r of rows){
  const {link}=simulate(r.case)
  const hardware=await checkHardware(link)
  const p={model:'A3065',knownBuild:true,hardware,peer:Uint8Array.of(5,6),build:'verified',sdk:'verified'}
  const d={version:r.version,levels:[100,r.case==='low'?59:100],hash:ORIGINAL,
   state:r.case==='mixed'?[65535,257]:r.case==='busy'?[785,785]:[65535,65535]}
  assert.equal(canCheckPair(p,d),r.pair)
  assert.equal(canFastBackup(p,d),r.fast)
  if(r.install)assert.doesNotThrow(()=>eligible(d,'popup',p))
  else assert.throws(()=>eligible(d,'popup',p))
 }
})
test('four D112 locations stay distinguishable in optional diagnostics and never serialize raw keys',async()=>{
 for(const role of [0,1])for(const kind of ['boot','dsp']){
  const {link,counts}=simulate(kind,role)
  const log=newReport('web');log.step('hardware')
  const hw=await checkHardware(link,log.region)
  const report=log.snapshot()
  assert.equal(report.issue,'D112')
  assert.equal(hw[kind],false)
  assert.equal(counts.get(kind+role),2)
  assert.equal([...counts.values()].reduce((x,y)=>x+y),5)
  const text=userMessage(report).join('')
  assert.ok(text.includes(role?'另一耳':'连接耳'))
  assert.ok(text.includes(kind==='boot'?'启动程序':'音频程序'))
  assert.doesNotMatch(text,/[0-9a-f]{64}/)
 }
})
test('invalid and non-repeatable digests fail closed as D204, not a hardware variant',async()=>{
 for(const kind of ['zero','ff','drift']){
  const {link,counts}=simulate(kind)
  const log=newReport('web');log.step('hardware')
  await assert.rejects(checkHardware(link,log.region),err=>{
   const report=log.snapshot(err)
   assert.equal(report.issue,'D204')
   assert.equal(report.debug.cause.why,kind==='drift'?'digest-drift':'digest-empty')
   assert.equal(report.debug.cause.ear,1)
   return true
  })
  assert.equal(counts.get('boot1'),kind==='drift'?2:1)
 }
})
test('boot readback corruption stops backup before export',async()=>{
 const log=newReport('web');log.step('backup')
 await assert.rejects(verifyObservedPrograms(new Uint8Array(0x1ca000),0,{boot:BOOT,dsp:DSP}),err=>{
  const report=log.snapshot(err)
  assert.equal(report.issue,'D204')
  assert.equal(report.debug.cause.why,'digest-read')
  return true
 })
})
