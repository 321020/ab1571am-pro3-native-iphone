// V310.1.865.11, 2026/10/12 15:44:12 GMT +08:00. All three variants have the
// same advertised version. Only the complete image hashes distinguish them.
import {insist} from './evidence.mjs'
import {downloadPackage,packageSize} from './download.mjs'
export const POPUP_MCU = 'aa3d241e359d71d2694c5f9d62cdc700294e7d36bf95e12addab00c5eccbcfc9'
export const POPUP_PACKAGE = 'e7bee70a00637fa4e72e6e1a6b1107690da82bfdce79e1c3d5fc928bd9fafbd6'
export const ORIGINAL = '4618fb38ff33a8453ced99e3d797b6ebd5f841039748116d7cc2bf6c7a474fb4'
export const PATCHED = '4e472427dbb9c277a4ea030b2bf383a53e2c030ebd10f5d624e0dbab48c7b9e7'
export const UPGRADE = '5a9360a8abdda8231852985c5959d72b031e49bed0cdc84fa4b080e4b39796dc'
export const ROLLBACK = 'eb27b920ee9bd52a9b3fa9a3f8ac024e34d4e035d5228eb0d2f7e3020e23df46'

export const BOOT = 'd317425d5cd7a0525fd80c719fb3caef9474b8bd50d93c19794cabba7275de28'
export const DSP = '5f4f3e3da51cfd62163b7f1234fccc8123a3b89bd520ed7cf254ba3df022e469'
export const FAST_VERSION = 'V310.1.865.11'
export const programRegions = Object.freeze([
  Object.freeze({name:'boot',label:'启动程序',start:0x3000,end:0x13000,expected:BOOT}),
  Object.freeze({name:'dsp',label:'音频程序',start:0x14000,end:0x1ca000,expected:DSP})
])
export const validDigest = value => /^[0-9a-f]{64}$/.test(value) && !/^([0f])\1{63}$/.test(value)

// One released row identifies a complete boot + DSP combination validated
// with all three pinned targets. Never combine independently known parts.
// Only R1 has evidence for fast reads/Active. Observations cannot add rows.
export const programCatalog = Object.freeze([
  Object.freeze({id:'A3065-R1',boot:BOOT,dsp:DSP})
])
export function programProfile(ears) {
  if(!Array.isArray(ears) || ears.length!==2 || !ears[0] || !ears[1])return null
  return programCatalog.find(row=>ears[0].boot===row.boot && ears[0].dsp===row.dsp &&
    ears[1].boot===row.boot && ears[1].dsp===row.dsp) ?? null
}

export function hardwareDifferences(ears) {
  if(programProfile(ears))return []
  const issues=[]
  for(const [i,ear] of ears.entries())for(const region of programRegions){
    if(validDigest(ear?.[region.name])&&ear[region.name]!==region.expected)
      issues.push((i?'另一耳':'连接耳')+'的'+region.label)
  }
  return issues
}

// These prefixes end immediately before the reference's trailing FF run.
// Diagnostic text only. No prefix can approve a package or classify padding
// on an unknown build as unused.
export async function describeProgramDifferences(images) {
  const compare=[
    [0x3000,0x13000,38128,BOOT,'b09cef8450a42a9ccfaf3c09c86dbe0a2869241712579ac832ca8abfb85193fb','启动程序'],
    [0x14000,0x1ca000,767420,DSP,'d8643f450109f0289470847860a9b9b512350b8ba49692aeffebda5f8b2ed223','音频程序']
  ]
  check(images.length===2 && images.every(b=>b instanceof Uint8Array && b.length===FLASH_SIZE),'备份长度不完整。')
  const result=[]
  for(const [i,image] of images.entries()){
    for(const [start,end,n,full,prefix,label] of compare){
      if(await sha256(image.subarray(start,end))===full)continue
      const tailOnly=await sha256(image.subarray(start,start+n))===prefix
      result.push((i?'另一耳':'连接耳')+label+(tailOnly?'仅在参考机的尾部空白范围内有差异':'在参考机尾部空白范围之前已有差异'))
    }
  }
  return result.join('。')
}

