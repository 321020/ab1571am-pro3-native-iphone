// Read-only RACE over Airoha_APP RFCOMM. The FOTA module shares only the framer.
import {checkLayout, MODEL, bindingHash, backupBindings, configBindings, sha256, DSP, targetForHash,
  verifyObservedPrograms, validDigest, FAST_VERSION} from './firmware.mjs'
import {fault,insist,note} from './evidence.mjs'
const BASE = 0x08000000
const SIZE = 8 * 1024 * 1024
const PAGE = 256
const WINDOW = 4
const SDK = 'IoT_SDK_for_BT_Audio_V3.10.0.c43sp_YFY_1'
const BUILD = '2026/10/12 15:44:12 GMT +08:00'

// This page differed between ears in the reference pair and contained several
// initial NVDM records. Use opaque bytes in memory as a continuity check only.
// Identical pages require independent local proof. A page alone
// is not a serial ID. A new session cannot inherit the alternate proof.
const SAMPLE = 0x087f8300
const orderedAnchors = new WeakMap()
const same = (a, b) => a.length === b.length && a.every((v, i) => v === b[i])
const u16 = (b, i) => b[i] | (b[i + 1] << 8)
const addressOf = b => new DataView(b.buffer, b.byteOffset, b.byteLength).getUint32(10, true)

export function frame(cmd, payload = []) {
  if (!Number.isInteger(cmd) || cmd < 0 || cmd > 0xffff ||
      !(Array.isArray(payload) || payload instanceof Uint8Array) || payload.length > 0xfffd) {
    throw new Error('无效的 RACE 指令或数据长度。')
  }
  const length = payload.length + 2
  const out = new Uint8Array(length + 4)
  out.set([5, 0x5a, length, length >>> 8, cmd, cmd >>> 8])
  out.set(payload, 6)
  return out
}

function isReply(b, type, cmd) {
  return b instanceof Uint8Array && b.length >= 6 && b[0] === 5 && b[1] === type &&
    u16(b, 2) + 4 === b.length && u16(b, 4) === cmd
}

async function read(link, cmd, peer, address) {
  let packet
  if (cmd === 0x0403 && Number.isInteger(address) && address >= BASE &&
      address + PAGE <= BASE + SIZE && address % PAGE === 0) {
    packet = frame(cmd, [0, 1, address, address >>> 8, address >>> 16, address >>> 24])
  } else if (cmd === 0x0a00) {
    // FB02 for preflight. The other two read-only keys are used for local
    // pair comparison only when matching a backup, never for identification by name.
    const key=address ?? 0xfb02
    if(![0xfb02,0xf33e,0xf33f].includes(key)) throw new Error('不支持的配置查询。')
    packet = frame(cmd, [key&255,key>>>8,0xe8,3])
  } else if (cmd === 0x0301 || cmd === 0x1e08 || (cmd === 0x0d00 && !peer)) {
    packet = frame(cmd)
  } else {
    throw new Error('请求超出只读范围。')
  }
  if (peer) packet = frame(0x0d01, [...peer, ...packet])

  // A successful 0x5b relay ACK accepts the request, not the inner reply.
  // A rejected ACK has no page address. Fail the whole read in that case.
  const rejected = b => peer && isReply(b, 0x5b, 0x0d01) && (b.length !== 7 || b[6] !== 0)
  const matches = b => {
    if (peer) {
      if (rejected(b)) return true
      if (!isReply(b, 0x5d, 0x0d01) || b[6] !== peer[0] || b[7] !== peer[1]) return false
      b = b.subarray(8)
    }
    if (!isReply(b, 0x5b, cmd)) return false
    return cmd !== 0x0403 || b.length < 14 || b[6] !== 0 || addressOf(b) === address
  }
  const raw = await link.request(packet, matches, 10000)
  if (rejected(raw)) throw fault(new Error('另一耳拒绝了读取请求，请检查双耳连接。'),'status',1)
  if (!matches(raw)) throw fault(new Error('读取回复与请求不匹配。'),'role-reply',peer?1:0)
  return peer ? raw.subarray(8) : raw
}

function asciiField(text, length) {
  const out = new Uint8Array(length)
  out.set(new TextEncoder().encode(text))
  return out
}

