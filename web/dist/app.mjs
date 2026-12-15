import {connect,authorizedPorts} from './serial.mjs'
import {identifyModel, backup, fastBackup, canFastBackup, pairSamples, matchPair,checkBindings,liveBindings} from './reader.mjs'
import {receiptKey as key,parseReceipt,makeReceipt,reserveReceipt,matchReceipt,clearReceipt} from './receipt.mjs'
import {targetForHash,releaseFor,POPUP_PACKAGE,UPGRADE,ROLLBACK,prepareRelease,verifySnapshot,checkStagedSnapshot,backupBindings,isIssuedRelease} from './firmware.mjs'
import {inspect, eligible, backupEligible, supportsPackage, testedSource, stage,checkHardware,allowsActive} from './fota.mjs'
import {makeArchive,readArchive} from './archive.mjs'
import {attachGuide} from './guide.mjs'
import {newReport} from './diagnostic.mjs'
import {retained,forgetTransfer,packageSize} from './download.mjs'
import {featureAdvice} from './features.mjs'
import {fault} from './evidence.mjs'
import {mountSupport,userMessage} from './support.mjs'
import {mountFlow} from './flow.mjs'
import {describeProgramDifferences} from './firmware.mjs'

const $ = id => document.getElementById(id)
const radios = [...document.querySelectorAll('[name=target]')]
const bar = document.querySelector('progress')
const names = {popup:'iPhone 原生控制弹窗版',upgrade:'iPhone 原生控制版',rollback:'原版固件'}
const available = window.isSecureContext && window.top === window.self &&
  !!navigator.serial?.requestPort && !!crypto.subtle &&
  (document.permissionsPolicy ?? document.featurePolicy)?.allowsFeature?.('serial') !== false
let phase='idle', choice='popup', link, peer, device, image, zip, samples, transaction
let profile, authorized=false, snapshots, packageIssue='', restoreFrom=null
let pending, oldPair, wake, readController, saved=false, operation='', busy=false, resumeStaged=false
let receipt, legacyBindings, receiptError=false
let timer, timing, confirmedPlan, liveFeatures
let transferKey={}, downloadJob, downloadPending=false
let log=newReport('web')
// Reporting never controls device eligibility, retries, timing or commit.
function diagnose(err,code) {
  try {
    const snapshot=log.snapshot(err,code)
    flow.record(snapshot.step==='start'?'connect':snapshot.step,snapshot.issue==='D101'?'cancel':'fail',
      snapshot.percent,snapshot.issue,snapshot.target)
    support.show(snapshot,{pending:!!pending,noPages:err?.noPagesSent===true})
    if($('diagnosis')?.scrollIntoView) $('diagnosis').scrollIntoView({block:'nearest'})
  } catch { /* Keep the original failure and backup controls usable. */ }
}
try {
  const marker=localStorage.getItem(key)
  if(marker?.startsWith('ota1:'))location.replace('./')
  receipt=parseReceipt(marker)
  if(receipt)pending=choice=receipt.target
} catch { receiptError=true }
const flow=mountFlow(log.r.platform,!!pending)
const support=mountSupport(flow)
$('pHash').textContent=POPUP_PACKAGE
$('uHash').textContent=UPGRADE
$('rHash').textContent=ROLLBACK
const openGuide=attachGuide($('guide'))
for (const button of document.querySelectorAll('[data-dialog]')) {
  button.onclick=()=>{
    const id=button.dataset.dialog
    $(id).showModal()
    if(id==='guide' && !$('walkthrough').closest('.tutorial').hidden) openGuide?.()
  }
}
for (const modal of document.querySelectorAll('dialog:not(#confirm):not(#failureDialog)')) {
  const close=document.createElement('button')
  close.className='close'
  close.setAttribute('aria-label','关闭')
  close.innerHTML='<svg aria-hidden="true"><use href="#cross"/></svg>'
  close.onclick=()=>modal.close()
  modal.append(close)
  modal.addEventListener('click',e=>{
    const r=modal.getBoundingClientRect()
    if(e.target===modal && (e.clientX<r.left || e.clientX>r.right || e.clientY<r.top || e.clientY>r.bottom)) modal.close()
  })
}
$('copyLink').onclick=async()=>{
  try {
    await navigator.clipboard.writeText(location.origin+location.pathname)
    $('copyLink').textContent='链接已复制'
  } catch { $('copyLink').textContent=location.origin+location.pathname }
}

