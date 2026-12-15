import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {frame,identifyModel,backup,fastBackup,canFastBackup,pairSamples,matchPair} from '../dist/reader.mjs'
import {newReport} from '../dist/diagnostic.mjs'
import {testedSource} from '../dist/fota.mjs'
import {ORIGINAL,PATCHED,sha256,verifySnapshot,stagingEmpty,checkStagedSnapshot,backupBindings} from '../dist/firmware.mjs'
import {makeArchive,readArchive} from '../dist/archive.mjs'

const files=[process.env.PRO3_CONNECTED,process.env.PRO3_PEER]
const skip=!files.every(Boolean)
const fixtures=()=>files.map(f=>new Uint8Array(readFileSync(f)))
const sdk='IoT_SDK_for_BT_Audio_V3.10.0.c43sp_YFY_1'
const build=Buffer.alloc(113)
build.write('ab157x_evk',1)
build.write(sdk,17)
build.write('2026/10/12 15:44:12 GMT +08:00',65)
const hardware={boot:true,dsp:true}
const profile={model:'A3065',knownBuild:true,hardware,peer:Uint8Array.of(5,6)}
const device={version:'V310.1.865.11',hash:ORIGINAL,state:[257,257],levels:[70,80]}
const reply=(id,body,type=91)=>{const f=frame(id,body);f[1]=type;return f}

// Only allow the actual fixed read commands, and independently calculate
// the returned digest from exactly the range and role requested on the wire.
function simulate(images,change=()=>{},keys) {
  const digests=[[],[]],reads=[new Set(),new Set()]
  return {digests,reads,async request(q,matches) {
    assert.equal(q[0],5)
    assert.equal(q[1],90)
    const relay=q[4]===1 && q[5]===13
    const p=Buffer.from(q.subarray(relay?8:0)),id=p.readUInt16LE(4)
    const role=id===0x431?p[7]:+relay
    let f,pos
    if(id===0x301) f=reply(id,[sdk.length+1,...Buffer.from(sdk),0])
    else if(id===0x1e08) f=reply(id,build)
    else if(id===0xd00 && !relay) f=reply(id,[5,6])
    else if(id===0xa00) {
      if(keys&&p[7]===0xf3){
        assert.ok([0x3e,0x3f].includes(p[6]))
        assert.deepEqual([...p.subarray(8)],[232,3])
        f=reply(id,[16,0,...keys(role,p[6])])
      }else{
        assert.deepEqual([...p.subarray(6)],[2,251,232,3])
        f=reply(id,[5,0,...Buffer.from('A3065')])
      }
    } else if(id===0x403) {
      pos=p.readUInt32LE(8)-0x8000000
      assert.ok(pos>=0 && pos<0x800000 && !(pos%256))
      reads[role].add(pos)
      f=reply(id,[0,0,0,0,...p.slice(8),...images[role].subarray(pos,pos+256)])
    } else if(id===0x431 && !relay){
      assert.equal(p.length,16)
      assert.equal(p[6],0)
      assert.ok(role===0||role===1)
      pos=p.readUInt32LE(8)
      const n=p.readUInt32LE(12)
      assert.ok(n>0 && n<=0x23f000 && pos+n<=0x800000 && !(pos%4096) && !(n%4096))
      if(keys && pos===0x7ef000 && (digests[role].length===0 || digests[role].at(-1)===0x800000)){
        assert.equal(n,0x11000)
      }else{
        assert.equal(pos,digests[role].at(-1)??0)
        digests[role].push(pos+n)
      }
      const hash=await sha256(images[role].subarray(pos,pos+n))
      assert.equal(matches(reply(id,[0])),false,'an ACK alone is insufficient')
      f=reply(id,[0,...p.subarray(6),...Buffer.from(hash,'hex')],93)
    } else assert.fail('Unexpected command '+id.toString(16))
    f=change({f,id,role,pos})??f
    const b=relay?reply(0xd01,[5,6,...f],93):f
    assert.ok(matches(b))
    return b
  }}
}

