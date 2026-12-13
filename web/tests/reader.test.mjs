import test from 'node:test'
import assert from 'node:assert/strict'
import { backup, frame, identify } from '../dist/reader.mjs'
import { Link } from '../dist/serial.mjs'

// Synthetic data throughout. No device dumps or trace files are needed.
const peer = Uint8Array.of(5, 6)
const u16 = (b, i) => b[i] + 256 * b[i + 1]
const hex = s => Uint8Array.from(Buffer.from(s.replaceAll(' ', ''), 'hex'))
const sdk = 'IoT_SDK_for_BT_Audio_V3.10.0.c43sp_YFY_1'
const build = '2026/10/12 15:44:12 GMT +08:00'
const metadata = new Uint8Array(113)
metadata.set(Buffer.from('ab157x_evk'), 1)
metadata.set(Buffer.from(sdk), 17)
metadata.set(Buffer.from(build), 65)

function reply(cmd, body, type = 0x5b) {
  const b = new Uint8Array(body.length + 6)
  new DataView(b.buffer).setUint16(2, body.length + 2, true)
  new DataView(b.buffer).setUint16(4, cmd, true)
  b.set([5, type])
  b.set(body, 6)
  return b
}

function simulate(packet, change = () => {}) {
  const other = u16(packet, 4) === 0x0d01
  const q = other ? packet.subarray(8) : packet
  const cmd = u16(q, 4)
  if (other) {
    assert.equal(packet[6], 5)
    assert.equal(packet[7], 6)
    assert.equal(u16(packet, 2), q.length + 4)
  }
  assert.equal(q[0], 5)
  assert.equal(q[1], 0x5a)
  assert.equal(u16(q, 2), q.length - 4)
  let f, address
  if (cmd === 0x0403) {
    assert.equal(q.length, 12)
    assert.equal(q[6], 0)
    assert.equal(q[7], 1)
    address = new DataView(q.buffer, q.byteOffset, q.length).getUint32(8, true)
    assert.ok(address >= 0x08000000 && address < 0x08800000 && address % 256 === 0)
    f = reply(cmd, new Uint8Array(264))
    f[9] = 0x31 // unassigned by the 0x0403 read handler
    f.set(q.subarray(8), 10)
    f.set(q.subarray(8), 14)
    f.fill(other ? 0x55 : 0xaa, 18)
  } else {
    assert.equal(q.length, 6)
    if (cmd === 0x0301) f = reply(cmd, [41, ...Buffer.from(sdk), 0])
    else if (cmd === 0x1e08) f = reply(cmd, metadata)
    else if (cmd === 0x0d00 && !other) f = reply(cmd, peer)
    else assert.fail('Unexpected command ' + cmd.toString(16))
  }
  f = change({ f, cmd, other, address }) ?? f
  if (!other) return f
  const envelope = new Uint8Array(f.length + 2)
  envelope.set(peer)
  envelope.set(f, 2)
  return reply(0x0d01, envelope, 0x5d)
}

function fake(change, wrongResponse = false) {
  return {
    active: 0, max: 0,
    async request(packet, matches) {
      this.max = Math.max(this.max, ++this.active)
      try {
        await Promise.resolve()
        const b = simulate(packet, change)
        if (u16(packet, 4) === 0x0d01) {
          assert.equal(matches(hex('05 5b 03 00 01 0d 00')), false)
        }
        if (packet.length >= 12 && packet.at(-3) % 4 === 0) {
          // Deliberately deliver selected pages behind the next three.
          await Promise.resolve()
          await Promise.resolve()
        }
        if (!wrongResponse) assert.ok(matches(b))
        return b
      } finally {
        this.active--
      }
    }
  }
}

test('RACE length, command and payload are little endian and bounded', () => {
  assert.deepEqual(frame(0x0301), hex('05 5a 02 00 01 03'))
  assert.deepEqual(frame(0x0403, [0, 1, 0, 0x40, 1, 8]), hex('05 5a 08 00 03 04 00 01 00 40 01 08'))
  assert.equal(u16(frame(0x0402, new Uint8Array(524)), 2), 526)
  assert.throws(() => frame(-1))
  assert.throws(() => frame(0x10000))
  assert.throws(() => frame(0x0403, new Uint8Array(65534)))
})

