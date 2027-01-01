/* v89: auto-update service worker.
   - skipWaiting + clients.claim so a new version takes over immediately,
     then notify open pages (they reload themselves once).
   - Navigations / index.html: network-first with cache:'no-cache'
     (revalidate with the server, so a deployed update is picked up at
     once instead of an HTTP-cached old page); cache is offline fallback.
   - Only same-origin GETs are cached (never Supabase/API responses).
   - Version-probe requests (__vcheck) and sw.js are never cached. */
const CACHE='platform-v105';
const VERSION=105;/* display 5.5.9 */
self.addEventListener('install',e=>{self.skipWaiting()});
self.addEventListener('activate',e=>{e.waitUntil((async()=>{
  const keys=await caches.keys();
  await Promise.all(keys.filter(k=>k!==CACHE).map(k=>caches.delete(k)));
  await self.clients.claim();
  const cs=await self.clients.matchAll({type:'window',includeUncontrolled:true});
  cs.forEach(c=>c.postMessage({type:'SW_UPDATED',version:VERSION}));
})())});
self.addEventListener('fetch',e=>{
  const req=e.request;
  if(req.method!=='GET')return;
  let url;try{url=new URL(req.url)}catch(err){return}
  if(url.origin!==self.location.origin)return; /* API/CDN: straight to network */
  if(url.searchParams.has('__vcheck')||url.pathname.endsWith('/sw.js')||/index-v\d+-backup\.html$/.test(url.pathname)||/\.(sql|yml|yaml)$/.test(url.pathname)){
    e.respondWith(fetch(req.url,{cache:'no-store'}));return}
  const isPage=req.mode==='navigate'||url.pathname.endsWith('/')||url.pathname.endsWith('/index.html');
  e.respondWith((async()=>{
    try{
      const r=await fetch(req.url,{cache:'no-cache',credentials:'same-origin'});
      if(r&&r.ok){const c=r.clone();caches.open(CACHE).then(x=>x.put(isPage?'./index.html':req,c)).catch(()=>{})}
      return r;
    }catch(err){
      const hit=await caches.match(isPage?'./index.html':req,{ignoreSearch:isPage});
      if(hit)return hit;
      if(isPage){const shell=await caches.match('./index.html');if(shell)return shell}
      throw err;
    }
  })());
});
self.addEventListener('message',e=>{
  const d=e.data||{};
  if(d.type==='SKIP_WAITING')self.skipWaiting();
  if(d.type==='CLEAR_CACHES')e.waitUntil(caches.keys().then(ks=>Promise.all(ks.map(k=>caches.delete(k)))));
});
self.addEventListener('notificationclick',e=>{e.notification.close();e.waitUntil(clients.openWindow('./'))});
