// The catalog contains no URLs, device IDs or write authorization. Download
// only the pinned release, never a package named by an untrusted response.
import {MODEL,POPUP_MCU,POPUP_PACKAGE} from './firmware.mjs'
export const catalogURL='https://www.helious.xyz/pro3/packages/updates.json'
export const family='V310.1.865'
export function twinVersions(versions){
  if(!Array.isArray(versions)||versions.length!==2)return null
  const revisions=[]
  for(const s of versions){
    if(typeof s!=='string'||!s.startsWith(family+'.'))return null
    const suffix=s.slice(family.length+1)
    if(!/^[0-9]{1,4}$/.test(suffix))return null
    revisions.push(Number(suffix))
  }
  return versions[Number(revisions[1]<revisions[0])]
}

export function chooseUpdate(catalog,profile,device){
  if(catalog?.format!==1 || !Array.isArray(catalog.releases))throw Error('无法核实更新目录，请重新查询。')
  const version=twinVersions(device.versions)
  if(!version || profile.model!==MODEL || profile.platform!=='AB157x')return {status:'unsupported'}
  // Resolve BOTH sources. The lower revision is a lookup key, not proof
  // that the other ear or an unrelated product is eligible.
  const rows=catalog.releases.filter(r=>r?.model===MODEL && r.platform==='AB157x' &&
    r.family===version.slice(0,version.lastIndexOf('.')))
  if(!rows.length)return {status:'unsupported'}
  const row=rows[0]
  if(rows.length!==1||row.target!=='popup'||row.package!==POPUP_PACKAGE||row.mcu!==POPUP_MCU||
      ![row.label,row.notes].every(t=>typeof t==='string'&&t.trim()&&t.length<=160&& !/[\x00-\x1F]/.test(t)))
    throw Error('更新目录与已验证的弹窗版不一致，请稍后重新查询。')
  return Object.freeze({status:device.hashes.every(x=>x===POPUP_MCU)?'current':'available',
    version,label:row.label,notes:row.notes})
}

export async function queryCatalog(signal){
  const res=await fetch(catalogURL,{credentials:'omit',redirect:'error',referrerPolicy:'no-referrer',
    cache:'no-store',signal})
  if(res.status!==200||res.url!==catalogURL||res.redirected||Number(res.headers.get('content-length'))>16384)
    throw Error('更新目录不可用，请稍后重试。')
  const raw=await res.text()
  if(raw.length>16384)throw Error('更新目录异常。')
  return JSON.parse(raw)
}
