// Offline verification only. The files are external, opt-in test inputs.
// No radio calls, installer, firmware modifications, or network requests.
import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {area} from './fixture-config.mjs'
import {ORIGINAL,PATCHED,UPGRADE,ROLLBACK,sha256,verifySnapshot,verifyHardware} from '../dist/firmware.mjs'
import {newReport,configFindings} from '../dist/diagnostic.mjs'

for(const [name,packet,image] of [
  ['PRO3_UPGRADE',UPGRADE,PATCHED],['PRO3_ROLLBACK',ROLLBACK,ORIGINAL]
]){
  test(name+' declares exactly one active MCU target and no configuration write',
    {skip:!process.env[name]},async()=>{
    const pkg=readFileSync(process.env[name])
    assert.equal(pkg.length,0x23f000)
    assert.equal(await sha256(pkg),packet)
    assert.equal(await sha256(pkg.subarray(0x100)),pkg.subarray(0,32).toString('hex'))
    const parts=new Map()
    let pos=0x100
    while(pos+4<=4096){
      const id=pkg.readUInt16LE(pos), n=pkg.readUInt16LE(pos+2)
      assert.ok(!parts.has(id)&&pos+4+n<=4096)
      parts.set(id,pkg.subarray(pos+4,pos+4+n))
      pos+=4+n
      if(id===0xf0)break
    }
    assert.deepEqual([...parts.keys()],[0x11,0x12,0x13,0x14,0xf0])
    assert.ok(pkg.subarray(pos,4096).every(x=>x===255))
    const spec=parts.get(0x12)
    assert.equal(spec.length,16)
    const [count,start,len,target]=[0,4,8,12].map(i=>spec.readUInt32LE(i))
    assert.deepEqual([count,start,len,target],[1,4096,0x23e000,0x1ca000])
    assert.equal(start+len,pkg.length)
    assert.equal(target+len,0x408000)
    assert.ok(target+len<=0x7f0000)
    assert.equal(await sha256(pkg.subarray(start)),image)
    assert.equal(parts.get(0x14).readUInt32LE(0),1)
    assert.equal(parts.get(0x14).subarray(4).toString('hex'),image)
  })
}

test('a common sample can accompany two distinct ears, missing FC04 or an unexpected FB03',async()=>{
  for(const [first,other,expected] of [
    [[0,1,0],[0,1,0],null],
    [[null,1,0],[0,1,0],/连接耳 FC04/],
    [[0,1,1],[0,0,1],/另一耳 FB03/],
    [[0,1,0],[0,1,2],/另一耳 FB00/]
  ]){
    const log=newReport('web')
    log.step('package')
    const pair=[area(11,first),area(33,other)]
    await log.areas(pair)
    const r=log.snapshot()
    assert.equal(r.sample,'ff')
    assert.equal(r.binding,'distinct')
    assert.deepEqual(r.extra.relation,['different','different'])
    if(expected){
      assert.equal(r.issue,'D301')
      assert.match(configFindings(r).join(),expected)
    }else{
      assert.equal(r.issue,'D000')
      assert.deepEqual(configFindings(r),[])
    }
  }
})

const references=[process.env.PRO3_CONNECTED,process.env.PRO3_PEER]
test('identical boot, DSP and MCU can pass backup yet fail the installation profile',
 {skip:!references.every(Boolean)},async()=>{
  const pair=references.map(f=>new Uint8Array(readFileSync(f)))
  for(const [values,ok] of [[[0,1,0],true],[[0,1,1],true],[[1,1,0],false],
      [[null,1,0],false],[[0,0,0],false],[[0,1,2],false]]){
    // Replace only the synthetic configuration in memory, never the input files.
    pair[0].set(area(11),0x7f0000)
    pair[1].set(area(33,values),0x7f0000)
    await verifySnapshot(pair,ORIGINAL)
    if(ok)await verifyHardware(pair,ORIGINAL)
    else await assert.rejects(verifyHardware(pair,ORIGINAL),/关键配置缺失/)
  }
})