async function start(link,source=device) {
  const model=await identifyModel(link)
  model.hardware=hardware
  let last=-1,finished=0
  const result=await fastBackup(link,model,source,(done,total,label)=>{
    assert.equal(total,0x1000000)
    assert.ok(done>=last && done<=total && label)
    last=done
    if(done===total) finished++
  })
  assert.equal(finished,1)
  return result
}

test('fast backup refuses unknown builds, low charge, unknown firmware and mismatched state before sending anything',async()=>{
  assert.ok(canFastBackup(profile,device))
  const link={request(){assert.fail('No query should be sent')}}
  for(const patch of [{model:'A3049'},{knownBuild:false},{hardware:{boot:true,dsp:false}},{hardware:undefined}]){
    await assert.rejects(fastBackup(link,{...profile,...patch},device),/不满足快速备份条件/)
  }
  for(const patch of [{hash:'c'.repeat(64)},{version:'other'},{state:[257,65535]},{state:[785,785]},{levels:[59,89]}]){
    await assert.rejects(fastBackup(link,profile,{...device,...patch}),/不满足快速备份条件/)
  }
})

test('both ears have seven contiguous verified ranges and exact independent 8 MiB outputs, no network',{skip},async t=>{
  const fetch=t.mock.method(globalThis,'fetch',()=>assert.fail('no download during backup'))
  const data=fixtures()
  for(const hash of [ORIGINAL,...(process.env.PRO3_UPGRADE?[PATCHED]:[])]) {
    if(hash===PATCHED) for(const b of data) b.set(readFileSync(process.env.PRO3_UPGRADE).subarray(4096),0x1ca000)
    const link=simulate(data)
    const {images,proofs}=await start(link,{...device,hash})
    assert.deepEqual(images,data)
    assert.notEqual(images[0].buffer,images[1].buffer)
    assert.ok(stagingEmpty(images))
    await verifySnapshot(images,hash)
    for (const role of [0,1]) {
      assert.deepEqual(link.digests[role],[0x14000,0x1ca000,0x408000,0x4b1000,0x6f0000,0x7ef000,0x800000])
      assert.equal(proofs[role].read,link.reads[role].size*256)
      assert.ok(link.reads[role].has(0x408000) && link.reads[role].has(0x7f8300))
      assert.equal(link.reads[role].has(0x1ca000),!role)
      assert.ok(!link.reads[role].has(0x4b1000))
    }
    assert.ok(proofs[0].read+proofs[1].read<0x400000)
    const zip=await makeArchive(...images,proofs)
    const recovered=await readArchive(zip)
    assert.deepEqual(recovered.images,data)
    assert.equal(recovered.target,hash===PATCHED?'upgrade':'rollback')
    const text=Buffer.from(await zip.arrayBuffer()).toString('latin1')
    assert.equal(text.split('device-sha256-regions-v1').length,3)
    const bad=structuredClone(proofs)
    bad[1].read-=256
    await assert.rejects(makeArchive(...images,bad),/不完整/)
  }
  assert.equal(fetch.mock.callCount(),0)
})

test('nonblank candidate holes trigger physical reads, nonblank staged data cannot pass as empty',{skip},async()=>{
  const data=fixtures()
  data[0][0x428012]=1
  data[1][0x4b1444]=7
  data[1][0x7eefff]=0
  const link=simulate(data)
  const {images,proofs}=await start(link)
  assert.deepEqual(images,data)
  assert.ok(link.reads[0].has(0x428000) && !link.reads[1].has(0x428000))
  assert.ok(link.reads[1].has(0x4b1400) && link.reads[1].has(0x7eef00))
  assert.equal(proofs[1].read,link.reads[1].size*256)
  assert.ok(!stagingEmpty(images))
  await assert.rejects(checkStagedSnapshot(images,'upgrade'),/不完整/)
})