// A diagnostic backup may contain a different program. Verify the captured
// bytes against this pair's observations, never add them to the release set.
export async function verifyObservedPrograms(image,ear,observed) {
  for(const {name,start,end} of programRegions){
    insist(validDigest(observed?.[name])&&await sha256(image.subarray(start,end))===observed[name],
      '备份中的程序与预检校验值不一致。','digest-read',ear,start)
  }
}
const FLASH_SIZE = 0x800000
const MCU_START = 0x1ca000
const MCU_SIZE = 0x23e000
const SECTOR = 4096

function check(ok, message) {
  if (!ok) throw new Error(message)
}

async function digest(bytes) {
  check(globalThis.crypto?.subtle, '当前浏览器无法校验固件，请通过 HTTPS 打开本页。')
  return new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))
}

export async function sha256(bytes) {
  return Array.from(await digest(bytes), b => b.toString(16).padStart(2, '0')).join('')
}

// Offsets from the base of the flash, lengths, and partition types in order.
const layout = [
  [0x001000, 0x001000, 8], [0x002000, 0x001000, 1],
  [0x003000, 0x010000, 3], [MCU_START, MCU_SIZE, 4],
  [0x014000, 0x1b6000, 6], [0x4b1000, 0x33f000, 7],
  [0x7f0000, 0x010000, 15], [0x408000, 0x020000, 9],
  [0x46f000, 0x042000, 10], [0x428000, 0x047000, 16],
  [0x013000, 0x001000, 68]
]

export function checkLayout(data,ear=-1) {
  insist(data instanceof Uint8Array && data.length >= 0x218, '分区表不完整。','layout',ear)
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength)
  const word = offset => view.getUint32(offset, true)
  for (const [i, [offset, size, type]] of layout.entries()) {
    const row = i * 0x30
    insist(word(row + 12) === 0x08000000 + offset && word(row + 20) === size &&
      data[row + 48] === type, '分区表与已验证的 Pro 3 不符。','layout',ear,row,i)
  }
  insist(String.fromCharCode(...data.subarray(0x210, 0x218)) === 'DUMMYEND', '分区表结束标记异常。','layout-end',ear,0x210)
}

// Version 1 NVDM, using the checksum layout documented by demoMT nvdm_core.
// The even/odd byte index restarts for each field (header, names, value).
function checksum(...fields) {
  let low = 0, high = 0
  for (const bytes of fields) {
    for (let i = 0; i < bytes.length; i += 2) {
      low += bytes[i]
      if (i + 1 < bytes.length) high += bytes[i + 1]
    }
  }
  return (low & 255) | ((high & 255) << 8)
}

function readName(field,ear,pos) {
  insist(field.at(-1) === 0 && field.subarray(0, -1).every(b => b > 0 && b < 128),
    '配置记录名称异常。','nvdm-name',ear,pos)
  return String.fromCharCode(...field.subarray(0, -1))
}

export const MODEL = 'A3065'

