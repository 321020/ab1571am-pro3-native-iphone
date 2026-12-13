// A capped record of decisions made by the normal UI. No network calls here.
// Never keep a raw request, response, file name, device route or exception text.
const commands=new Set('0301 1e08 0d00 0d01 0402 0403 0431 0433 0a00 0cd4 0cd6 0cd7 1c01 1c06 1c07 1c08 1c0a 1c11 1c12 1c14 1c1b 1c1c'.split(' '))
const reasons=new Set('select service open protocol read-end write-end malformed cancel switch-notice unsolicited reply timeout busy status invalid-response role-reply role-drift routes sdk platform model build layout layout-end version-pair mcu-pair mcu-invalid role-state page-format sample-changed sample-equal digest-scope digest-empty digest-drift digest-read config-digest identity-format identity-value identity-same identity-swap identity-local identity-other identity-pair identity-restore nvdm-header nvdm-size nvdm-crc nvdm-name nvdm-duplicate nvdm-model nvdm-binding nvdm-key nvdm-gate snapshot-mcu identical staged-image archive-size archive-format archive-crc archive-index archive-manifest archive-coverage archive-sha archive-target network http url length content packet mcu-payload blank-scope blank-data staged-digest stored-digest switched-digest stage-state switch-channel switch-state stage-echo active-echo interval pending hidden review retry-check'.split(' '))
const noteKey=Symbol('checked fault')
const integer=(n,max)=>Number.isInteger(n)&&n>=0&&n<=max?n:-1
const clean=(s,re)=>typeof s==='string' && re.test(s)?s:'-'
const hex=/^[a-f0-9]{64}$/
const version=/^V\d{1,3}\.\d{1,3}\.\d{1,4}\.\d{1,4}$/
const sdk=/^V\d{1,3}\.\d{1,3}\.\d{1,3}$/
const build=/^20\d\d\/\d\d\/\d\d \d\d:\d\d:\d\d GMT [+-]\d\d:\d\d$/
const word=(b,i)=>b[i]|b[i+1]<<8
const uint=(b,i)=>(word(b,i)|word(b,i+2)<<16)>>>0
const ms=n=>Math.min(86400000,Math.max(0,Math.round(n)))