test('exact SDK, platform, build, unique peer and both nested frame lengths are required', async () => {
  assert.deepEqual(await identify(fake()), peer)
  for (const other of [true, false]) {
    for (const [id, index] of [[0x301, 6], [0x301, 10], [0x1e08, 6], [0x1e08, 7],
      [0x1e08, 23], [0x1e08, 71], [0x1e08, 118]]) {
      await assert.rejects(identify(fake(r => {
        if (r.other === other && r.cmd === id) r.f[index] ^= 1
      })), /不匹配/)
    }
  }
  for (const destinations of [[], [5], [3, 7], [5, 6, 5, 7]]) {
    await assert.rejects(identify(fake(({ cmd }) => {
      if (cmd === 0x0d00) return reply(cmd, destinations)
    })), /另一耳|不完整/)
  }
  for (const corrupt of [b => b[2]++, b => b[6]++, b => b[8]++, b => b[10]++]) {
    const link = fake()
    const request = link.request.bind(link)
    link.request = async (q, m) => {
      const b = await request(q, m)
      if (u16(q, 4) === 0x0d01) {
        corrupt(b)
        assert.equal(m(b), false)
      }
      return b
    }
    await assert.rejects(identify(link), /不匹配/)
  }
})

test('real serial parser handles fragmented replies and coalesced relay ACKs', async () => {
  for (const refuse of [false, true]) {
    let rx
    const port = {
      readable: new ReadableStream({ start(controller) { rx = controller } }),
      writable: new WritableStream({
        write(packet) {
          const b = simulate(packet)
          const ack = hex('05 5b 03 00 01 0d 00')
          if (refuse) ack[6] = 1
          if (u16(packet, 4) === 0x0d01) {
            rx.enqueue(refuse ? ack : Uint8Array.of(...ack, ...b))
          } else {
            rx.enqueue(b.slice(0, 3))
            rx.enqueue(b.slice(3))
          }
        }
      }),
      close() {}
    }
    const link = new Link(port)
    try {
      if (refuse) await assert.rejects(identify(link), /拒绝/)
      else assert.deepEqual(await identify(link), peer)
    } finally { link.close() }
  }
})

test('read-only 16 MiB, four concurrent requests, out-of-order pages and monotonic progress', async () => {
  const link = fake()
  let last = -1
  const pair = await backup(link, peer, (done, total) => {
    assert.equal(total, 0x1000000)
    assert.ok(done > last && done <= total)
    last = done
  })
  assert.equal(last, 0x1000000)
  assert.equal(link.max, 4)
  assert.equal(pair.length, 2)
  for (const [role, image] of pair.entries()) {
    assert.equal(image.length, 0x800000)
    const view = new DataView(image.buffer)
    for (let i = 0; i < image.length; i += 256) {
      assert.equal(view.getUint32(i, true), 0x08000000 + i)
      assert.equal(image[i + 255], role ? 0x55 : 0xaa)
    }
  }
})

test('stop on invalid page status, length, address, swapped role or changed route', async () => {
  for (const index of [6, 7, 8, 10]) {
    await assert.rejects(backup(fake(({ f, address }) => {
      if (address === 0x08000000) f[index] ^= 1
    }, true), peer), /不符|不匹配/)
  }
  await assert.rejects(backup(fake(({ cmd, address }) => {
    if (address) return reply(cmd, new Uint8Array(7))
  }), peer), /不符/)
  await assert.rejects(backup(fake(({ f, other, address }) => {
    if (address && other) f.fill(0xaa, 18)
  }), peer), /无法区分/)
  let sampleCount = 0
  await assert.rejects(backup(fake(({ f, address }) => {
    if (address === 0x087f8300 && ++sampleCount === 3) f[255] ^= 1
  }), peer), /初始连接/)
  await assert.rejects(backup(fake(), Uint8Array.of(5, 7)), /连接角色/)
  await assert.rejects(backup(fake(), Uint8Array.of(5)), /识别双耳/)
})
