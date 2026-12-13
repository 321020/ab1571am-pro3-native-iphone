import { sha256, verifySnapshot, ORIGINAL, PATCHED, verifyHardware } from './firmware.mjs'

import {fault} from './evidence.mjs'
const encoder = new TextEncoder()
const SIZE = 8 * 1024 * 1024
const PAGE = 256
const crcTable = Uint32Array.from({ length: 256 }, (_, n) => {
  for (let bit = 0; bit < 8; bit++) n = (n >>> 1) ^ ((n & 1) ? 0xedb88320 : 0)
  return n
})

function crc32(data) {
  let crc = 0xffffffff
  for (let i = 0; i < data.length; i++) crc = (crc >>> 8) ^ crcTable[(crc ^ data[i]) & 255]
  return (crc ^ 0xffffffff) >>> 0
}

// Small ZIP32 writer for the four known, uncompressed files. Use Blob parts so
// the browser does not have to concatenate 16 MiB into another JS allocation.
function zip(files) {
  const body = [], directory = []
  let offset = 0, directorySize = 0
  for (const [filename, bytes] of files) {
    const name = encoder.encode(filename)
    const header = new Uint8Array(30 + name.length)
    const local = new DataView(header.buffer)
    local.setUint32(0, 0x04034b50, true)
    local.setUint16(4, 20, true)
    local.setUint16(6, 0x0800, true) // UTF-8, method 0 (stored)
    local.setUint16(12, 0x0021, true) // DOS epoch, no local time metadata
    local.setUint32(14, crc32(bytes), true)
    local.setUint32(18, bytes.length, true)
    local.setUint32(22, bytes.length, true)
    local.setUint16(26, name.length, true)
    header.set(name, 30)
    body.push(header, bytes)

    const record = new Uint8Array(46 + name.length)
    const central = new DataView(record.buffer)
    central.setUint32(0, 0x02014b50, true)
    central.setUint16(4, 20, true)
    record.set(header.subarray(4, 30), 6)
    central.setUint32(42, offset, true)
    record.set(name, 46)
    directory.push(record)
    directorySize += record.length
    offset += header.length + bytes.length
  }
  const end = new DataView(new ArrayBuffer(22))
  end.setUint32(0, 0x06054b50, true)
  end.setUint16(8, files.length, true)
  end.setUint16(10, files.length, true)
  end.setUint32(12, directorySize, true)
  end.setUint32(16, offset, true)
  return new Blob([...body, ...directory, end.buffer], { type: 'application/zip' })
}

// Fast archives cover every page, but only part of the image crosses the link
// as individual page replies. Keep page counts and digest coverage distinct.
function validCoverage(p,i) {
  // Each ear reads the non-shared headers and private pages. Only ear 0
  // additionally reads the non-erased DSP and MCU prefixes.
  const privateBytes=0x14000+0x20000+0x28000+0x11000
  const programBytes=(0xd0000-0x14000)+(0x367000-0x1ca000)
  return p?.regions===7 && [p.read,p.shared,p.blank].every(n=>
    Number.isSafeInteger(n) && n>=0 && n<=SIZE && n%PAGE===0) &&
    p.read+p.shared+p.blank===SIZE && p.shared===(i===1?0x408000-0x14000:0) &&
    p.read>=privateBytes+(i===0?programBytes:0)
}

// Only call with completed read-only web transport results.
export async function makeArchive(connected, peer, proofs) {
  if (![connected, peer].every(b => b instanceof Uint8Array && b.length === SIZE)) {
    throw new Error('请先完成双耳各 8 MiB 的只读备份。')
  }
  const images = [new Uint8Array(connected), new Uint8Array(peer)]
  const hashes = await Promise.all(images.map(sha256))
  if (hashes[0] === hashes[1]) throw new Error('双耳备份完全相同，请检查耳机连接后重新读取。')
  if (proofs!==undefined && (!Array.isArray(proofs) || proofs.length!==2 ||
      !validCoverage(proofs[0],0) || !validCoverage(proofs[1],1))) throw new Error('快速备份校验记录不完整。')
  const target = 'web-' + crypto.randomUUID()
  const files = []
  for (const [i, stem] of ['connected', 'peer'].entries()) {
    const file = stem + '.bin'
    const manifest = {
      source: 'earbud-web',
      target,
      target_kind: 'random local web session ID, not a Bluetooth address',
      file,
      role: i === 0 ? 'connected_ear' : 'discovered_peer',
      physical_left_right_known: false,
      start: '0x08000000',
      bytes_requested: SIZE,
      page_size: PAGE,
      pages_verified: SIZE / PAGE,
      page_checks: ['command', 'status', 'address', 'length'],
      ...(proofs ? {
        verification: 'device-sha256-regions-v1',
        digest_coverage_bytes: SIZE,
        pages_read: proofs[i].read / PAGE,
        coverage: proofs[i]
      } : {}),
      hardware_writes: false,
      complete: true,
      sha256: hashes[i]
    }
    files.push([file, images[i]], [stem + '.json', encoder.encode(JSON.stringify(manifest, null, 2) + '\n')])
  }
  return zip(files)
}

