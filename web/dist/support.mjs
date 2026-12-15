import {reportURL} from './diagnostic.mjs'
import {hardwareDifferences} from './firmware.mjs'
import {programSize,sendPrograms} from './programs.mjs'

const $=id=>document.getElementById(id)
const working=['staging','first','second','switch','verify','staged','committing']

// Only retained for the lifetime of this form. A retry of the same request
// uses the same nonce. Nothing identifying is written to browser storage.
export function newTicket() {
  return Array.from(crypto.getRandomValues(new Uint8Array(32)),b=>b.toString(16).padStart(2,'0')).join('')
}

export function normalizeContact(input) {
  if(typeof input!=='string'||input.length>120||/[\u0000-\u001f\u007f]/.test(input))return ''
  const v=input.trim()
  if(/^[A-Za-z][A-Za-z0-9_-]{5,19}$/.test(v))return v
  if(/^[A-Za-z0-9_+%-]+(?:\.[A-Za-z0-9_+%-]+)*@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*\.[A-Za-z]{2,24}$/.test(v) && v.indexOf('@')<=64)return v
  const digits=v.replace(/[ ()-]/g,'')
  if(/^1[3-9]\d{9}$/.test(digits)||/^\+[1-9]\d{6,14}$/.test(digits))return digits
  return ''
}

export async function sendReport(report,ticket,input,include=false) {
  const contact=normalizeContact(input)
  if(!contact||!/^[0-9a-f]{64}$/.test(ticket))throw new Error('invalid form')
  if(include&&!programSize(report))throw new Error('unavailable')
  const record=report.web===14
    ? {...report,extra:{...report.extra,consent:include?'program-v1':'none'}}:report
  const response=await fetch(reportURL,{
    method:'POST',headers:{'Content-Type':'application/json'},
    body:JSON.stringify({v:3,ticket,contact,report:record}),
    credentials:'omit',redirect:'error',referrerPolicy:'no-referrer',
    cache:'no-store',keepalive:true,signal:AbortSignal.timeout(90000)
  })
  if(response.status!==201)throw new Error('unconfirmed')
  const receipt=await response.json()
  if(receipt?.received!==true || (include&&receipt.firmware!=='ready'))throw new Error('no receipt')
  return receipt
}

export function userMessage(r,{pending=false,noPages=false,online=false}={}) {
  if(pending||['sent','reboot'].includes(r.step)||r.issue==='D402')
    return ['安装结果待确认','请勿重复提交安装。等待耳机重启，重新连接后只做复核。']
  if(working.includes(r.step)||r.issue==='D401')
    return ['本次安装已停止',noPages?'本次未发送固件数据页，请先不要重复刷写。':'耳机可能已接收部分数据。请保留备份，不要重复刷写。']
  if(r.issue==='D114')return ['需要确认耳机状态','请先不要重新安装或清除数据。']
  if(r.issue==='D112'&&r.source==='web'){
    const names=hardwareDifferences([r.a,r.b])
    const what=names.length?names.join('、'):'启动程序或音频程序'
    return ['当前仅支持备份',what+'与已验证版本不同。本次没有写入固件。'+
      (r.zip?'备份已生成，请保存到本机。':'上传排障包即可反馈，无需反复连接。')]
  }
  if(r.issue==='D204'&&r.step==='hardware')return ['程序校验未通过','未取得稳定的校验值，无法判断兼容性。本次没有写入固件。']
  if(r.issue==='D304'&&r.zip)return ['固件下载未完成','已保留双耳备份。保持本页和耳机连接，网络恢复后继续下载。尚未写入耳机。']
  const halted=r.source==='zip'||r.step==='import'?'备份未通过检查':'暂时无法刷写'
  const titles={
    D100:'请换用支持蓝牙串口的浏览器',D101:'未选择耳机',D102:'未能连接耳机',D103:'未能连接双耳',
    D104:'蓝牙连接中断',D105:'耳机未正常响应',D110:'这款耳机暂不支持',
    D111:'双耳版本未能匹配',D112:'当前版本不适用',D113:'双耳电量不足',
    D201:'未能确认双耳',D202:'双耳连接发生变化',D203:'未能确认双耳',D204:'备份未能完成',
    D301:'旧版功能配置提示',D302:'未能确认耳机配置',D303:'无法读取这份备份',
    D304:'未能下载固件',D305:'当前版本不适用'
  }
  const info=r.issue==='D113'?(online?'双耳电量都需高于 20%。':'两耳电量均达到 60% 后才能安装。'):
    r.issue==='D100'?'可使用电脑或安卓手机的 Chrome。':
    r.source==='zip'||r.step==='import'?'原始文件没有改动。':
    r.zip?'备份已生成，可保存在本机。':''
  return [titles[r.issue]||halted,info+'本次没有写入固件。']
}


