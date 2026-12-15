import test from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {attachGuide} from '../dist/guide.mjs'

const html=readFileSync(new URL('../dist/maintenance.html',import.meta.url),'utf8')
test('one upgrade path shows a short estimate before connection and no mode controls',()=>{
  const initial=html.slice(0,html.indexOf('id="connect"'))
  const summary=initial.match(/<summary>([\s\S]*?)<\/summary>/)[1]
  assert.match(summary,/快速刷写约 10–15 分钟/)
  assert.doesNotMatch(summary,/35–40|20–25|约 25 分钟/)
  assert.doesNotMatch(html,/10[–—~\-到]40 分钟|约 10 分钟/)
  assert.doesNotMatch(html,/标准写入|标准备份|写入方式|使用快速备份|fastOption|writeOptions|name="writeMode"|35–40|20–25/)
  assert.match(initial,/备份双耳[\s\S]*确认写入和安装/)
  assert.equal((html.match(/type="radio"/g)??[]).length,3)
  assert.match(html,/name="target" value="popup" checked/)
  assert.equal((html.match(/name="target"[^>]* checked/g)??[]).length,1)
  assert.equal((html.match(/type="checkbox"/g)??[]).length,2)
  assert.match(html,/<input id="shareFlow" type="checkbox" autocomplete="off" aria-describedby="flowDetails" checked>/)
  assert.match(html,/id="flowChoice"[^>]*hidden/)
  assert.match(html,/type="checkbox" id="understand"/)
  assert.match(html,/id="backupOnly"/)
  assert.match(html,/id="download"/)
  assert.match(html,/id="guideTitle">使用指南[\s\S]*快速刷写约 10–15 分钟/)
  assert.match(html,/暂停播放、结束通话/)
  assert.doesNotMatch(html,/尚待真机验证|实机耗时待验证/)
  assert.match(html,/视频省略了等待过程/)
  assert.match(html,/id="elapsed" hidden/)
  assert.match(html,/aria-labelledby="step"/)
})
test('guide uses no automatic playback, with fixed media origin and local-only data inputs',()=>{
  const player=html.match(/<video\s[^>]+>/)[0]
  assert.match(player,/controls playsinline preload="none"/)
  assert.doesNotMatch(player,/autoplay|src=/)
  assert.match(html,/connect-src https:\/\/www.helious.xyz\/pro3\/packages\//)
  assert.match(html,/form-action 'none'/)
  assert.match(html,/media-src 'self' https:\/\/www.helious.xyz\/pro3\/media\//)
})

test('orientation control, local choice, no fetch on page load, and pause on close',()=>{
  for (const phone of [false,true]){
    const create=()=>({setAttribute(k,v){this[k]=v}})
    const controls={saveMovie:{},wide:create(),tall:create(),videoError:{hidden:true}}
    const player=controls.walkthrough={dataset:{},currentTime:0,paused:false,
      classList:{toggle(){}},getAttribute(k){return this[k]},pause(){this.paused=true}}
    const chapters=[...html.matchAll(/data-chapter="([0-9.]+)"/g)].map(m=>({dataset:{chapter:m[1]}}))
    const dialog={addEventListener(k,fn){this[k]=fn},querySelectorAll:()=>chapters}
    globalThis.document={getElementById:k=>controls[k]}
    globalThis.window={matchMedia:()=>({matches:phone})}
    const open=attachGuide(dialog)
    assert.equal(player.src,undefined)
    open()
    assert.equal(new URL(player.src).pathname.endsWith('-mobile.mp4'),phone)
    assert.equal(controls.saveMovie.href,player.src)
    assert.equal(new URL(player.poster).pathname.endsWith('vertical.jpg'),phone)
    player.currentTime=19.2
    const option=phone?controls.wide:controls.tall
    option.onclick()
    assert.equal(option['aria-pressed'],'true')
    assert.equal(new URL(player.src).pathname.endsWith('-mobile.mp4'),!phone)
    player.currentTime=0;player.duration=194.32;player.onloadedmetadata()
    assert.equal(player.currentTime,19.2)
    player.play=async()=>{player.paused=false}
    player.scrollIntoView=()=>{}
    assert.deepEqual(chapters.map(b=>Number(b.dataset.chapter)),[0,117.4,126.56,151.16,169.24])
    for(const b of chapters) {
      b.onclick()
      assert.equal(player.currentTime,Number(b.dataset.chapter))
      assert.equal(player.paused,false)
    }
    player.onerror()
    assert.equal(controls.videoError.hidden,false)
    player.paused=false
    dialog.close()
    assert.ok(player.paused)
    delete globalThis.document
    delete globalThis.window
  }
})
