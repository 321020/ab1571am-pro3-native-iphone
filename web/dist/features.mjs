// Read-only interpretation of saved preferences, independent of package
// eligibility. Only presentation code consumes these results.
export function featureAdvice({flags,info}={},target='upgrade') {
  if(target==='popup'){
    const usable=flags?.length===2&&flags.every(row=>row?.length===3&&
      ['00','01','02'].includes(row[1])&&['00','01'].includes(row[2]))&&
      info?.length===2&&info.every(x=>x==='11111111')
    const detail=!usable?'部分功能配置未能确认，弹窗可能不显示。':
      flags.some(row=>row[1]==='02')?'部分配对提示仍取决于连接状态。':
      '一副样机已确认出现弹窗，实际效果取决于耳机和 iPhone 的配对状态。'
    return '弹窗版会在运行时启用近距离配对提示，并在信息完整加载时向已连接的手机发送设备信息。不改写配对和校准区。'+detail
  }
  if(!Array.isArray(flags)||flags.length!==2||!flags.every(row=>Array.isArray(row)&&row.length===3))
    return '未能判断弹窗和卡片效果。安装会保留原有设置。'
  const values=i=>flags.map(row=>row[i])
  const service=values(0),ad=values(1),report=values(2)
  const unusual=service.some(x=>x!=='00')
  const mixed=[service,ad,report].some(([a,b])=>a!==b)
  const group=info?.length===2&&info.every(x=>x==='11111111')
  const prefix=mixed?'两耳功能设置有差异。':unusual?'检测到不同的功能设置。':''
  let hint
  if(report.some(x=>x==='00')){
    hint=(report.every(x=>x==='00')?'双耳':'一耳')+'未开启设备信息上报，图片或连接卡片可能不显示。'
  }else if(!report.every(x=>x==='01')||!group){
    hint='设备信息配置未能完整确认，弹窗和卡片效果待实测。'
  }else if(ad.every(x=>x==='00')){
    hint='检测到近距离配对和设备信息上报设置，弹窗以 iPhone 实际显示为准。'
  }else if(ad.every(x=>x==='01')){
    hint='部分近距离配对提示可能不出现，连接后仍可能显示卡片。'
  }else if(ad.every(x=>['00','02'].includes(x))){
    hint='近距离配对提示还取决于耳机的连接状态。'
  }else{
    hint='近距离配对提示和连接卡片以 iPhone 实际显示为准。'
  }
  return prefix+hint
}
export function reportFeatures(r) {
  return {flags:[r.a.keys,r.b.keys],info:r.extra?.info}
}
