// Only fixed, non-identifying observations may enter this object.
// The UI never serializes an Error, profile, transport, archive, UUID or raw response.
import {ORIGINAL,PATCHED,POPUP_MCU,targetForHash,BOOT,DSP,sha256,inspectConfigPair,hardwareDifferences,programProfile} from './firmware.mjs'
import {capturePrograms} from './programs.mjs'
import {newEvidence,programMap} from './evidence.mjs'
export const reportURL='https://www.helious.xyz/pro3/api/report'
export const steps={
  start:'打开页面', connect:'连接串口', model:'核对双耳型号', inspect:'核对主控和电量',
  hardware:'核对启动程序和 DSP', ready:'预检完成', backup:'读取双耳', snapshot:'校验备份',
  archive:'生成备份', package:'校验安装条件', download:'获取成品包', import:'核对恢复文件',
  offline:'读取本机 ZIP', config:'检查独立配置', staging:'暂存前复查', first:'暂存第一耳',
  switch:'切换连接耳', second:'暂存第二耳', verify:'核对暂存', staged:'等待安装确认',
  committing:'提交前复核', sent:'提交结果待确认', reboot:'重启后复核', complete:'复核完成'
}
const pause='请保留备份，不要反复刷写或手动修改配置。'
export const reasons={
  D000:['只读检查完成','原生控制由目标主控提供。弹窗和卡片仅供参考，安装前仍会复核两耳。'],
  D100:['当前浏览器不能连接耳机','请在电脑 Chrome 或安卓版 Chrome 138 及以上版本中打开。已有备份时也可直接检查 ZIP。'],
  D101:['没有选中耳机','在系统蓝牙中配对，检查浏览器附近设备权限，关闭占用耳机的其他页面。'],
  D102:['串口授权或连接失败','请在独立标签页中打开，检查系统授权，并关闭其他耳机管理程序。'],
  D103:['未确认双耳通信','保持两耳在仓外，等它们互联。确认没有另一个手机或工具占用耳机。'],
  D104:['蓝牙响应超时或中断','保留本页诊断记录。若尚未开始写入，可让双耳靠近手机、保持页面亮屏并关闭其他耳机工具。'],
  D105:['设备拒绝请求或回复异常','不要把通信错误当成型号不匹配。可以上传排障包。'],
  D110:['型号、平台或分区不匹配','只支持已核对的第三方 Pro 3。请勿套用其他型号的固件。'],
  D111:['双耳主控、版本或角色不一致','请停止安装，核对两耳是否来自同一副，避免连接角色在检测时变化。'],
  D112:['启动程序或 DSP 不匹配','可保留已生成的备份，当前成品包不适用。'],
  D113:['双耳电量未达要求','请在两耳电量均达到 60% 后再做预检。'],
  D114:['升级状态需要核实','两耳状态不一致或已有未结束的更新。请勿重试、清除或覆盖暂存数据。'],
  D201:['两耳的同一抽样页相同','网页比对的 256 字节可能正好相同，不能据此认定两耳相同。请用只读检查核对两耳独立配置。'],
  D202:['备份期间数据或连接角色变化','本次未能保持稳定的双耳对应关系。保持耳机在仓外，先做只读检查。'],
  D203:['两份数据无法可靠区分','无法核对独立的双耳记录。请保持原状，不要继续安装。'],
  D204:['分区校验或读回不一致','没有得到可信的完整读回。请停止安装，不要使用未校验的数据。'],
  D301:['旧版功能配置限制','当前版本仅提示功能差异。安装前仍会核验硬件、双耳身份和数据完整性。'],
  D302:['配置记录重复、格式异常或校验失败','记录无法按参考格式解析，不能判断实际功能是否已启用。'+pause],
  D303:['备份文件未通过核验','请选择本站原样保存的双耳 ZIP，不要解压、编辑或重新压缩。'],
  D304:['安装包暂时无法下载','检查网络。已通过的备份仍可保存，未开始写入时可重新校验目标包。'],
  D305:['主控或目标版本不适用','请核对原版和修改版的区别。不同构建不能只凭名称或版本文字决定是否安装。'],
  D401:['暂存未确认完成','可能只有一部分数据到达耳机。请停止操作，保留备份。'],
  D402:['安装结果待复核','不要重复提交。等双耳重启并连接手机后，只在原页面重连复核。'],
  D499:['未能完成此步骤',pause]
}
export const keys=['FC04','FB03','FB00']
const unknown='-'
export function configFindings(r) {
 const issues=[]
 for(const [i,ear] of [r.a,r.b].entries()){
   const name=i?'另一耳':'连接耳'
   for(const [k,key] of keys.entries()){
     const v=ear.keys[k]
     if(v===unknown)continue
     const mismatch=k===2?!['00','01'].includes(v):v!==(k===0?'00':'01')
     if(mismatch)issues.push(name+' '+key+' '+({'--':'未找到有效记录','!!':'长度异常','++':'重复'}[v]??('读到 '+v+'，仅供参考')))
   }
 }
 return issues
}
export function deviceIssue(r) {
 if(!programProfile([r.a,r.b]) && [r.a,r.b].some(e=>e.boot!==unknown&&e.boot!==BOOT||e.dsp!==unknown&&e.dsp!==DSP))return 'D112'
 if(['same','missing'].includes(r.binding))return 'D203'
 if(['ff','zero','equal'].includes(r.sample)&&r.binding!=='distinct')return 'D201'
 if(r.a.mcu!==unknown && !targetForHash(r.a.mcu))return 'D305'
 return 'D000'
}
export function classify(err,step) {
 const m=String(err?.message??'')
 if(/无法区分两耳的备份数据/.test(m))return 'D201'
 if(/关键配置缺失/.test(m))return 'D301'
 if(/关键配置|配置记录|NVDM/.test(m))return 'D302'
 if(/无法区分两耳|识别记录|两份备份完全相同/.test(m))return 'D203'
 if(/备份数据与初始|备份期间|连接角色|角色意外|备份中连接耳/.test(m))return 'D202'
 if(/未发现另一耳|转发目标|另一耳拒绝|双耳连接信息/.test(m))return 'D103'
 if(/电量.*(20|60)/.test(m))return 'D113'
 if(/无法确认双耳电量/.test(m))return 'D105'
 if(/启动程序|DSP/.test(m))return 'D112'
 if(/不同步|暂存区有|未完成或未知/.test(m))return 'D114'
 if(/双耳.*不一致|版本不一致/.test(m))return 'D111'
 if(/型号标识|平台|SDK|分区表|升级分区|构建信息/.test(m))return 'D110'
 if(err?.name==='DownloadError')return 'D304'
 if(err?.name==='NotFoundError')return 'D101'
 if(['NotAllowedError','SecurityError'].includes(err?.name)||/打开蓝牙串口/.test(m))return 'D102'
 if(/超时|中断|失效/.test(m)||err?.name==='NetworkError')return 'D104'
 if(/拒绝|回复|无效的页/.test(m))return 'D105'
 if(/校验值|读取|备份页|快速备份/.test(m))return 'D204'
 if(/目标|版本|主控|成品包/.test(m))return 'D305'
 if(['import','offline'].includes(step))return 'D303'
 if(['sent','reboot'].includes(step))return 'D402'
 if(writing.has(step))return 'D401'
 return 'D499'
}
const writing=new Set(['staging','first','second','switch','verify','staged','committing'])
const sampleText={ff:'两耳抽样页均为空白（FF）',zero:'两耳抽样页均为零',equal:'两耳抽样内容相同',different:'两耳抽样内容不同','-':'未检查'}
const bindingText={distinct:'两耳识别记录可区分',same:'两耳识别记录相同',missing:'缺少有效的双耳识别记录','-':'未核对识别记录'}
const firmwareName=hash=>hash===ORIGINAL?'原版主控':hash===POPUP_MCU?'原生控制弹窗版':hash===PATCHED?'修改版主控':hash===unknown?'未核实主控':'其他主控'
export function advice(r) {
 const [title,action]=reasons[r.issue]
 const items=configFindings(r)
 const checks=[]
 if(r.sample!==unknown)checks.push(sampleText[r.sample])
 if(r.binding!==unknown)checks.push(bindingText[r.binding])
 if(r.binding==='distinct' && ['ff','zero','equal'].includes(r.sample)) checks.push('固定页无法区分双耳，但独立记录不同，存在抽样误判。')
 if(r.issue==='D112')checks.push(...hardwareDifferences([r.a,r.b]).map(part=>part+'未匹配'))
 const stop=['sent','reboot'].includes(r.step)?reasons.D402[1]:writing.has(r.step)?reasons.D401[1]:action
 return {title, action:stop, info:[...items,...checks], firmware:firmwareName(r.a.mcu)}
}
function blankEar() {
 return {level:-1,state:-1,mcu:'-',boot:'-',dsp:'-',keys:['-','-','-'],offsets:[-1,-1,-1]}
}
const bounded=(v,re)=>typeof v==='string'&&re.test(v)?v:unknown
const hashRE=/^[0-9a-f]{64}$/
export function newReport(source) {
 const ua=globalThis.navigator?.userAgent??''
 const platform=/Android/i.test(ua)?'android':/iPhone|iPod|iPad/i.test(ua)?'ios':/Win|Mac|Linux|X11/i.test(ua)?'desktop':'other'
 const browser=/Edg\//.test(ua)?'edge':/Chrome\//.test(ua)?'chrome':'other'
 const evidence=newEvidence()
 let attach
 const r={v:1,web:14,source,platform,browser,issue:'D499',step:'start',mode:'none',target:'none',percent:0,seconds:0,
  zip:false,model:'-',version:'-',build:'-',sdk:'-',sample:'-',binding:'-',command:'-',a:blankEar(),b:blankEar(),trace:[]}
 let transfer
 function transferring(e){
    const bound=(v,m)=>Number.isFinite(v)?Math.max(0,Math.min(m,Math.floor(v))):0
    const reason=['idle','network','http','url','length','range','content','short'].includes(e.reason)?e.reason:'-'
    transfer={bytes:bound(e.bytes,2355200),tries:bound(e.attempt,4),resumes:bound(e.resumes,3),
      ms:bound(e.elapsed,86400000),idle:bound(e.idle,86400000),status:bound(e.status,599),reason}
    r.percent=Math.min(99,Math.floor(100*transfer.bytes/2355200))
 }
 const start=performance.now()
 function tick(){r.seconds=Math.min(86400,Math.max(0,Math.floor((performance.now()-start)/1000)))}
 function step(name){
  if(!Object.hasOwn(steps,name))return
  tick();r.step=name
  if(r.trace.at(-1)?.step!==name){
   if(r.trace.length===20)r.trace.splice(1,1)
   r.trace.push({step:name,s:r.seconds})
  }
 }
 step('start')
 function profile(p){
  if(p?.model==='A3065')r.model='A3065'
  if(p?.build)r.build=bounded(p.build,/^20\d\d\/\d\d\/\d\d \d\d:\d\d:\d\d GMT [+-]\d\d:\d\d$/)
  if(p?.sdk)r.sdk=bounded(p.sdk.match(/^IoT_SDK_for_BT_Audio_(V\d{1,3}\.\d{1,3}\.\d{1,3})(?:[._]|$)/)?.[1],/^V\d{1,3}\.\d{1,3}\.\d{1,3}$/)
 }
 function device(d){
  if(!d)return
  r.version=bounded(d.version,/^V\d{1,3}\.\d{1,3}\.\d{1,4}\.\d{1,4}$/)
  for(const [i,e] of [r.a,r.b].entries()){
     e.level=d.levels[i];e.state=d.state[i];e.mcu=bounded(d.hashes?.[i]??d.hash,hashRE)
  }
 }
 function region(i,boot,dsp){
  const e=i?r.b:r.a
  e.boot=bounded(boot,hashRE);e.dsp=bounded(dsp,hashRE)
 }
 function progress(done,total){
  if(total>0)r.percent=Math.max(0,Math.min(100,Math.floor(100*done/total)))
 }
 async function areas(pair){
  const {flags,offsets,bindings,sample,relation,info}=await inspectConfigPair(pair,(i,v)=>evidence.observe('config',i,v))
  for(const [i,e] of [r.a,r.b].entries()){
   e.keys=flags[i];e.offsets=offsets[i]
  }
  r.binding=bindings;r.sample=sample
  evidence.observe('relation',-1,relation)
  evidence.observe('info',-1,info)
  return {flags,info}
 }
 async function programs(images) {
  // Only walk the trusted MCU region of a pair that passed snapshot checks.
  // Both sides have the exact same program. Reuse the comparison, not bytes.
  try{
    attach=undefined
    if(r.a.mcu==='-' || r.a.mcu!==r.b.mcu)return
    attach=await capturePrograms(images,r)
    if(targetForHash(r.a.mcu))return
    const map=await programMap(images[0],sha256)
    for(const i of [0,1])evidence.observe('blocks',i,map)
  }catch{}
 }
 async function archive(images){
  // Only the validated local ZIP path calls this. Do not assign an observed
  // version, charge, active state or timestamp the archive doesn't contain.
  for(const [i,e] of [r.a,r.b].entries()){
   const b=images[i]
   e.mcu=await sha256(b.subarray(0x1ca000,0x408000))
   region(i,await sha256(b.subarray(0x3000,0x13000)),await sha256(b.subarray(0x14000,0x1ca000)))
  }
  r.model='A3065';r.zip=true
  await programs(images)
  await areas(images.map(b=>b.subarray(0x7f0000)))
 }
 function snapshot(err,explicit){
  tick()
  const out=JSON.parse(JSON.stringify(r))
  out.debug=evidence.snapshot(err)
  const {cause,events}=out.debug
  const direct=new Map([
    ['service','D102'],['open','D102'],['timeout','D104'],['malformed','D105'],['write-end','D104'],['read-end','D104'],
    ['version-pair','D111'],['mcu-pair','D111'],['build','D111'],['config-digest','D204'],
    ['digest-scope','D204'],['digest-empty','D204'],['digest-drift','D204'],['digest-read','D204'],['page-format','D204'],
    ['mcu-invalid','D204'],
    ['nvdm-gate','D301'],['nvdm-key','D302'],['nvdm-duplicate','D302'],['nvdm-binding','D203'],
    ['nvdm-model','D110'],['identity-value','D203'],['identity-format','D203'],['role-drift','D202'],
    ['archive-target','D305'],['packet','D305'],['mcu-payload','D305'],['content','D304'],
    ['snapshot-mcu','D204'],['staged-image','D114'],['blank-data','D114'],['stage-state','D114']
  ])
  out.issue=explicit??(err?(direct.get(cause.why)??classify(err,r.step)):deviceIssue(r))
  if((out.debug.review||r.step==='sent')&&out.issue!=='D101')out.issue='D402'
  // Preserve the last complete preflight in a/b, and the partial/latest
  // per-role observations in debug. Never guess a missing peer value.
  if(!out.zip)for(const [i,ear] of [out.a,out.b].entries()){
    const latest=out.debug.ears[i]
    for(const key of ['level','state','mcu','boot','dsp'])
      if(ear[key]===-1||ear[key]==='-')ear[key]=latest[key]
  }
  if(err?.observed) {
    out.model=bounded(err.observed.model,/^A\d{4}$/)
    out.build=bounded(err.observed.build,/^20\d\d\/\d\d\/\d\d \d\d:\d\d:\d\d GMT [+-]\d\d:\d\d$/)
    out.sdk=bounded(err.observed.sdk,/^V\d{1,3}\.\d{1,3}\.\d{1,3}$/)
  }
  if(['ff','zero','equal'].includes(err?.sample))out.sample=err.sample
  const id=String(err?.message??'').match(/（([0-9a-f]{4})）/i)?.[1]?.toLowerCase()
  if(id&&/^(0301|1e08|0d00|0d01|040[23]|043[13]|0a00|0cd[467]|1c(01|06|07|08|0a|11|12|14|1b|1c))$/.test(id))out.command=id
  const failed=events.findLast?.(e=>['timeout','invalid','refused','failed','unmatched'].includes(e.out))
  if(failed)out.command=failed.cmd
  out.extra=JSON.parse(JSON.stringify(evidence.extra))
  if(transfer)out.extra.transfer={...transfer}
  if(out.issue!=='D000'&&out.issue!=='D101')attach?.(out)
  return out
 }
 return {r,step,profile,device,region,progress,transferring,areas,archive,programs,evidence,snapshot}
}