// The reviewed 0x0301 reply includes its trailing NUL in the byte count.
const SDK_REPLY = Uint8Array.of(SDK.length + 1, ...asciiField(SDK, SDK.length + 1))
const BUILD_REPLY = Uint8Array.of(0, ...asciiField('ab157x_evk', 16),
  ...asciiField(SDK, 48), ...asciiField(BUILD, 48))

async function checkBuild(link, peer) {
  const sdk = await read(link, 0x0301, peer)
  if (!same(sdk.subarray(6), SDK_REPLY) ||
      !same((await read(link, 0x1e08, peer)).subarray(6), BUILD_REPLY)) {
    throw new Error((peer ? '另一耳' : '连接耳') + '的平台、SDK 或构建时间不匹配，已停止。')
  }
}

export async function identify(link) {
  await checkBuild(link)
  const peer = await routeFor(link)
  await checkBuild(link, peer)
  return peer
}

async function routeFor(link) {
  const routes = await read(link, 0x0d00)
  if (routes.length % 2) throw fault(new Error('双耳连接信息不完整。'),'routes',1,-1,1)
  let peer
  note(link,'routes',-1,0)
  for (let i = 6; i < routes.length; i += 2) {
    if (routes[i] !== 5) continue
    note(link,'routes',-1,peer?2:1)
    if (peer) throw fault(new Error('发现多个转发目标，无法确认另一耳。'),'routes',1,-1,2)
    peer = Uint8Array.of(5, routes[i + 1])
  }
  if (!peer) throw fault(new Error('未发现另一耳。请将双耳取出，等待两耳互联。'),'routes',1,-1,0)
  return peer
}

function ascii(bytes) {
  const end=bytes.indexOf(0)
  if (end < 1 || bytes.subarray(end).some(v=>v!==0) ||
      bytes.subarray(0,end).some(v=>v<32 || v>126)) throw new Error('无法识别构建信息。')
  return String.fromCharCode(...bytes.subarray(0,end))
}

// A platform family and a partition table alone also match the archived Pro 2.
// FB02 is a reported model code, not a unique serial or hardware attestation.
async function readModel(link, peer) {
  const role=peer?'另一耳':'连接耳', ear=peer?1:0
  const sdk=(await read(link,0x0301,peer)).subarray(6)
  const build=(await read(link,0x1e08,peer)).subarray(6)
  if (sdk.length<3 || sdk.length>49 || sdk[0]!==sdk.length-1 || build.length!==113 ||
      build[0]!==0 || ascii(build.subarray(1,17))!=='ab157x_evk') {
    throw fault(new Error(role+'的平台与 AB157x 参考设备不匹配。'),'platform',ear)
  }
  const name=ascii(sdk.subarray(1))
  note(link,'profile',ear,{sdk:name})
  if(!name.startsWith('IoT_SDK_for_BT_Audio_') || name!==ascii(build.subarray(17,65)))
    throw fault(new Error(role+'的 SDK 信息无法交叉核对。'),'sdk',ear)
  const tag=(await read(link,0x0a00,peer)).subarray(6)
  const reported=tag.length===7 && u16(tag,0)===5 ? String.fromCharCode(...tag.subarray(2)) : ''
  const result={model:reported,sdk:name,build:ascii(build.subarray(65)),knownBuild:same(sdk,SDK_REPLY)&&same(build,BUILD_REPLY)}
  note(link,'profile',ear,result)
  if(reported!==MODEL) {
    const error=new Error(role+'的型号标识不符。仅支持本工具验证过的第三方 Pro 3（'+MODEL+'）。')
    error.observed={model:/^A\d{4}$/.test(reported)?reported:'-',build:ascii(build.subarray(65)),
      sdk:name.match(/^IoT_SDK_for_BT_Audio_(V\d{1,3}\.\d{1,3}\.\d{1,3})(?:[._]|$)/)?.[1]}
    throw fault(error,'model',ear)
  }
  const header=new Uint8Array(768)
  for(let i=0;i<768;i+=256) header.set(await page(link,peer,BASE+i),i)
  checkLayout(header,ear)
  return result
}

// The update page needs only the product and transport family. SDK builds,
// configuration samples and full partition tables belong to the archive tool.
export async function updateProduct(link) {
  const peer=await routeFor(link)
  for(const route of [null,peer]){
    const board=(await read(link,0x1e08,route)).subarray(6)
    const tag=(await read(link,0x0a00,route)).subarray(6)
    if(board.length<17||board[0]!==0||ascii(board.subarray(1,17))!=='ab157x_evk'||
       tag.length!==7||u16(tag,0)!==5||String.fromCharCode(...tag.subarray(2))!==MODEL)
      throw fault(new Error('这款耳机暂时没有可用的弹窗固件。'),'model',route?1:0)
  }
  return {model:MODEL,platform:'AB157x',peer}
}

