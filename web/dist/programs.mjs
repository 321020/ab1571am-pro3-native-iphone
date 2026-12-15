// Separate, optional support attachment. No arbitrary ranges, archive data,
// settings, calibration or unused/staging areas may enter the attachment.
import {sha256,checkLayout,MODEL} from './firmware.mjs'

const programURL='https://www.helious.xyz/pro3/api/firmware'
const regions=[
  ['boot',0x003000,0x013000],
  ['dsp', 0x014000,0x1ca000],
  ['mcu', 0x1ca000,0x408000]
]
const approved=new WeakMap()
const hash=/^[0-9a-f]{64}$/
const signature=r=>regions.map(([key])=>r.a[key]+r.b[key]).join('')

// Called only after successful readback or a verified local archive. Keep
// detached copies of the allowlisted program parts, never an 8 MiB view.
export async function capturePrograms(images,r){
  if(!['web','zip'].includes(r.source)||r.model!==MODEL||r.a.mcu!==r.b.mcu||
     !Array.isArray(images)||images.length!==2)return
  for(const image of images){
    if(!(image instanceof Uint8Array)||image.byteLength!==0x800000)return
    checkLayout(image)
  }
  const parts=[]
  for(const [key,start,end] of regions){
    for(const [i,ear] of [r.a,r.b].entries()){
      if(!hash.test(ear[key]))return
      const data=new Uint8Array(images[i].subarray(start,end))
      if(data.length!==end-start || ((data[0]===255||data[0]===0)&&data.every(v=>v===data[0])) ||
         await sha256(data)!==ear[key])return
      // Recheck BOTH copies independently before deduplicating this part.
      if(!i || r.a[key]!==r.b[key])parts.push(data)
    }
  }
  const block=new Blob(parts,{type:'application/octet-stream'})
  const expected=0x404000+(r.a.boot!==r.b.boot?0x10000:0)+(r.a.dsp!==r.b.dsp?0x1b6000:0)
  if(block.size!==expected)return
  const match=signature(r)
  return report=>{
    if(report.web===14&&report.zip&&report.binding==='distinct'&&report.model===MODEL&&report.source===r.source&&
       report.source!=='live'&&signature(report)===match)approved.set(report,{block,match})
  }
}
function item(report){
  const entry=approved.get(report)
  return entry&&entry.match===signature(report)&&report.zip&&report.model===MODEL?entry:null
}
export function programSize(report){return item(report)?.block.size??0}

// A second write-only request uses the same random incident secret. It is
// never sent until the server acknowledges the matching contact and consent.
export async function sendPrograms(report,ticket,stop){
  const entry=item(report)
  if(!entry||!/^[a-f0-9]{64}$/.test(ticket))throw Error('unavailable')
  const {block}=entry
  entry.digest??=await sha256(await block.arrayBuffer())
  const ctrl=new AbortController()
  const cancel=()=>ctrl.abort()
  stop?.throwIfAborted()
  stop?.addEventListener('abort',cancel,{once:true})
  const timer=setTimeout(cancel,20*60*1000)
  try{
    const response=await fetch(programURL,{
      method:'POST',headers:{'Content-Type':'application/octet-stream'},
      body:new Blob([ticket,block],{type:'application/octet-stream'}),
      credentials:'omit',redirect:'error',referrerPolicy:'no-referrer',cache:'no-store',
      signal:ctrl.signal
    })
    if(response.status!==201)throw Error('unconfirmed')
    const receipt=await response.json()
    if(receipt?.firmware!=='verified'||receipt.bytes!==block.size||receipt.sha256!==entry.digest)
      throw Error('incomplete')
    return receipt
  }finally{clearTimeout(timer);stop?.removeEventListener('abort',cancel)}
}
