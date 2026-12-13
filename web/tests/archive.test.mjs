import test from 'node:test'
import assert from 'node:assert/strict'
import { crc32 } from 'node:zlib'
import { createHash } from 'node:crypto'
import { makeArchive } from '../dist/archive.mjs'

const SIZE = 8 * 1024 * 1024

async function unzip(blob) {
  assert.equal(blob.type, 'application/zip')
  const zip = Buffer.from(await blob.arrayBuffer())
  const end = zip.length - 22
  assert.equal(zip.readUInt32LE(end), 0x06054b50)
  assert.equal(zip.readUInt16LE(end + 8), 4)
  assert.equal(zip.readUInt16LE(end + 10), 4)
  const start = zip.readUInt32LE(end + 16)
  assert.equal(start + zip.readUInt32LE(end + 12), end)
  let pos = start, written = 0
  const files = new Map()
  for (let i = 0; i < 4; i++) {
    assert.equal(zip.readUInt32LE(pos), 0x02014b50)
    assert.equal(zip.readUInt16LE(pos + 10), 0)
    const nameSize = zip.readUInt16LE(pos + 28)
    const name = zip.toString('utf8', pos + 46, pos + 46 + nameSize)
    const offset = zip.readUInt32LE(pos + 42)
    assert.equal(offset, written)
    assert.equal(zip.readUInt32LE(offset), 0x04034b50)
    assert.equal(zip.toString('utf8', offset + 30, offset + 30 + nameSize), name)
    assert.deepEqual(zip.subarray(offset + 4, offset + 30), zip.subarray(pos + 6, pos + 32))
    const length = zip.readUInt32LE(pos + 24)
    assert.equal(length, zip.readUInt32LE(pos + 20))
    const data = offset + 30 + nameSize
    const contents = zip.subarray(data, data + length)
    assert.equal(crc32(contents), zip.readUInt32LE(pos + 16))
    files.set(name, contents)
    written = data + length
    pos += 46 + nameSize
  }
  assert.equal(written, start)
  assert.equal(pos, end)
  assert.deepEqual([...files.keys()].sort(), ['connected.bin', 'connected.json', 'peer.bin', 'peer.json'])
  return files
}

test('archive rejects incomplete, invalid and duplicate reads', async () => {
  const bytes = new Uint8Array(SIZE)
  await assert.rejects(makeArchive(bytes, bytes.subarray(1)), /8 MiB/)
  await assert.rejects(makeArchive(null, bytes), /8 MiB/)
  await assert.rejects(makeArchive(bytes, bytes.slice()), /完全相同/)
})

test('stored ZIP preserves exact snapshots, web provenance and fresh session pairing', async () => {
  const a = Buffer.alloc(SIZE + 1, 42).subarray(1), b = Buffer.alloc(SIZE, 24)
  const pending = makeArchive(a, b)
  a[0] = 0
  b[0] = 0
  const files = await unzip(await pending)
  a[0] = 42
  b[0] = 24
  const session = JSON.parse(files.get('connected.json')).target
  assert.match(session, /^web-[a-f0-9-]{36}$/)
  for (const [stem, role, original] of [['connected', 'connected_ear', a], ['peer', 'discovered_peer', b]]) {
    const text = files.get(stem + '.json').toString()
    assert.doesNotMatch(text, /(?:[0-9a-f]{2}:){5}[0-9a-f]{2}/i)
    const manifest = JSON.parse(text)
    assert.equal(manifest.source, 'earbud-web')
    assert.equal(manifest.role, role)
    assert.equal(manifest.target, session)
    assert.equal(manifest.complete, true)
    assert.equal(manifest.hardware_writes, false)
    assert.equal(manifest.page_size, 256)
    assert.equal(manifest.pages_verified, 32768)
    assert.deepEqual(manifest.page_checks, ['command', 'status', 'address', 'length'])
    assert.equal(manifest.file, stem + '.bin')
    assert.equal(manifest.sha256, createHash('sha256').update(original).digest('hex'))
    assert.deepEqual(files.get(manifest.file), original)
  }
  const next = await unzip(await makeArchive(a, b))
  assert.notEqual(JSON.parse(next.get('connected.json')).target, session)
})