// Only accept the exact, uncompressed four-entry archive produced above.
// No extraction to disk, paths, compression or arbitrary firmware inputs.
export async function readDiagnosticArchive(file) {
  let why='archive-size', ear=-1, entry=-1
  function require(ok,msg='请选择本页保存的原始双耳 ZIP，不要解压后重新打包。') {
    if (!ok) throw fault(new Error(msg),why,ear,-1,entry)
  }
  require(file instanceof Blob && file.size>2*SIZE && file.size<=2*SIZE+16384)
  const bytes=new Uint8Array(await file.arrayBuffer())
  const view=new DataView(bytes.buffer)
  const decoder=new TextDecoder('utf-8',{fatal:true})
  const entries=[], images=[]
  let p=0, session, fastFormat
  for (const [i,name] of ['connected.bin','connected.json','peer.bin','peer.json'].entries()) {
    ear=i>>1;entry=i;why='archive-format'
    require(p+30<=bytes.length && view.getUint32(p,true)===0x04034b50 &&
      view.getUint16(p+6,true)===0x800 && view.getUint16(p+8,true)===0 &&
      view.getUint16(p+26,true)===name.length && view.getUint16(p+28,true)===0)
    const size=view.getUint32(p+18,true), start=p+30+name.length
    require((i%2 ? size>0 && size<=4096 : size===SIZE) &&
      view.getUint32(p+22,true)===size && start+size<=bytes.length)
    try {require(decoder.decode(bytes.subarray(p+30,start))===name)}catch(e){throw fault(e,why,ear,-1,entry)}
    const data=bytes.subarray(start,start+size)
    why='archive-crc'
    require(view.getUint32(p+14,true)===crc32(data),'ZIP 内的文件已损坏。')
    entries.push([name,data])
    p=start+size
    if(i%2===0) {images.push(data);continue}
    why='archive-manifest'
    let meta
    try {meta=JSON.parse(decoder.decode(data))}catch(e){throw fault(e,why,ear,-1,entry)}
    require(meta?.source==='earbud-web' && typeof meta.target==='string' &&
      /^web-[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(meta.target) &&
      meta.complete===true && meta.hardware_writes===false && meta.page_size===PAGE &&
      meta.bytes_requested===SIZE && meta.pages_verified===SIZE/PAGE && meta.start==='0x08000000' &&
      meta.file===entries[i-1][0] && meta.role===(i===1?'connected_ear':'discovered_peer') &&
      (!session || session===meta.target),'两份备份清单不匹配或读取不完整。')
    session=meta.target
    const fast=['verification','coverage','pages_read','digest_coverage_bytes'].some(k=>Object.hasOwn(meta,k))
    why='archive-coverage'
    if (i===1) fastFormat=fast
    require(fast===fastFormat,'双耳备份清单的校验方式不同。')
    if (fast) {
      require(meta.verification==='device-sha256-regions-v1' && meta.digest_coverage_bytes===SIZE &&
        validCoverage(meta.coverage,(i-1)/2) && meta.pages_read===meta.coverage.read/PAGE,
        '快速备份的范围记录不匹配。')
    }
    why='archive-sha'
    require(meta.sha256===await sha256(entries[i-1][1]),'备份文件与 SHA-256 清单不匹配。')
  }
  why='archive-index';ear=entry=-1
  const canonical=new Uint8Array(await zip(entries).arrayBuffer())
  require(bytes.length===canonical.length && bytes.subarray(p).every((v,i)=>canonical[p+i]===v) &&
    await sha256(bytes)===await sha256(canonical),'ZIP 目录、格式或文件数量异常。')
  const hash=await sha256(images[0].subarray(0x1ca000,0x408000))
  await verifySnapshot(images,hash)
  return {images,hash,fast:fastFormat}
}

// Restoration always executes the full, stricter installation checks, even
// when the same ZIP passed the independent local diagnostic reader.
export async function readArchive(file,observe) {
  const {images,hash}=await readDiagnosticArchive(file)
  if (observe) await observe(images)
  const target=hash===ORIGINAL?'rollback':hash===PATCHED?'upgrade':null
  // The archived data supplies no bytes to the installer.
  if(target) await verifyHardware(images,hash)
  return {images,hash,target}
}
