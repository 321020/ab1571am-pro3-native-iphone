import {readDiagnosticArchive} from './archive.mjs'
import {identifyModel,readDiagnosticRegions} from './reader.mjs'
import {connect} from './serial.mjs'
import {inspect,checkHardware,backupEligible} from './fota.mjs'
import {newReport} from './diagnostic.mjs'
import {featureAdvice,reportFeatures} from './features.mjs'
import {mountSupport} from './support.mjs'
import {programProfile,describeProgramDifferences} from './firmware.mjs'

const $=id=>document.getElementById(id)
const ui=mountSupport()
const available=window.top===window.self && window.isSecureContext && !!navigator.serial?.requestPort &&
  (document.permissionsPolicy??document.featurePolicy)?.allowsFeature?.('serial')!==false
let busy=false, link, abort
if(!available)$('liveHint').textContent='当前浏览器未开放蓝牙串口。请改用电脑 Chrome 或安卓版 Chrome 138 以上，也可以直接检查 ZIP。'
function text(s){$('checkStatus').textContent=s}
function begin(source){
  busy=true
  ui.clear()
  $('choose').disabled=$('inspect').disabled=true
  $('stop').hidden=source!=='live'
  $('meter').hidden=source!=='live'
  $('meter').value=0
  return newReport(source)
}
function finish(){
  link?.close()
  link=abort=null
  $('meter').hidden=$('stop').hidden=true
  busy=false
  $('choose').disabled=$('inspect').disabled=false
}
function result(report,differences=''){
  const row=programProfile([report.a,report.b])
  text(report.issue==='D112'&&differences?differences+'。无法确认兼容性，仅可备份。':
    report.issue==='D000'?'只读检查完成，未写入耳机。'+(row?row.id+' 双耳匹配。':'')+featureAdvice(reportFeatures(report))+'功能设置仅供参考，安装前仍会复核双耳。':
    report.issue==='D101'?'未选择耳机。':'已停止检查，未写入耳机。')
  ui.show(report)
  $('diagnosis').scrollIntoView?.({block:'nearest'})
}

$('choose').onclick=()=>{if(!busy)$('file').click()}
$('file').onchange=async()=>{
  const file=$('file').files?.[0]
  $('file').value=''
  if(!file||busy)return
  const log=begin('zip')
  log.step('offline')
  text('正在本机核对 ZIP 目录、文件和双耳校验值…')
  try {
    const {images,fast}=await readDiagnosticArchive(file)
    log.r.mode=fast?'fast':'full'
    log.step('config')
    await log.archive(images)
    log.progress(1,1)
    const report=log.snapshot()
    result(report,report.issue==='D112'?await describeProgramDifferences(images):'')
  } catch(e) {
    result(log.snapshot(e))
  } finally {finish()}
}

// A separate allowlist at the transport boundary. Only diagnostic requests
// and relay envelopes for explicitly permitted, fixed read ranges may pass.
function onlyReads(base){
  const word=(b,i)=>b[i]|(b[i+1]<<8)
  const dword=(b,i)=>(word(b,i)|word(b,i+2)<<16)>>>0
  function allowed(b,other=false){
    if(b.length<6||b[0]!==5||b[1]!==0x5a||word(b,2)+4!==b.length)return false
    const cmd=word(b,4)
    if(cmd===0xd01)return !other && b[6]===5 && allowed(b.subarray(8),true)
    if(cmd===0x301||cmd===0x1e08)return b.length===6
    if(cmd===0xa00)return b.length===10 && word(b,6)===0xfb02 && word(b,8)===1000
    if(cmd===0x403) {
      const pos=dword(b,8)-0x8000000
      return b.length===12 && word(b,6)===256 && pos%256===0 &&
        ((pos>=0 && pos<768)||(pos>=0x7ef000 && pos<0x800000))
    }
    if(other)return false
    if([0xd00,0xcd4,0x1c12].includes(cmd))return b.length===6
    if(cmd===0xcd6||cmd===0x1c07)return b.length===7 && b[6]<=1
    if(cmd===0x1c14)return b.length===7 && b[6]===0
    if(cmd===0x431)return b.length===16 && b[6]===0 && b[7]<=1 &&
      [[0x3000,0x10000],[0x14000,0x1b6000],[0x1ca000,0x23e000],[0x7ef000,0x11000]]
        .some(([a,n])=>a===dword(b,8)&&n===dword(b,12))
    return false
  }
  return {evidence:base.evidence,request(q,m,t){
    if(!allowed(q))throw new Error('排障请求超出只读范围。')
    return base.request(q,m,t)
  }}
}

$('stop').onclick=()=>{abort?.abort();link?.close()}
window.addEventListener('pagehide',()=>{abort?.abort();link?.close()})
$('inspect').onclick=async()=>{
  if(busy)return
  const log=begin('live')
  abort=new AbortController()
  try{
    log.step('connect')
    if(!available){result(log.snapshot(null,'D100'));return}
    let pending=false
    try {pending=!!localStorage.getItem('pro3-awaiting-verification')}catch{}
    if(pending){log.step('reboot');result(log.snapshot(null,'D402'));return}
    text('在系统列表选择自己的耳机…')
    link=await connect(()=>{},abort.signal,false,log.evidence)
    const safe=onlyReads(link)
    log.step('model')
    text('核对双耳型号和构建…')
    const profile=await identifyModel(safe)
    log.profile(profile)
    log.step('inspect')
    const before=await inspect(safe,{readOnly:true})
    log.device(before)
    backupEligible(before)
    log.step('hardware')
    await checkHardware(safe,log.region)
    log.step('config')
    const pair=await readDiagnosticRegions(safe,profile,(i,f)=>{
      log.progress(i+f,2)
      $('meter').value=log.r.percent
      text('正在核对'+(i?'另一耳':'连接耳')+'配置 · '+log.r.percent+'%')
    })
    try{
      const after=await inspect(safe,{readOnly:true})
      if(before.channel!==after.channel || before.hash!==after.hash || before.version!==after.version ||
         before.state.join(',')!==after.state.join(','))throw new Error('双耳连接角色或程序已变化。')
      await log.areas(pair)
    }finally {for(const area of pair)area.fill(0)}
    if(abort.signal.aborted || link.closed)throw new Error('连接中断。')
    result(log.snapshot())
  }catch(e){
    if(abort.signal.aborted)text('已停止检查。')
    else result(log.snapshot(e))
  }finally{finish()}
}