test('wrong digest role, length, status, offset, hash, stale page or unequal DSP aborts the read',{skip},async()=>{
  const data=fixtures()
  for(const index of [6,7,8,9,13,17]) {
    await assert.rejects(start(simulate(data,({id,f,pos})=>{
      if(id===0x431 && pos===0) f[index]^=1
    })),/校验值/)
  }
  await assert.rejects(start(simulate(data,({id,pos})=>{
    if(id===0x431 && pos===0) return reply(id,[0,0],93)
  })),/范围/)
  await assert.rejects(start(simulate(data,({id,pos,f})=>{
    if(id===0x403 && pos===0x5400) f[19]^=1
  })),/不一致/)
  data[1][0x14011]^=1
  await assert.rejects(start(simulate(data)),/程序已变化/)
})


import {area,blankImage} from './fixture-config.mjs'
test('same 256-byte page gets a stronger ordered check, never a blanket exemption',{skip},async()=>{
  const data=fixtures()
  const ids=(role,which)=>new Uint8Array(16).fill(11+role*22+which-62)
  for(const i of [0,1])data[i].set(area(11+22*i),0x7f0000)
  const link=simulate(data,undefined,ids)
  const {images}=await start(link)
  assert.deepEqual(images,data)
  const samples=pairSamples(images)
  assert.deepEqual(samples[0],samples[1])
  const m=await identifyModel(link)
  await matchPair(link,m.peer,samples,false,m)
  await assert.rejects(matchPair(link,m.peer,samples.slice(),false,m),/无法区分/)
  const reversed=simulate(data.slice().reverse(),undefined,(role,k)=>ids(1-role,k))
  await assert.rejects(matchPair(reversed,m.peer,samples,false,m),/识别记录/)
  await matchPair(reversed,m.peer,samples,true,m)
  await assert.rejects(start(simulate(data,undefined,(_,k)=>ids(0,k))),/识别记录/)
  await assert.rejects(start(simulate(data,undefined,()=>new Uint8Array(16))),/识别记录/)
  const mixed=simulate(data,({id,f,pos})=>{if(id===0x431&&pos===0x7ef000)f[24]^=1},ids)
  await assert.rejects(start(mixed),/校验值不一致/)
  const changed=data.map(b=>b.slice())
  changed[1].set(area(33,[0,0,1]),0x7f0000)
  const result=await start(simulate(changed,undefined,ids))
  const reopened=await readArchive(await makeArchive(...result.images,result.proofs))
  assert.equal(reopened.target,'rollback')
  assert.deepEqual(reopened.images,result.images)
})

// The mock supplies preflight results. Full backup must still read every page.
const v12={...device,version:'V310.1.865.12',state:[65535,65535],levels:[100,100]}
const records=(role,which)=>new Uint8Array(16).fill(11+role*22+which-62)
function blankSamples() {
  return [11,33].map(id=>{
    const b=blankImage()
    b.set(area(id),0x7f0000)
    return new Uint8Array(b.buffer,b.byteOffset,b.length)
  })
}
async function modelFor(link) {
  return {...await identifyModel(link),hardware}
}

test('full .12 backup with blank samples retains ordered proof through stage and reboot checks',async()=>{
  const data=blankSamples(),digestRoles=[]
  const link=simulate(data,({id,role})=>{if(id===0x431)digestRoles.push(role)},records)
  const p=await modelFor(link),log=newReport('web')
  assert.equal(canFastBackup(p,v12),false)
  assert.equal(testedSource(v12,p),false)
  let checks=0,finished=0
  const images=await backup(link,p.peer,(n,total,label)=>{
    if(label){assert.equal(n,0);checks++}
    if(n===total)finished++
  },p,v12,log.areas)
  assert.ok(checks>0)
  assert.equal(finished,1)
  assert.equal(log.r.sample,'ff')
  assert.equal(log.r.binding,'distinct')
  assert.deepEqual(link.reads.map(x=>x.size),[32768,32768])
  assert.deepEqual(digestRoles,[0,1,0,1])
  assert.deepEqual(images,data)
  const samples=pairSamples(images)
  await matchPair(link,p.peer,samples,false,p)
  await assert.rejects(matchPair(link,p.peer,samples.slice(),false,p),/无法区分/)
  const reversed=simulate(data.slice().reverse(),undefined,(role,k)=>records(1-role,k))
  await assert.rejects(matchPair(reversed,p.peer,samples,false,p),/识别记录/)
  await matchPair(reversed,p.peer,samples,true,p)
})

