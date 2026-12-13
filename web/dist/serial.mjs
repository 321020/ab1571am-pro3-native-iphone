// RFCOMM over Web Serial. The system pairing and the site's grant are separate.
import {fault,note} from './evidence.mjs'

// Observation is best effort and must never affect the request window.
function observe(target,op,...args) {
  try{return target.evidence?.[op](...args)}catch{}
}
export const SERVICE = '00000000-0000-0000-0099-aabbccddeeff'
const word = (b,i) => b[i] | (b[i+1] << 8)
const lost = () => new Error('耳机连接已中断。请检查蓝牙，保持两只耳机在附近。')

export async function authorizedPorts() {
  if (!navigator.serial?.getPorts) return []
  const ports=await navigator.serial.getPorts()
  return ports.filter(port=>port.getInfo().bluetoothServiceClassId?.toLowerCase?.()===SERVICE)
}

export async function connect(onLost, signal, reuse=false, evidence) {
  let timer, opening, port, cancel, phase='select'
  const aborted = new Promise((_,reject) => {
    cancel = () => reject(new Error('已取消连接。'))
    signal?.addEventListener('abort',cancel,{once:true})
  })
  const deadline = (ms,reason) => new Promise((_,reject) => {
    timer=setTimeout(()=>reject(new Error(reason)),ms)
  })
  try {
    signal?.throwIfAborted()
    const choose = reuse ? authorizedPorts().then(ports=>{
      if (ports.length!==1) throw new Error('没有唯一的已授权耳机，请从系统列表选择。')
      return ports[0]
    }) : navigator.serial.requestPort({
      filters: [{ bluetoothServiceClassId: SERVICE }],
      allowedBluetoothServiceClassIds: [SERVICE]
    })
    port = await Promise.race([choose,aborted,deadline(60000,'未在 60 秒内选择耳机。请关闭选择窗口，用 Chrome 重试。')])
    clearTimeout(timer)
    signal?.throwIfAborted()
    phase='service'
    if (port.getInfo().bluetoothServiceClassId?.toLowerCase?.() !== SERVICE)
      throw new Error('选中的设备没有提供对应的耳机升级服务。')
    phase='open'
    opening = port.open({baudRate:115200,bufferSize:65536})
    await Promise.race([opening,aborted,deadline(25000,'打开蓝牙串口超时，请退出其他耳机管理应用。')])
    signal?.throwIfAborted()
    const link=new Link(port, onLost, evidence)
    note(link,'connection',-1,reuse?'reuse':'picker')
    return link
  } catch (error) {
    if (opening) opening.then(() => port.close()).catch(()=>{})
    throw fault(error,phase)
  } finally {
    clearTimeout(timer)
    signal?.removeEventListener('abort',cancel)
  }
}

export class Link {
  closed = false
  pending = new Set()
  remainder = new Uint8Array()
  switching = null
  constructor(port, onLost = ()=>{}, evidence) {
    this.evidence=evidence
    this.port = port
    this.reader = port.readable.getReader()
    this.writer = port.writable.getWriter()
    this.onLost = onLost
    this.read()
  }

  watchSwitch() {
    const signal = {channel:null}
    this.switching = signal
    return () => {
      this.switching = null
      return signal.channel
    }
  }

  async read() {
    try {
      while (!this.closed) {
        const {value, done} = await this.reader.read()
        if (done) throw fault(lost(),'read-end')
        const all = new Uint8Array(this.remainder.length + value.length)
        all.set(this.remainder)
        all.set(value, this.remainder.length)
        let i = 0
        while (i + 4 <= all.length && !this.closed) {
          const n = 4 + word(all,i+2)
          if (![5,21].includes(all[i]) || ![0x5a,0x5b,0x5c,0x5d].includes(all[i+1]) || n < 6 || n > 8196)
            throw fault(new Error('蓝牙数据帧无效，已停止通信。'),'malformed')
          if (i + n > all.length) break
          this.accept(all.slice(i,i+n))
          i += n
        }
        this.remainder = all.slice(i)
      }
    } catch (error) {
      this.close(fault(error instanceof DOMException ? lost() : error,'read-end'))
    }
  }

  accept(reply) {
    const id = word(reply,4)
    if (id === 0x1c03 || id === 0x1c15) throw fault(new Error('耳机已取消本次更新。'),'cancel')
    if (reply[1] === 0x5a && id === 0x0900 && reply[6] === 20) {
      if (!this.switching || this.switching.channel !== null || reply.length !== 10 ||
          reply[7] || reply[8] || reply[9] > 1) throw fault(new Error('双耳连接角色意外变化。'),'switch-notice')
      this.switching.channel = reply[9]
      note(this,'switched',-1,reply[9])
      return
    }
    if (![0x5b,0x5d].includes(reply[1])) return
    for (const item of this.pending) {
      if (id !== item.id) continue
      try {
        if(!item.match(reply))continue
      } catch(error) {
        this.close(fault(error,'reply'),item,'invalid',reply)
        throw error
      }
      observe(this,'finish',item.token,'ok',reply)
      clearTimeout(item.timer)
      this.pending.delete(item)
      item.resolve(reply)
      return
    }
    if (id === 0x0402 || id === 0x0403 || id === 0x0d01 && reply[1] === 0x5d) {
      const err=fault(new Error('耳机回复的地址或顺序异常，已停止通信。'),'unsolicited')
      this.close(err,null,'unmatched')
      throw err
    }
    if(this.evidence) {
      if(reply[1]===0x5b&&reply.length===7&&reply[6]===0)
        observe(this,'interim',id,[...this.pending].filter(x=>x.id===id).map(x=>x.token))
      else observe(this,'ignore')
    }
  }

  request(bytes, match, timeout=10000) {
    if (this.closed) return Promise.reject(lost())
    if (this.pending.size >= 4) return Promise.reject(fault(new Error('待处理请求过多，已停止通信。'),'busy'))
    return new Promise((resolve, reject) => {
      const id = word(bytes,4)
      const item={id,match,resolve,reject,token:observe(this,'send',bytes,this.pending.size+1)}
      item.timer=setTimeout(()=>this.close(fault(new Error('耳机响应超时（'+id.toString(16).padStart(4,'0')+'），未自动重试。'),'timeout'),item,'timeout'),timeout)
      // A negative ACK may carry no address. With several matching
      // requests in flight, don't blame a specific page for that refusal.
      if(item.token)for(const p of this.pending){
        if(p.id===id&&p.token)item.token.shared=p.token.shared=true
      }
      this.pending.add(item)
      this.writer.write(bytes).catch(() => this.close(fault(lost(),'write-end'),item,'failed'))
    })
  }

  close(error,culprit,out='interrupted',reply) {
    if (this.closed) return
    this.closed = true
    if(error&&this.evidence){
      for(const item of this.pending)if(item!==culprit)
        observe(this,'finish',item.token,culprit?'interrupted':out)
      if(culprit&&this.pending.has(culprit))observe(this,'finish',culprit.token,out,reply)
    }
    for (const item of this.pending) {
      clearTimeout(item.timer)
      item.reject(error || lost())
    }
    this.pending.clear()
    Promise.allSettled([this.reader.cancel(),this.writer.abort()]).then(async () => {
      this.reader.releaseLock()
      this.writer.releaseLock()
      await this.port.close()
    }).catch(()=>{})
    if (error) this.onLost(error)
  }
}
