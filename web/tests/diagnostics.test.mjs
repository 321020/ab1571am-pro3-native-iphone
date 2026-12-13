import {test} from 'node:test'
import assert from 'node:assert/strict'
import {newReport,configFindings,advice,reportURL,classify} from '../dist/diagnostic.mjs'
import {sendReport,newTicket,normalizeContact,userMessage} from '../dist/support.mjs'
import {inspectConfigPair,ORIGINAL,BOOT,DSP} from '../dist/firmware.mjs'
import {readFileSync} from 'node:fs'

import {area} from './fixture-config.mjs'
test('same blank sample can coexist with different binding records, and distinct program settings',async()=>{
  const a=area(11), b=area(33,[0,0,1])
  const pair=await inspectConfigPair([a,b])
  assert.equal(pair.sample,'ff')
  assert.equal(pair.bindings,'distinct')
  assert.deepEqual(pair.flags,[['00','01','00'],['00','00','01']])
  const log=newReport('zip')
  await log.areas([a,b])
  const report=log.snapshot()
  assert.equal(report.issue,'D000')
  assert.equal(report.web,14)
  assert.match(advice(report).info.join(),/另一耳 FB03/)
  assert.match(advice(report).info.join(),/抽样误判/)
  assert.doesNotMatch(JSON.stringify(report),/0b0b0b0b|21212121|F33E|F33F/i)
})
test('missing, unusual length, duplicate ear and checksum corruption are distinguishable',async()=>{
  const log=newReport('live'),a=area(11)
  await log.areas([area(7,[null,1,1]),a])
  assert.match(configFindings(log.r).join(),/连接耳 FC04 未找到/)
  await log.areas([a,area(8,[0,1,[1,2]])])
  assert.equal(log.snapshot().issue,'D000')
  assert.match(configFindings(log.r).join(),/FB00 长度异常/)
  await log.areas([a,a])
  assert.equal(log.snapshot().issue,'D203')
  const damaged=area(18);damaged[45]^=1
  await assert.rejects(log.areas([a,damaged]),/校验失败/)
})
test('no arbitrary text, filenames, device identities or hardware payloads reach reports',async t=>{
  const f=t.mock.method(globalThis,'fetch',async(url,options)=>{
    assert.equal(url,reportURL)
    assert.equal(options.method,'POST')
    assert.equal(options.redirect,'error')
    assert.equal(options.credentials,'omit')
    assert.equal(options.referrerPolicy,'no-referrer')
    assert.equal(options.headers['Content-Type'],'application/json')
    assert.ok(options.body.length<3072)
    assert.doesNotMatch(JSON.stringify(JSON.parse(options.body).report),/secret|arbitrary|customer|superuser|ID-TOKEN|data:|file:|@|00:11|12:AB|F33F/i)
    const body=JSON.parse(options.body)
    assert.equal(body.v,3);assert.equal(body.contact,'tester@example.invalid')
    assert.match(body.ticket,/^[a-f0-9]{64}$/)
    return new Response('{"received":true}',{status:201})
  })
  const log=newReport('web')
  log.profile({build:'a@b.c',name:'ID-TOKEN',model:'customer',sdk:'test_secret'})
  log.device({hash:ORIGINAL,version:'arbitrary zip filename',levels:[81,99],state:[257,257],raw:'superuser'})
  log.region(0,BOOT,DSP)
  for(let i=0;i<40;i++)log.step(i%2?'inspect':'config')
  log.step('customer')
  const report=log.snapshot(new Error('secret 12:AB:00:11:'+['AC','21'].join(':')))
  assert.equal(report.trace.length,20)
  assert.equal(report.trace[0].step,'start')
  assert.equal(f.mock.callCount(),0)
  assert.equal((await sendReport(report,newTicket(),'tester@example.invalid')).received,true)
  assert.equal(f.mock.callCount(),1)
})
test('do not show saved unless server gives a valid receipt, no resends',async t=>{
  const report=newReport('zip').snapshot(new Error('invalid'))
  for(const status of [413,429,503,200,201]){
    const mock=t.mock.method(globalThis,'fetch',async()=>new Response('{"code":"wrong"}',{status}))
    await assert.rejects(sendReport(report,newTicket(),'tester@example.invalid'))
    assert.equal(mock.mock.callCount(),1)
    mock.mock.restore()
  }
})
test('an ambiguous write never gets instructions to repeat or silently downgrade',()=>{
 for(const stage of ['staging','switch','first','second','verify','staged','committing','sent','reboot']){
   const log=newReport('web');log.step(stage)
   const note=advice(log.snapshot(new Error('耳机响应超时（1c11）')))
   assert.match(note.action,/停止|不要重复提交/)
 }
 assert.equal(classify(new Error('无法区分两耳的备份数据，已停止。'),'backup'),'D201')
 assert.equal(classify(new Error('关键配置缺失或与已验证的设备不符。'),'package'),'D301')
})
test('diagnostic page permits only opt-in support endpoints and has no installation path',()=>{
  const src=name=>readFileSync(new URL('../dist/'+name,import.meta.url),'utf8')
  const page=src('check.html'), code=src('check.mjs')
  assert.match(page,/connect-src https:\/\/www.helious.xyz\/pro3\/api\/report https:\/\/www.helious.xyz\/pro3\/api\/firmware;/)
  assert.doesNotMatch(code,/\.commit\(|\bstage\(|prepareRelease|fetchRelease|localStorage\.setItem|sendBeacon|\bfetch\(/)
  assert.match(code,/onlyReads\(link\)/)
  assert.doesNotMatch(src('support.mjs'),/FormData|sendBeacon|XMLHttpRequest|innerHTML\s*=\s*[^\x60]/)
})

test('the customer sees no engineering data, extra testing tasks or share code',()=>{
  const source=name=>readFileSync(new URL('../dist/'+name,import.meta.url),'utf8')
  const landing=source('index.html'),help=source('support.mjs')
  assert.doesNotMatch(landing,/check\.html|自助排障|排障码|开启本页异常上报|自动上报/)
  assert.doesNotMatch(help,/复制诊断|复制排障码|打开只读排查|FB03|FC04|FB00|sheet\.innerHTML|sendBeacon/)
  for(const issue of ['D201','D301','D302','D499']){
    const [title,text]=userMessage({issue,step:'package',zip:true})
    assert.doesNotMatch(title+text,/D\d{3}|FB03|FC04|排障码|ZIP|复现|重新连接/)
    assert.match(text,/没有写入/)
  }
  for(const step of ['staging','first','second','switch','verify','staged','committing','sent','reboot']){
    const [title,text]=userMessage({issue:'D104',step})
    assert.match(text,/不要重复|请勿重复/)
    assert.doesNotMatch(title+text,/没有写入/)
  }
  assert.match(userMessage({issue:'D104',step:'connect'},{pending:true})[1],/复核/)
})


test('contact input is validated locally; no inbox, message polling or persistent contact storage',async t=>{
  const fetch=t.mock.method(globalThis,'fetch',async()=>{throw Error('unexpected network')})
  for(const invalid of ['', ' ', 'abc@', 'aaa@foo..org','12345','123456789012345678','name\n@example.org','test abc','https://example.com','<script>','x'.repeat(121)]){
    assert.equal(normalizeContact(invalid),'')
    await assert.rejects(sendReport({},newTicket(),invalid))
  }
  assert.equal(fetch.mock.callCount(),0)
  assert.equal(normalizeContact('  test_1234  '),'test_1234')
  assert.equal(normalizeContact('+1 (202) 555-0104'),'+12025550104')
  assert.equal(normalizeContact('  inbox+test@example.invalid '),'inbox+test@example.invalid')
  const help=readFileSync(new URL('../dist/support.mjs',import.meta.url),'utf8')
  assert.doesNotMatch(help,/supportInbox|readReply|localStorage|sessionStorage|setInterval|visibilitychange|等待开发者回复|排障码/)
  assert.match(help,/联系方式/)
  assert.match(help,/autocomplete="off"/)
})