export function fault(error,why,ear=-1,at=-1,detail=-1) {
  // Tag the first failed check. Calling code still throws the original error.
  try {
    if(error && !error[noteKey] && reasons.has(why))
      error[noteKey]={why,ear:integer(ear,1),at:integer(at,0x7fffff),detail:integer(detail,65535)}
  } catch {}
  return error
}
export function insist(ok,message,why,ear,at,detail) {
  if(!ok)throw fault(new Error(message),why,ear,at,detail)
}
export function note(link,...args) {
  try {link?.evidence?.observe(...args)} catch {}
}
const statusCommands=new Set(['0402','0403','0431','0433','0cd4','0cd6','0cd7','1c01','1c06','1c07','1c08','1c0a','1c11','1c12','1c14','1c1b','1c1c'])
function describe(q,pass) {
  const relay=word(q,4)===0x0d01
  if(relay)q=q.subarray(8)
  const cmd=word(q,4).toString(16).padStart(4,'0')
  if(!commands.has(cmd))return
  let ear=relay?1:0, at=-1, end=-1, key=-1
  if(cmd==='0403')at=uint(q,8)-0x08000000
  else if(cmd==='0402'){ear=pass;at=uint(q,9);end=uint(q,270)}
  else if(cmd==='0431'||cmd==='0433'){ear=q[7];at=uint(q,8);end=at+uint(q,12)-1}
  else if(cmd==='0cd6'||cmd==='1c07')ear=q[6]
  else if(cmd==='0a00')key=[0xfb02,0xf33e,0xf33f].indexOf(word(q,6))
  else if(!['0301','1e08'].includes(cmd))ear=cmd==='1c08'?pass:-1
  const addr=n=>n%256===0?integer(n,0x7fffff):-1
  return {cmd,ear:integer(ear,1),relay,key,at:addr(at),end:cmd==='0402'?addr(end):integer(end,0x7fffff)}
}
function blank(){
  return {model:'-',build:'-',sdk:'-',known:-1,version:'-',level:-1,state:-1,mcu:'-',boot:'-',dsp:'-',
    staged:'-',blocks:'-',active:-1,old:[-1,-1,-1],identity:[-1,-1]}
}
// Hash comparisons use only the two public packages. The block map contains
// 36 comparison results, never a hash of user settings or a firmware fragment.
const reference=[
  'aea1ffb05f9d7a5f4dd441035be0a29870cf7cd22b92e0ee93fdefe76ab2e060',
  'bd417973654b8ac0f9a03f134247dcede5354aa5a03f883f7f9b9d364e7c115c',
  '29f31367476780f071251526d0a76499f81c017b679a139e7c0a0d96de94676a',
  '573876897a09b90a848e708cddec851a47610d15c88a1622305d13990dd39523',
  '7dafe84e62405a1f34ad18fd64b9e67e4386826dbfb0e2d5aec05c69c99bb03c',
  'e448b3a51ce0304d4e2c212f3160596f1ebdff1764187986f8be1fa9bf7e4d8f',
  '4d7a0657e8861f6f857885cfce09067c9c5f8481ef87995ce3f4e6869d515c4e',
  '9975e645fb6dc6b3ea1b00735616ee7a35264fd0d2c045c0f5b8c442bd34cb03',
  '57f364c728a42775ef2c2ec727fb026db4e0df433efb7dabaf8c6c613b337a83',
  '2c1cb7fdc5422b4af7b58b034eb5d3a91686357542cfce225ad3825288ca8ca5',
  '12a7b44c355f4d0a751d543992df7680e5e0fb4abe4c485a066163465cf5adc2',
  'ae809608952430c4aa0bfe1c44473e6f7d0aa523646cad02a60501ce13d387a8',
  'a57941d431b21cb43a19ff39d32f4fdf09628d5c4d301c08279bf45fbb8bf198',
  '1078d5a8f12641254ce7c887a6413e0538b1f6d06656af49c4280bf2159d7ae4',
  '56bb082e52855302e08932c242ce4d081b7b9717685b72cd8d9b732c9d2f4aa7',
  '87cc2c7fede694700c369622482bdc5fcdeadd9b12763d7f8351978c5ccbe859',
  '637ee9955127742413f753b9628d831db22e5ae2684127b667f9c57fb22df46a',
  '33be442f13305bb95ae7881a7e2b961b0e9e91a870c97855db830c688ff55a06',
  '5560e63b448a56344d36687ab771c5fc4e95840b4947f529090af1ebb6377a32',
  '2c7ee93f569609e4905d44536abe5e9af67e0127d7c807d29cd2531e0688fa42',
  '63b138b7e18de8f8e18a383309cd308c199274344ced4f5adfe1b6679d1959c7',
  'b16910b7d758c8497c74c6f6c1e3ce89dd09abfc109c3756f048a63e4c83190b',
  '6fd0e26b52075d8842b83397a2847f7dcdcabf770cb8317055730ffaa41dd647',
  '7205ebc28fb851a84122bfce0a6c96ed81bb787af48b142636611f838dfdcf96',
  'df82d64946780f57ed07e2fe2ed5222c3bf03010ad76411e17cf27fbf6ecb224',
  'd149c4d5827b555f34bf8281bc45a0098e16c751f286eaa3641ddb3e206cbd35',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  '71189f7fb6aed638640078fba3a35fda6c39c8962e74dcc75935aac948da9063',
  'd078e2a26c51299488a166281edd3c6daebc1611316ef04580d24d6583e79acf'
]
const alternative={"9":"fd9aceb07390b0acda7de4e5aed43925e5aa2b5e1fc68c9b2ac11da23882e001"}
export async function programMap(image,sha256) {
  if(!(image instanceof Uint8Array)||image.length!==0x800000)return '-'
  let map=''
  for(const [i,hash] of reference.entries()){
    const at=0x1ca000+i*65536
    const value=await sha256(image.subarray(at,Math.min(at+65536,0x408000)))
    map+=value===hash?(alternative[i]?'o':'='):value===alternative[i]?'p':'?'
  }
  return map
}

