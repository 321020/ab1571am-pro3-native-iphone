// Constrained to the pinned containers for this Pro 3 build.
// No external files, address inputs, generic writes, automatic retries or erase.
import {fault,insist,note} from './evidence.mjs'
import { frame,updateProduct } from './reader.mjs'
import {chooseUpdate} from './updates.mjs'
import {fetchRelease,POPUP_PACKAGE,POPUP_MCU} from './firmware.mjs'
import { releaseFor, targetForHash, sha256, isIssuedRelease, activeCandidate, MODEL, programRegions, programProfile, validDigest, FAST_VERSION as VERSION } from './firmware.mjs'

const START = 0x4b1000, LENGTH = 0x23f000, READY = 0x0311
const wait = ms => new Promise(resolve => setTimeout(resolve, ms))
const word = (b,i) => b[i] | b[i+1] << 8
const u32 = (b,i) => (word(b,i) | word(b,i+2) << 16) >>> 0
const le = n => [n&255, (n>>8)&255, (n>>16)&255, n>>>24]
const hex = b => Array.from(b, n => n.toString(16).padStart(2,'0')).join('')
const same = (b,expected) => b.length === expected.length && expected.every((x,i)=>b[i]===x)
function check(test, message='耳机回复内容异常，已停止。') {
  if (!test) throw new Error(message)
}

async function ask(link, id, args=[], {ack=false, session=false, timeout=15000, match, strict=false}={}) {
  const q = frame(id,args)
  if (session) q[0] = 0x15
  const answer = await link.request(q, r => {
    if (word(r,4) !== id || ![0x5b,0x5d].includes(r[1])) return false
    if (strict) {
      check(r[0]===q[0], 'Active 回复通道不匹配，已停止。')
      if (ack) check(r[1]===0x5b, 'Active 确认类型不匹配，已停止。')
      else if (r[1]===0x5b) check(r.length===7,'Active 接收确认异常，已停止。')
      if (id===0x1c08 && r.length>=7 && r[6]!==0)
        throw fault(new Error('耳机拒绝了 Active 模式。请暂停播放、结束通话并检查双耳状态。'),'status')
    }
    insist(r.length >= 7 && r[6] === 0, '耳机拒绝指令（'+id.toString(16)+'），已停止。',r.length<7?'invalid-response':'status')
    return r[1] === (ack ? 0x5b : 0x5d) && (!match || match(r))
  }, timeout)
  return answer.subarray(7)
}
async function battery(link, session=false) {
  const levels = []
  for (const role of [0,1]) {
    const b = await ask(link,0xcd6,[role],{session})
    insist(b.length === 2 && b[0] === role && b[1] <= 100,'无法确认双耳电量。','protocol',role)
    levels.push(b[1])
    note(link,'level',role,b[1])
  }
  return levels
}
function charged(levels,online=false) {
  if(online)return check(levels.every(n=>n>20),'两只耳机的电量都需高于 20%，请充电后再试。')
  check(levels.every(n=>n>=60),'两只耳机的电量都需要达到 60%，请先充电。')
}
async function states(link, session=false) {
  const s = await ask(link,0x1c12,[],{session})
  insist(s.length===4,'无法读取双耳升级状态。','protocol')
  for(const i of [0,1])note(link,'state',i,word(s,2*i))
  return [word(s,0),word(s,2)]
}
async function info(link,readOnly=false,online=false) {
  const ch = await ask(link,0xcd4,[],{ack:true})
  check(ch.length===1 && ch[0]<=1,'无法确认连接耳。')
  note(link,'channel',-1,ch[0])
  const levels = await battery(link)
  const versions=[]
  for (const role of [0,1]) {
    const v = await ask(link,0x1c07,[role])
    insist(v.length>=3 && v.length<=66 && v[0]===role && v[1]===v.length-2 &&
      v.subarray(2).every(x=>x>=32 && x<=126),'耳机固件版本回复异常。','protocol',role)
    versions.push(String.fromCharCode(...v.subarray(2)))
    note(link,'version',role,versions[role])
  }
  if(!online)insist(versions[0]===versions[1] && versions[0].trim().length>0,'双耳固件版本不一致。','version-pair')
  check(readOnly || versions[0]===VERSION,'该固件只允许只读检查和备份。')
  const state = await states(link)
  const p = await ask(link,0x1c14,[0])
  check(p.length===19 && p[0]===0 && [1,10].every(i=>
    p[i]===0 && u32(p,i+1)===START && u32(p,i+5)>=LENGTH+8192 && u32(p,i+5)<=0x33f000),
    '双耳升级分区不符合要求。')
  return {channel:ch[0],levels,state,version:versions[0],...(online?{versions}: {})}
}
async function regionHash(link,role,offset,length,session) {
  const scope = [0,role,...le(offset),...le(length)]
  const reply = await ask(link,0x431,scope,{session,timeout:35000})
  insist(reply.length===42 && same(reply.subarray(0,10),scope),'耳机校验范围与请求不符。','digest-scope',role,offset)
  const value=hex(reply.subarray(10))
  if(offset===0x3000)note(link,'boot',role,value)
  if(offset===0x14000)note(link,'dsp',role,value)
  if(offset===0x1ca000)note(link,'mcu',role,value)
  return value
}
function checksum(link,role,staged,session=staged) {
  return regionHash(link,role,staged?START:0x1ca000,staged?LENGTH:0x23e000,session)
}