export async function identifyModel(link, expected) {
  const local=await readModel(link)
  const peer=await routeFor(link)
  const other=await readModel(link,peer)
  if(local.sdk!==other.sdk || local.build!==other.build || local.knownBuild!==other.knownBuild)
    throw fault(new Error('双耳构建信息不一致，已停止。'),'build')
  if(expected && (!same(peer,expected.peer) || local.build!==expected.build ||
    local.sdk!==expected.sdk || local.model!==expected.model || local.knownBuild!==expected.knownBuild))
    throw fault(new Error('双耳型号、构建或连接角色已变化。'),'role-drift')
  return {...local,peer}
}

async function page(link, peer, address) {
  const b = await read(link, 0x0403, peer, address)
  // On this build the 0x0403 handler always reads 256 bytes. Byte 9 is
  // unassigned, not the program-page CRC used in the 0x0402 write path.
  if (b.length !== 14 + PAGE || b[6] || b[7] || b[8] || addressOf(b) !== address) {
    const at=b.length>=14 && !b[6] && addressOf(b)===address ? address-BASE : -1
    throw fault(new Error('备份页的长度、状态或地址不符，已停止。'),'page-format',peer?1:0,at,b.length)
  }
  return b.subarray(14)
}

function pairingComparison(link,seen,expected) {
  const result=seen[0]===seen[1]?'same':same(seen,expected)?'ordered':
    same(seen,[expected[1],expected[0]])?'swapped':'changed'
  note(link,'match',-1,result)
}
function compareAnchors(link,seen,expected,allowSwap=false) {
  pairingComparison(link,seen,expected)
  if(seen.length!==2 || expected.length!==2 || seen[0]===seen[1] ||
    !same(seen,expected) && !(allowSwap && same(seen,[expected[1],expected[0]])))
    throw fault(new Error('双耳识别记录或连接角色发生变化，已停止。'),seen[0]===seen[1]?'identity-same':
      same(seen,[expected[1],expected[0]])?'identity-swap':seen[0]===expected[0]?'identity-other':
      seen[1]===expected[1]?'identity-local':'identity-pair')
}

// An NVDM block can move. Use two independent
// sources: an exact digest-checked read of each final region and the live
// per-role key getters. Values and derived identifiers stay in memory.
async function proveCollision(link,profile,samples,progress,observe) {
  const areas=await readDiagnosticRegions(link,profile,progress)
  try {
    if(!areas.every((area,i)=>same(area.subarray(0x8300,0x8400),samples[i])))
      throw new Error('备份数据与初始连接不符，已停止。')
    if(observe)await observe(areas)
    const proof=await configBindings(areas)
    compareAnchors(link,await liveBindings(link,profile.peer),proof)
    orderedAnchors.set(samples,proof)
  } finally {for (const area of areas) area.fill(0)}
}

// Bind the completed, ordered images to the original proof. pairSamples()
// carries it over to the pre-stage and post-reboot checks in this session.
async function bindCompletedImages(link, samples, images) {
  const expected=orderedAnchors.get(samples)
  if(!expected)return
  compareAnchors(link,await backupBindings(images),expected)
  orderedAnchors.set(images,expected)
}

async function continuity(link, peer, expected, profile, collision) {
  const current = profile ? (await identifyModel(link,profile)).peer : await identify(link)
  if (!same(current, peer)) throw new Error('双耳连接角色发生变化，请重新连接。')
  const samples = [(await page(link, null, SAMPLE)).slice(), (await page(link, peer, SAMPLE)).slice()]
  if (same(...samples)) {
    if(expected && orderedAnchors.has(expected)){
      if(!samples.every((s,i)=>same(s,expected[i])))throw new Error('备份数据与初始连接不符，已停止。')
      compareAnchors(link,await liveBindings(link,peer),orderedAnchors.get(expected))
      return samples
    }
    if(!expected && collision) {
      try {await collision(samples);return samples}
      catch(error) {
        error.sample=samples[0].every(x=>x===255)?'ff':samples[0].every(x=>!x)?'zero':'equal'
        throw error
      }
    }
    const error=new Error('无法区分两耳的备份数据，已停止。两耳的 256 字节抽样页相同，不能据此认定整份备份相同。')
    error.sample=samples[0].every(x=>x===255)?'ff':samples[0].every(x=>!x)?'zero':'equal'
    throw fault(error,'sample-equal')
  }
  if (expected && !samples.every((s, i) => same(s, expected[i]))) {
    throw fault(new Error('双耳数据在备份期间发生变化，请重新连接。'),'sample-changed',same(samples[0],expected[0])?1:0,SAMPLE-BASE)
  }
  return samples
}

