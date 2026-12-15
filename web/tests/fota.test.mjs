import test from 'node:test'
import assert from 'node:assert/strict'
import {connect,SERVICE} from '../dist/serial.mjs'
import {stage,eligible,crc8,inspect,checkHardware} from '../dist/fota.mjs'
import {ORIGINAL,PATCHED,BOOT,DSP} from '../dist/firmware.mjs'
import {frame} from '../dist/reader.mjs'

test('boot and audio checks use both exact regions, reject wrong roles and report differing firmware',async()=>{
  for(const variant of ['normal','mismatched DSP','wrong role']) {
    const queries=[]
    const run=()=>checkHardware({async request(q,match) {
      const b=Buffer.from(q)
      assert.equal(b[0],5)
      assert.equal(b.readUInt16LE(4),0x431)
      const addr=b.readUInt32LE(8),len=b.readUInt32LE(12),role=b[7]
      queries.push([role,addr,len])
      const hash=addr===0x3000?BOOT:DSP
      const rep=frame(0x431,[0,...b.subarray(6),...Buffer.from(hash,'hex')])
      rep[1]=0x5d
      if(variant==='wrong role')rep[8]^=1
      if(variant==='mismatched DSP' && addr===0x14000 && role===1)rep[32]^=2
      assert.ok(match(rep))
      return rep
    }})
    if(variant==='wrong role') {await assert.rejects(run,/校验范围/); continue}
    const hw=await run()
    assert.equal(hw.boot,true)
    assert.equal(hw.dsp,variant==='normal')
    assert.deepEqual(hw.byEar[0],{boot:BOOT,dsp:DSP})
    assert.equal(hw.byEar[1].dsp===DSP,variant==='normal')
    const expected=[[0,0x3000,0x10000],[0,0x14000,0x1b6000],[1,0x3000,0x10000],[1,0x14000,0x1b6000]]
    if(variant!=='normal')expected.push(expected[3])
    assert.deepEqual(queries,expected)
  }
})

test('cancelled picker ignores a late service grant and never opens the device',async()=>{
  const old = Object.getOwnPropertyDescriptor(navigator,'serial')
  const ctrl = new AbortController()
  let grant, opened=false
  try {
    Object.defineProperty(navigator,'serial',{configurable:true,value:{
      requestPort:()=>new Promise(resolve=>{grant=resolve})
    }})
    const p=connect(()=>{},ctrl.signal)
    ctrl.abort()
    await assert.rejects(p,/取消/)
    grant({getInfo:()=>({bluetoothServiceClassId:SERVICE}),open:async()=>{opened=true}})
    await new Promise(setImmediate)
    assert.equal(opened,false)
  } finally { if(old) Object.defineProperty(navigator,'serial',old); else delete navigator.serial }
})
test('custom Bluetooth service only, no fallback to arbitrary serial ports',async()=>{
  const old = Object.getOwnPropertyDescriptor(navigator,'serial')
  let opened=false
  try {
    Object.defineProperty(navigator,'serial',{configurable:true,value:{requestPort:async opts=>{
      assert.deepEqual(opts,{filters:[{bluetoothServiceClassId:SERVICE}],allowedBluetoothServiceClassIds:[SERVICE]})
      return {getInfo:()=>({bluetoothServiceClassId:'wrong'}),open:()=>{opened=true}}
    }}})
    await assert.rejects(connect(()=>{}),/服务/)
    assert.equal(opened,false)
  } finally { if (old) Object.defineProperty(navigator,'serial',old); else delete navigator.serial }
})
test('the same version number does not authorize either direction',()=>{
  const clean={levels:[60,60],state:[65535,65535],hash:ORIGINAL}
  eligible(clean,'upgrade')
  assert.throws(()=>eligible(clean,'rollback'))
  eligible({...clean,state:[257,257]},'upgrade')
  for (const change of [{levels:[60,59]},{state:[785,785]},{state:[65535,257]},{state:[784,784]},{hash:PATCHED},{hash:'0'.repeat(64)}])
    assert.throws(()=>eligible({...clean,...change},'upgrade'))
  eligible({...clean,hash:PATCHED,state:[257,257]},'rollback')
  assert.throws(()=>eligible({...clean,hash:PATCHED,state:[257,785]},'rollback'))
})
test('unknown image cannot start an update or even issue a query',async()=>{
  let sent=0
  const link={request(){sent++}}
  await assert.rejects(stage(link,'upgrade',new Uint8Array(0x23f000),{},()=>{}),/固件包校验失败/)
  assert.equal(sent,0)
  assert.equal(crc8(Uint8Array.from({length:256},(_,i)=>i)),169)
})
test('inspection is read only and checks both hash scopes, roles and partition sizes',async()=>{
  async function simulate(change) {
    const ids=[]
    const result=await inspect({async request(q,match){
      const id=q[4]+(q[5]<<8)
      ids.push(id)
      const data={
        0xcd4:[0], 0xcd6:[q[6],65],
        0x1c07:[q[6],13,...Buffer.from('V310.1.865.11')],0x1c12:[255,255,255,255],
        0x1c14:[0,...Array(2).fill([0,0,16,75,0,0,224,51,0]).flat()],
        0x431:[...q.slice(6),...Buffer.from(ORIGINAL,'hex')]
      }[id]
      assert.ok(data)
      const response=frame(id,[0,...data])
      response[1]=id===0xcd4?0x5b:0x5d
      change?.(id,response)
      assert.ok(match(response))
      return response
    }})
    assert.deepEqual(ids,[0xcd4,0xcd6,0xcd6,0x1c07,0x1c07,0x1c12,0x1c14,0x431,0x431])
    return result
  }
  assert.equal((await simulate()).hash,ORIGINAL)
  for (const [id,byte] of [[0x1c14,24],[0x431,8],[0x431,9],[0x431,17],[0x1c07,9],[0xcd6,7],[0xcd4,6]]) {
    await assert.rejects(simulate((cmd,r)=>{if(cmd===id)r[byte]=0xbe}))
  }
})