// Compare on-device digests before spending time reading 65,536 backup pages.
// A new build may still be backed up if its audio DSP differs.
export async function checkHardware(link, onRegion) {
  const checks={boot:true,dsp:true,byEar:[]}
  for (const role of [0,1]) {
    const ear={}
    for(const {name,start,end,expected} of programRegions) {
      const read=()=>regionHash(link,role,start,end-start,false)
      const sum=await read()
      insist(validDigest(sum),'耳机返回了无效的校验值。','digest-empty',role,start)
      // Confirm a negative observation once. Never promote a changing digest
      // to a match, even if the second response happens to equal the pin.
      if(sum!==expected){
        insist(await read()===sum,'同一区域两次校验值不一致，已停止。','digest-drift',role,start)
        checks[name]=false
      }
      ear[name]=sum
    }
    checks.byEar.push(Object.freeze(ear))
    onRegion?.(role,ear.boot,ear.dsp)
  }
  Object.freeze(checks.byEar)
  checks.profileID=programProfile(checks.byEar)?.id ?? null
  if(checks.profileID) checks.boot=checks.dsp=true
  return Object.freeze(checks)
}
export async function inspect(link,{readOnly=false}={}) {
  const device = await info(link,readOnly)
  const hash = await checksum(link,0,false)
  insist(!/^([0f])\1{63}$/.test(hash),'设备未返回有效的主控校验值。','mcu-invalid',0)
  check(readOnly || targetForHash(hash)!==null,'主控镜像不匹配。相同版本号的其他批次也无法刷写。')
  insist(await checksum(link,1,false)===hash,'双耳当前固件不一致，请停止操作。','mcu-pair')
  return {...device,hash}
}

