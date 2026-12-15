import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {makeArchive,readArchive} from '../dist/archive.mjs'
import {targetForHash,releaseFor,POPUP_MCU,POPUP_PACKAGE,releaseURL,fetchRelease,sha256} from '../dist/firmware.mjs'
import {eligible,testedSource} from '../dist/fota.mjs'
import {canFastBackup} from '../dist/reader.mjs'
import {featureAdvice} from '../dist/features.mjs'
const profile={model:'A3065',peer:new Uint8Array([5,6]),knownBuild:true,sdk:'test',build:'verified',
  hardware:{boot:true,dsp:true}}
const current={hash:POPUP_MCU,channel:1,levels:[80,81],version:'V310.1.865.11',state:[257,257]}
test('web choices, default and all download pins match the iOS contract',()=>{
 const contract=JSON.parse(readFileSync(new URL('./firmware.contract.json',import.meta.url),'utf8'))
 const html=readFileSync(new URL('../dist/maintenance.html',import.meta.url),'utf8')
 const inputs=[...html.matchAll(/<input [^>]*name="target"[^>]*value="([^"]+)"[^>]*>/g)]
 assert.deepEqual(inputs.filter(([tag])=>/\bchecked\b/.test(tag)).map(([,key])=>key),[contract[0].target])
 assert.deepEqual(inputs.map(([,target])=>({
   target,url:releaseURL(target),file:releaseFor(target).packet,mcu:releaseFor(target).hash
 })),contract)
})
test('popup is identified by MCU digest, never by the shared version string',()=>{
 const variants=['popup','upgrade','rollback']
 assert.equal(new Set(variants.map(t=>releaseFor(t).packet)).size,3)
 for(const key of variants)assert.equal(targetForHash(releaseFor(key).hash),key)
 assert.equal(targetForHash('a'.repeat(64)),null)
 assert.equal(targetForHash(POPUP_PACKAGE),null)
 assert.throws(()=>releaseFor('constructor'))
 assert.throws(()=>eligible(current,'popup',profile),/无需重复/)
 assert.doesNotThrow(()=>eligible(current,'upgrade',profile))
 assert.doesNotThrow(()=>eligible(current,'rollback',profile))
 assert.equal(testedSource(current,profile),true)
 assert.equal(canFastBackup(profile,current),true)
 assert.equal(canFastBackup(profile,{...current,levels:[60,59]}),false)
 assert.equal(canFastBackup({...profile,hardware:{boot:true,dsp:false}},current),false)
 assert.throws(()=>eligible({...current,hash:releaseFor('upgrade').hash,levels:[59,89]},'popup',profile),/电量/)
})
test('advice describes runtime settings, limited evidence and missing groups',()=>{
 const example={flags:[['00','01','01'],['00','01','01']],info:['11111111','11111111']}
 assert.match(featureAdvice(example,'popup'),/运行时.*一副样机/)
 assert.match(featureAdvice({...example,info:['00000000','11111111']},'popup'),/未能确认/)
 assert.match(featureAdvice(example,'upgrade'),/可能不出现/)
})
const {PRO3_CONNECTED,PRO3_PEER,PRO3_POPUP,PRO3_UPGRADE}=process.env
test('popup ZIP identifies the right target and the native package cannot substitute for it',
 {skip:![PRO3_CONNECTED,PRO3_PEER,PRO3_POPUP,PRO3_UPGRADE].every(Boolean)},async t=>{
 const popup=readFileSync(PRO3_POPUP)
 assert.equal(await sha256(popup),POPUP_PACKAGE)
 assert.equal(await sha256(popup.subarray(4096)),POPUP_MCU)
 const ears=[PRO3_CONNECTED,PRO3_PEER].map(path=>{
  const image=new Uint8Array(readFileSync(path))
  image.set(popup.subarray(4096),0x1ca000)
  return image
 })
 const decoded=await readArchive(await makeArchive(...ears))
 assert.equal(decoded.target,'popup')
 assert.equal(decoded.hash,POPUP_MCU)
 let body=readFileSync(PRO3_UPGRADE)
 t.mock.method(globalThis,'fetch',async url=>{
  assert.equal(url,releaseURL('popup'))
  return {ok:true,status:200,url,headers:{get:k=>k==='content-length'?String(body.length):null},
          arrayBuffer:async()=>Uint8Array.from(body).buffer}
 })
 await assert.rejects(fetchRelease('popup'),/不符/)
 body=popup
 assert.deepEqual(Buffer.from(await fetchRelease('popup')),popup)
})
