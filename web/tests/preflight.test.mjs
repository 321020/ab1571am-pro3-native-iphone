import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {frame,identifyModel,pairSamples,checkBindings} from '../dist/reader.mjs'
import {ORIGINAL,PATCHED,sha256,verifySnapshot,stagingEmpty,bindingHash,prepareRelease,isIssuedRelease,ROLLBACK,backupBindings} from '../dist/firmware.mjs'
import {inspect,eligible,backupEligible,supportsPackage} from '../dist/fota.mjs'
import {makeArchive,readArchive} from '../dist/archive.mjs'

const files=[process.env.PRO3_CONNECTED,process.env.PRO3_PEER]
const enabled=files.every(Boolean)
const originals=()=>files.map(f=>new Uint8Array(readFileSync(f)))
const sdk='IoT_SDK_for_BT_Audio_V3.10.0.c43sp_YFY_1'
const date='2026/10/12 15:44:12 GMT +08:00'
const sampleVersion='V310.1.865.11'
function simulation({header,models=['A3065','A3065'],platform='ab157x_evk',dateText=date,version=sampleVersion,hash=ORIGINAL}={}) {
  const calls=[]
  return {calls,async request(q,match) {
    const relayed=q[4]===1 && q[5]===13
    const p=Buffer.from(q.slice(relayed?8:0))
    const id=p.readUInt16LE(4)
    calls.push(id)
    const role=relayed?1:0
    const reply=(cmd,body,type=91)=>{
      const b=frame(cmd,body)
      b[1]=type
      return b
    }
    let out
    if(id===0x301)out=reply(id,[sdk.length+1,...Buffer.from(sdk),0])
    else if(id===0x1e08){
      const body=Buffer.alloc(113)
      body.write(platform,1)
      body.write(sdk,17)
      body.write(dateText,65)
      out=reply(id,body)
    }else if(id===0xd00)out=reply(id,[5,6])
    else if(id===0xa00) {
      assert.deepEqual([...p.slice(6)],[2,251,232,3])
      out=reply(id,[5,0,...Buffer.from(models[role])])
    }else if(id===0x403){
      const index=p.readUInt32LE(8)-0x08000000
      assert.ok([0,256,512].includes(index))
      out=reply(id,[0,0,0,0,...p.slice(8),...header.slice(index,index+256)])
    } else {
      const body={
        0xcd4:[0],0xcd6:[p[6],89],0x1c07:[p[6],version.length,...Buffer.from(version)],
        0x1c12:[1,1,1,1],0x1c14:[0,...Array(2).fill([0,0,16,75,0,0,224,51,0]).flat()],
        0x431:[...p.slice(6),...Buffer.from(hash,'hex')]
      }[id]
      assert.ok(body,'No other command allowed')
      out=reply(id,[0,...body],id===0xcd4?91:93)
    }
    if(relayed)out=reply(0xd01,[5,6,...out],93)
    assert.ok(match(out))
    return out
  }}
}
test('Pro 2 marker is refused before any flash page is read even with identical platform and SDK',async()=>{
  const link=simulation({models:['A3049','A3049']})
  await assert.rejects(identifyModel(link),/型号标识/)
  assert.deepEqual(link.calls,[0x301,0x1e08,0xa00])
})
test('archive binding tolerates a role swap but rejects a mixed pair',async()=>{
  const peer=Uint8Array.of(5,6)
  const record=(i,k)=>new Uint8Array(16).fill(i*50+k)
  const proof=i=>bindingHash([record(i,62),record(i,63)])
  const [a,b,c]=await Promise.all([1,2,3].map(proof))
  const link={async request(q,accept){
    const other=q[4]===1 && q[5]===13
    const inner=other?q.subarray(8):q
    assert.deepEqual([inner[4],inner[5],inner[7],inner[8],inner[9]],[0,10,243,232,3])
    assert.ok([62,63].includes(inner[6]))
    const resp=frame(0xa00,[16,0,...record(other?1:2,inner[6])])
    resp[1]=91
    const reply=other?frame(0xd01,[...peer,...resp]):resp
    if(other)reply[1]=93
    assert.ok(accept(reply))
    return reply
  }}
  await checkBindings(link,peer,[a,b])
  await checkBindings(link,peer,[b,a])
  await assert.rejects(checkBindings(link,peer,[c,b]),/不匹配/)
  await assert.rejects(checkBindings(link,peer,[a,a]),/缺少/)
})
test('wrong platform and bad partition table cannot enter backup mode',async()=>{
  await assert.rejects(identifyModel(simulation({platform:'ab1562'})),/平台/)
  await assert.rejects(identifyModel(simulation({header:Buffer.alloc(768)})),/分区/)
})
test('untrusted archive, enormous file, invalid checksums and extra entries are rejected',async()=>{
  await assert.rejects(readArchive(new Blob(['hello'])))
  await assert.rejects(readArchive(new Blob([new Uint8Array(17000000)])))
  const good=await makeArchive(new Uint8Array(8388608),new Uint8Array(8388608).fill(1))
  const bytes=new Uint8Array(await good.arrayBuffer())
  bytes[100]^=1
  await assert.rejects(readArchive(new Blob([bytes])),/损坏/)
  await assert.rejects(readArchive(new Blob([good,'extra'])),/目录/)
})
test('known pair, mixed identity, stale metadata, and different-build backup',{skip:!enabled},async()=>{
  const images=originals()
  const header=images[0].subarray(0,768)
  const link=simulation({header})
  const profile=await identifyModel(link)
  assert.equal(profile.knownBuild,true)
  const known=await inspect(link,{readOnly:true})
  assert.ok(supportsPackage(known,profile))
  assert.equal(known.hash,ORIGINAL)
  assert.ok(stagingEmpty(images))
  await assert.rejects(identifyModel(simulation({header,models:['A3065','A3049']})),/型号/)
  for(const b of images)b[0x1ca3a8]^=0x34
  const other=simulation({header,dateText:'2026/11/24 10:12:13 GMT +08:00',version:'V311.0.111.24',hash:await sha256(images[0].slice(0x1ca000,0x408000))})
  await assert.rejects(identifyModel(other,profile),/变化/)
  const alternateProfile=await identifyModel(other)
  const changed=await inspect(other,{readOnly:true})
  assert.equal(supportsPackage(changed,alternateProfile),true)
  eligible(changed,'upgrade',alternateProfile)
  eligible(changed,'rollback',alternateProfile)
  backupEligible(changed)
  assert.throws(()=>eligible(changed,'upgrade'))
  assert.throws(()=>eligible(changed,'rollback'))
  await verifySnapshot(images,changed.hash)
  const decoded=await readArchive(await makeArchive(...images))
  assert.equal(decoded.target,null)
  assert.equal(decoded.hash,changed.hash)
  await assert.rejects(inspect(other),/只读/)
})
test('exact local ZIPs from each known active variant select only a pinned target',{skip:!enabled||!process.env.PRO3_UPGRADE},async()=>{
  for(const mod of [0,1]) {
    const data=originals()
    if(mod)for(const b of data)b.set(readFileSync(process.env.PRO3_UPGRADE).subarray(4096),0x1ca000)
    const archive=await readArchive(await makeArchive(...data))
    assert.equal(archive.hash,mod?PATCHED:ORIGINAL)
    assert.equal(archive.target,mod?'upgrade':'rollback')
    assert.deepEqual(pairSamples(archive.images),pairSamples(data))
  }
})
test('a different build receives the same fixed target and restoration requires matching pair proof',{skip:!enabled||!process.env.PRO3_ROLLBACK},async t=>{
  const archived=await readArchive(await makeArchive(...originals()))
  const live=originals().reverse()
  for(const b of live)b[0x1ca328]^=128
  const source={levels:[80,90],state:[257,257],channel:1,version:'V310.1.999.12',hash:await sha256(live[0].slice(0x1ca000,0x408000))}
  assert.throws(()=>eligible(source,'rollback'))
  const profile={model:'A3065',sdk:'sample',build:'later',peer:new Uint8Array([5,6])}
  const archive={target:'rollback',hash:ORIGINAL,proofs:await backupBindings(archived.images)}
  const bytes=readFileSync(process.env.PRO3_ROLLBACK)
  const mock=t.mock.method(globalThis,'fetch',async url=>({url,ok:true,status:200,
    headers:{get:()=>String(bytes.length)},arrayBuffer:async()=>Uint8Array.from(bytes).buffer}))
  const out=await prepareRelease(live,source,profile,'rollback',archive)
  assert.equal(await sha256(out),ROLLBACK)
  assert.deepEqual(Buffer.from(out),bytes)
  assert.deepEqual(Buffer.from(await prepareRelease(live,source,profile,'rollback')),bytes)
  assert.ok(isIssuedRelease(out,source,'rollback'))
  assert.ok(!isIssuedRelease(out,{...source},'rollback'))
  assert.ok(!isIssuedRelease(out.slice(),source,'rollback'))
  assert.ok(!isIssuedRelease(out,source,'upgrade'))
  await assert.rejects(prepareRelease(live,source,profile,'upgrade',archive))
  for(const offset of [0x3000,0x14200,0x1ca333,0x4b1000,0x7f0001]) {
    live[1][offset]^=1
    await assert.rejects(prepareRelease(live,source,profile,'rollback',archive))
    live[1][offset]^=1
  }
  archive.proofs[1]='0'.repeat(64)
  await assert.rejects(prepareRelease(live,source,profile,'rollback',archive))
  assert.equal(mock.mock.callCount(),2)
})
