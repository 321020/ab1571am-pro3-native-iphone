// First-party workflow statistics on the primary site. A persistent opt-out
// outlives every short-lived random identity. No contact or radio data here.
const offKey='pro3-flow-disabled-v1'
const storageKey='pro3-flow-opt-in-v1'
const pendingKey='pro3-flow-pending-v1'
const week=7*24*60*60*1000
const valid=s=>typeof s==='string'&&/^[a-f0-9]{32}$/.test(s)
const token=()=>crypto.randomUUID().replaceAll('-','')
const steps=new Set('open choose connect model inspect hardware ready backup snapshot archive save import package download prepared confirm staging first switch second verify staged committing sent reboot complete report attachment'.split(' '))
const outcomes=new Set('start ok fail cancel pause resume leave progress wait'.split(' '))
const clamp=(n,max)=>Math.min(max,Math.max(0,Math.floor(n)||0))
const post=event=>fetch('https://www.helious.xyz/pro3/api/flow',{
  method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(event),
  credentials:'omit',redirect:'error',referrerPolicy:'no-referrer',cache:'no-store',
  keepalive:true,signal:AbortSignal.timeout(8000)
}).catch(()=>{})

export function createFlow({store,client,send=post,now=Date.now,fresh=token,review=false}){
  let pref,run,last='',lastResult='',target='none',seq=0,start=0,lastBucket=0,finished=false
  const read=key=>{try{return JSON.parse(store.getItem(key))}catch{return null}}
  const write=(key,value)=>{try{store.setItem(key,JSON.stringify(value))}catch{}}
  const remove=key=>{try{store.removeItem(key)}catch{}}
  function begin(restore=false){
    const previous=restore&&read(pendingKey)
    if(previous&&previous.actor===pref.id&&valid(previous.run)&&
       Number.isInteger(previous.seq)&&previous.seq>0&&previous.seq<2048&&
       now()>=previous.start&&now()-previous.start<86400000){
      run=previous.run;seq=previous.seq;start=previous.start;target=previous.target
    }else{
      run=fresh();seq=0;start=now();target='none'
    }
    last=lastResult='';lastBucket=0;finished=false
  }
  function active(){
    if(!pref||!run||!valid(run))return false
    // Verify every send in case another tab switched it off.
    if(read(offKey)===true||read(storageKey)?.id!==pref.id){pref=run=null;return false}
    if(pref.until<=now()){
      remove(pendingKey)
      return startNew()
    }
    return true
  }
  function allow(on){
    try{
      if(!on){
        pref=run=null
        remove(storageKey);remove(pendingKey)
        write(offKey,true)
        return false
      }
      if(active())return true
      remove(offKey)
      return startNew()
    }catch{pref=run=null;return false}
  }
  function startNew(){
    if(read(offKey)===true)return false
    pref={id:fresh(),until:now()+week}
    write(storageKey,pref)
    begin()
    record('open','ok')
    return active()
  }
  function record(step,result='start',percent=0,code='-',choice){
    try{
      if(!active()||!steps.has(step)||!outcomes.has(result))return
      const extra=step==='report'||step==='attachment'
      if(finished&&!extra){
        if(!['choose','connect','import','backup','package'].includes(step))return
        begin()
      }
      if(['popup','upgrade','rollback','backup','none'].includes(choice))target=choice
      if(!['popup','upgrade','rollback','backup','none'].includes(target))target='none'
      if(result==='start'&&step===last&&lastResult==='start')return
      if(seq>=2048)return
      if(!extra&&result!=='leave'){
        if(last!==step||result==='start')lastBucket=0
        last=step;lastResult=result
        if(result==='ok'&&(step==='complete'||step==='save'&&target==='backup')){finished=true;remove(pendingKey)}
      }
      const data={actor:pref.id,client,code:/^D[0-9]{3}$/.test(code)?code:'-',
        ms:clamp(now()-start,86400000),percent:clamp(percent,100),result,run,seq:++seq,step,target,v:1}
      if(step==='sent'||step==='reboot'||review&&!finished)
        write(pendingKey,{actor:pref.id,run,start,seq,target})
      send(data)
    }catch{} // never let telemetry affect the operation or its recovery
  }
  function progress(n){
    const bucket=Math.floor(n/25)
    if(!last||lastResult==='fail'||bucket<=lastBucket||bucket>=4)return
    lastBucket=bucket
    record(last,'progress',n)
  }
  function leave(){if(last&&!finished)record(last,'leave')}
  function ref(){try{return active()?run:null}catch{return null}}
  function support(step,result){record(step,result)}
  try{
    const saved=read(storageKey)
    if(read(offKey)===true){
      remove(storageKey);remove(pendingKey)
    }else if(saved&&valid(saved.id)&&Number.isSafeInteger(saved.until)&&saved.until>now()&&saved.until<=now()+week){
      pref=saved;begin(review);record('open','ok')
    }else{
      remove(pendingKey)
      startNew()
    }
  }catch{pref=run=null}
  return {record,progress,allow,leave,ref,support}
}

export function mountFlow(platform,review){
  const idle=()=>{}
  const fallback={record:idle,progress:idle,leave:idle,ref:idle,support:idle}
  try{
    const box=document.getElementById('shareFlow')
    if(!box||location.origin!=='https://www.helious.xyz'||window.top!==window.self)return fallback
    const client=platform==='ios'?'web-ios':platform
    const flow=createFlow({store:localStorage,client,review})
    box.checked=!!flow.ref()
    box.onchange=()=>{box.checked=flow.allow(box.checked)}
    document.getElementById('flowChoice').hidden=false
    window.addEventListener('storage',e=>{
      if(!e.key||e.key===storageKey||e.key===offKey)box.checked=!!flow.ref()
    })
    window.addEventListener('pageshow',()=>{box.checked=!!flow.ref()})
    return flow
  }catch{return fallback}
}