// Functional preferences are observations, never installation requirements.
// Keep only presence/size checks for the companion metadata fields. The
// format allows variable length values up to the firmware's read capacity.
const preferences=['FC04','FB03','FB00']
const infoKeys=['FB00','FB01','FB17','FB18','FB02','FB07','FB19','FB24']
const infoCapacity=[1,12,18,18,5,10,8,2]
function checkSettings(data, observe, ear=-1, stats) {
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength)
  const word = i => view.getUint16(i, true)
  const seen = new Set(), pairFields = new Map()
  let model
  for (let base = 0; base < data.length; base += SECTOR) {
    insist(view.getUint32(base) === 0x4e56444d && data[base + 10] === 1, 'NVDM 配置区版本或格式异常。','nvdm-header',ear,base)
    if (data[base + 8] !== 0xe0) continue
    if(stats)stats.active++
    let i = base + 12
    while (i + 20 <= base + SECTOR && [0xf8, 0xfc, 0xfe].includes(data[i])) {
      const groupSize = data[i + 6], keySize = data[i + 7], valueSize = word(i + 8)
      const start = i + 20, keyStart = start + groupSize, valueStart = keyStart + keySize
      const end = valueStart + valueSize
      insist(data[i + 1] === base / SECTOR && word(i + 4) === i - base - 12 &&
        groupSize > 0 && groupSize <= 64 && keySize > 0 && keySize <= 64 &&
        end + 2 <= base + SECTOR, '配置记录长度或位置异常。','nvdm-size',ear,i)
      insist(checksum(data.subarray(i + 1, start), data.subarray(start, valueStart),
        data.subarray(valueStart, end)) === word(end), '配置记录校验失败。','nvdm-crc',ear,i)
      if(stats && data[i]!==0xfc && keySize===5 && data[valueStart-1]===0){
        // Count only inactive preference and binding entries. Never use
        // old values as active ones, or expose any other record's name/value.
        const name=String.fromCharCode(...data.subarray(keyStart,valueStart-1)).toUpperCase()
        const k=preferences.indexOf(name)
        if(name==='F33E'||name==='F33F')stats.retired[name==='F33E'?0:1]++
        if(k>=0)stats.old[k]++
      }
      if (data[i] === 0xfc) {
        const group = readName(data.subarray(start, keyStart),ear,i)
        const key = readName(data.subarray(keyStart, valueStart),ear,i).toUpperCase()
        const id = group + '\0' + key
        insist(!seen.has(id), '配置记录重复，无法确认当前值。','nvdm-duplicate',ear,i,preferences.indexOf(key))
        seen.add(id)
        if(stats){
          const idx=infoKeys.indexOf(key)
          if(idx>=0){
            const usable=valueSize>0 && valueSize<=infoCapacity[idx]
            stats.info[idx]=stats.info[idx]===null&&usable?'1':'0'
          }
        }
        if (observe && preferences.includes(key)) {
          observe(key, valueSize === 1 ? data[valueStart] : null, i)
        }
        if (key === 'FB02') {
          insist(model === undefined && valueSize === 5,'型号字段异常。','nvdm-model',ear,i)
          model = String.fromCharCode(...data.subarray(valueStart, end))
        }
        if(key==='F33E'||key==='F33F') {
          insist(!pairFields.has(key),'双耳识别记录不唯一。','nvdm-binding',ear,i)
          pairFields.set(key,data.slice(valueStart,end))
        }
      }
      i = end + 2
    }
  }
  insist(model === MODEL, '备份中的型号标识与目标 Pro 3 不匹配。','nvdm-model',ear)
  return [pairFields.get('F33E'), pairFields.get('F33F')]
}

// Independent observations only. Never produces an installation capability.
// Do not expose names, full records, codes for paired devices or raw per-ear IDs.
export async function inspectConfigPair(areas,summary) {
  check(areas.length===2 && areas.every(a=>a instanceof Uint8Array && a.length===65536),'双耳配置区不完整。')
  const flags=[], offsets=[], proofs=[], info=[]
  let firstFields, relation=['-','-']
  for(const [ear,area] of areas.entries()) {
    const stats={active:0,old:[0,0,0],retired:[0,0],info:Array(8).fill(null)}
    const row=['--','--','--'], where=[-1,-1,-1]
    const fields=checkSettings(area,(key,value,pos)=>{
      const i=preferences.indexOf(key)
      row[i]=row[i]!=='--'?'++':value===null?'!!':value.toString(16).padStart(2,'0').toUpperCase()
      where[i]=pos
    },ear,stats)
    // absent, malformed, all zero, erased, or usable. No identity bytes or hashes.
    stats.identity=fields.map(x=>!x?0:x.length!==16?1:x.every(b=>b===0)?2:x.every(b=>b===255)?3:4)
    if(ear===0)firstFields=fields
    else relation=fields.map((f,i)=>{
      const a=firstFields[i]
      if(stats.identity[i]!==4||a?.length!==16||a.every(v=>v===0)||a.every(v=>v===255))return '-'
      return f.every((x,j)=>x===a[j])?'same':'different'
    })
    info.push(stats.info.map(bit=>bit??'0').join(''))
    summary?.(ear,stats)
    flags.push(row)
    offsets.push(where)
    try { proofs.push(await bindingHash(fields)) } catch { proofs.push(null) }
  }
  const bindings=proofs.includes(null)?'missing':proofs[0]===proofs[1]?'same':'distinct'
  const [a,b]=areas.map(x=>x.subarray(0x8300,0x8400))
  const sample=!a.every((v,i)=>v===b[i])?'different':a.every(v=>v===255)?'ff':a.every(v=>!v)?'zero':'equal'
  return {flags, offsets, bindings, sample, relation, info}
}