// Separate authority for a catalog update. No backup, current-program
// whitelist, reference Boot/DSP or same-version requirement.
const onlinePlans=new WeakMap()
export async function inspectUpdate(link) {
  const profile=await updateProduct(link)
  const d=await info(link,true,true)
  const hashes=[await checksum(link,0,false),await checksum(link,1,false)]
  return {profile,device:{...d,hash:hashes[0],hashes}}
}
function updateReady(device) {
  charged(device.levels,true)
  check(device.state.every(x=>x===0xffff||x===0x101),'耳机有未结束的升级，请先复核。')
}
export async function downloadUpdate(link,catalog,initial,options={}) {
  const {profile,device}=await inspectUpdate(link)
  const entry=chooseUpdate(catalog,profile,device)
  check(entry.status==='available'&&same(device.versions,initial.versions)&&
    same(device.hashes,initial.hashes)&&device.channel===initial.channel,'耳机信息已变化，请重新查询。')
  updateReady(device)
  const stored=[await checksum(link,0,true,false),await checksum(link,1,true,false)]
  const reuse=stored.every(h=>h===POPUP_PACKAGE)
  const empty=await sha256(new Uint8Array(LENGTH).fill(255))
  check(reuse||stored.every(h=>h===empty),'双耳暂存区内有未完成或不同的内容，请先核实。')
  const image=await fetchRelease('popup',options)
  // The target and issued bytes stay fixed even if the directory changes.
  const mode=!reuse&&device.hashes.every(h=>targetForHash(h)!==null)?'active':'background'
  const plan=Object.freeze({image,mode,reuse,device})
  onlinePlans.set(image,{link,plan,versions:[...device.versions],hashes:[...device.hashes],channel:device.channel})
  return plan
}
export function stageUpdate(link,plan,onProgress,beforeBegin,sleep=wait) {
  const issued=onlinePlans.get(plan?.image)
  check(issued?.plan===plan&&issued?.link===link,'请先为当前连接下载更新。')
  return stage(link,'popup',plan.image,plan.device,onProgress,sleep,plan.reuse,plan.mode,beforeBegin)
}
export function verifyUpdate(device) {
  check(device.hashes.length===2&&device.hashes.every(h=>h===POPUP_MCU)&&
    device.state.length===2&&device.state.every(s=>s===0x101),'两耳尚未同时确认安装完成，请重新连接复核。')
}
export function supportsPackage(device,profile) {
  return profile?.model===MODEL && profile.peer?.length===2 && profile.peer[0]===5 &&
    (!profile.hardware?.byEar || !!programProfile(profile.hardware.byEar)) &&
    profile.hardware?.boot!==false && profile.hardware?.dsp!==false &&
    !!profile.build && !!profile.sdk && /^[a-f0-9]{64}$/.test(device.hash)
}
export function testedSource(device,profile) {
  return profile?.knownBuild === true && (!profile.hardware?.byEar || profile.hardware.profileID==='A3065-R1') &&
    device.version===VERSION && targetForHash(device.hash)!==null
}
export function allowsActive(image,source,target) {
  return activeCandidate(image,source,target) && source.version===VERSION
}
export function backupEligible(device) {
  const [a,b]=device.state
  check(a===b && (a===0xffff || a===0x0101),'双耳当前有未完成或未知的升级状态，请先核实，切勿重复写入。')
  charged(device.levels)
}
export function eligible(device,target,profile) {
  const selected = releaseFor(target)
  check(supportsPackage(device,profile) || (!profile && targetForHash(device.hash)!==null &&
    (!device.version || device.version===VERSION)), '尚未核对双耳型号，不能安装。')
  check(device.hash!==selected.hash,'已在使用所选固件，无需重复刷写。')
  // 0101 is FW_MOVE_WORKING_AREA_COMPLETE after either direction. Before
  // programming, require the expected source and recheck blankMap on both.
  backupEligible(device)
}

export function crc8(page) {
  let c=0
  for (const byte of page) {
    c ^= byte
    for(let i=0;i<8;i++) c=((c<<1) ^ (c&128 ? 0x31:0)) & 255
  }
  let reversed=0
  for(let i=0;i<8;i++) { reversed=(reversed<<1)|(c&1); c>>>=1 }
  return reversed
}
function plan(bytes) {
  const pages=[], sectors=new Set()
  for(let i=0;i<LENGTH;i+=256) {
    const data=bytes.subarray(i,i+256)
    if (data.every(v=>v===255)) continue
    pages.push({address:START+i,data,crc:crc8(data)})
    sectors.add(i>>12)
  }
  check(pages.length===6608 && sectors.size===414,'固件页布局异常。')
  return {pages,sectors}
}
async function blankMap(link,pass,sectors,alreadyPresent=false) {
  for(const role of [0,1]) {
    for(let i=0;i<LENGTH;i+=0x80000) {
      const length=Math.min(LENGTH-i,0x80000)
      const scope=[0,role,...le(START+i),...le(length)]
      const map=await ask(link,0x433,scope,{session:true})
      const size=Math.ceil(length/32768)
      insist(same(map.subarray(0,10),scope) && word(map,10)===size && map.length===12+size,'暂存区范围无效。','blank-scope',role,START+i)
      for(let bit=0;bit<length/4096;bit++) {
        const blank=!!(map[12+(bit>>3)] & (0x80>>(bit&7)))
        insist(blank===!((alreadyPresent || pass===1 && role===1) && sectors.has((i>>12)+bit)),
          '暂存区存在未知数据或写入范围不符，已停止，不会擦除。','blank-data',role,START+i+bit*4096,Number(blank))
      }
    }
  }
}

