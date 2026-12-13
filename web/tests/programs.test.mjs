import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {area} from './fixture-config.mjs'
import {readArchive,makeArchive} from '../dist/archive.mjs'
import {newReport,reportURL} from '../dist/diagnostic.mjs'
import {sendReport,newTicket} from '../dist/support.mjs'
import {programSize,sendPrograms} from '../dist/programs.mjs'
import {sha256} from '../dist/firmware.mjs'

const marker='SYNTHETIC_PAIR_MARKER_NO_UPLOAD'
const ranges=[[0x3000,0x13000],[0x14000,0x1ca000],[0x1ca000,0x408000]]
const contact='testing@example.invalid'
function fixture(role,diff) {
 const b=Buffer.alloc(0x800000,255)
 const layout=[[0x1000,4096,8],[0x2000,4096,1],[0x3000,0x10000,3],[0x1ca000,0x23e000,4],
  [0x14000,0x1b6000,6],[0x4b1000,0x33f000,7],[0x7f0000,0x10000,15],[0x408000,0x20000,9],
  [0x46f000,0x42000,10],[0x428000,0x47000,16],[0x13000,4096,68]]
 for (const [i,[start,length,type]] of layout.entries()){
   b.writeUInt32LE(0x8000000+start,i*48+12);b.writeUInt32LE(length,i*48+20);b[i*48+48]=type
 }
 b.write('DUMMYEND',0x210)
 // Sentinels on both sides of program boundaries and in non-program data.
 for(const offset of [0x3000-marker.length,0x13000,0x14000-marker.length,0x408000,0x4b1000,0x7ee000])b.write(marker,offset)
 for(const [i,[start,end]] of ranges.entries()){
   b.fill(32+i+((diff&(1<<i))&&role&&i<2?42:0),start,end)
   b[start]=i+7;b[end-1]=11+i
 }
 b.set(area(role?27:34,role?[0,0,0]:[0,1,0]),0x7f0000)
 return b
}
async function source(diff=0) {
 const imgs=[fixture(0,diff),fixture(1,diff)]
 const log=newReport('web')
 log.step('import')
 const x=await readArchive(await makeArchive(...imgs),log.archive)
 assert.equal(x.target,null)
 const report=log.snapshot(new Error('版本没有已验证的恢复方案。'))
 return {imgs,report}
}
function ack(fields){return new Response(JSON.stringify(fields),{status:201})}
test('no active snapshot or no attachment consent sends no program bytes',async t=>{
 const f=t.mock.method(globalThis,'fetch',async(url,options)=>{
   assert.equal(url,reportURL);assert.equal(options.headers['Content-Type'],'application/json')
   const msg=JSON.parse(options.body)
   assert.equal(msg.report.extra.consent,'none')
   assert.doesNotMatch(options.body,/SYNTHETIC_PAIR_MARKER|F33E|F33F|22222222222|1b1b1b1b1b1b/i)
   assert.ok(options.body.length<8192)
   return ack({received:true})
 })
 const {report}=await source()
 assert.equal(f.mock.callCount(),0)
 assert.deepEqual(report.extra.relation,['different','different'])
 await sendReport(report,newTicket(),contact)
 assert.equal(f.mock.callCount(),1)
 for(const item of [newReport('live').snapshot(),newReport('web').snapshot(),structuredClone(report)]){
   assert.equal(programSize(item),0)
   await assert.rejects(sendReport(item,newTicket(),contact,true))
   await assert.rejects(sendPrograms(item,newTicket()))
 }
 assert.equal(f.mock.callCount(),1)
})
test('consented attachment includes all six program regions and no other bytes, including asymmetric cases',async t=>{
 for(const diff of [0,1,2,3]){
  const {imgs,report}=await source(diff)
  const ticket=newTicket()
  const parts=[]
  for(const [i,[start,end]] of ranges.entries()){
    parts.push(imgs[0].subarray(start,end))
    if(diff&(1<<i))parts.push(imgs[1].subarray(start,end))
  }
  const expected=Buffer.concat(parts)
  assert.equal(programSize(report),expected.length)
  const f=t.mock.method(globalThis,'fetch',async(url,s)=>{
    assert.equal(s.credentials,'omit');assert.equal(s.referrerPolicy,'no-referrer')
    assert.equal(s.method,'POST');assert.equal(s.redirect,'error')
    if(url===reportURL){
      const msg=JSON.parse(s.body)
      assert.equal(msg.report.extra.consent,'program-v1')
      assert.equal(msg.ticket,ticket);assert.ok(s.body.length<8192)
      return ack({received:true,firmware:'ready'})
    }
    assert.equal(url,'https://www.helious.xyz/pro3/api/firmware')
    assert.equal(s.headers['Content-Type'],'application/octet-stream')
    assert.equal(s.keepalive,undefined)
    const buf=Buffer.from(await s.body.arrayBuffer())
    assert.equal(buf.subarray(0,64).toString(),ticket)
    assert.ok(buf.subarray(64).equals(expected))
    assert.ok(!buf.includes(marker)&&!buf.includes(contact))
    return ack({firmware:'verified',bytes:expected.length,sha256:await sha256(expected)})
  })
  await sendReport(report,ticket,contact,true);await sendPrograms(report,ticket)
  assert.equal(f.mock.callCount(),2);f.mock.restore()
 }
})
test('invalid receipt or corrupted copy never presents an attachment as accepted',async t=>{
 const {report,imgs}=await source()
 const tkt=newTicket()
 const f=t.mock.method(globalThis,'fetch',async()=>ack({received:true,firmware:'verified',bytes:0,sha256:'f'.repeat(64)}))
 await assert.rejects(sendReport(report,tkt,contact,true))
 await assert.rejects(sendPrograms(report,tkt))
 report.a.mcu='f'.repeat(64)
 assert.equal(programSize(report),0)
 await assert.rejects(sendPrograms(report,tkt))
 const live=newReport('web')
 live.profile({model:'A3065'})
 live.device({hash:report.b.mcu,levels:[100,100],state:[257,257]})
 live.r.zip=true
 for(const [i,v] of [report.a,report.b].entries())live.region(i,v.boot,v.dsp)
 imgs[1][0x1ca000]^=1
 await live.programs(imgs)
 assert.equal(programSize(live.snapshot(Error('aborted'))),0)
 assert.equal(f.mock.callCount(),2)
})
test('invalid or incomplete archives cannot supply firmware',async()=>{
 const log=newReport('zip');log.step('offline')
 await assert.rejects(readArchive(new Blob(['test']),log.archive))
 assert.equal(programSize(log.snapshot(new Error('invalid'))),0)
 const pair=[fixture(0,0),fixture(1,0)]
 pair[1][0x7f0030]^=1
 await assert.rejects(readArchive(await makeArchive(...pair),log.archive))
 assert.equal(programSize(log.snapshot(new Error('invalid'))),0)
  const erased=[fixture(0,0),fixture(1,0)]
  erased[1].fill(255,0x3000,0x13000)
  await readArchive(await makeArchive(...erased),log.archive)
  assert.equal(programSize(log.snapshot(new Error('erased boot'))),0)
})
test('a verified original approved pair has only the permitted program ranges', {skip:!process.env.PRO3_CONNECTED||!process.env.PRO3_PEER},async()=>{
 const images=[process.env.PRO3_CONNECTED,process.env.PRO3_PEER].map(x=>new Uint8Array(readFileSync(x)))
 const log=newReport('web')
 log.step('import')
 await readArchive(await makeArchive(...images),log.archive)
 assert.equal(programSize(log.snapshot(new Error('test failure'))),0x404000)
})