// Only 0x0403 page reads run concurrently. On error drain outstanding
// requests, and never advance to another range or export an incomplete image.
async function readPages(link, target, image, sample, start, end, advance) {
  let next = start, failure
  async function worker() {
    while (!failure && next < end) {
      const offset = next
      next += PAGE
      try {
        const data = await page(link, target, BASE + offset)
        if (failure) return
        if (BASE + offset === SAMPLE && !same(data, sample)) {
          throw fault(new Error('备份数据与初始连接不符，已停止。'),'sample-changed',target?1:0,offset)
        }
        image.set(data, offset)
        advance()
      } catch (error) {
        failure ??= error || new Error('备份读取中断。')
      }
    }
  }
  await Promise.all(Array.from({ length: WINDOW }, worker))
  if (failure) throw failure
}

export async function backup(link, peer, onProgress = () => {}, profile, device, observe) {
  if (!(peer instanceof Uint8Array) || peer.length !== 2 || peer[0] !== 5) {
    throw new Error('请先识别双耳。')
  }
  const route = Uint8Array.from(peer)
  const total = SIZE * 2
  let done = 0
  onProgress(0, total)
  const checkPair = canCheckPair(profile,device) ? pair =>
    proveCollision(link,profile,pair,(role,fraction)=>{
      const percent=Math.floor(100*(role+fraction)/2)
      onProgress(0,total,'核对双耳识别记录 '+percent+'%')
    },observe) : undefined
  const samples = await continuity(link, route, undefined, profile, checkPair)
  const images = []
  if(orderedAnchors.has(samples))onProgress(0,total)
  for (const target of [null, route]) {
    const image = new Uint8Array(SIZE)
    await readPages(link, target, image, samples[images.length], 0, SIZE, () => {
      done += PAGE
      if (done < total && done % 16384 === 0) onProgress(done, total)
    })
    if(orderedAnchors.has(samples))await verifyConfigRegion(link,images.length,image.subarray(CONFIG_START))
    if(profile?.hardware?.byEar)await verifyObservedPrograms(image,images.length,profile.hardware.byEar[images.length])
    await continuity(link, route, samples, profile)
    images.push(image)
  }
  await bindCompletedImages(link,samples,images)
  onProgress(done, total)
  return images
}

// Optional, read-only fast path for the two pinned builds. Each row starts
// exactly where the preceding row ends. Holes are candidates, never facts.
// A candidate MUST match the SHA-256 computed on that ear over the entire
// row. No ZIP, cached file, package download or other device is a source.
const ranges = [
  {end:0x014000, label:'启动区'},
  {end:0x1ca000, label:'音频程序', shared:'dsp', holes:[[0x0d0000,0x1ca000]]},
  {end:0x408000, label:'主控程序', shared:'mcu', holes:[[0x367000,0x408000]]},
  {end:0x4b1000, label:'设备数据', holes:[[0x428000,0x46f000],[0x497000,0x4b1000]]},
  {end:0x6f0000, label:'暂存区', holes:[[0x4b1000,0x6f0000]]},
  {end:0x7ef000, label:'保留区', holes:[[0x6f0000,0x7ef000]]},
  {end:SIZE, label:'独立配置'}
]

async function deviceDigest(link, role, start, end) {
  const scope = new Uint8Array(10)
  const v = new DataView(scope.buffer)
  scope[1] = role
  v.setUint32(2, start, true)
  v.setUint32(6, end-start, true)
  const r = await link.request(frame(0x0431,scope), b =>
    isReply(b,0x5d,0x0431) || (isReply(b,0x5b,0x0431) && (b.length!==7 || b[6]!==0)), 35000)
  if (!isReply(r,0x5d,0x0431) || r.length!==49 || r[6]!==0 || !same(r.subarray(7,17),scope)) {
    throw fault(new Error('耳机未按指定范围返回校验值，已停止。'),'digest-scope',role,start)
  }
  const hash = Array.from(r.subarray(17), n=>n.toString(16).padStart(2,'0')).join('')
  if (/^([0f])\1{63}$/.test(hash)) throw fault(new Error('耳机校验值无效，已停止。'),'digest-empty',role,start)
  return hash
}