// A dropped host can leave FOTA idle despite a complete, identical package
// in BOTH storage areas. Never resume a partial or mismatched image. Check
// both full-file device hashes independently before accepting this case.
async function checkStored(link,role,expected,session,message,reason){
  const matches=await checksum(link,role,true,session)===expected
  note(link,'staged',role,matches?'match':'other')
  insist(matches,message,reason,role,START)
}
async function requireStored(link,expected,session=true) {
  for(const role of [0,1])
    await checkStored(link,role,expected,session,'两耳暂存内容不一致或不完整，禁止继续。','stored-digest')
}
async function writePair(link,a,b,strict=false) {
  const body=new Uint8Array(524)
  body[1]=2
  for (const [i,page] of [a,b].entries()) {
    check(page.address>=START && page.address+256<=START+LENGTH && page.address%256===0)
    const at=2+i*261
    body[at]=page.crc
    body.set(le(page.address),at+1)
    body.set(page.data,at+5)
  }
  const addresses=[0,2,...le(a.address),...le(b.address)]
  await ask(link,0x402,body,{ack:true,session:true,strict,match:r=>same(r.subarray(7),addresses)})
}

// SDK Active uses a sliding window of four two-page commands. Keep the
// window anchored to the oldest missing ACK. Later, valid out-of-order ACKs
// can never hide a missing page or allow the sender to run ahead of it.
async function sendActive(link,pages,report) {
  const window=[]
  let next=0, confirmed=0, fault
  function abort(e) {
    fault??=e
    if (!link.closed) link.close(fault)
  }
  try {
    while (confirmed<pages.length) {
      if (fault) throw fault
      check(!link.closed,'Active 连接已中断，已停止。')
      while (next<pages.length && window.length<4 && !link.closed && !fault) {
        window.push(writePair(link,pages[next],pages[next+1],true).catch(abort))
        next+=2
      }
      check(window.length>0,'Active 未收到有效的页确认。')
      await window.shift()
      if (fault) throw fault
      check(!link.closed,'Active 连接已中断，已停止。')
      confirmed+=2
      if (confirmed%8===0 || confirmed===pages.length) report(confirmed)
    }
  } catch(e) {
    abort(e)
    await Promise.allSettled(window)
    throw fault
  }
}

async function verifyBoth(link,expected) {
  insist(same(await states(link,true),[READY,READY]),'双耳暂存尚未完成。','stage-state')
  for (const role of [0,1])
    await checkStored(link,role,expected,true,'暂存固件校验失败，禁止提交。','staged-digest')
}