test('full backup never accepts equal pages without pinned preflight and fresh live proof',async()=>{
  const data=blankSamples()
  const link=simulate(data),p=await modelFor(link)
  for(const d of [undefined,{...v12,version:'invalid'},{...v12,hash:'1'.repeat(64)},
    {...v12,levels:[59,60]},{...v12,state:[65535,257]}]){
    await assert.rejects(backup(link,p.peer,undefined,p,d),/无法区分/)
  }
  for(const hw of [undefined,{boot:false,dsp:true},{boot:true,dsp:false}]){
    await assert.rejects(backup(link,p.peer,undefined,{...p,hardware:hw},v12),/无法区分/)
  }
  assert.deepEqual(link.reads.map(x=>x.size),[4,4])
  for(const keys of [(_,k)=>records(0,k),(role,k)=>records(1-role,k),()=>new Uint8Array(16)]){
    await assert.rejects(backup(simulate(data,undefined,keys),p.peer,undefined,p,v12),/识别记录/)
  }
  const log=newReport('web')
  const copies=simulate([data[0],data[0]],undefined,records)
  await assert.rejects(backup(copies,p.peer,undefined,p,v12,log.areas),/识别记录/)
  assert.equal(log.r.binding,'same')
  assert.equal(log.r.sample,'ff')
})

test('full backup stops on damaged config, a changed role or a late digest mismatch',async()=>{
  const data=blankSamples(),p=await modelFor(simulate(data))
  const bad=simulate(data,({id,f,role})=>{if(id===0x431 && role===1)f[22]^=1},records)
  await assert.rejects(backup(bad,p.peer,undefined,p,v12),/校验值不一致/)
  let reads=0,finished=0,digests=0
  const count=(n,total)=>{if(n===total)finished++}
  const switched=simulate(data,undefined,(role,k)=>records(++reads>4?1-role:role,k))
  await assert.rejects(backup(switched,p.peer,count,p,v12),/识别记录/)
  const late=simulate(data,({id,f})=>{if(id===0x431&&++digests===3)f[22]^=1},records)
  await assert.rejects(backup(late,p.peer,count,p,v12),/校验值不一致/)
  assert.equal(finished,0)
})

test('a new interface version alone can prove the same pinned pair but cannot enable fast mode',async()=>{
  const data=blankSamples()
  const link=simulate(data,undefined,records)
  const p=await modelFor(link), d={...v12,version:'V310.1.865.13'}
  assert.equal(canFastBackup(p,d),false)
  assert.equal(testedSource(d,p),false)
  const images=await backup(link,p.peer,undefined,p,d)
  assert.deepEqual(images,data)
  await matchPair(link,p.peer,pairSamples(images),false,p)
  assert.deepEqual(link.reads.map(x=>x.size),[32768,32768])
})

test('distinct stable sample pages alone cannot mask replaced or reversed live identities',async()=>{
  const data=blankSamples()
  data[1][0x7f8300]=1
  const link=simulate(data,undefined,records),p=await modelFor(link)
  const keys=await backupBindings(data), samples=pairSamples(data)
  await matchPair(link,p.peer,samples,false,p,keys)
  for(const key of [(role,n)=>records(1-role,n),(_,n)=>records(1,n)]){
    await assert.rejects(matchPair(simulate(data,undefined,key),p.peer,samples,false,p,keys),/识别记录/)
  }
})