// The interface version is a setting, not the MCU identity. This predicate
// only permits additional read-only checks, never staging or fast transfer.
export function canCheckPair(profile, device) {
  const hw=profile?.hardware
  const measured=hw?.byEar?.length===2 && hw.byEar.every(e=>validDigest(e.boot)&&validDigest(e.dsp))
  const pinned=profile?.knownBuild===true && targetForHash(device?.hash)!==null &&
    hw?.boot===true && hw.dsp===true
  // D112 cannot enter prepareRelease. Retain a read-only route for the
  // programs that most need inspection, even when their MCU is unfamiliar.
  const diagnostic=measured && (hw.boot===false || hw.dsp===false) &&
    !!profile.sdk && !!profile.build && validDigest(device?.hash)
  return profile?.model===MODEL && (pinned || diagnostic) &&
    /^V[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,4}\.[0-9]{1,4}$/.test(device?.version) &&
    device.levels?.length===2 &&
    device.levels.every(n=>Number.isInteger(n) && n>=60 && n<=100) &&
    device.state?.length===2 && device.state[0]===device.state[1] && [0xffff,0x0101].includes(device.state[0])
}

export function canFastBackup(profile, device) {
  return device?.version===FAST_VERSION && profile?.hardware?.boot===true &&
    (!profile.hardware.byEar || profile.hardware.profileID==='A3065-R1') &&
    profile.hardware.dsp===true && canCheckPair(profile,device)
}

export async function fastBackup(link, profile, device, onProgress=()=>{},observe) {
  if (!canFastBackup(profile,device)) throw new Error('当前设备不满足快速备份条件，请重新连接并检查双耳。')
  const route = Uint8Array.from(profile.peer)
  const total = SIZE*2, images = [], proofs = []
  onProgress(0,total,'核对快速备份条件')
  const samples = await continuity(link,route,undefined,profile,pair=>
    proveCollision(link,profile,pair,()=>onProgress(0,total,'正在核对两耳，请保持连接'),observe))
  for (const role of [0,1]) {
    const image = new Uint8Array(SIZE).fill(255)
    const target = role ? route : null
    const ear = role ? '另一耳' : '连接耳'
    let start=0, read=0, shared=0, verified=0
    for (const {end, label, shared:part, holes=[]} of ranges) {
      const section=image.subarray(start,end)
      let offset=start, loaded=0
      // Never report the final page of a section before the device agrees.
      const progress = text => onProgress(role*SIZE+start+Math.min(loaded,section.length-PAGE),total,text+ear+'的'+label)
      const fill = async (from,to) => {
        if (from===to) return
        await readPages(link,target,image,samples[role],from,to,()=>{
          loaded+=PAGE
          read+=PAGE
          if (loaded%16384===0 && start+loaded<end) progress('正在读取')
        })
      }
      // Only firmware shared by the two *current* buds may be deduplicated.
      // User data, identifiers, configuration and calibration never cross ears.
      if (part && role===1) {
        section.set(images[0].subarray(start,end))
        shared+=section.length
      } else {
        for (const [a,b] of holes) {
          await fill(offset,a)
          offset=b
        }
        await fill(offset,end)
      }
      progress('正在校验')
      const expected=await deviceDigest(link,role,start,end)
      if ((part==='dsp' && expected!==DSP) || (part==='mcu' && expected!==device.hash)) {
        note(link,part,role,expected)
        throw fault(new Error(ear+'的程序已变化，快速备份已停止。'),'digest-drift',role,start)
      }
      if (await sha256(section)!==expected) {
        // Non-empty storage or a different data layout. Read all omitted
        // pages on that ear, never assume they are erased or silently accept.
        if (!part) for (const [a,b] of holes) await fill(a,b)
        if (part || await sha256(section)!==expected) {
          throw fault(new Error(ear+'的'+label+'与设备校验值不一致。已停止，请重新连接并检查双耳。'),'digest-read',role,start)
        }
      }
      verified+=section.length
      start=end
      if (role*SIZE+end<total) onProgress(role*SIZE+end,total,'已核对'+ear+'的'+label)
    }
    if (verified!==SIZE || start!==SIZE) throw new Error('快速备份的校验范围不完整。')
    if(profile.hardware.byEar)await verifyObservedPrograms(image,role,profile.hardware.byEar[role])
    await continuity(link,route,samples,profile)
    proofs.push({read,shared,blank:SIZE-read-shared,regions:ranges.length})
    images.push(image)
  }
  await bindCompletedImages(link,samples,images)
  onProgress(total,total,'双耳分区校验通过')
  return {images,proofs}
}