function show(text='',kind='') {
  $('notice').hidden=!text
  $('notice').className=kind
  $('notice').textContent=text
}
function details(title,description,action='') {
  $('step').textContent=title
  $('detail').textContent=description
  $('next').textContent=action
  $('next').hidden=!action
}
function clearDownload(){
  if(downloadJob){
    const running=downloadJob
    downloadJob=null
    running.controller.abort()
    clearInterval(running.timer)
    $('elapsed').hidden=true
  }
  forgetTransfer(transferKey)
  transferKey={}
  downloadPending=false
}
function transferDisplay(job) {
  if(job!==downloadJob||phase!=='downloading'||!job.last)return
  const s=job.last
  const now=performance.now()
  const check=s.phase==='checking'
  const pct=Math.min(99,Math.floor(100*s.bytes/packageSize))
  const gap=Math.floor((now-job.lastByte)/1000)
  const second=Math.max(0,Math.floor((now-job.start)/1000))
  const speed=second<1||!s.received||gap>=5?'':(s.received/1024/second).toFixed(1)+' KiB/s'
  const wait=s.phase==='retrying'
  const title=check?'正在核对固件完整性':wait?'下载中断，准备重试':s.phase==='resuming'?'正在恢复下载':'正在下载固件'
  const summary=check?title:title+' · '+pct+'%'
  if($('step').textContent!==summary)$('step').textContent=summary
  const status=wait?'将在 '+Math.max(1,Math.ceil((job.retryAt-now)/1000))+' 秒后自动重试（'+s.attempt+'/3）':
    check?'正在核对整包与主控校验值。通过前不会写入耳机。':
    gap>=5?'已等待数据 '+gap+' 秒。连续 3 分钟没有新数据时尝试续传。':
    s.phase==='restart'?'服务器返回完整文件，已从头下载，无需重做备份。':
    '双耳备份已完成。请保持连接，下载期间不会写入耳机。'
  if($('detail').textContent!==status)$('detail').textContent=status
  const size=b=>(b/1000000).toFixed(2)
  $('elapsed').hidden=false
  $('elapsed').textContent=[size(s.bytes)+' / '+size(s.total)+' MB',speed,
    '已用 '+Math.floor(second/60)+':'+String(second%60).padStart(2,'0')].filter(Boolean).join(' · ')
  bar.value=pct
  $('pauseDownload').disabled=check || job.paused
}
function startDownload(job) {
  if(job!==downloadJob||readController?.signal.aborted||!link||link.closed)throw new Error('连接已失效。')
  stopTime()
  phase='downloading'
  job.start=job.lastByte=performance.now()
  log.step('download')
  flow.record('download','start',0,'-',choice)
  log.r.percent=0
  render()
  bar.value=0
  $('pauseDownload').disabled=false
  job.timer=setInterval(()=>transferDisplay(job),1000)
}
function transferProgress(job,s) {
  if(job!==downloadJob)return
  const now=performance.now()
  if(s.phase==='reading'||s.phase==='connecting'||s.phase==='resuming')job.lastByte=now
  if(s.phase==='retrying')job.retryAt=now+s.retryMs
  job.last=s
  log.transferring(s)
  flow.progress(log.r.percent)
  transferDisplay(job)
}
$('pauseDownload').onclick=()=>{
  if(!downloadJob||phase!=='downloading'||$('pauseDownload').disabled)return
  downloadJob.paused=true
  $('pauseDownload').disabled=true
  downloadJob.controller.abort()
}
function drawTime() {
  if(!timing) return
  const now=performance.now()
  const secs=Math.floor((now-timing.start)/1000)
  const units=n=>String(n).padStart(2,'0')
  let text=timing.name+'已用 '+units(Math.floor(secs/60))+':'+units(secs%60)
  const {earStart,last,remaining}=timing
  if(remaining>0 && now-last<6000 && now-earStart>=12000) {
    text+=' · 本耳传输预计剩余'+(remaining<60?'不到 1 分钟':'约 '+Math.ceil(remaining/60)+' 分钟')
  }
  $('elapsed').textContent=text
}
function startTime(step) {
  const backup=step==='backup', quick=backup && useFastBackup()
  timing={start:performance.now(),name:backup?'双耳备份':resumeStaged?'暂存复核':'双耳写入',
    // The fast path advances by hash-confirmed regions, not uniform pages.
    linear:backup?!quick:!resumeStaged}
  $('elapsed').hidden=false
  drawTime()
  timer=setInterval(drawTime,1000)
}
function stopTime() {
  if(timer!==undefined) clearInterval(timer)
  timing=timer=undefined
  $('elapsed').hidden=true
}
function update(done,total,label) {
  log.progress(done,total)
  if(phase==='staging'){
    const step=label.includes('切换')?'switch':label.includes('正在核对双耳')?'verify':
      label.includes('第二耳')?'second':label.includes('第一耳')?'first':null
    if(step && step!==log.r.step){
      if(['first','switch','second','verify'].includes(log.r.step))flow.record(log.r.step,'ok',100)
      log.step(step)
      flow.record(step)
    }
  }
  const pct=Math.floor(100*done/total)
  flow.progress(pct)
  bar.value=pct
  $('step').textContent=label.replace(/^Active /,'')+' · '+pct+'%'
  if(timing?.linear) {
    const now=performance.now(), half=total/2
    // Estimate each ear independently. Reset at the switch and at final verification.
    if(done===0 || done===half || done===total || timing.label!==label) {
      Object.assign(timing,{earStart:now,base:done,label,remaining:0})
      drawTime()
    } else if(done>timing.base) {
      const end=done<=half?half:total
      timing.last=now
      timing.remaining=(now-timing.earStart)/1000*(end-done)/(done-timing.base)
    }
  }
}
function useFastBackup() {
  return !packageIssue && canFastBackup(profile,device)
}
// Choose exactly once before the user confirms. Never retry a transfer in
// another mode. A complete staged pair needs verification only, no page writes.
function transferMode() {
  if (!device || !profile || !image || packageIssue || !isIssuedRelease(image,device,choice,resumeStaged)) return null
  if (resumeStaged) return 'background'
  if (allowsActive(image,device,choice)) return 'active'
  if (!testedSource(device,profile) && supportsPackage(device,profile)) return 'background'
  return null
}
function planIsCurrent() {
  return confirmedPlan && confirmedPlan.mode===transferMode() &&
    confirmedPlan.image===image && confirmedPlan.device===device && confirmedPlan.link===link &&
    confirmedPlan.target===choice && confirmedPlan.resume===resumeStaged
}
function render() {
  const inspecting=phase==='inspect', connected=!!device, writing=['staging','staged','committing'].includes(phase)
  const held=phase==='archived' && !!zip && !!packageIssue && !link
  const locked=busy || writing || !!pending || phase==='prepared' || phase==='stopped' || held
  // Only ever describe the current verified pair. A reference ZIP does not
  // determine this device's settings or whether staging is allowed.
  const note=$('featureNote')
  if(note){
    note.hidden=phase!=='prepared'||!connected||busy||!image||!['upgrade','popup'].includes(choice)
    $('featureText').textContent=note.hidden?'':featureAdvice(liveFeatures,choice)
  }
  const helpVideo=$('walkthrough')
  if(helpVideo?.pause) {
    const avoidPlayback=busy || writing || !helpVideo.dataset.ready
    helpVideo.closest('.tutorial').hidden=avoidPlayback
    if(avoidPlayback) helpVideo.pause()
  }
  $('badge').textContent=inspecting?'检查中':writing?'更新中':connected?'已连接':pending?'待复核':'未连接'
  $('badge').className='badge '+(busy?'live':connected?'ok':'')
  $('title').textContent=inspecting?'正在检查双耳':pending?'重连你的 Pro 3':connected?'Pro 3':'连接你的 Pro 3'
  $('instruction').textContent=inspecting?'请在系统列表中选择自己的耳机。检查期间不会写入固件。':
    pending?'请等待双耳重启并重新连接当前设备，再授权网页读取实际固件。':
    connected?('当前为'+(names[targetForHash(device.hash)]||'其他版本')+'。连接耳 '+device.levels[0]+'%，另一耳 '+device.levels[1]+'%。'):
    available?'先在电脑或安卓手机上用蓝牙连接双耳，网页将只读检查型号、版本和电量。':
    '当前浏览器无法访问蓝牙串口。请使用桌面 Chrome 或安卓 Chrome 138 及以上版本。'
  $('reuse').hidden=!available || !authorized || busy || connected || phase==='stopped'
  $('reuse').textContent=pending?'复核已授权耳机':'连接已授权耳机'
  $('pickArchive').disabled=busy || writing || receiptError || (!!pending && !receipt?.legacy) || phase==='stopped' || held
  $('restoreBox').hidden=writing || held
  $('duration').hidden=!!pending || busy || writing || !!zip || phase==='stopped'
  $('durationLabel').textContent='快速刷写约 10–15 分钟'
  $('durationInfo').textContent='选好固件后，网页会先备份双耳，再请你确认写入和安装。总用时还会受到网络下载速度和蓝牙连接影响。'
  $('preflight').hidden=!connected
  const compatible=connected && supportsPackage(device,profile) && !packageIssue && !receiptError
  if(connected) {
    $('model').textContent=profile.model+' · AB157x'
    $('version').textContent=device.version
    $('build').textContent=profile.build
    $('hardware').textContent=profile.hardware.profileID ? profile.hardware.profileID+' · 双耳匹配' : '未验证的组合 · 仅备份'
    $('deviceHash').textContent=device.hash
    $('states').textContent='连接耳 / 另一耳状态　'+device.state.map(n=>'0x'+n.toString(16).padStart(4,'0')).join(' / ')
    $('access').textContent=compatible?(testedSource(device,profile)?'可选择固件':'选择后自动检查'):'仅备份'
    $('access').className=compatible && testedSource(device,profile)?'':'limited'
    $('backupActions').hidden=busy || !!zip || writing
    $('backupOnly').disabled=false
    if(!compatible) $('duration').hidden=true
    else if(!testedSource(device,profile)) {
      $('durationLabel').textContent='此版本预计 35–40 分钟'
      $('durationInfo').textContent='这副耳机的固件需要逐页读取和分批写入。请预留充足时间，连接不稳时可能更久。'
    }
    $('backupNote').textContent=useFastBackup()?'双耳各 8 MiB · 仅备份约 2–3 分钟':'双耳各 8 MiB · 仅备份约 16–18 分钟'
    try {backupEligible(device)} catch(e) {
      $('duration').hidden=true
      $('backupOnly').disabled=true
      $('backupNote').textContent=e.message
      $('access').textContent='仅查看'
      $('access').className='limited'
    }
  }
  $('connect').disabled=busy || writing || phase==='stopped'
  $('connect').querySelector('span').textContent=!available?'查看连接方法':connected?'断开连接':pending?'重连并复核':'连接耳机'
  $('help').hidden=writing || !available || busy
  $('cancelRead').hidden=!inspecting && phase!=='backup'
  $('cancelRead').textContent=inspecting?'取消连接':'停止备份'
  radios.forEach(r=>{
    r.disabled=locked || connected && (!compatible || $('backupOnly').disabled || targetForHash(device.hash)===r.value)
    r.checked=choice===r.value
  })
  $('task').hidden=(!choice && !connected && phase!=='stopped' && !held) || !!pending
  $('clear').hidden=!choice || busy || writing || phase==='stopped'
  $('download').hidden=!zip || (busy&&phase!=='downloading') || writing
  $('pauseDownload').hidden=phase!=='downloading'
  bar.hidden=!['backup','downloading','staging'].includes(phase)
  if (busy) $('next').hidden=true
  if (phase==='idle' && choice) details('已选 '+names[choice],available?'请先连接耳机检查兼容性。选择版本不会开始刷写。':'请在安卓 Chrome 中打开此页并连接耳机。选择版本不会开始刷写。')
  if (phase==='connected') {
    if (!compatible) return details('仅可备份',receiptError?'无法读取本机安装记录，请勿重复安装。':packageIssue || '无法核实硬件与成品包的兼容性。')
    if (!choice) return details('选择想安装的固件',testedSource(device,profile)?'网页会自动备份和检查。确认前不会写入。':'当前为其他版本。跨版本安装仅通过模拟测试。')
    try {
      eligible(device,choice,profile)
      const estimate=useFastBackup()
        ? '全程约 10–15 分钟。'
        : '此版本需要逐页备份和分批写入，预计全程 35–40 分钟。'
      details((restoreFrom?'从备份恢复 · ':'已选 ')+names[choice],estimate+'接下来会备份双耳并校验成品包。确认前不会写入，请保持亮屏。','备份并检查')
    } catch(err) {details('暂时无法刷写',err.message)}
  }
  if(phase==='archived') {
    if(packageIssue)return details('暂时无法安装',packageIssue)
    if(!choice) return details('双耳备份校验通过',packageIssue || (saved?'请确认 ZIP 已下载。可断开耳机结束本次备份。':'保存 ZIP 到本机即可结束，无需刷写。文件含配对和校准数据，请勿分享。'))
    if(downloadPending){
      const bytes=retained(transferKey)
      return details(bytes?'下载已暂停 · '+Math.floor(100*bytes/packageSize)+'%':'固件尚未下载完成',
        '双耳备份已保留。请勿刷新或断开耳机，继续下载无需重做备份。',bytes?'继续下载':'重新下载固件')
    }
    return details('已选 '+names[choice],'将从本站下载固定成品包，核对整包和主控校验值。不会修改备份或写入耳机。','校验目标固件')
  }
  if (phase==='prepared') details(resumeStaged?'两耳已存在相同的完整成品包':'双耳备份与固件校验通过',
    saved?(resumeStaged?'将重新核对两耳已有的暂存包，不会重新写入数据页。':'请确认 ZIP 已保存到本机，再开始写入暂存区。'):'请先保存备份 ZIP，内含配对和校准数据，切勿分享。',saved?(resumeStaged?'复核已有暂存':'准备暂存'):'')
  if (phase==='staged') details('双耳暂存校验通过','两耳已分别核对完整升级包，尚未安装。请保持连接并确认是否重启安装。','复核并安装')
}
function release() {
  clearDownload()
  readController?.abort()
  transaction?.stop()
  link?.close()
  link=peer=device=zip=image=samples=transaction=null
  profile=snapshots=null
  liveFeatures=undefined
  clearImport()
  packageIssue=''
  saved=false
  if ($('confirm').open) $('confirm').close()
}
function clearImport() {
  restoreFrom=null
  $('fileStatus').hidden=true
}
function clearChoice() {
  clearDownload()
  resumeStaged=false
  confirmedPlan=undefined
  clearImport()
  choice=''
  image=null
  if (phase==='prepared') phase='archived'
  render()
}
function reset() {
  release()
  phase='idle'
  clearChoice()
}
$('clear').onclick=()=>{flow.record('choose','cancel');clearChoice()}
radios.forEach(r=>r.onchange=()=>{if(r.value!==choice)clearDownload();clearImport();choice=r.value;flow.record('choose','ok',0,'-',choice);render()})

