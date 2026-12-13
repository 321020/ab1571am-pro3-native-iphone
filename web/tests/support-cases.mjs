// Schema interoperability tests. All records, times and protocol events are
// manufactured in memory. Never load files, use serial, or send any report.
import {area} from './fixture-config.mjs'
import {newReport} from '../dist/diagnostic.mjs'
import {BOOT,DSP,ORIGINAL,PATCHED} from '../dist/firmware.mjs'
import {fault} from '../dist/evidence.mjs'
import {frame} from '../dist/reader.mjs'

const outputs={}
const baseVersion='V310.1.865.11'
function event(log,cmd,ear,out='ok',ack=false) {
  const q=cmd===0x403 ? frame(0xd01,[5,1,...frame(cmd,[0,1,0,131,127,8])]) : frame(cmd,[ear])
  const token=log.evidence.send(q,1)
  if(ack)log.evidence.interim(0xd01,[token])
  log.evidence.finish(token,out)
}
async function simulate(name,step,issue,why='-',ear=-1,at=-1,detail=-1) {
  const source=name.endsWith('-zip')?'zip':name.endsWith('-live')?'live':'web'
  const log=newReport(source)
  log.step(step)
  if(name!=='invalid-zip'){
    log.profile({model:'A3065'})
    log.device({levels:[92,88],state:[65535,65535],version:baseVersion,hash:ORIGINAL})
    for(const i of [0,1])log.region(i,BOOT,DSP)
    if(source!=='zip'){
      log.evidence.observe('connection',-1,'picker')
      log.evidence.observe('routes',-1,1)
      for(const i of [0,1]){
        log.evidence.observe('version',i,i&&name==='versions-contrast'?'V310.1.865.10':baseVersion)
        event(log,0x1c07,i)
      }
    }
    if(name==='hashes-contrast')log.r.b.mcu=PATCHED
    if(name.endsWith('-contrast') && name.includes('Timeout'))event(log,0x403,1,'timeout',name==='ackTimeout-contrast')
    if(name==='refused-stage')event(log,0x1c08,0,'refused')
    if(name==='lostCommit-stage')event(log,0x1c11,0,'timeout')
    if(['package','config','staging','first','second','sent','download'].includes(step)) {
      const flags=name.startsWith('peerFlag')||name.startsWith('all')?[0,0,0]:name.startsWith('both')?[0,1,2]:[0,1,0]
      const left=area(11,name.startsWith('localMissing')?[null,1,0]:[0,1,0])
      const right=name.startsWith('same')?left.slice():area(33,flags)
      if(!/^(all|equal|same)/.test(name))right[0x8300]=123
      await log.areas([left,right])
      log.r.zip=source!=='live'
    }
    if(name==='all-main')log.evidence.observe('match',-1,'ordered')
    if(name==='mismatch-main')log.evidence.observe('match',-1,'same')
    if(name==='swapped-main')log.evidence.observe('match',-1,'swapped')
  }
  const r=log.snapshot(why==='-'?null:fault(new Error('fixture'),why,ear,at,detail),issue)
  r.seconds=0
  for(const point of r.trace)point.s=0
  for(const item of r.debug.events)item.ms=item.out==='timeout'?10000:1
  if(name==='refused-stage')r.debug.events.at(-1).status=15
  if(name==='partial-stage')Object.assign(r.debug,{sent:[8,0],ack:[6,0],pass:0})
  if(name==='decline2-stage')Object.assign(r.debug,{sent:[6608,0],ack:[6608,0],pass:1})
  if(name==='lostCommit-stage')Object.assign(r.debug,{sent:[6608,6608],ack:[6608,6608],pass:1})
  if(name==='localMissing-main')r.debug.ears[0].old[0]=1
  if(name.startsWith('equal'))r.sample='ff'
  return r
}

for(const spec of [
  ['all-main','package','D301','nvdm-gate',1],
  ['localMissing-main','package','D301','nvdm-gate',0],
  ['peerFlag-main','package','D301','nvdm-gate',1],
  ['versions-contrast','inspect','D111','version-pair'],
  ['hashes-contrast','inspect','D111','mcu-pair'],
  ['ackTimeout-contrast','backup','D104','timeout'],
  ['bareTimeout-contrast','backup','D104','timeout'],
  ['crc-contrast','snapshot','D302','nvdm-crc',1,12],
  ['header-contrast','snapshot','D302','nvdm-header',0,4096],
  ['http-contrast','download','D304','http',-1,-1,503],
  ['size-contrast','download','D304','length',-1,-1,200],
  ['fragile-main','backup','D203','identity-value',0,-1,1],
  ['mismatch-main','backup','D203','identity-same'],
  ['swapped-main','backup','D203','identity-swap'],
  ['badDigest-main','backup','D204','config-digest',0,0x7ef000],
  ['partial-stage','first','D104','timeout'],
  ['lostCommit-stage','sent','D402','timeout'],
  ['decline2-stage','second','D105','status'],
  ['refused-stage','staging','D105','status'],
  ['echo-stage','staging','D401','active-echo'],
  ['download503-stage','download','D304','http',-1,-1,503],
  ['bad-stage','backup','D204','digest-read'],
  ['invalid-zip','offline','D303','archive-size']
]){
  const result=await simulate(...spec)
  const {extra,...legacy}=structuredClone(result)
  const {info,...v12}=extra
  outputs['web12-'+spec[0]+'.json']={...legacy,web:12,extra:v12}
  outputs['check-'+spec[0]+'.json']={...legacy,web:11}
  // Reproduce old recipe failures only for legacy reports. For web 13,
  // exercise a genuine downstream failure with the same preferences.
  if(result.issue==='D301'){
    result.issue='D304'
    result.debug.cause={why:'http',ear:-1,at:-1,detail:503}
    result.step='download'
    result.trace.push({step:'download',s:result.seconds})
  }
  outputs['web13-'+spec[0]+'.json']={...result,web:13}
  outputs['web14-'+spec[0]+'.json']=result
}
for(const spec of [
  ['good-zip','D000'],['good-live','D000'],['equal-main','D201'],['equal-live','D201'],
  ['peerFlag-main','D301'],['peerFlag-zip','D301'],['localMissing-main','D301'],
  ['localMissing-zip','D301'],['both-main','D301'],['both-zip','D301'],
  ['same-live','D203'],['all-live','D301'],['invalid-zip','D303']
]){
  const [name,issue]=spec
  const {debug,extra,...legacy}=await simulate(name,name==='invalid-zip'?'offline':'config',issue)
  outputs['sim-'+name+'.json']={...legacy,web:8}
}
const stalled=newReport('web')
stalled.r.target='upgrade'
stalled.r.zip=true
stalled.step('download')
stalled.transferring({bytes:1506828,attempt:4,resumes:2,reason:'idle',
                      elapsed:420000,idle:180000,status:206})
outputs['web14-interrupted.json']=stalled.snapshot(fault(Object.assign(new Error('fixture'),{name:'DownloadError'}),'content',-1,-1,206))
process.stdout.write(JSON.stringify(outputs))
