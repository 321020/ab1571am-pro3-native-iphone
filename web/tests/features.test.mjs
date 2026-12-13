import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {area} from './fixture-config.mjs'
import {newReport} from '../dist/diagnostic.mjs'
import {featureAdvice,reportFeatures} from '../dist/features.mjs'
import {inspectConfigPair,ORIGINAL,PATCHED,prepareRelease,backupBindings,sha256,UPGRADE,ROLLBACK,isIssuedRelease} from '../dist/firmware.mjs'
import {makeArchive,readArchive} from '../dist/archive.mjs'

// Synthetic records only. Extra values must not be serialized.
const group={FB01:'TEST-V1.00',FB17:'META_PRIVATE_17',FB18:'META_PRIVATE_18',
             FB07:'COMPANY-07',FB19:'GROUP-19',FB24:[42,23]}
const sameBase=(a=[0,1,1],b=a,props=group)=>[area(11,a,group),area(33,b,props)]
test('optional flags and incomplete information groups are advisory, not faults',async()=>{
  for(const [input,note] of [
    [sameBase([0,0,1]),/检测到近距离/],
    [sameBase([0,1,1]),/仍可能显示卡片/],
    [sameBase([0,2,1]),/连接状态/],
    [sameBase([0,0,0]),/未开启设备信息上报/],
    [sameBase([0,1,1],[0,0,0]),/两耳功能设置有差异/],
    [sameBase([null,1,1]),/不同的功能设置/],
    [sameBase([null,null,null]),/未能完整确认/],
    [sameBase([255,99,128]),/未能完整确认/],
    [sameBase([0,0,[1,2]]),/未能完整确认/],
    [sameBase([0,0,1],[0,0,1],{...group,FB19:null}),/未能完整确认/]
  ]){
    const log=newReport('zip')
    const observed=await log.areas(input)
    const r=log.snapshot()
    assert.equal(r.issue,'D000')
    assert.equal(r.web,14)
    assert.match(featureAdvice(observed),note)
    assert.equal(featureAdvice(observed),featureAdvice(reportFeatures(r)))
    assert.doesNotMatch(JSON.stringify(r),/META_PRIVATE|TEST-V1|COMPANY|GROUP-19|F33E|F33F/)
  }
})
test('presence mask counts validated active records only and never substitutes a default',async()=>{
  for(const [k,index] of [['FB01',1],['FB17',2],['FB18',3],['FB07',5],['FB19',6],['FB24',7]]){
    const missing={...group,[k]:null}
    const {info}=await inspectConfigPair(sameBase([0,0,1],[0,0,1],missing))
    assert.equal(info[0],'11111111')
    assert.equal(info[1],'11111111'.slice(0,index)+'0'+'11111111'.slice(index+1))
  }
  const badSize=await inspectConfigPair(sameBase([0,1,1],[0,1,1],{...group,FB24:[1,2,3]}))
  assert.equal(badSize.info[1],'11111110')
  const unobserved=newReport('live').snapshot(Error('no serial'))
  assert.deepEqual(unobserved.extra.info,['-','-'])
  assert.doesNotMatch(featureAdvice(),/已开启/)
})
test('safety failures take precedence over preferences',async()=>{
  const log=newReport('web')
  await log.areas([area(11,[null,null,null]),area(11,[0,0,1])])
  assert.equal(log.snapshot().issue,'D203')
  const corrupt=area(33,[0,0,1]);corrupt[45]^=1
  await assert.rejects(log.areas([area(11),corrupt]),/校验失败/)
  await assert.rejects(log.areas(sameBase([0,1,1],[0,0,1],{...group,FB02:'A3049'})),/型号/)
  const duplicate=area(33,[0,0,1],{fb03:2})
  await assert.rejects(log.areas([area(11),duplicate]),/配置记录重复/)
})
const {PRO3_CONNECTED,PRO3_PEER,PRO3_UPGRADE,PRO3_ROLLBACK}=process.env
test('both pinned releases and ZIP selection keep original settings byte-for-byte, even when missing',
 {skip:![PRO3_CONNECTED,PRO3_PEER,PRO3_UPGRADE,PRO3_ROLLBACK].every(Boolean)},async t=>{
   const up=readFileSync(PRO3_UPGRADE),down=readFileSync(PRO3_ROLLBACK)
   const downloads=t.mock.method(globalThis,'fetch',async (url,options)=>{
      assert.equal(options.method,'GET')
      const bytes=url.endsWith('pro3-apple-native.fota.bin')?up:down
      return {url,status:200,ok:true,headers:{get:()=>String(bytes.length)},arrayBuffer:async()=>Uint8Array.from(bytes).buffer}
   })
   for(const reverse of [false,true]){
      const target=reverse?'rollback':'upgrade'
      const images=[PRO3_CONNECTED,PRO3_PEER].map(f=>new Uint8Array(readFileSync(f)))
      if(reverse)for(const x of images)x.set(up.subarray(4096),0x1ca000)
      images[0].set(area(11,[null,0,null],group),0x7f0000)
      images[1].set(area(33,[1,2,1],group),0x7f0000)
      const originals=images.map(x=>x.slice(0x7f0000))
      const hash=reverse?PATCHED:ORIGINAL
      const src={version:'V310.1.865.11',hash,channel:0,state:[257,257],levels:[95,100]}
      const profile={model:'A3065',peer:Uint8Array.of(5,7),build:'verified',sdk:'verified',knownBuild:true,hardware:{boot:true,dsp:true}}
      const reference=await readArchive(await makeArchive(...images))
      assert.equal(reference.target,reverse?'upgrade':'rollback')
      const pkg=await prepareRelease(images,src,profile,target)
      assert.equal(await sha256(pkg),reverse?ROLLBACK:UPGRADE)
      assert.ok(isIssuedRelease(pkg,src,target))
      for(const [i,img] of images.entries())assert.deepEqual(img.subarray(0x7f0000),originals[i])
      const proofs=await backupBindings(images)
      const mirror=await prepareRelease(images,src,profile,target,{target,hash:reverse?ORIGINAL:PATCHED,proofs})
      assert.deepEqual(pkg,mirror)
      const n=downloads.mock.callCount()
      for(const pos of [0x3000,0x14000,0x1ca000,0x4b1000,0x7f0000+45]){
        images[1][pos]^=1
        await assert.rejects(prepareRelease(images,src,profile,target))
        images[1][pos]^=1
      }
      images[1].set(area(11,[0,0,1],group),0x7f0000)
      await assert.rejects(prepareRelease(images,src,profile,target),/识别记录/)
      assert.equal(downloads.mock.callCount(),n)
   }
 })
