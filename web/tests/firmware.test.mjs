import test from 'node:test'
import assert from 'node:assert/strict'
import {readFile} from 'node:fs/promises'
import {ORIGINAL,PATCHED,UPGRADE,ROLLBACK,fetchRelease,sha256,prepareRelease,verifyHardware,isIssuedRelease,releaseURL,checkStagedSnapshot} from '../dist/firmware.mjs'

test('public client contains no byte patcher or package assembler',async()=>{
  for(const name of ['firmware','fota','archive','reader','app']){
    const source=await readFile(new URL('../dist/'+name+'.mjs',import.meta.url),'utf8')
    assert.doesNotMatch(source,/buildFirmware|0x99b1a|PATCH_OFFSET|function pack\(/i)
  }
})
test('only three exact HTTPS release locations are valid',()=>{
  assert.equal(releaseURL('popup'),'https://www.helious.xyz/pro3/packages/pro3-apple-popup.fota.bin')
  assert.throws(()=>releaseURL('other'))
  assert.throws(()=>releaseURL('__proto__'))
  assert.equal(releaseURL('upgrade'),'https://www.helious.xyz/pro3/packages/pro3-apple-native.fota.bin')
  assert.equal(releaseURL('rollback'),'https://www.helious.xyz/pro3/packages/pro3-original-rollback.fota.bin')
})
test('malformed responses, redirect, network failure and wrong hashes fail closed',async t=>{
  for (const fault of ['redirect','partial','sha','length','network']) {
    const mock=t.mock.method(globalThis,'fetch',async(url,init)=>{
      assert.equal(init.credentials,'omit')
      assert.equal(init.method,'GET')
      assert.equal(init.redirect,'error')
      assert.equal(init.body,undefined)
      if(fault==='network')throw new Error('local request setup failure')
      return {url:fault==='redirect'?url+'x':url,ok:true,status:fault==='partial'?206:200,
        headers:{get:()=>fault==='length'?'10':'2355200'},arrayBuffer:async()=>new ArrayBuffer(2355200)}
    })
    await assert.rejects(fetchRelease('upgrade'),/成品包/)
    assert.equal(mock.mock.callCount(),1)
    mock.mock.restore()
  }
})

const files=[process.env.PRO3_CONNECTED,process.env.PRO3_PEER]
const resources=[process.env.PRO3_UPGRADE,process.env.PRO3_ROLLBACK]
const enabled=files.every(Boolean)&&resources.every(Boolean)
const profile={model:'A3065',build:'example',peer:new Uint8Array([5,6]),sdk:'example'}
const source={levels:[95,91],version:'V310.1.865.11',hash:ORIGINAL,channel:1,state:[65535,65535]}
test('approved release data is copied unchanged from the HTTP response, in both directions',{skip:!enabled},async t=>{
  const images=await Promise.all(files.map(async f=>new Uint8Array(await readFile(f))))
  const [native,rollback]=await Promise.all(resources.map(f=>readFile(f)))
  const before=await Promise.all(images.map(sha256))
  const mock=t.mock.method(globalThis,'fetch',async(url,init)=>{
    const data=url===releaseURL('upgrade')?native:rollback
    assert.equal(init.body,undefined)
    return {url,ok:true,status:200,headers:{get:()=>String(data.length)},arrayBuffer:async()=>Uint8Array.from(data).buffer}
  })
  const up=await prepareRelease(images,source,profile,'upgrade')
  assert.deepEqual(Buffer.from(up),native)
  assert.equal(await sha256(up),UPGRADE)
  assert.equal(await sha256(up.slice(4096)),PATCHED)
  assert.equal(isIssuedRelease(up,source,'upgrade'),true)
  assert.equal(isIssuedRelease(up,{...source},'upgrade'),false)
  assert.equal(isIssuedRelease(up.slice(),source,'upgrade'),false)
  assert.deepEqual(await Promise.all(images.map(sha256)),before)
  const modified=images.map(x=>{const b=x.slice();b.set(native.subarray(4096),0x1ca000);return b})
  const down=await prepareRelease(modified,{...source,hash:PATCHED},profile,'rollback')
  assert.equal(await sha256(down),ROLLBACK)
  assert.deepEqual(Buffer.from(down),rollback)
  assert.equal(await sha256(down.slice(4096)),ORIGINAL)
  assert.equal(mock.mock.callCount(),2)
  await assert.rejects(prepareRelease(images,source,{...profile,model:'A3049'},'upgrade'))
  await assert.rejects(prepareRelease(images,source,profile,'rollback'))
  await assert.rejects(prepareRelease(images,{...source,levels:[100,3]},profile,'upgrade'))
  assert.equal(mock.mock.callCount(),2)
  for(const offset of [0xf0+20,0x3000,0x14000,0x1ca001,0x7f0000]){
    images[1][offset]^=1
    await assert.rejects(verifyHardware(images,source.hash))
    images[1][offset]^=1
  }
  // Only accept both completely blank or both entirely equal to the chosen package.
  assert.equal(await checkStagedSnapshot(images,'upgrade'),false)
  images[0].set(up,0x4b1000)
  await assert.rejects(checkStagedSnapshot(images,'upgrade'))
  images[1].set(up,0x4b1000)
  assert.equal(await checkStagedSnapshot(images,'upgrade'),true)
  await assert.rejects(checkStagedSnapshot(images,'rollback'))
  images[1][0x4b1000+333]^=1
  await assert.rejects(checkStagedSnapshot(images,'upgrade'))
})