export function newEvidence() {
  const ua=globalThis.navigator?.userAgent??''
  const major=integer(Number(ua.match(/(?:Chrome|Edg)\/([0-9]{1,3})\./)?.[1]),999)
  // Link-level relationships only. No paired phone directory or reusable keys.
  const extra={consent:'none',connection:'-',routes:-1,relation:['-','-'],retired:[[-1,-1],[-1,-1]],match:'-',info:['-','-']}
  const d={major,hidden:false,backgrounds:0,backup:'-',review:false,knownPair:false,
    channel:-1,switched:-1,pass:-1,commit:'-',sent:[0,0],ack:[0,0],pages:[0,0],
    count:0,relayed:0,ignored:0,ears:[blank(),blank()],events:[]}
  let lastHidden=false
  function visibility() {
    const hidden=globalThis.document?.hidden===true
    if(hidden&&!lastHidden)d.backgrounds=Math.min(255,d.backgrounds+1)
    lastHidden=d.hidden=hidden
  }
  function observe(kind,i,v) {
    const e=d.ears[integer(i,1)]
    switch(kind) {
      case 'profile':
        e.model=clean(v.model,/^A\d{4}$/)
        e.sdk=clean(v.sdk?.match(/^IoT_SDK_for_BT_Audio_(V\d{1,3}\.\d{1,3}\.\d{1,3})(?:[._]|$)/)?.[1],sdk)
        e.build=clean(v.build,build);e.known=v.knownBuild===undefined?-1:Number(v.knownBuild===true)
        break
      case 'version':e.version=clean(v,version);break
      case 'state':e.state=integer(v,65535);break
      case 'level':e.level=integer(v,100);break
      case 'mcu':case 'boot':case 'dsp':e[kind]=clean(v,hex);break
      case 'staged':if(['match','other','blank'].includes(v))e.staged=v;break
      case 'blocks':e.blocks=clean(v,/^[=op?]{36}$/);break
      case 'connection':if(['picker','reuse'].includes(v))extra.connection=v;break
      case 'routes':extra.routes=integer(v,2);break
      case 'match':if(['ordered','swapped','same','changed'].includes(v))extra.match=v;break
      case 'relation':extra.relation=[0,1].map(j=>['same','different'].includes(v[j])?v[j]:'-');break
      case 'info':extra.info=[0,1].map(j=>clean(v[j],/^[01]{8}$/));break
      case 'config':
        extra.retired[i]=[0,1].map(j=>integer(v.retired?.[j],2048))
        e.active=integer(v.active,16)
        e.old=e.old.map((_,k)=>integer(v.old[k],2048))
        e.identity=e.identity.map((_,k)=>integer(v.identity[k],4))
        break
      case 'backup':if(['fast','full'].includes(v))d.backup=v;break
      case 'channel':case 'switched':d[kind]=integer(v,1);break
      case 'review':d.review=true;d.knownPair=v===true;break
      case 'reviewed':d.review=d.knownPair=false;break
      case 'visibility':visibility();break
    }
  }
  function send(q,depth) {
    const begin=performance.now()
    if(word(q,4)===0x1c08)d.pass=Math.min(1,d.pass+1)
    const meta=describe(q,d.pass)
    if(!meta)return
    if(meta.cmd==='0402'&&d.pass>=0)d.sent[d.pass]+=2
    if(meta.cmd==='1c11')d.commit='attempt'
    const event={seq:++d.count,...meta,depth,interim:false,out:'pending',status:-1,size:-1,ms:0}
    // Store completions in receipt order. A missing early response cannot
    // disappear when other commands complete while it is still outstanding.
    return {event,begin}
  }
  function finish(token,out,reply) {
    if(!token)return
    const {event:e,begin}=token
    e.ms=ms(performance.now()-begin)
    e.out=out
    if(reply){
      const denied=e.relay && reply[1]===0x5b && word(reply,4)===0x0d01
      const b=e.relay&&!denied?reply.subarray(8):reply
      e.size=integer(b.length,8196)
      // An SDK name, key, route, identity or build reply has NO status byte.
      if((denied&&b.length===7 || statusCommands.has(e.cmd)&&word(b,4).toString(16).padStart(4,'0')===e.cmd) &&
         b.length>=7 && [0x5b,0x5d].includes(b[1])){
        e.status=integer(b[6],255)
        if(e.status>0 && out!=='unmatched')e.out='refused'
      }
      if(denied&&b.length!==7)e.out='invalid'
      if(e.out==='ok' && e.status===0){
        if(e.cmd==='0402'&&e.ear>=0)d.ack[e.ear]+=2
        if(e.cmd==='0403'&&b.length===270&&b[7]===0&&b[8]===0)d.pages[e.ear]++
        if(e.cmd==='1c11'&&b.length===7)d.commit='ack'
      }
    }
    if(token.shared && ((e.out==='refused'||e.out==='invalid'||e.out==='unmatched') ||
        (e.cmd==='0403'&&e.size!==270&&e.size>=0))){
      e.at=e.end=-1
    }
    if(e.cmd==='1c11'&&e.out==='refused')d.commit='refused'
    if(d.events.length===18)d.events.shift()
    d.events.push(e)
  }
  function interim(id,candidates) {
    if(id===0x0d01)d.relayed++
    // A relay ACK with four pages in flight cannot be attributed to a page.
    if(candidates.length===1&&candidates[0]?.event&&!candidates[0].shared)candidates[0].event.interim=true
  }
  function ignore(){d.ignored=Math.min(1000000,d.ignored+1)}
  function snapshot(err) {
    visibility()
    const tag=err?.[noteKey]??err?.cause?.[noteKey]
    const cause=tag??{why:'-',ear:-1,at:-1,detail:-1}
    const group=['NotAllowedError','SecurityError','NetworkError','NotFoundError','TimeoutError','AbortError',
      'InvalidStateError','QuotaExceededError','NotReadableError','TypeError','RangeError','SyntaxError'].includes(err?.name)?err.name:'-'
    return JSON.parse(JSON.stringify({...d,cause,group}))
  }
  return {observe,send,finish,interim,ignore,snapshot,extra}
}