// These opaque records distinguished the two physical buds in both captures.
// They are additional local cross-checks, not cryptographic proof of ownership.
export async function bindingHash(fields) {
  check(fields.length===2 && fields.every(x=>x instanceof Uint8Array && x.length===16 &&
    !x.every(v=>v===0) && !x.every(v=>v===255)), '无法确认这副耳机的双耳识别记录。')
  return sha256(new Uint8Array([...fields[0],...fields[1]]))
}
export async function backupBindings(images) {
  return configBindings(images.map(b=>b.subarray(0x7f0000)))
}
export async function configBindings(areas) {
  check(areas.length===2 && areas.every(b=>b instanceof Uint8Array && b.length===65536),'双耳配置区不完整。')
  const proofs=await Promise.all(areas.map((b,i)=>bindingHash(checkSettings(b,undefined,i))))
  check(proofs.length===2 && proofs[0]!==proofs[1], '备份缺少不同的双耳识别记录。')
  return proofs
}

// Readback is useful on other versions. It never implicitly authorizes a patch.
export async function verifySnapshot(images, expectedHash) {
  check(images.length===2 && /^[0-9a-f]{64}$/.test(expectedHash), '双耳校验信息不完整。')
  for (const [ear,bytes] of images.entries()) {
    check(bytes instanceof Uint8Array && bytes.length===FLASH_SIZE,'未收到完整的 8 MiB 镜像。')
    checkLayout(bytes,ear)
    checkSettings(bytes.subarray(0x7f0000),undefined,ear)
    insist(await sha256(bytes.subarray(MCU_START,MCU_START+MCU_SIZE))===expectedHash,
      '备份与耳机上实际运行的主控不一致。','snapshot-mcu',ear,MCU_START)
  }
  insist(await sha256(images[0])!==await sha256(images[1]),'无法区分两耳的备份。','identical')
}

export function stagingEmpty(images) {
  return images.length === 2 && images.every(b => b.length === FLASH_SIZE &&
    b.subarray(0x4b1000,0x6f0000).every(x => x === 255))
}

export async function checkStagedSnapshot(images, target) {
  if (stagingEmpty(images)) return false
  check(images.length===2 && Object.hasOwn(catalog,target),'暂存检查缺少两耳数据。')
  for (const [ear,b] of images.entries()) insist(b.length===FLASH_SIZE &&
    await sha256(b.subarray(0x4b1000,0x6f0000))===catalog[target].packet,
    '暂存区有不完整或不同的数据，禁止擦除或继续。','staged-image',ear,0x4b1000)
  return true
}

// These immutable release files are the ONLY source of installation bytes.
// Device snapshots and imported ZIPs are used solely as evidence and for backup.
const catalog=Object.freeze({
  popup: Object.freeze({name:'pro3-apple-popup.fota.bin',packet:POPUP_PACKAGE,hash:POPUP_MCU}),
  upgrade: Object.freeze({name:'pro3-apple-native.fota.bin',packet:UPGRADE,hash:PATCHED}),
  rollback: Object.freeze({name:'pro3-original-rollback.fota.bin',packet:ROLLBACK,hash:ORIGINAL})
})
export function releaseFor(target) {
  check(typeof target==='string'&&Object.hasOwn(catalog,target),'请选择本站提供的目标固件。')
  return catalog[target]
}
export function targetForHash(hash) {
  return Object.keys(catalog).find(key=>catalog[key].hash===hash)??null
}
const issued=new WeakMap()
export function releaseURL(target) {
  check(Object.hasOwn(catalog,target),'请选择升级或回退。')
  return 'https://www.helious.xyz/pro3/packages/'+catalog[target].name
}