async function keepAwake() {
  if (wake || (!busy && phase!=='staged')) return
  try {
    const handle=await navigator.wakeLock.request('screen')
    if(!busy && phase!=='staged') return void handle.release()
    wake=handle
    handle.onrelease=()=>{ if(wake===handle) wake=null }
  } catch {}
}
function endWake() {wake?.release().catch(()=>{});wake=null}
document.addEventListener('visibilitychange',()=>{log.evidence.observe('visibility');if(!document.hidden) keepAwake()})
function problem(err) {
  const writing=['staging','staged','committing'].includes(phase)
  const noPages=phase==='staging' && err.noPagesSent===true
  const [title,detail]=userMessage(log.snapshot(err),{pending:!!pending,noPages})
  reset()
  show(title+'。'+detail)
  if(writing && !pending && !noPages) {
    phase='stopped'
    details('刷写已停止','请不要重复操作。')
  }
  endWake()
  render()
  diagnose(err)
}
async function run(step,fn) {
  if (busy) return
  busy=true
  support.clear()
  readController=['inspect','backup'].includes(step)?new AbortController():null
  phase=step
  show()
  render()
  if(!bar.hidden) bar.value=0
  if(step==='backup'||step==='staging') startTime(step)
  keepAwake()
  try {
    await fn()
    if(link?.closed) throw new Error('连接已失效。')
  } catch(err) {
    if(readController?.signal.aborted) {
      flow.record(log.r.step,'cancel',log.r.percent)
      reset()
      show(step==='backup'?'已停止备份，未写入耳机。':'已取消连接，未写入耳机。','note')
    } else problem(err)
  }
  finally {
    stopTime()
    readController=null
    busy=false
    if(phase!=='staged') endWake()
    render()
  }
}

