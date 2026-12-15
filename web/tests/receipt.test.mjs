import assert from 'node:assert/strict'
import test from 'node:test'
import {receiptKey,parseReceipt,makeReceipt,matchReceipt,reserveReceipt,clearReceipt} from '../dist/receipt.mjs'

const bindings=['ab'.repeat(32),'cd'.repeat(32)]
const id='A3065-R1'
function mockStorage(){
  const values=new Map()
  return {getItem:k=>values.get(k)??null,setItem:(k,v)=>values.set(k,v),removeItem:k=>values.delete(k)}
}
test('reopening the browser accepts either ear order, never another pair or a changed target',async()=>{
  for(const target of ['popup','upgrade','rollback']){
    const store=mockStorage()
    const first=await makeReceipt(target,id,bindings)
    const second=await makeReceipt(target,id,bindings)
    assert.notEqual(first.proof,second.proof)
    reserveReceipt(store,first)
    const raw=store.getItem(receiptKey)
    assert.ok(bindings.every(v=>!raw.includes(v)))
    const r=parseReceipt(raw)
    assert.equal(r.target,target)
    await matchReceipt(r,id,[...bindings].reverse())
    await assert.rejects(matchReceipt(r,id,[bindings[0],'af'.repeat(32)]))
    await assert.rejects(matchReceipt(r,id,[bindings[1],bindings[1]]))
    await assert.rejects(matchReceipt(r,'A3065-unknown',bindings))
    await assert.rejects(matchReceipt({...r,target:target==='popup'?'upgrade':'popup'},id,bindings))
    assert.throws(()=>reserveReceipt(store,second))
    assert.throws(()=>clearReceipt(store,second))
    assert.equal(store.getItem(receiptKey),first.raw)
    clearReceipt(store,r)
    assert.equal(store.getItem(receiptKey),null)
  }
})
test('unreliable local storage or an unconfirmed marker cannot authorize another submission',async()=>{
  const r=await makeReceipt('popup',id,bindings)
  assert.throws(()=>reserveReceipt({getItem:()=>null,setItem:()=>{}},r))
  assert.throws(()=>reserveReceipt({getItem:()=>null,setItem:()=>{throw Error('quota')}},r))
  const store=mockStorage()
  for(const value of ['', 'v1:popup', 'broken', 'constructor', 'v2:any']){
    store.setItem(receiptKey,value)
    assert.throws(()=>parseReceipt(value))
    assert.throws(()=>reserveReceipt(store,r))
    assert.equal(store.getItem(receiptKey),value)
  }
  for(const target of ['upgrade','rollback','popup']){
    const old=parseReceipt(target)
    assert.ok(old.legacy)
    assert.equal(old.target,target)
    await assert.rejects(matchReceipt(old,id,bindings))
  }
  await assert.rejects(makeReceipt('popup',id,['0'.repeat(64),bindings[1]]))
  await assert.rejects(makeReceipt('popup',id,bindings.slice(0,1)))
})
