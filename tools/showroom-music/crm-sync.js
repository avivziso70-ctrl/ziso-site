/* CRM remote control sync: reports the real state every 3 s and applies the desired state from the CRM.
   The answer also carries the list of radio stations (setStations in controller.html). */
(function(){
  var URL_='https://ppnjosyraosrdephsksu.supabase.co/rest/v1/rpc/showroom_music_report';
  var KEY='sb_publishable_yjpTHQkvH5-l4v-HCcEj4w_ofAYpQmV';
  function lget(k){try{return localStorage.getItem(k)}catch(e){return null}}
  function lset(k,v){try{localStorage.setItem(k,String(v))}catch(e){}}
  var busy=false;
  function title(){var t=document.getElementById('now').textContent||'';return t.replace(/^♪\s*/,'').slice(0,120)}
  function can(k){return isR(k)?!!station(k):(T[k]||[]).length>0}
  function tick(){
    if(busy)return; busy=true;
    var body={p_style:style,p_paused:isPaused(),p_volume:Number(vol.value),p_track:title()};
    fetch(URL_,{method:'POST',headers:{'apikey':KEY,'Authorization':'Bearer '+KEY,'content-type':'application/json'},body:JSON.stringify(body)})
    .then(function(r){return r.ok?r.json():null}).then(function(d){
      if(!d)return; if(Array.isArray(d))d=d[0]; if(!d)return;
      if(d.stations)setStations(d.stations);
      var rev=lget('crm_rev'), skip=lget('crm_skip');
      if(rev===null||skip===null){lset('crm_rev',d.rev);lset('crm_skip',d.skip||0);return}
      if(String(d.rev)!==rev){
        lset('crm_rev',d.rev);
        if(d.style&&d.style!==style&&can(d.style))pick(d.style);
        if(typeof d.volume==='number'){vol.value=Math.max(0,Math.min(100,d.volume));sv()}
        if(d.paused===true&&!isPaused())hold();
        if(d.paused===false&&isPaused())resume();
      }
      if(Number(d.skip||0)>Number(skip)){lset('crm_skip',d.skip);playIdx(cur+1)}
    }).catch(function(){}).then(function(){busy=false});
  }
  try{var w=new Worker(URL.createObjectURL(new Blob(["setInterval(function(){postMessage(1)},3000)"],{type:"text/javascript"})));w.onmessage=tick;w.onerror=function(){window.__zmFallback=setInterval(tick,3000)};window.__zmWorker=w}catch(e){setInterval(tick,3000)} setTimeout(tick,1500);
})();