$('cancelRead').onclick=()=>{
  if(!readController) return
  readController.abort()
  link?.close()
}
async function checkAuthorization(){
  if(!available) return
  try { authorized=(await authorizedPorts()).length===1 } catch { authorized=false }
  if(!busy && phase==='idle') render()
}
$('connect').onclick=()=>openDevice(false)
$('reuse').onclick=()=>openDevice(true)
function openDevice(reuse){
  if(!available) {flow.record('connect','fail',0,'D100',choice||'none');return $('trouble').showModal()}
  if(device) {flow.record(log.r.step,'cancel',log.r.percent);reset();show('已断开网页连接。','note');return}
  if(zip && !link)reset()
  log=newReport('web')
  log.r.target=pending||choice||'none'
  if(pending)log.evidence.observe('review',-1,!!oldPair || !!legacyBindings || !receipt.legacy)
  log.step('connect')
  flow.record('connect','start',0,'-',log.r.target)
  run('inspect',async()=>{
    const current=await connect(err=>{
      if(link!==current)return
      if(downloadJob){
        downloadJob.lost=err
        downloadJob.controller.abort()
      }else if(!busy)problem(err)
    },readController.signal,reuse,log.evidence)
    link=current
    $('instruction').textContent='正在核对双耳型号、版本和主控哈希。此时只读取信息。'
    await checkAuthorization()
    flow.record('connect','ok',100)
    log.step('model')
    flow.record('model')
    profile=await identifyModel(link)
    log.profile(profile)
    peer=profile.peer
    flow.record('model','ok',100)
    log.step('inspect')
    flow.record('inspect')
    const checked=await inspect(link,{readOnly:true})
    log.device(checked)
    $('instruction').textContent='正在核对双耳启动程序和 DSP，请保持连接。'
    flow.record('inspect','ok',100)
    log.step('hardware')
    flow.record('hardware')
    profile.hardware=await checkHardware(link,log.region)
    if(!profile.hardware.profileID) {
      packageIssue='暂不支持安装，可在本机保存备份。'
      choice=''
    }
    if(receiptError)choice=''
    if(!packageIssue)flow.record('hardware','ok',100)
    if(pending) {
      log.step('reboot')
      flow.record('reboot')
      if(oldPair) await matchPair(link,peer,oldPair,true,profile)
      if(receipt.legacy){
        if(!legacyBindings)throw fault(new Error('旧版未记录耳机身份，请先选择安装前保存的双耳备份 ZIP。'),'review')
        await checkBindings(link,peer,legacyBindings)
      }else{
        await matchReceipt(receipt,profile.hardware.profileID,await liveBindings(link,peer))
      }
      const expected=releaseFor(pending).hash
      if(packageIssue || checked.hash!==expected || !checked.state.every(x=>x===0x0101))
        throw fault(new Error('当前双耳未同时满足目标主控哈希和安装完成状态。'),'review')
      const known=!receipt.legacy
      const verified=names[pending]
      const aftercare=pending!=='rollback'?' 请断开刷机端，戴好双耳，在 iPhone 的蓝牙设置中测试降噪、通透和耳机柄同步。若控制项未出现，请按使用指南重新配对。没有弹窗无需重刷。':''
      if(link.closed || readController.signal.aborted) throw fault(new Error('复核连接已失效。'),'review')
      clearReceipt(localStorage,receipt)
      pending=oldPair=receipt=legacyBindings=null
      log.step('complete')
      flow.record('reboot','ok',100)
      flow.record('complete','ok',100)
      log.evidence.observe('reviewed')
      log.r.target='none'
      choice=''
      show((known?'安装已复核。':'已核对当前双耳与所选旧备份。')+'双耳实际主控均为'+verified+'，耳机报告安装完成。'+aftercare,'success')
    }
    device=checked
    if(receiptError || !supportsPackage(device,profile)) {
      choice=''
    } else if(choice && targetForHash(device.hash)===choice) {
      choice=''
      show('双耳已经在使用该固件，无需刷写。','note')
    }
    phase='connected'
    if(packageIssue)diagnose(null,'D112')
    else {
      log.step('ready')
      try{backupEligible(checked);flow.record('ready','ok',100)}catch(e){diagnose(e)}
    }
  })
}
async function preparePackage() {
  const job={controller:new AbortController()}
  downloadJob=job
  downloadPending=false
  try {
    log.step('package')
    flow.record('package','start',0,'-',choice)
    log.r.target=choice || 'none'
    resumeStaged=await checkStagedSnapshot(snapshots,choice)
    eligible(device,choice,profile)
    details('正在校验目标固件','正在核查双耳硬件和来自本站的固定成品包。不会修改耳机。')
    const checked=await prepareRelease(snapshots,device,profile,choice,restoreFrom,()=>startDownload(job),{
      key:transferKey,signal:job.controller.signal,progress:s=>transferProgress(job,s)
    })
    if(job!==downloadJob)return
    job.controller.signal.throwIfAborted()
    if(!link||link.closed)throw new Error('连接已失效。')
    image=checked
    flow.record('download','ok',100)
    log.progress(1,1)
    if(restoreFrom) {
      await checkBindings(link,peer,restoreFrom.proofs)
      if(restoreFrom.target!==choice || restoreFrom.hash!==releaseFor(choice).hash)
        throw new Error('成品包与备份目标不一致。')
    }
    if(!transferMode()) throw new Error('无法确认此版本的写入条件。已停止，请保留备份。')
    phase='prepared'
    flow.record('package','ok',100)
    flow.record('prepared','ok',100)
  } catch (err) {
    image=null
    resumeStaged=false
    if(downloadJob!==job||readController?.signal.aborted)return
    if(job.lost)err=job.lost
    if(!job.lost&&job.paused){
      flow.record('download','pause',log.r.percent)
      downloadPending=true
      phase='archived'
      show('已暂停下载。备份已保留，尚未写入耳机。','note')
      return
    }
    if(err.name==='DownloadError')log.step('download')
    diagnose(err)
    if(!job.lost&&err.name==='DownloadError') {
      downloadPending=true
      phase='archived'
      show(err.message+' 保持本页和耳机连接即可重试下载。')
      return
    }
    forgetTransfer(transferKey)
    choice=''
    clearImport()
    phase='archived'
    packageIssue='本次没有写入固件。已生成的双耳备份可保存在本机。'
    // A failed compatibility check is terminal for this session. Preserve
    // the optional local download without holding the Bluetooth port open.
    link?.close()
    link=peer=profile=device=samples=snapshots=null
    liveFeatures=undefined
  }finally{
    clearInterval(job.timer)
    if(downloadJob===job){
      downloadJob=null
      $('elapsed').hidden=true
    }
  }
}
$('backupOnly').onclick=()=>{
  if(phase!=='connected' || busy) return
  clearImport()
  choice=''
  prepare()
}
$('pickArchive').onclick=()=>{
  if(!busy && ['connected','idle','archived','prepared'].includes(phase)) $('archiveFile').click()
}
$('archiveFile').onchange=async()=>{
  const file=$('archiveFile').files?.[0]
  $('archiveFile').value=''
  if(file && !busy && phase==='idle' && pending && receipt?.legacy){
    legacyBindings=null
    return run('checking',async()=>{
      const {images}=await readArchive(file)
      legacyBindings=await backupBindings(images)
      phase='idle'
      show('已读取备份中的双耳凭据。请连接原耳机复核，无需再次安装。','note')
    })
  }
  if(!file || busy || pending || receiptError || !['connected','idle','archived','prepared'].includes(phase)) return
  clearChoice()
  const report=$('fileStatus')
  const originalPhase=phase
  const previousLog=log
  log=newReport('web')
  log.step('import')
  flow.record('import')
  const current=link
  if(current)current.evidence=log.evidence
  await run('checking',async()=>{
    report.hidden=false
    report.className=''
    report.textContent='正在本机校验两耳镜像与清单…'
    try {
      const {images,target,hash}=await readArchive(file,log.archive)
      if(!target) throw fault(new Error('备份校验通过，当前版本没有已验证的恢复方案，仅可留档。'),'archive-target')
      log.r.target=target
      if(!device) {
        flow.record('import','ok',100,'-',target)
        report.textContent='备份校验通过 · '+names[target]+'。如需恢复，请先连接原耳机，再选一次此 ZIP 核对双耳。'
        return
      }
      if(packageIssue) throw new Error('当前耳机仅可备份。')
      const cross=!testedSource(device,profile)
      const proofs=await backupBindings(images)
      await checkBindings(link,peer,proofs)
      eligible(device,target,profile)
      if(current!==link || link.closed) throw new Error('当前连接已失效。')
      restoreFrom={proofs,target,hash,cross}
      flow.record('import','ok',100,'-',target)
      choice=target
      report.textContent='双耳样本与备份匹配，目标为 '+names[target]+'。'+
        (cross?'跨版本恢复仅通过离线验证。还需完整备份当前固件并核对兼容性。':'请继续上方步骤，保存当前版本后再决定是否写入。')
    } catch(err) {
      report.textContent='这份备份暂时不能用于恢复。本次未写入固件。'
      report.className='bad'
      diagnose(err)
    } finally {
      log=previousLog
      if(current)current.evidence=log.evidence
      phase=originalPhase
    }
  })
}
function prepare() {
  run('backup',async()=>{
    log.step('backup')
    flow.record('backup','start',0,'-',choice||'backup')
    log.r.target=choice || 'none'
    backupEligible(device)
    const quick=useFastBackup()
    liveFeatures=undefined
    log.r.mode=quick?'fast':'full'
    log.evidence.observe('backup',-1,log.r.mode)
    details('正在读取双耳',(quick?'正在备份并校验双耳，样机约 2–3 分钟。部分区域通过校验后进度会跳跃。':'双耳备份约 16–18 分钟，另一耳可能较慢。')+'请保持亮屏，双耳靠近设备。')
    $('task').scrollIntoView?.({block:'nearest'})
    const initial=await inspect(link,{readOnly:true})
    backupEligible(initial)
    if(initial.channel!==device.channel || initial.hash!==device.hash || initial.version!==device.version ||
       initial.state.some((v,i)=>v!==device.state[i])) throw fault(new Error('连接耳、状态或固件已变化，请重新连接。'),'role-state')
    const {images:backups,proofs}=quick
      ? await fastBackup(link,profile,initial,update,log.areas)
      : {images:await backup(link,peer,(n,total,checking)=>{
          if(checking) {
            $('step').textContent=checking
            return
          }
          update(n,total,n>total/2?'正在备份另一耳':'正在备份连接耳')
        },profile,initial,log.areas)}
    update(1,1,'校验双耳分区与固件')
    flow.record('backup','ok',100)
    log.step('snapshot')
    flow.record('snapshot')
    await verifySnapshot(backups,initial.hash)
    await log.programs(backups)
    samples=pairSamples(backups)
    flow.record('snapshot','ok',100)
    log.step('archive')
    flow.record('archive')
    zip=await makeArchive(...backups,proofs)
    log.r.zip=true
    // Only derive categorical comparisons and the three permitted config fields. No raw pages.
    // Do not make any extra Bluetooth queries or persist a copy of the ZIP.
    try {liveFeatures=await log.areas(backups.map(b=>b.subarray(0x7f0000)))}catch{}
    // Structural checks are always enforced, even if advice is unavailable.
    device=await inspect(link,{readOnly:true})
    log.device(device)
    if(device.channel!==initial.channel || device.hash!==initial.hash || device.version!==initial.version ||
      device.state.some((v,i)=>v!==initial.state[i])) throw fault(new Error('备份中连接耳或固件状态发生变化。'),'role-state')
    snapshots=backups
    phase='archived'
    flow.record('archive','ok',100)
    // A D112 at preflight predates the verified backup. Make a fresh,
    // optional attachment available only now, without another failure event.
    if(packageIssue){
      // Keep the failure attributed to hardware, not the successful archive.
      const differences=await describeProgramDifferences(backups)
      if(differences)packageIssue=differences+'。尚未验证这套组合，请保存备份。'
      log.step('hardware')
      log.progress(0,1)
      support.show(log.snapshot(null,'D112'),{inlineOnly:true})
    }
    if(choice) await preparePackage()
  })
}
$('download').onclick=()=>{
  if(!['prepared','archived','downloading'].includes(phase) || !zip || (busy&&phase!=='downloading')) return
  const a=document.createElement('a')
  a.href=URL.createObjectURL(zip)
  a.download='pro3-backup-'+Date.now()+'.zip'
  document.body.appendChild(a)
  a.click()
  a.remove()
  setTimeout(()=>URL.revokeObjectURL(a.href),60000)
  saved=true
  // The browser can confirm the save request, not disk persistence.
  flow.record('save','ok',100)
  render()
}