// Compare the same two opaque samples again before staging and after reboot.
// The agent role can change during installation. Do not persist these bytes.
export function pairSamples(images) {
  const samples=images.map(data => data.slice(SAMPLE - BASE, SAMPLE - BASE + PAGE))
  if(orderedAnchors.has(images))orderedAnchors.set(samples,orderedAnchors.get(images))
  return samples
}
export async function matchPair(link, peer, before, allowSwap = false, profile, snapshotKeys) {
  if(orderedAnchors.has(before)){
    const current=await continuity(link,peer,undefined,profile,pair=>
      proveCollision(link,profile,pair,()=>{}))
    if(!orderedAnchors.has(current) || !current.every((s,i)=>same(s,before[i])))
      throw new Error('备份数据与初始连接不符，已停止。')
    compareAnchors(link,orderedAnchors.get(current),orderedAnchors.get(before),allowSwap)
    if(snapshotKeys)compareAnchors(link,orderedAnchors.get(current),snapshotKeys,allowSwap)
    return
  }
  const current = await continuity(link, peer, undefined, profile)
  const equal = (a, b) => same(current[0], a) && same(current[1], b)
  if (!equal(before[0],before[1]) && !(allowSwap && equal(before[1],before[0]))) {
    throw new Error('无法确认仍为备份时的同一副耳机，请停止操作。')
  }
  // Distinct samples can also be stable across an identity change.
  if(snapshotKeys)compareAnchors(link,await liveBindings(link,peer),snapshotKeys,allowSwap)
}

export async function liveBindings(link,peer) {
  const seen=[]
  for(const route of [null,peer]) {
    const fields=[]
    for(const key of [0xf33e,0xf33f]) {
      const value=(await read(link,0x0a00,route,key)).subarray(6)
      insist(value.length===18 && u16(value,0)===16,'耳机未返回完整识别记录。','identity-format',route?1:0,-1,fields.length)
      insist(!value.subarray(2).every(v=>v===255)&&!value.subarray(2).every(v=>v===0),'无法确认这副耳机的双耳识别记录。','identity-value',route?1:0,-1,fields.length)
      fields.push(value.subarray(2))
    }
    seen.push(await bindingHash(fields))
  }
  return seen
}

export async function checkBindings(link,peer,proofs) {
  if(!Array.isArray(proofs) || proofs.length!==2 || proofs[0]===proofs[1])
    throw new Error('缺少两耳各自的识别记录。')
  const seen=await liveBindings(link,peer)
  pairingComparison(link,seen,proofs)
  if(!same(seen.sort(),[...proofs].sort())) throw fault(new Error('双耳识别记录与备份不匹配，已阻止恢复。'),'identity-restore')
}

// Include the sector preceding NVDM in the device's aligned digest scope.
const CONFIG_START=0x7ef000
async function verifyConfigRegion(link,role,area) {
  if(await sha256(area)!==await deviceDigest(link,role,CONFIG_START,SIZE))
    throw fault(new Error('配置区与设备校验值不一致，无法判断配置。'),'config-digest',role,CONFIG_START)
}

export async function readDiagnosticRegions(link,profile,progress) {
  const ranges=[]
  const area=new Uint8Array(SIZE-CONFIG_START)
  try {
    for(const role of [0,1]) {
      for(let i=0;i<area.length;i+=PAGE) {
        area.set(await page(link,role?profile.peer:null,BASE+CONFIG_START+i),i)
        if(i%(PAGE*8)===0) progress(role, i/area.length)
      }
      await verifyConfigRegion(link,role,area)
      ranges.push(area.slice(4096))
      progress(role,1)
    }
    await identifyModel(link,profile)
    return ranges
  } catch(error) {
    for(const range of ranges)range.fill(0)
    throw error
  } finally {area.fill(0)}
}
