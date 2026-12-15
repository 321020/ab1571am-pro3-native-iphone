import assert from 'node:assert/strict'
import test from 'node:test'
import {readFileSync} from 'node:fs'
import {catalogURL,queryCatalog,chooseUpdate,twinVersions} from '../dist/updates.mjs'
import {POPUP_MCU,ORIGINAL,PATCHED} from '../dist/firmware.mjs'
import {stageUpdate,verifyUpdate} from '../dist/fota.mjs'

const directory=JSON.parse(readFileSync(new URL('../dist/updates.json',import.meta.url),'utf8'))
const product={model:'A3065',platform:'AB157x'}
const v=n=>'V310.1.865.'+n
const device={versions:[v(120),v(9)],hashes:[ORIGINAL,'ae'.repeat(32)]}
const lookup=(d=device,cat=directory,p=product)=>chooseUpdate(cat,p,d)
test('numeric older revision selects one popup release without per-revision entries',()=>{
  for(const [a,b] of [[11,11],[10,9],[9,10],[11,12],[12,11],[99,121],[700,9909]]){
    for(const hashes of [[ORIGINAL,PATCHED],[POPUP_MCU,ORIGINAL],device.hashes]){
      const offer=lookup({versions:[v(a),v(b)],hashes})
      assert.equal(offer.status,'available')
      assert.equal(offer.version,v(Math.min(a,b)))
    }
  }
  assert.equal(lookup({...device,hashes:[POPUP_MCU,POPUP_MCU]}).status,'current')
  assert.equal(lookup(device,{...directory,releases:[]}).status,'unsupported')
  for(const variant of [{model:'A3049'},{platform:'AB1562'}]){
    assert.equal(lookup(device,directory,{...product,...variant}).status,'unsupported')
  }
  for(const s of ['V310.1.866.2','V310.1.865.x','V310.1.865.-1','v310.1.865.3','V310.1.865.12x']){
    assert.equal(twinVersions([v(11),s]),null)
  }
})
test('the catalog cannot inject arbitrary URLs, release payloads or ambiguous duplicates',async t=>{
  const row=directory.releases[0]
  for(const change of [{target:'upgrade'},{mcu:ORIGINAL},{package:'0'.repeat(64)},{label:''}]){
    assert.throws(()=>lookup(device,{...directory,releases:[{...row,...change}]}))
  }
  assert.throws(()=>lookup(device,{...directory,releases:[row,row]}))
  const mock=t.mock.method(globalThis,'fetch',async(url,opts)=>{
    assert.equal(url,catalogURL)
    assert.equal(opts.redirect,'error')
    assert.equal(opts.credentials,'omit')
    assert.equal(opts.body,undefined)
    const response=new Response(JSON.stringify(directory))
    Object.defineProperty(response,'url',{value:'https://example.invalid'})
    return response
  })
  await assert.rejects(queryCatalog())
  assert.equal(mock.mock.callCount(),1)
  const link={request(){assert.fail('unissued image must not contact a device')}}
  assert.throws(()=>stageUpdate(link,{image:new Uint8Array()},()=>{},()=>{}))
})
test('new home has one update flow, with maintenance separate and consent before writes',()=>{
  const file=name=>readFileSync(new URL('../dist/'+name,import.meta.url),'utf8')
  const html=file('index.html'),app=file('update-app.mjs')
  assert.match(html,/maintenance\.html/)
  assert.doesNotMatch(html,/name="target"|id="backupOnly"|id="archiveFile"/)
  assert.match(html,/确认升级/)
  assert.match(app,/查询更新/)
  assert.doesNotMatch(app,/checkHardware|identifyModel|readDiagnosticRegions|fastBackup|backupBindings|prepareRelease/)
  assert.match(file('maintenance.html'),/name="target" value="rollback"/)
})
test('reboot confirmation needs both actual target controllers and completion state',()=>{
  const current={hashes:[POPUP_MCU,POPUP_MCU],state:[257,257]}
  verifyUpdate(current)
  for(const d of [{hashes:[ORIGINAL,POPUP_MCU]},{state:[257,0xffff]},{hashes:[]},{state:[]}]){
    assert.throws(()=>verifyUpdate({...current,...d}))
  }
})
