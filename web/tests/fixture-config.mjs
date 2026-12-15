// Synthetic flash layout and NVDM, no hardware data.
export function blankImage() {
 const b=Buffer.alloc(0x800000,255)
 const layout=[[0x1000,4096,8],[0x2000,4096,1],[0x3000,0x10000,3],[0x1ca000,0x23e000,4],
  [0x14000,0x1b6000,6],[0x4b1000,0x33f000,7],[0x7f0000,0x10000,15],[0x408000,0x20000,9],
  [0x46f000,0x42000,10],[0x428000,0x47000,16],[0x13000,4096,68]]
 for (const [i,[start,length,type]] of layout.entries()){
   b.writeUInt32LE(0x8000000+start,i*48+12);b.writeUInt32LE(length,i*48+20);b[i*48+48]=type
 }
 b.write('DUMMYEND',0x210)
 return b
}

export function area(id,flags=[0,1,0],extras={}) {
  const a=new Uint8Array(65536).fill(255)
  for(let i=0;i<65536;i+=4096) a.set([78,86,68,77,0,0,0,0,i===0?224:254,0,1,0],i)
  let p=12
  const val=v=>typeof v==='number'?[v]:Array.from(Buffer.from(v))
  for(const [k,v] of Object.entries({FB02:'A3065',F33E:Array(16).fill(id),F33F:Array(16).fill(id+1),
     FC04:flags[0],FB03:flags[1],FB00:flags[2],...extras})){
    if(v==null)continue
    const name=Buffer.from('AB15\x00'+k+'\x00'), data=val(v), start=p+20
    a.set([252,0,0,0,(p-12)&255,(p-12)>>>8,5,5,data.length,0],p)
    a.set(name,start)
    a.set(data,start+10)
    const sum=[0,0]
    for(const field of [a.slice(p+1,start),name,data])
      field.forEach((b,i)=>sum[i%2]=(sum[i%2]+b)%256)
    a.set(sum,start+10+data.length)
    p+=32+data.length
  }
  return a
}