function confirmAction(commit) {
  if(!commit) {
    const mode=transferMode()
    if(!mode) return diagnose(null,'D305')
    confirmedPlan={mode,image,device,link,target:choice,resume:resumeStaged}
  }
  const quick=confirmedPlan?.mode==='active'
  operation=commit?'commit':'stage'
  $('confirmTitle').textContent=commit?'确认安装并重启？':resumeStaged?'重新核验双耳暂存区？':'确认写入双耳暂存区？'
  $('confirmText').textContent='目标为 '+names[choice]+'。'+
    (!testedSource(device,profile)?'跨版本安装仅经过离线验证，未适配的现有版本可能无法刷回。':'')+
    (choice==='rollback'?'回退仅恢复主控程序，保留设备配置。':commit?'':'仅更新主控，保留原配置。'+featureAdvice(liveFeatures,choice))+
    (commit?'核对双耳与电量后只提交一次。本浏览器会保存目标和本次双耳校验凭据，重连复核通过后删除。'
      :resumeStaged?'将重新核验已暂存的成品包，不重复写入数据页。仍需单独确认安装。'
      :(quick?'样机双耳写入约 1–2 分钟。':'此版本的双耳写入约 13 分钟。')+'请暂停播放、结束通话并保持亮屏。写入后仍需单独确认安装。')
  $('consent').textContent=commit?'我确认安装所选固件，重启期间不会再次提交。':resumeStaged?'我已保存备份，了解风险并同意重新核验。':'我已保存备份、暂停播放并结束通话，了解风险并同意写入。'
  $('understand').checked=false
  $('approve').textContent=commit?'确认安装':resumeStaged?'开始复核':'开始暂存'
  $('approve').disabled=true
  flow.record('confirm','start')
  $('confirm').showModal()
}
$('cancel').onclick=()=>{flow.record('confirm','cancel');$('confirm').close()}
$('confirm').addEventListener?.('cancel',()=>flow.record('confirm','cancel'))
$('understand').onchange=()=>{$('approve').disabled=!$('understand').checked}
$('next').onclick=()=>{
  if(busy) return
  if(phase==='connected' && choice) prepare()
  else if(phase==='archived' && choice) run('checking',preparePackage)
  else if(phase==='prepared' && saved) confirmAction(false)
  else if(phase==='staged') confirmAction(true)
}
$('approve').onclick=()=>{
  if(busy || !$('confirm').open || !$('understand').checked) return
  $('confirm').close()
  flow.record('confirm','ok',100)
  if(operation==='stage' && (document.hidden || !planIsCurrent())) {
    render()
    show('页面、耳机或固件已变化。尚未写入。')
    diagnose(null,'D202')
    return
  }
  if(operation==='stage' && phase==='prepared' && saved) run('staging',async()=>{
    log.step('staging')
    flow.record('staging')
    log.r.mode=resumeStaged?'resume':confirmedPlan.mode
    log.r.percent=0
    details('重新检查双耳',(resumeStaged?'正在复核已有暂存包。':'写入期间请勿播放音频或接打电话。')+'请保持连接，勿将耳机放回充电仓。暂存后还需要你单独确认安装。')
    if(receiptError || localStorage.getItem(key)!==null) throw fault(new Error('无法确认上次安装记录，已停止。'),'pending')
    await identifyModel(link,profile)
    const hw=await checkHardware(link)
    if(!hw.profileID || hw.profileID!==profile.hardware.profileID) throw new Error('启动程序或 DSP 与预检时不符。')
    if(!supportsPackage(device,profile) || !isIssuedRelease(image,device,choice) ||
      (await checkStagedSnapshot(snapshots,choice))!==resumeStaged) throw new Error('固件或暂存区不符合写入条件。')
    if(restoreFrom) await checkBindings(link,peer,restoreFrom.proofs)
    await matchPair(link,peer,samples,false,profile,await backupBindings(snapshots))
    if(!planIsCurrent()) throw fault(new Error('连接或目标固件已变化，已停止。'),'retry-check')
    transaction=await stage(link,choice,image,device,update,undefined,resumeStaged,confirmedPlan.mode,()=>{
      if(document.hidden || pending || localStorage.getItem(key)!==null)
        throw fault(new Error('页面状态变化或另一次安装尚未复核，已停止。'),document.hidden?'hidden':'pending')
    })
    phase='staged'
    if(log.r.step==='verify')flow.record('verify','ok',100)
    flow.record('staging','ok',100)
    log.step('staged')
    flow.record('staged','ok',100)
  })
  else if(operation==='commit' && phase==='staged') run('committing',async()=>{
    log.step('committing')
    flow.record('committing')
    details('正在复核并提交','请勿关闭页面、切换应用或重复操作。')
    const intent=await makeReceipt(choice,profile.hardware.profileID,await backupBindings(snapshots))
    await transaction.commit(()=>{
      if(document.hidden || pending || intent.target!==choice) throw fault(new Error('页面状态变化或已有待复核的提交，已停止。'),document.hidden?'hidden':'pending')
      reserveReceipt(localStorage,intent)
      receipt=intent
      pending=choice
      oldPair=samples
      log.step('sent')
      flow.record('sent')
    })
    flow.record('committing','ok',100)
    flow.record('sent','wait',100)
    reset()
    show('已收到提交回执。等待双耳重启并重新连接当前设备后，点“重连并复核”。','note')
  })
}
window.addEventListener('beforeunload',e=>{
  if (['backup','downloading','staging','staged','committing'].includes(phase)) { e.preventDefault(); e.returnValue=true }
})
window.addEventListener('pagehide',()=>{flow.leave();reset();endWake()})
if(receiptError) show('无法读取本机安装记录，仅可检查和备份。请勿重复安装。')
else if(receipt?.legacy) show('旧版安装待复核。请先选择安装前保存的备份 ZIP，再连接原耳机。请勿重复安装。')
else if(pending) show('上次提交尚未复核。请勿重复刷写，连接上次的耳机检查双耳状态。')
render()
checkAuthorization()
