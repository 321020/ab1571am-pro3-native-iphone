import {connect,authorizedPorts} from './serial.mjs'
import {liveBindings} from './reader.mjs'
import {inspectUpdate,downloadUpdate,stageUpdate,verifyUpdate} from './fota.mjs'
import {chooseUpdate,queryCatalog} from './updates.mjs'
import {sha256} from './firmware.mjs'
import {receiptKey} from './receipt.mjs'
import {mountFlow} from './flow.mjs'
import {mountSupport} from './support.mjs'
import {newReport} from './diagnostic.mjs'
import {forgetTransfer,retained} from './download.mjs'

const $=id=>document.getElementById(id)
const available=window.isSecureContext && window.top===window.self && !!navigator.serial?.requestPort &&
  !!crypto.subtle && (document.permissionsPolicy??document.featurePolicy)?.allowsFeature?.('serial')!==false
let log=newReport('web'),link,source,catalog,plan,offer,receipt,request,transaction,reconnect
let busy=false,writing=false,operation='',key={},wake,approved=false
const readReceipt=()=>localStorage.getItem(receiptKey)
const pending=()=>{try{return readReceipt()}catch{return 'unavailable'}}
receipt=pending()
const flow=mountFlow(log.r.platform,!!receipt)
const support=mountSupport(flow)
const validMarker=s=>/^ota1:[0-9a-f]{32}:(?:[0-9a-f]{64}|-)$/.test(s)
function step(name,title,detail='',action='',error=false) {
  operation=name
  $('result').hidden=false
  $('result').dataset.error=String(error)
  $('step').textContent=title
  $('detail').textContent=detail
  $('next').hidden=!action
  $('next').textContent=action
  $('progress').hidden=true
  $('cancel').hidden=!['download','available','prepared'].includes(name)
  $('cancel').textContent=name==='download'?'暂停下载':'取消'
}
function render(){
  const connected=!!link&&!link.closed
  $('badge').textContent=writing?'升级中':receipt?'待复核':connected?'已连接':busy?'连接中':'未连接'
  $('connect').disabled=busy||!available
  $('connect').hidden=connected
  $('connect').textContent=receipt?'重连并复核':busy?'正在连接…':'连接耳机'
  $('disconnect').hidden=!connected||busy
  $('device').hidden=!source
  $('next').disabled=busy
  $('maintenance').hidden=busy||!!connected||!!receipt&&validMarker(receipt)
  $('instruction').textContent=!available?'请用支持蓝牙串口的电脑或安卓 Chrome 连接。':
    receipt?'等待耳机重启，用当前浏览器重连原耳机。请勿重复升级。':
    connected?'升级时请保持双耳在仓外，勿切换应用。':'先通过系统蓝牙连接双耳，取出耳机并保持在附近。'
  if(source)for(const i of [0,1]){
    $('v'+i).textContent=source.device.versions[i]
    $('b'+i).textContent=source.device.levels[i]+'%'
  }
}
function close(){
  clearTimeout(reconnect)
  request?.abort()
  transaction?.stop()
  link?.close()
  forgetTransfer(key)
  key={}
  link=source=catalog=plan=offer=transaction=null
  approved=false
  if($('confirm').open)$('confirm').close()
}
function record(name){
  log.step(name)
  flow.record(name,'start',0,'-','popup')
}
function done(name){flow.record(name,'ok',100,'-','popup')}
function failed(error){
  const hadWrites=writing && !error?.noPagesSent
  const report=log.snapshot(error)
  const code=receipt?'D402':hadWrites?'D401':report.issue
  if(code==='D101'&&!hadWrites&&!receipt){
    flow.record('connect','cancel',0,code)
    close()
    step('idle','已取消连接','没有写入耳机。')
    return
  }
  flow.record(report.step,'fail',report.percent,code,'popup')
  const retry=!hadWrites&&!receipt&&!!link&&!link.closed&&['query','download'].includes(operation)
  const downloading=operation==='download'&&error.name==='DownloadError'
  if(!retry)close()
  const text=receipt?'请重新连接原耳机核对结果，不要重复提交。':
    hadWrites?'请保持耳机供电，切勿重复写入。':error.message||'请重新连接耳机。'
  step(retry?(downloading?'available':'connected'):'idle',
    receipt?'安装结果待复核':hadWrites?'升级已停止':'暂时无法完成操作',
    text,retry?(downloading?'重新下载':'重新查询'):'',true)
  try{support.show(report,{online:true,inlineOnly:true,pending:!!receipt,noPages:error?.noPagesSent})}catch{}
}
async function run(fn){
  if(busy)return
  busy=true
  support.clear()
  request=new AbortController()
  render()
  try{await fn(request.signal)}
  catch(e){failed(e)}
  finally{
    request=null
    busy=writing=false
    await wake?.release().catch(()=>{})
    wake=null
    render()
  }
}
function guard(){
  if(!link||link.closed||document.hidden||readReceipt()!==null||request?.signal.aborted)
    throw Error('页面或连接状态已变化，请检查上次操作。')
}
async function identity(nonce){
  // Used only to correlate the reboot receipt. Never selects a bundle or
  // authorizes a transfer. Some products do not expose separate records.
  try{
    const ids=await liveBindings(link,source.profile.peer)
    if(ids[0]!==ids[1])return await sha256(new TextEncoder().encode([nonce,...ids.sort()].join('|')))
  }catch{}
  return '-'
}
function open(reuse=false){
  if(busy||link)return
  clearTimeout(reconnect)
  receipt=pending()
  if(receipt!==null&&!validMarker(receipt)){
    step('idle','请先核对上次操作','旧版待复核记录请在备份与维护中处理。')
    return
  }
  log=newReport('web')
  log.r.target='popup'
  run(async signal=>{
    step('opening',receipt?'正在重连双耳':'正在连接耳机','请在蓝牙列表中选择自己的耳机。')
    record('connect')
    const current=await connect(e=>{
      if(current===link&&!busy){failed(e);render()}
    },signal,reuse,log.evidence)
    link=current
    done('connect')
    record('inspect')
    source=await inspectUpdate(link)
    log.profile(source.profile)
    log.device(source.device)
    done('inspect')
    if(receipt){
      record('reboot')
      const [,nonce,hash]=receipt.split(':')
      if(hash!=='-'&&await identity(nonce)!==hash)throw Error('请连接刚才的双耳复核。')
      verifyUpdate(source.device)
      if(signal.aborted||link.closed||readReceipt()!==receipt)throw Error('待复核记录变化。')
      localStorage.removeItem(receiptKey)
      if(readReceipt()!==null)throw Error('无法清除待复核记录。')
      receipt=null
      done('reboot')
      if(hash!=='-')done('complete')
      step('current',hash==='-'?'当前双耳已是弹窗版':'升级完成',
        (hash==='-'?'未能独立确认上次的设备身份。':'已复核双耳。')+'请将耳机放回充电仓合盖，待指示灯熄灭后取出，再靠近 iPhone。')
    }else{
      done('ready')
      step('connected','固件更新','查询适用于这副耳机的 iPhone 弹窗版。','查询更新')
    }
  })
}
async function query(signal){
  step('query','正在查询更新…')
  record('package')
  const timer=setTimeout(()=>request?.abort(),20000)
  try{catalog=await queryCatalog(signal)}finally{clearTimeout(timer)}
  if(link.closed)throw Error('连接已中断。')
  offer=chooseUpdate(catalog,source.profile,source.device)
  done('package')
  if(offer.status==='current')step('current','已是最新版本','双耳均已安装 '+offer.label+'，无需重复升级。')
  else if(offer.status!=='available')step('none','暂无适用更新','当前设备在更新目录中没有可用固件。')
  else step('available','发现新版本 · '+offer.label,offer.notes,'下载')
}
async function download(signal){
  if(navigator.connection?.type==='cellular'){
    step('available','请连接 Wi-Fi','切换网络后再点下载。','下载')
    return
  }
  step('download','正在下载更新…')
  record('download')
  try{
    plan=await downloadUpdate(link,catalog,source.device,{signal,key,progress:p=>{
      log.transferring(p)
      const n=Math.min(100,Math.floor(p.bytes*100/p.total))
      $('progress').hidden=false
      $('progress').value=n
      $('detail').textContent='已下载 '+n+'% · '+Math.floor(p.bytes/1024)+' / '+Math.floor(p.total/1024)+' KiB'
      flow.progress(n)
    }})
  }catch(e){
    if(!signal.aborted||link?.closed)throw e
    flow.record('download','pause')
    step('available','下载已暂停','保持当前连接，随时可继续。',retained(key)?'继续下载':'重新下载')
    return
  }
  if(signal.aborted||link.closed)throw Error('连接已中断。')
  done('download')
  done('prepared')
  step('prepared','下载完成 · '+offer.label,'固件已校验。请取出双耳，暂停播放和通话，保持亮屏。','开始升级')
}
async function install(){
  guard()
  const nonce=crypto.randomUUID().replaceAll('-','')
  const hash=await identity(nonce)
  guard()
  try{wake=await navigator.wakeLock?.request('screen')}catch{}
  guard()
  step('writing','正在升级双耳…','请保持连接，升级完成后耳机会自动重启。')
  log.r.mode=plan.reuse?'resume':plan.mode
  record('staging')
  writing=true
  let phase=''
  transaction=await stageUpdate(link,plan,(n,total,label)=>{
    log.progress(n,total)
    const p=n===total?'verify':label.includes('切换')?'switch':n<total/2?'first':'second'
    if(p!==phase){if(phase)done(phase);record(p);phase=p}
    const percent=Math.floor(n*100/total)
    $('step').textContent=label.replace(/^Active /,'')+' · '+percent+'%'
    $('progress').hidden=false
    $('progress').value=percent
    flow.progress(percent)
  },guard)
  if(phase)done(phase)
  done('staging')
  done('staged')
  guard()
  record('committing')
  step('committing','正在安装…','两耳已校验，请等待重启。')
  await transaction.commit(()=>{
    guard()
    const raw='ota1:'+nonce+':'+hash
    localStorage.setItem(receiptKey,raw)
    receipt=raw
    if(readReceipt()!==raw)throw Error('未能保存待复核记录。')
    record('sent')
  })
  done('committing')
  flow.record('sent','wait',100)
  const port=link.port
  close()
  step('pending','正在等待耳机重启','请等待双耳重新连接蓝牙。若未自动复核，请点击重连并复核。')
  reconnect=setTimeout(async()=>{
    const ports=await authorizedPorts().catch(()=>[])
    if(receipt&&!busy&&!link&&!document.hidden&&ports.length===1&&ports[0]===port)open(true)
  },10000)
}
$('connect').onclick=()=>open()
$('next').onclick=()=>{
  if(busy||!link||receipt)return
  if(operation==='connected')return run(query)
  if(operation==='available')return run(download)
  if(operation==='prepared'&&plan){
    approved=false
    flow.record('confirm')
    $('confirm').showModal()
  }
}
$('cancel').onclick=()=>{
  if(operation==='download')request?.abort()
  else if(!busy){
    forgetTransfer(key);key={}
    plan=offer=catalog=null
    flow.record('choose','cancel')
    step('connected','已取消更新','没有写入耳机。','查询更新')
  }
}
$('decline').onclick=()=>$('confirm').close()
$('confirm').onclose=()=>{if(!approved)flow.record('confirm','cancel')}
$('approve').onclick=()=>{
  if(busy||operation!=='prepared'||!plan||!$('confirm').open||approved)return
  approved=true
  $('confirm').close()
  flow.record('confirm','ok',100)
  run(install)
}
$('disconnect').onclick=()=>{
  if(busy)return
  flow.record('connect','cancel')
  close();support.clear()
  $('result').hidden=true
  render()
}
window.addEventListener('pagehide',()=>{flow.leave();close()})
window.addEventListener('beforeunload',e=>{if(writing){e.preventDefault();e.returnValue=true}})
if(receipt&&!validMarker(receipt))step('idle','上次安装尚未复核','请在备份与维护中核对原设备。')
render()
