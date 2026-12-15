// Never persist the ZIP, raw identifiers, per-ear hashes or a reusable ID.
import {programCatalog,releaseFor,sha256,validDigest} from './firmware.mjs'
import {fault} from './evidence.mjs'
export const receiptKey='pro3-awaiting-verification'
const stop=message=>{throw fault(new Error(message),'review')}

export function parseReceipt(raw) {
  if(raw===null)return null
  if(['popup','upgrade','rollback'].includes(raw))return {raw,target:raw,legacy:true}
  const match=/^v1:(popup|upgrade|rollback):([a-f0-9]{32}):([a-f0-9]{64})$/.exec(raw)
  if(!match)stop('本机待复核记录损坏，请勿重复安装。')
  return {raw,target:match[1],nonce:match[2],proof:match[3],legacy:false}
}

async function proof(target,profileID,nonce,bindings) {
  if(!programCatalog.some(p=>p.id===profileID) || !Array.isArray(bindings) ||
      bindings.length!==2 || !validDigest(bindings[0]) || !validDigest(bindings[1]) ||
      bindings[0]===bindings[1])stop('无法确认本次安装的两只耳机。')
  const payload=['Pro3/review/v1',nonce,target,releaseFor(target).hash,profileID,...[...bindings].sort()]
  return sha256(new TextEncoder().encode(JSON.stringify(payload)))
}

export async function makeReceipt(target,profileID,bindings) {
  const nonce=Array.from(crypto.getRandomValues(new Uint8Array(16)),n=>n.toString(16).padStart(2,'0')).join('')
  return parseReceipt(['v1',target,nonce,await proof(target,profileID,nonce,bindings)].join(':'))
}

export async function matchReceipt(receipt,profileID,bindings) {
  if(!receipt || receipt.legacy || await proof(receipt.target,profileID,receipt.nonce,bindings)!==receipt.proof)
    stop('这副耳机与上次提交安装的双耳不符。请连接原设备复核。')
}

// No await between reserving the record and dispatching the single commit.
export function reserveReceipt(storage,receipt) {
  if(storage.getItem(receiptKey)!==null || !receipt || parseReceipt(receipt.raw)?.legacy!==false)
    stop('已有待复核的安装，未再次提交。')
  storage.setItem(receiptKey,receipt.raw)
  if(storage.getItem(receiptKey)!==receipt.raw)stop('无法核对本机安装记录，未提交。')
}

export function clearReceipt(storage,receipt) {
  if(!receipt || storage.getItem(receiptKey)!==receipt.raw)stop('待复核记录发生变化，请重新打开页面核对。')
  storage.removeItem(receiptKey)
  if(storage.getItem(receiptKey)!==null)stop('无法清除待复核记录，请勿重复安装。')
}
