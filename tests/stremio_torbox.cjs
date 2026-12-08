'use strict';
// Stremio in the iPhone app with TorBox: torrent results become playable, cached ones first, the right episode file is picked.
const assert=require('node:assert/strict'),fs=require('node:fs');
const code=fs.readFileSync(require.resolve('../stremio.js'),'utf8');
let views=[],native=[],played=null,store=new Map();
const tick=async(n=40)=>{for(let i=0;i<n;i++)await new Promise(r=>setImmediate(r))};
const bridge={render(){},list:(title,items,extra={})=>({title,items,...extra}),push:v=>views.push(v),pop:()=>views.pop(),replaceTop:v=>views[views.length-1]=v,top:()=>views.at(-1),
  msgView:(title,msg)=>({title,msg}),loadingView:title=>({title}),inputView:(title,ph,onSubmit)=>({title,ph,onSubmit}),pauseMusic(){},restoreMusicControls(){}};
const H1='a'.repeat(40),H2='b'.repeat(40);
const ipodStore={postMessage:async o=>{native.push(o);
  if(o.op==='secretGet')return 'saved-session';
  if(o.op==='torboxKey')return true;
  if(o.op==='video'){played=o;return {time:42,duration:1200,ended:false}}
  if(o.op==='torbox'){
    if(o.path.endsWith('/checkcached'))return {status:200,body:{success:true,data:{[H1]:{name:'cached'}}}};
    if(o.path.endsWith('/createtorrent'))return {status:200,body:{success:true,data:{torrent_id:7}}};
    if(o.path.endsWith('/mylist'))return {status:200,body:{success:true,data:{id:7,download_finished:true,files:[
      {id:1,short_name:'readme.txt',size:5},{id:2,short_name:'Show.S01E01.1080p.mp4',size:900},{id:3,short_name:'Show.S01E02.1080p.mp4',size:950},{id:4,short_name:'Show.S01E03.1080p.mp4',size:990}]}}};
    if(o.path.endsWith('/requestdl'))return {status:200,body:{success:true,data:'https://storage.torbox.app/dld/xyz?token=k'}};
  }
  return true}};
const window={ipodVideoBridge:bridge,webkit:{messageHandlers:{ipodStore}},addEventListener(){},removeEventListener(){}};
const localStorage={getItem:k=>store.get(k)||null,setItem:(k,v)=>store.set(k,v)};
const respond=async url=>{
  if(url.endsWith('/api/addonCollectionGet'))return {result:{addons:[{transportUrl:'https://torrentio.strem.fun/manifest.json',manifest:{id:'t',name:'Torrentio',resources:['stream'],types:['series'],idPrefixes:['tt']}}]}};
  if(url.includes('/catalog/'))return {metas:[{id:'tt9',name:'Show'}]};
  if(url.includes('/meta/'))return {meta:{id:'tt9',name:'Show',videos:[{id:'tt9:1:2',season:1,episode:2,title:'Two'}]}};
  if(url.includes('/stream/'))return {streams:[{name:'Torrentio\n720p',title:'Show.S01.720p',infoHash:H2},{name:'Torrentio\n1080p',title:'Show.S01.1080p',infoHash:H1}]};
  throw Error(url)};
const fetch=async url=>({ok:true,status:200,json:()=>respond(url)});
const api=new Function('window','document','localStorage','navigator','fetch','AbortSignal','setTimeout',code+';return window.ipodVideos')(
  window,{querySelector:()=>null},localStorage,{},fetch,AbortSignal,(f)=>{Promise.resolve().then(f);return 0});
const rows=()=>typeof views.at(-1).items==='function'?views.at(-1).items():views.at(-1).items;
const choose=async label=>{const r=rows().find(x=>String(x.label).includes(label));assert(r,'missing '+label+' in '+rows().map(x=>x.label));r.action();await tick()};
(async()=>{
  await tick();
  assert(native.some(o=>o.op==='secretGet'),'signs back in from the Keychain');
  api.open();await choose('Shows');await choose('Show');await choose('Season 1');await choose('2. Two');
  const list=rows();
  assert(list[0].label.startsWith('⚡'),'cached torrent first: '+list.map(x=>x.label));
  assert(list[0].sub.includes('TorBox · instant'));
  assert(list[1].label.startsWith('⏳')&&list[1].sub.includes('downloads first'));
  await choose('⚡');await choose('Play');await tick(80);
  assert(native.some(o=>o.op==='torbox'&&o.path.endsWith('/createtorrent')&&o.form.magnet.includes(H1)),'adds the torrent to TorBox');
  const dl=native.find(o=>o.op==='torbox'&&o.path.endsWith('/requestdl'));
  assert(dl&&dl.withToken&&dl.query.file_id==='3','picks the S01E02 file: '+JSON.stringify(dl&&dl.query));
  assert(played&&played.url.startsWith('https://storage.torbox.app/'),'plays the TorBox link in the app player');
  assert(!JSON.stringify(native.filter(o=>o.op==='torbox')).includes('Bearer'),'the page never handles the TorBox key');
  console.log('PASS TorBox: Keychain session, cached-first torrent list, add + pick episode file + play natively');
})().catch(e=>{console.error('FAIL',e);process.exit(1)});
