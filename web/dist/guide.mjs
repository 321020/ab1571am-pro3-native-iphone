// Source files are served by the personal website. No video request before opening the guide.
const root='https://www.helious.xyz/pro3/media/'
export function attachGuide(dialog) {
  const movie=document.getElementById('walkthrough')
  if(!movie?.pause) return
  movie.dataset.ready='1'
  const wide=document.getElementById('wide')
  const tall=document.getElementById('tall')
  const link=document.getElementById('saveMovie')
  const error=document.getElementById('videoError')
  let portrait=window.matchMedia('(max-width: 600px)').matches
  let lastTime=0
  function choose(vertical) {
    const file=vertical?'Pro3-guide-mobile.mp4':'Pro3-guide.mp4'
    const url=root+file+'?v=iphone-2'
    if(movie.getAttribute('src')===url) return
    if(!movie.ended && movie.currentTime>0) lastTime=movie.currentTime
    movie.pause()
    error.hidden=true
    portrait=vertical
    wide.setAttribute('aria-pressed',String(!vertical))
    tall.setAttribute('aria-pressed',String(vertical))
    movie.classList.toggle('tall',vertical)
    movie.poster=root+(vertical?'vertical.jpg':'horizontal.jpg')+'?v=iphone-2'
    movie.onloadedmetadata=()=>{if(lastTime>=0 && movie.duration>lastTime) movie.currentTime=lastTime}
    movie.onerror=()=>{error.hidden=false}
    movie.onended=()=>{lastTime=0}
    movie.src=url
    link.href=url
    link.download=file
  }
  wide.onclick=()=>choose(false)
  tall.onclick=()=>choose(true)
  for(const button of dialog.querySelectorAll('[data-chapter]')) {
    button.onclick=()=>{
      lastTime=Number(button.dataset.chapter)
      movie.currentTime=lastTime
      movie.scrollIntoView({block:'nearest'})
      movie.play().catch(()=>{ /* Native play controls remain available. */ })
    }
  }
  dialog.addEventListener('close',()=>movie.pause())
  return ()=>{
    choose(portrait)
    dialog.scrollTop=0
  }
}