export function mountSupport(flow) {
  const container=$('diagnosis')
  if(!container?.replaceChildren)return {show(){},clear(){}}
  container.innerHTML=`
    <div class="support-line"><strong id="diagnosisTitle"></strong>
      <button id="openOffer" class="text" type="button">上传排障包</button>
    </div>
    <p id="advice"></p>
  `
  const modal=document.createElement('dialog')
  modal.id='failureDialog'
  modal.setAttribute('aria-labelledby','failedHeading')
  modal.setAttribute('aria-describedby','failedDetail')
  modal.innerHTML=`
    <div class="support-symbol" aria-hidden="true">!</div>
    <h2 id="failedHeading" tabindex="-1" autofocus></h2>
    <p id="failedDetail"></p>
    <div id="offer">
      <label for="contact" class="contactLabel">联系方式</label>
      <input id="contact" type="text" autocomplete="off" autocapitalize="none" autocorrect="off" spellcheck="false"
             placeholder="微信号、手机号或邮箱，任选一项" maxlength="120" required aria-describedby="contactHint reportStatus">
      <p id="contactHint">上传后，开发者会通过你留下的方式联系你。联系方式和排障包仅用于本次排障，保留 7 天。若已开启操作统计，会关联本次流程。</p>
      <div id="programOffer" hidden></div>
      <details><summary>排障包里有什么？</summary>
        <p>包含步骤和耗时、系统和浏览器类别、浏览器主版本、切后台情况、双耳型号和版本、电量、程序校验、功能设置、上报字段完整性、下载进度与中断原因、蓝牙指令编号、响应状态和写入进度。配对诊断仅含连接方式、双耳识别记录是否有效和匹配等状态。</p>
        <p>只有单独勾选才上传启动程序、音频程序和主控程序。程序可能含厂商写入的标识。不会上传整机备份、手机配对列表、蓝牙配对密钥或校准区。</p>
      </details>
    </div>
    <p id="reportStatus" role="status"></p>
    <div class="actions">
      <button type="button" class="secondary" id="skipEvidence">暂不上传</button>
      <button type="button" class="primary" id="sendEvidence">上传排障包</button>
    </div>
  `
  document.body.append(modal)
  const input=$('contact'),status=$('reportStatus'),skip=$('skipEvidence'),send=$('sendEvidence')
  let current, consent
  function offerPrograms(size){
    const box=$('programOffer')
    box.replaceChildren()
    box.hidden=!size
    consent=null
    if(!size)return
    const label=document.createElement('label')
    consent=document.createElement('input')
    consent.type='checkbox'
    consent.checked=false
    consent.onchange=()=>input.oninput()
    const caption=document.createElement('span')
    caption.textContent='同时上传完整程序固件（可选，约 '+(size/1000000).toFixed(1)+' MB）'
    const hint=document.createElement('small')
    hint.textContent='方便开发者复现。程序可能含厂商标识，不含配对密钥。'
    caption.append(hint)
    label.append(consent,caption)
    box.append(label)
  }
  function forget(){
    if(consent)consent.checked=false
    input.value=''
    input.removeAttribute('aria-invalid')
    status.textContent=''
  }
  function dismiss(){
    if(current?.recorded){current.upload?.abort();current=null;container.hidden=true;offerPrograms(0)}
    forget()
    if(modal.open)modal.close()
  }
  function clear(){
    current?.upload?.abort()
    current=null
    container.hidden=true
    offerPrograms(0)
    dismiss()
  }
  function open(){
    if(!current||modal.open)return
    forget()
    modal.querySelector('details').open=false
    send.textContent='上传排障包'
    modal.showModal()
  }
  $('openOffer').onclick=open
  skip.onclick=()=>{if(!skip.disabled){if(current)flow?.support(current.recorded?'attachment':'report','cancel');dismiss()}}
  modal.addEventListener('cancel',event=>{if(skip.disabled)event.preventDefault();else forget()})
  modal.addEventListener('close',()=>{if(!modal.open)dismiss()})
  window.addEventListener('pagehide',clear)
  input.oninput=()=>{
    input.removeAttribute('aria-invalid')
    status.textContent=''
    if(current){current.ticket=null;send.textContent='上传排障包'}
  }
  function show(report,options={}) {
    clear()
    if(report.issue==='D000'||report.issue==='D101')return
    const [title,detail]=userMessage(report,options)
    current={report,run:flow?.ref()}
    offerPrograms(programSize(report))
    modal.classList.remove('received')
    modal.querySelector('.support-symbol').textContent='!'
    container.hidden=false
    $('diagnosisTitle').textContent=$('failedHeading').textContent=title
    $('advice').textContent=$('failedDetail').textContent=detail
    $('offer').hidden=false
    send.disabled=skip.disabled=input.disabled=send.hidden=false
    skip.textContent='暂不上传'
    if(!options.inlineOnly)open()
  }
  send.onclick=async()=>{
    const incident=current
    if(!incident||send.disabled||send.hidden||!modal.open)return
    const contact=normalizeContact(input.value)
    if(!incident.recorded&&!contact){
      status.textContent='请填写一个有效的微信号、手机号或邮箱。'
      input.setAttribute('aria-invalid','true')
      input.focus()
      return
    }
    const include=incident.recorded||consent?.checked===true
    send.disabled=skip.disabled=input.disabled=true
    if(consent)consent.disabled=true
    status.textContent='正在上传…'
    try {
      incident.ticket??=newTicket()
      if(!incident.recorded){
        if(incident.run&&flow?.ref()===incident.run)incident.report.extra.run=incident.run
        else if(incident.report.extra)delete incident.report.extra.run
        flow?.support('report','start')
        await sendReport(incident.report,incident.ticket,contact,include)
        flow?.support('report','ok')
        if(current!==incident)return
      }
      if(include){
        incident.recorded=true
        input.value=''
        $('offer').hidden=true
        $('failedHeading').textContent='排障信息已收到'
        $('failedDetail').textContent='正在上传程序固件，请保持页面打开。网速较慢时可能需要几分钟。'
        status.textContent=''
        incident.upload=new AbortController()
        skip.textContent='停止上传附件'
        skip.disabled=false
        send.textContent='上传附件中…'
        flow?.support('attachment','start')
        await sendPrograms(incident.report,incident.ticket,incident.upload.signal)
        flow?.support('attachment','ok')
        if(current!==incident)return
      }
      current=null
      forget()
      offerPrograms(0)
      container.hidden=true
      $('offer').hidden=true
      $('failedHeading').textContent='排障包已提交'
      $('failedDetail').textContent=include?'联系方式和程序固件已收到。可以关闭页面，等待开发者联系。':'联系方式已收到。可以关闭页面，等待开发者联系。'
      send.hidden=true
      skip.textContent='知道了'
      modal.querySelector('.support-symbol').textContent='✓'
      modal.classList.add('received')
      skip.disabled=false
      skip.focus()
    } catch {
      if(current!==incident)return
      flow?.support(incident.recorded?'attachment':'report','fail')
      send.disabled=skip.disabled=false
      if(incident.recorded){
        // The small report is already durable. Do not submit it a second time.
        $('failedDetail').textContent='联系方式和排障信息已收到。固件附件未确认上传成功。可以关闭页面等待联系，也可以只重试附件。'
        skip.textContent='关闭'
        send.textContent='重试附件'
        container.hidden=true
        return
      }
      status.textContent='未确认上传成功。可以只重试上传，无需重新刷机。'
      send.textContent='重试上传'
      input.disabled=false
      if(consent)consent.disabled=false
    }
  }
  return {show,clear}
}