export async function fetchRelease(target,options={}) {
  const url=releaseURL(target)
  const {packet,hash}=catalog[target]
  const buffer=await downloadPackage(url,options)
  options.signal?.throwIfAborted()
  const message='成品包与已验证版本不符，禁止写入。'
  insist(buffer.length===packageSize,message,'content')
  insist(await sha256(buffer)===packet,message,'packet')
  insist(await sha256(buffer.subarray(4096))===hash,message,'mcu-payload')
  options.signal?.throwIfAborted()
  return buffer
}

export async function verifyHardware(images,expectedHash) {
  await verifySnapshot(images,expectedHash)
  const measured=await Promise.all(images.map(async data=>({
    boot:await sha256(data.subarray(0x3000,0x13000)),
    dsp:await sha256(data.subarray(0x14000,MCU_START))
  })))
  const row=programProfile(measured)
  check(row,hardwareDifferences(measured).join('、')+'与实测版本不符。')
  return row
}

// Bind a validated download to the checked, currently connected source.
// The updater rechecks the active hash, state, charge and transfer scope.
export function isIssuedRelease(image,source,target,stored) {
  const proof=issued.get(image)
  return !!proof && proof.source===source && proof.target===target &&
    (stored===undefined || stored===proof.stored) &&
    source.hash===proof.hash && source.version===proof.version &&
    source.channel===proof.channel && proof.state===source.state.join(',')
}

// Bound at the same time as the pinned download. A copied package, imported
// ZIP, different build or existing staged image cannot opt into Active.
export function activeCandidate(image,source,target) {
  return isIssuedRelease(image,source,target) && issued.get(image).activeCandidate===true
}

export async function prepareRelease(images,source,profile,target,restore,onDownload,options={}) {
  const url=releaseURL(target)
  const dest=catalog[target]
  check(profile?.hardware?.boot!==false && profile?.hardware?.dsp!==false,
    '启动程序或 DSP 与已验证版本不同，仅可备份。')
  check(profile?.model===MODEL && profile.peer instanceof Uint8Array &&
    profile.peer.length===2 && profile.peer[0]===5 && profile.sdk && profile.build,
    '双耳型号或连接角色未核实。')
  check(source.hash!==dest.hash && source.version && source.state.length===2 &&
    source.state[0]===source.state[1] && [0x0101,0xffff].includes(source.state[0]) &&
    source.levels.length===2 && source.levels.every(n=>Number.isInteger(n)&&n>=60&&n<=100),
    '当前版本、双耳状态或电量不符合要求。')
  const stored=await checkStagedSnapshot(images,target)
  if(stored)
    check(source.state.every(n=>n===0xffff),'暂存区有数据且设备尚未回到空闲状态。')
  const hardware=await verifyHardware(images,source.hash)
  if(profile.hardware?.byEar)check(programProfile(profile.hardware.byEar)===hardware,
    '启动程序或 DSP 与预检时不符。')
  // Identity, hardware and integrity checks are independent of optional
  // iPhone feature settings. Never copy any settings into the delivery.
  const current=await backupBindings(images)
  if(restore) {
    check(restore.target===target && restore.hash===dest.hash,'备份对应的版本不匹配。')
    check(restore.proofs.length===2 && current.slice().sort().every((v,i)=>v===restore.proofs.slice().sort()[i]),
      '双耳识别记录与备份不符。')
  }
  // No user bytes are copied into the outgoing data, including on restoration.
  onDownload?.()
  const delivery=await fetchRelease(target,options)
  issued.set(delivery,{source,target,stored,hash:source.hash,version:source.version,channel:source.channel,
    state:source.state.join(','),url,
    activeCandidate:hardware.id==='A3065-R1' && !stored && profile.knownBuild===true && profile.hardware?.boot===true &&
      profile.hardware.dsp===true && targetForHash(source.hash)!==null})
  return delivery
}