// Each pass programs the current agent. After the first pass, the other
// earpiece must become agent while the same RFCOMM connection stays open.
export async function stage(link, target, image, initial, onProgress, sleep=wait, alreadyPresent=false, mode='background', beforeBegin) {
  const online=onlinePlans.get(image)
  if(online){
    onlinePlans.delete(image)
    check(online.link===link && online.plan.device===initial && target==='popup' &&
      online.plan.mode===mode && online.plan.reuse===alreadyPresent && typeof beforeBegin==='function',
      '升级连接或目标已变化。')
  }
  check(mode==='active'||mode==='background','不支持的写入模式。')
  const foreground=mode==='active'
  if (foreground) check(!alreadyPresent && (online || allowsActive(image,initial,target)),
    'Active 仅支持已核验的主控版本和空白暂存区。')
  const bytes = new Uint8Array(image)
  const expected = releaseFor(target).packet
  check(bytes.length===LENGTH && await sha256(bytes)===expected,'暂存前固件包校验失败。')
  check(online || isIssuedRelease(image,initial,target,alreadyPresent),'缺少本次备份与成品包的匹配记录。')
  if (alreadyPresent) {
    check(initial.state.every(x=>x===0xffff),'不能复用未验证的暂存。')
    // Until 1c08 opens FOTA, query the staged address using the normal pipe.
    await requireStored(link,expected,false)
  }
  const {pages,sectors}=plan(bytes)
  const current = online ? (await inspectUpdate(link)).device : await inspect(link,{readOnly:true})
  if(online){
    updateReady(current)
    check(same(online.versions,current.versions)&&same(online.hashes,current.hashes)&&online.channel===current.channel,
      '下载后设备发生了变化，请重新查询。')
  }else{
    backupEligible(current)
    check(isIssuedRelease(image,initial,target,alreadyPresent) && current.version===initial.version,
      '暂存前实际固件已变化。')
  }
  check(current.hash===initial.hash && current.channel===initial.channel && same(current.state,initial.state),
    '备份后连接耳或固件状态已变化，请重新检查。')
  const askSession = (id,args,ack=false) => ask(link,id,args,{ack,session:true})
  const step = async (id,args,result,ack=false) => {
    insist(same(await askSession(id,args,ack),result),'升级阶段确认异常，已停止。','stage-echo',-1,-1,id)
  }
  const total=pages.length*2
  for(const pass of [0,1]) {
    onProgress(pass*pages.length,total,'检查双耳暂存区')
    await sleep(220)
    // Both roles must explicitly echo the requested mode before their pass.
    // Never change modes or replay the request on a refusal or timeout.
    try {
      if (pass===0) beforeBegin?.()
      if (foreground) {
        const echo=await ask(link,0x1c08,[3,1],{session:true,strict:true})
        insist(same(echo,[3,1]),'耳机没有确认双耳 Active 模式，已停止。','active-echo',pass)
      } else await step(0x1c08,[3,0],[3,0])
    } catch (error) {
      // A refusal on the second pass means one bud may already be staged.
      if(pass===0 && !alreadyPresent) {
        const stopped=new Error(error.message,{cause:error})
        stopped.noPagesSent=true
        throw stopped
      }
      throw error
    }
    await sleep(220)
    // The device returns its normal RFCOMM pacing parameter in either
    // mode. The vendor SDK applies it only in background long-packet mode.
    const interval=await ask(link,0x1c1c,[1,0],{session:true,strict:foreground})
    insist(same(interval,[1,0,200,0]),'耳机返回的传输间隔与已验证的连接不符，已停止。','interval',pass)
    await sleep(300)
    await blankMap(link,pass,sectors,alreadyPresent)
    if(alreadyPresent) await requireStored(link,expected)
    else if(pass===1) await checkStored(link,1,expected,true,'切换后的第一耳固件校验失败。','switched-digest')
    await sleep(220)
    await step(0x1c0a,[],[],true)
    await sleep(220)
    await step(0x1c06,[0x10,3],[0x10,3],true)
    await sleep(350)
    if (alreadyPresent) onProgress(pass*pages.length,total,pass?'重新核对第二耳':'重新核对第一耳')
    else if (foreground) {
      await sendActive(link,pages,n=>onProgress(pass*pages.length+n,total,pass?'Active 正在暂存第二耳':'Active 正在暂存第一耳'))
    } else for(let i=0;i<pages.length;i+=6) {
      const writes=[]
      const end=Math.min(i+6,pages.length)
      for(let j=i;j<end;j+=2) writes.push(writePair(link,pages[j],pages[j+1]))
      await Promise.all(writes)
      onProgress(pass*pages.length+end,total,pass?'正在暂存第二耳':'正在暂存第一耳')
      await sleep(210)
    }
    await step(0x1c01,[1,0,0],[1,0,0])
    await sleep(220)
    await step(0x1c06,[0x11,3],[0x11,3],true)
    await sleep(220)
    insist(same(await states(link,true),[READY,pass?READY:current.state[1]]),'双耳暂存阶段不符，禁止提交。','stage-state',pass)
    if(pass===0) {
      onProgress(pages.length,total,'正在切换连接耳')
      await sleep(1200)
      const switched=link.watchSwitch()
      await step(0xcd7,[],[])
      await sleep(500)
      const channel=switched()
      insist(channel===1-current.channel,'未收到正确的双耳角色切换通知。','switch-channel')
      const next=await info(link,true,!!online)
      charged(next.levels,!!online)
      const expected=online?same(next.versions,[...current.versions].reverse()):next.version===current.version
      insist(expected && next.channel===channel && same(next.state,[current.state[1],READY]),'连接耳切换后状态不符。','switch-state')
    }
  }
  onProgress(total,total,'正在核对双耳暂存包')
  let active=true, busy=false, inFlight=Promise.resolve()
  const timer=setInterval(()=>{
    if(!active || busy || link.closed) return
    busy=true
    inFlight=step(0x1c1b,[1,1],[1,1]).catch(err=>{
      stop()
      link.close(err)
    }).finally(()=>{busy=false})
  },9000)
  function stop() { active=false; clearInterval(timer) }
  try {
    await verifyBoth(link,expected)
    check(active && !link.closed,'耳机连接已失效。')
  } catch(err) { stop(); throw err }
  return {
    stop,
    async commit(beforeSend) {
      check(active && !link.closed,'本次提交已使用或失效。')
      stop()
      await inFlight
      await verifyBoth(link,expected)
      charged(await battery(link,true),!!online)
      check(!link.closed,'连接已失效。')
      beforeSend()
      await step(0x1c11,[],[],true)
    }
  }
}
