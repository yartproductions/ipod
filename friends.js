/* iPod Friends — optional anonymous social layer. The music player does not depend on Firebase. */
(function(){
'use strict';
const bridge=window.ipodFriendsBridge;
if(!bridge){console.error('iPod Friends: player bridge unavailable');return}
const {audio,cur,list,go,push,replaceTop,top,msgView,loadingView,inputView}=bridge;
const esc_=s=>String(s??'');
const CONFIG={
  apiKey:"AIzaSyDSMe2R6QTVd3htWfP7-ScKMZyWd5dePNU",
  authDomain:"ipod-friends.firebaseapp.com",
  projectId:"ipod-friends",
  storageBucket:"ipod-friends.firebasestorage.app",
  messagingSenderId:"222255543131",
  appId:"1:222255543131:web:135687a1679707d515e07e"
};
const SDK="13.3.0";
let api=null,initTask=null,account=null,profile=null;
const nameOK=s=>/^[a-z][a-z0-9_]{2,19}$/.test(s);
const normalize=s=>String(s||'').trim().replace(/^@/,'').toLowerCase();
const serverTime=()=>firebase.firestore.FieldValue.serverTimestamp();
const maybeError=e=>e&&e.code==='permission-denied'
  ?'Firestore permission denied. Deploy the reviewed Friends rules first.'
  :e&&(e.code==='unreachable'||isTransient(e))?'Friends couldn’t reach the server. Check your connection and try again.'
  :e&&e.message||'Please try again.';
// Reliability layer. Firebase is slow to (re)connect after a cold start, after iOS
// suspends the page, or when WebKit stalls the streaming channel. Rather than
// failing on the first slow request, every call gets a bounded wait, the Firestore
// channel is reset, and the call is retried. Errors only surface after all retries.
const TRANSIENT=new Set(['unavailable','deadline-exceeded','aborted','internal','resource-exhausted',
  'auth/network-request-failed','auth/timeout','auth/internal-error','timeout']);
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
function limited(task,label,ms){
  return new Promise((resolve,reject)=>{
    const timer=setTimeout(()=>{const e=Error(label+' timed out.');e.code='timeout';reject(e)},ms);
    Promise.resolve(task).then(v=>{clearTimeout(timer);resolve(v)},e=>{clearTimeout(timer);reject(e)});
  });
}
const isTransient=e=>!e||TRANSIENT.has(e.code)||/network|timed out|offline|failed to fetch|load failed/i.test(e.message||'');
async function resetNetwork(){
  if(!dbRef)return;
  try{await limited(dbRef.disableNetwork(),'disable',3000)}catch(e){}
  try{await limited(dbRef.enableNetwork(),'enable',3000)}catch(e){}
}
// Run fn() with retries. fn must be safe to repeat (all Friends writes are).
async function withRetry(label,fn,waits=[9000,12000,18000,25000]){
  let last;
  for(let i=0;i<waits.length;i++){
    if(i&&!navigator.onLine)await waitOnline(8000);
    try{return await limited(fn(),label,waits[i])}
    catch(e){
      last=e;
      if(!isTransient(e))throw e;
      console.warn('Friends:',label,'attempt',i+1,'failed:',e.code||e.message);
      await resetNetwork();
      await sleep(400*(i+1));
    }
  }
  const e=Error('Friends couldn’t reach the server. Check your connection and try again.');e.code='unreachable';e.cause=last;throw e;
}
function waitOnline(ms){
  if(navigator.onLine)return Promise.resolve();
  return new Promise(r=>{const t=setTimeout(done,ms);function done(){clearTimeout(t);window.removeEventListener('online',done);r()}window.addEventListener('online',done)});
}
function loadSDKOnce(file){
  return new Promise((resolve,reject)=>{
    const src='https://www.gstatic.com/firebasejs/'+SDK+'/'+file;
    document.querySelectorAll('script[data-fb="'+file+'"]').forEach(x=>x.remove());
    const script=document.createElement('script');
    script.dataset.fb=file;script.src=src;
    script.onload=()=>resolve();
    script.onerror=()=>{script.remove();reject(Object.assign(Error('Could not load '+file),{code:'unavailable'}))};
    document.head.appendChild(script);
  });
}
const sdkReady={'firebase-app-compat.js':()=>window.firebase&&firebase.initializeApp,
  'firebase-auth-compat.js':()=>window.firebase&&firebase.auth,
  'firebase-firestore-compat.js':()=>window.firebase&&firebase.firestore};
async function loadSDK(file){
  if(sdkReady[file]())return;
  await withRetry('Loading '+file,()=>loadSDKOnce(file),[12000,15000,20000]);
}
// Profile is cached so Friends opens instantly and refreshes in the background.
const PKEY='ipod.friends.profile';
function cachedProfile(uid){try{const c=JSON.parse(localStorage.getItem(PKEY)||'null');return c&&c.uid===uid?c:null}catch(e){return null}}
function cacheProfile(p){try{p?localStorage.setItem(PKEY,JSON.stringify({...p,createdAt:null,updatedAt:null})):localStorage.removeItem(PKEY)}catch(e){}}
let dbRef=null,profileLoaded=false;
async function refreshProfile(){
  const doc=await withRetry('Loading Friends profile',()=>dbRef.collection('profiles').doc(account.uid).get());
  profile=doc.exists?doc.data():null;profileLoaded=true;cacheProfile(profile);
  return profile;
}
async function connect(){
  if(api)return api;
  if(initTask)return initTask;
  initTask=(async()=>{
    await loadSDK('firebase-app-compat.js');
    await loadSDK('firebase-auth-compat.js');
    await loadSDK('firebase-firestore-compat.js');
    if(!window.firebase)throw Error('Firebase SDK did not initialize.');
    let app=firebase.apps.find(x=>x.name==='ipod-friends'),fresh=!app;
    if(!app)app=firebase.initializeApp(CONFIG,'ipod-friends');
    const auth=app.auth(),db=app.firestore();
    if(fresh){
      // WebKit (iOS app + Safari) often stalls Firestore's streaming channel; long polling is steady.
      const webkit=/AppleWebKit/.test(navigator.userAgent)&&!/Chrome|Chromium|Android/.test(navigator.userAgent);
      try{db.settings(webkit?{experimentalForceLongPolling:true,merge:true}:{experimentalAutoDetectLongPolling:true,merge:true})}catch(e){}
    }
    dbRef=db;
    // Restoring a saved session is local (IndexedDB); just wait for it.
    const existing=await limited(new Promise(resolve=>{
      const unsub=auth.onAuthStateChanged(user=>{try{unsub()}catch(e){}resolve(user)},()=>resolve(null));
    }),'Restoring session',10000).catch(()=>auth.currentUser);
    account=existing||(await withRetry('Creating anonymous account',()=>auth.signInAnonymously())).user;
    const cached=cachedProfile(account.uid);
    if(cached&&!profileLoaded){profile=cached;refreshProfile().catch(e=>console.warn('Friends: profile refresh',e.message))}
    else if(!profileLoaded)await refreshProfile();
    api={auth,db};
    return api;
  })();
  try{return await initTask}finally{initTask=null}
}
// Keep the connection warm: reconnect when the app comes back, and pre-connect
// in the background for people who already use Friends.
function wake(){if(dbRef&&navigator.onLine)dbRef.enableNetwork().catch(()=>{})}
const usedBefore=()=>{try{return !!localStorage.getItem(PKEY)||localStorage.getItem('ipod.friends.used')==='1'}catch(e){return false}};
if(typeof document!=='undefined'){
  document.addEventListener('visibilitychange',()=>{if(document.visibilityState==='visible')wake()});
  window.addEventListener('online',()=>{wake();if(!api&&usedBefore())connect().catch(()=>{})});
  if(usedBefore()&&navigator.onLine)setTimeout(()=>connect().catch(e=>console.warn('Friends warm-up:',e.message)),2500);
}
/* ---------- profile pictures: a small square JPEG kept in the profile doc ---------- */
const PHOTO_PX=128,PHOTO_MAX=40000;
const AV_COLORS=['#2b7fde','#e0573e','#2fa36b','#8a5cd6','#d9922b','#d64a8b','#3a9bb0','#6b7686'];
function initialsAvatar(p){
  const name=String(p&&(p.displayName||p.username)||'?').trim();
  const ch=(name.match(/[A-Za-z0-9]/)||['?'])[0].toUpperCase();
  let h=0;for(const c of String(p&&p.username||name))h=(h*31+c.charCodeAt(0))>>>0;
  const svg=`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 40"><rect width="40" height="40" fill="${AV_COLORS[h%AV_COLORS.length]}"/><text x="20" y="27" font-family="-apple-system,Helvetica,Arial,sans-serif" font-size="19" font-weight="700" fill="#fff" text-anchor="middle">${ch}</text></svg>`;
  return 'data:image/svg+xml,'+encodeURIComponent(svg);
}
const avatarOf=p=>p&&typeof p.photo==='string'&&p.photo.startsWith('data:image/jpeg;base64,')?p.photo:initialsAvatar(p);
async function shrinkPhoto(file){
  if(!file||!/^image\//.test(file.type||'image/'))throw Error('Choose a photo.');
  let src;
  try{src=await createImageBitmap(file,{imageOrientation:'from-image'})}
  catch(e){
    src=await new Promise((res,rej)=>{const u=URL.createObjectURL(file),im=new Image();
      im.onload=()=>{URL.revokeObjectURL(u);res(im)};im.onerror=()=>{URL.revokeObjectURL(u);rej(Error('That photo couldn’t be read. Try a JPEG or PNG.'))};im.src=u});
  }
  const w=src.width,h=src.height,side=Math.min(w,h);
  if(!side)throw Error('That photo couldn’t be read.');
  const c=document.createElement('canvas');c.width=c.height=PHOTO_PX;
  const g=c.getContext('2d');g.imageSmoothingQuality='high';
  g.fillStyle='#fff';g.fillRect(0,0,PHOTO_PX,PHOTO_PX);
  g.drawImage(src,(w-side)/2,(h-side)/2,side,side,0,0,PHOTO_PX,PHOTO_PX);
  if(src.close)src.close();
  for(const q of [.85,.75,.62,.5]){const d=c.toDataURL('image/jpeg',q);if(d.length<=PHOTO_MAX)return d}
  throw Error('That photo is too detailed. Try another one.');
}
function pickPhoto(){
  // Must run synchronously inside the wheel press so iOS allows the picker.
  const input=document.createElement('input');
  input.type='file';input.accept='image/*';input.style.display='none';
  document.body.appendChild(input);
  input.addEventListener('change',()=>{
    const file=input.files&&input.files[0];input.remove();
    if(!file)return;
    runView('Saving Picture…',async()=>{
      const photo=await shrinkPhoto(file);
      await api.db.collection('profiles').doc(account.uid).update({photo,updatedAt:serverTime()});
      profile.photo=photo;cacheProfile(profile);
      return msgView('Picture Saved','Friends will see it next to @'+profile.username+'.');
    });
  },{once:true});
  input.click();
  setTimeout(()=>{if(document.body.contains(input)&&!input.files.length)input.remove()},120000);
}
function photoMenu(){
  return list('Profile Picture',()=>{const has=!!(profile.photo);return [
    {label:has?'Your Picture':'No Picture Yet',val:has?'Set':'Initials',thumb:avatarOf(profile),avatar:1},
    {label:has?'Choose New Picture':'Choose Picture',chev:1,action:pickPhoto},
    ...(has?[{label:'Remove Picture',action:()=>runView('Removing Picture…',async()=>{
      await api.db.collection('profiles').doc(account.uid).update({photo:firebase.firestore.FieldValue.delete(),updatedAt:serverTime()});
      delete profile.photo;cacheProfile(profile);return msgView('Picture Removed','Your initials are shown instead.');
    })}]:[]),
    {label:'Who Sees It',chev:1,action:()=>push(msgView('Profile Picture','Your picture is shown with your username, so anyone who looks you up can see it. It’s shrunk to a small square on this device before uploading.'))}
  ]});
}
function friendsMenu(){
  if(!profile)return list('Friends',[
    {label:'Create My Profile',chev:1,action:()=>push(inputView('Choose Username','3–20 letters, numbers, _',createProfile))},
    {label:'About Identity',chev:1,action:()=>push(msgView('No Recovery Yet','Your Friends identity belongs to this browser. If you clear its site data or change devices, you may permanently lose access to this profile.'))}
  ]);
  return list('Friends',[
    {label:'My Profile',chev:1,thumb:avatarOf(profile),avatar:1,action:()=>push(profileMenu())},
    {label:'Find Friends',chev:1,action:()=>push(inputView('Find Username','Exact @username',findFriend))},
    {label:'Friend Requests',chev:1,action:()=>runView('Loading requests…',requestMenu)},
    {label:'My Friends',chev:1,action:()=>runView('Loading friends…',friendsList)},
    {label:'Songs for You',chev:1,action:()=>runView('Loading songs…',inbox)},
    {label:'Friends Map',chev:1,action:()=>runView('Loading map…',friendsMap)},
    {label:'Location Sharing',val:locPrefs().on?(locPrefs().ghost?'Ghost':'On'):'Off',chev:1,action:()=>runView('Loading…',locationMenu)},
    {label:'Share Listening',val:profile.sharing?'On':'Off',action:()=>runView('Updating privacy…',toggleSharing)},
    {label:'Identity Notice',chev:1,action:()=>push(msgView('Anonymous Identity','No login or recovery is available. Clearing browser storage may permanently lose your profile.'))}
  ]);
}
function profileMenu(){
  return list('My Profile',()=>[
    {label:profile.displayName,val:'@'+profile.username,thumb:avatarOf(profile),avatar:1},
    {label:'Profile Picture',chev:1,action:()=>push(photoMenu())},
    {label:'Change Display Name',chev:1,action:()=>push(inputView('Display Name','New display name',changeDisplayName,profile.displayName))},
    {label:'Change Username',chev:1,action:()=>push(inputView('New Username','3–20 letters, numbers, _',changeUsername,profile.username))},
    {label:'Listening Activity',val:profile.sharing?'Shared':'Private'},
    {label:'My User ID',chev:1,action:()=>push(msgView('Permanent User ID',account.uid))}
  ]);
}
async function runView(label,action){
  const loading=loadingView(label);push(loading);
  try{const next=await withRetry(label,action,[15000,20000,25000]);if(top()===loading)replaceTop(next||friendsMenu())}
  catch(e){if(top()===loading)replaceTop(msgView('Friends Error',maybeError(e)))}
}
async function open(){
  if(!navigator.onLine){push(msgView('Friends Offline','Connect to the internet to use Friends. Your downloaded music still works offline.'));return}
  try{localStorage.setItem('ipod.friends.used','1')}catch(e){}
  if(api){push(friendsMenu());return}
  await runView('Connecting Friends…',async()=>{await connect();return friendsMenu()});
}
async function createProfile(raw){
  const username=normalize(raw);
  if(!nameOK(username)){replaceTop(msgView('Invalid Username','Use 3–20 characters, starting with a letter. Only lowercase letters, numbers and underscores are allowed.'));return}
  await runView('Creating Profile…',async()=>{
    const {db}=await connect(),uid=account.uid;
    await db.runTransaction(async tx=>{
      const user=db.collection('profiles').doc(uid),handle=db.collection('handles').doc(username);
      const [userSnapshot,handleSnapshot]=await Promise.all([tx.get(user),tx.get(handle)]);
      if(userSnapshot.exists){if(userSnapshot.data().username===username)return;throw Error('This device already has a profile.')}
      if(handleSnapshot.exists)throw Error('That username is already taken.');
      const time=serverTime();
      tx.set(user,{uid,username,displayName:username,sharing:false,createdAt:time,updatedAt:time});
      tx.set(handle,{uid});
    });
    profile=(await db.collection('profiles').doc(uid).get()).data();cacheProfile(profile);
    return msgView('Welcome, @'+username,'Your identity is ready. Sharing is OFF until you enable it under Friends.');
  });
}
async function changeDisplayName(raw){
  const displayName=String(raw||'').trim();
  if(!displayName||displayName.length>32){replaceTop(msgView('Invalid Name','Choose a display name with 1–32 characters.'));return}
  await runView('Saving Name…',async()=>{
    await api.db.collection('profiles').doc(account.uid).update({displayName,updatedAt:serverTime()});
    profile.displayName=displayName;cacheProfile(profile);return profileMenu();
  });
}
async function changeUsername(raw){
  const username=normalize(raw);
  if(!nameOK(username)){replaceTop(msgView('Invalid Username','Username must start with a letter and contain 3–20 letters, digits or underscores.'));return}
  if(profile.username===username){replaceTop(profileMenu());return}
  await runView('Changing Username…',async()=>{
    const db=api.db,uid=account.uid;
    await db.runTransaction(async tx=>{
      const p=db.collection('profiles').doc(uid);
      const newRef=db.collection('handles').doc(username);
      const [oldProfile,newHandle]=await Promise.all([tx.get(p),tx.get(newRef)]);
      if(!oldProfile.exists)throw Error('Profile missing.');
      const previous=oldProfile.data().username;
      if(previous===username)return;
      if(newHandle.exists)throw Error('Username already taken.');
      tx.delete(db.collection('handles').doc(previous));
      tx.set(newRef,{uid});
      tx.update(p,{username,updatedAt:serverTime()});
    });
    profile.username=username;cacheProfile(profile);return profileMenu();
  });
}
async function findFriend(raw){
  const username=normalize(raw);
  if(!nameOK(username)){replaceTop(msgView('Invalid Username','Search for an exact username such as @moonlight.'));return}
  await runView('Searching…',async()=>{
    const handle=await api.db.collection('handles').doc(username).get();
    if(!handle.exists)return msgView('Not Found','No iPod user has that username.');
    if(handle.data().uid===account.uid)return profileMenu();
    return friendCard(handle.data().uid);
  });
}
async function friendCard(uid){
  const doc=await api.db.collection('profiles').doc(uid).get();
  if(!doc.exists)return msgView('Not Found','This profile is unavailable.');
  const p=doc.data();
  // A request that doesn't exist can come back as permission-denied with older rules: treat it as missing.
  const getReq=async id=>{const ref=api.db.collection('friendRequests').doc(id);
    try{return await ref.get()}catch(e){if(e&&e.code==='permission-denied')return {exists:false,ref,data:()=>undefined};throw e}};
  const [outbound,inbound]=await Promise.all([getReq(account.uid+'_'+uid),getReq(uid+'_'+account.uid)]);
  const chosen=outbound.exists?outbound:inbound;
  const state=chosen.exists?chosen.data().status:'none';
  return list('@'+p.username,[
    {label:p.displayName,val:'@'+p.username,thumb:avatarOf(p),avatar:1},
    {label:'Connection',val:state==='none'?'Not Friends':state},
    ...(state==='none'||(state==='declined'&&outbound.exists)?[{label:state==='declined'?'Send Request Again':'Send Friend Request',chev:1,action:()=>runView('Sending Request…',async()=>{
      if(state==='declined'){
        await outbound.ref.update({status:'pending',updatedAt:serverTime()});
      }else{
        await api.db.collection('friendRequests').doc(account.uid+'_'+uid).set({
          from:account.uid,to:uid,status:'pending',createdAt:serverTime(),updatedAt:serverTime()
        });
      }
      return msgView('Request Sent','Waiting for @'+p.username+' to accept.');
    })}]:[]),
    ...(state==='accepted'?[{label:'Latest 3 Songs',chev:1,action:()=>runView('Loading Listening…',()=>friendListening(uid,p))}]:[]),
    ...(state==='accepted'?await socialRows(uid,p):[]),
    ...(state==='pending'&&inbound.exists?[{label:'Accept Request',chev:1,action:()=>runView('Accepting…',async()=>{
      await inbound.ref.update({status:'accepted',updatedAt:serverTime()});
      return friendCard(uid);
    })}]:[]),
    ...(state==='pending'&&inbound.exists?[{label:'Decline Request',action:()=>runView('Declining…',async()=>{
      await inbound.ref.update({status:'declined',updatedAt:serverTime()});
      return msgView('Declined','The friend request was declined.');
    })}]:[]),
    ...(state==='accepted'?[{label:'Remove Friend',action:()=>runView('Removing Friend…',async()=>{
      await chosen.ref.update({status:'declined',updatedAt:serverTime()});
      return msgView('Removed','You are no longer connected.');
    })}]:[])
  ]);
}
async function requestMenu(){
  const db=api.db,uid=account.uid;
  const [incoming,outgoing]=await Promise.all([
    db.collection('friendRequests').where('to','==',uid).get(),
    db.collection('friendRequests').where('from','==',uid).get()
  ]);
  const pending=[...incoming.docs.filter(d=>d.data().status==='pending').map(d=>({uid:d.data().from,kind:'Received'})),
    ...outgoing.docs.filter(d=>d.data().status==='pending').map(d=>({uid:d.data().to,kind:'Sent'}))];
  if(!pending.length)return msgView('Friend Requests','No pending friend requests.');
  const entries=await Promise.all(pending.map(async item=>{
    const p=await db.collection('profiles').doc(item.uid).get();
    return {label:(p.exists?'@'+p.data().username:'Unknown user'),val:item.kind,chev:1,thumb:avatarOf(p.exists?p.data():null),avatar:1,
      action:()=>runView('Loading…',()=>friendCard(item.uid))};
  }));
  return list('Requests',entries);
}
async function friendsList(){
  const db=api.db,uid=account.uid;
  const [incoming,outgoing]=await Promise.all([
    db.collection('friendRequests').where('to','==',uid).get(),
    db.collection('friendRequests').where('from','==',uid).get()
  ]);
  const uids=[...new Set([
    ...incoming.docs.filter(x=>x.data().status==='accepted').map(x=>x.data().from),
    ...outgoing.docs.filter(x=>x.data().status==='accepted').map(x=>x.data().to)
  ])];
  if(!uids.length)return msgView('No Friends Yet','Search for someone by username to send your first request.');
  const entries=await Promise.all(uids.map(async friendUid=>{
    const doc=await db.collection('profiles').doc(friendUid).get(),p=doc.data();
    return {label:p?'@'+p.username:'Unknown user',val:p&&p.sharing?'Listening':'Private',chev:1,thumb:avatarOf(p),avatar:1,
      action:()=>runView('Loading Friend…',()=>friendCard(friendUid))};
  }));
  return list('My Friends',entries);
}
async function toggleSharing(){
  const sharing=!profile.sharing;await connect();
  await api.db.collection('profiles').doc(account.uid).update({sharing,updatedAt:serverTime()});
  profile.sharing=sharing;cacheProfile(profile);
  return msgView('Listening '+(sharing?'Shared':'Private'),
    sharing?'Approved friends can see your three most recently recorded listens.':'Other users can no longer see your listening history.');
}
function inferVibe(recent){
  const text=recent.map(x=>x.title+' '+x.album).join(' ').toLowerCase();
  if(/\b(love|heart|kiss|romance|snooze)\b/.test(text))return 'Romantic';
  if(/\b(night|moon|dream|sleep|stars)\b/.test(text))return 'Dreamy';
  if(/\b(dance|party|club|disco|energy)\b/.test(text))return 'Energetic';
  if(/\b(sad|lonely|cry|lost|blue)\b/.test(text))return 'Reflective';
  return 'Eclectic Mix';
}
async function friendListening(uid,p){
  if(!p.sharing)return msgView('Private Listening','@'+p.username+' has paused sharing.');
  const doc=await api.db.collection('activity').doc(uid).get();
  if(!doc.exists||!doc.data().recent?.length)return msgView('No Listening Yet','No shared songs have been played yet.');
  const recent=doc.data().recent.slice(0,3);
  return list('@'+p.username+' Listens',[
    {label:'Listening Vibe',val:inferVibe(recent)},
    ...recent.map(x=>({label:x.title,val:x.artist,chev:1,action:()=>push(msgView(x.title,x.artist+(x.album?' — '+x.album:'')))})),
    {label:'About Vibe',action:()=>push(msgView('Music-Based Vibe','This label is a lighthearted guess from song titles, not a statement about a person’s emotional state.'))}
  ]);
}
let trackedId=null,lastTime=0,seconds=0,published=false;
function recordTime(){
  if(!api||!profile?.sharing||audio.paused)return;
  const track=cur();
  if(!track||!track.title)return;
  const id=track.id||track.sourceId||track.title+'|'+track.artist;
  const t=audio.currentTime||0;
  if(trackedId!==id||t<lastTime-2){trackedId=id;seconds=0;published=false;lastTime=t}
  const delta=t-lastTime;
  lastTime=t;
  if(delta>0&&delta<3)seconds+=delta;
  if(!published&&seconds>=30){
    published=true;
    withRetry('Sharing listen',()=>publishPlay(track)).catch(e=>console.warn('Friends activity unavailable:',e.message));
  }
}
async function publishPlay(song){
  if(!profile?.sharing||!api)return;
  const uid=account.uid,ref=api.db.collection('activity').doc(uid);
  const existing=await ref.get();
  const previous=existing.exists?(existing.data().recent||[]):[];
  const artwork=String(song.artworkUrl||song.artUrl||'');
  const entry={
    title:String(song.title||'Untitled').slice(0,140),
    artist:String(song.artist||'').slice(0,140),
    album:String(song.album||'').slice(0,140),
    artworkUrl:artwork.startsWith('https://')?artwork.slice(0,500):'',
    listenedAt:new Date()
  };
  const st=bridge.stats?bridge.stats():null;   // your top songs this week + top artists, for friends' cards and taste match
  await ref.set({uid,recent:[entry,...previous].slice(0,3),...(st?{week:st.week,artists:st.artists}:{}),updatedAt:serverTime()});
}
audio.addEventListener('timeupdate',recordTime);

/* ================= social: activity feed, top songs, taste match, sending songs ================= */
async function friendUids(){
  const db=api.db,uid=account.uid;
  const [incoming,outgoing]=await Promise.all([
    db.collection('friendRequests').where('to','==',uid).get(),
    db.collection('friendRequests').where('from','==',uid).get()
  ]);
  return [...new Set([
    ...incoming.docs.filter(x=>x.data().status==='accepted').map(x=>x.data().from),
    ...outgoing.docs.filter(x=>x.data().status==='accepted').map(x=>x.data().to)
  ])];
}
const toMs=t=>t&&t.toMillis?t.toMillis():t instanceof Date?+t:+new Date(t)||0;
async function activityOf(uid,p){
  if(!p||!p.sharing)return null;
  try{const a=await api.db.collection('activity').doc(uid).get();return a.exists?a.data():null}catch(e){return null}
}
// What your friends are listening to, newest first (only friends who share their listening).
async function friendFeed(){
  let cached=null;try{cached=JSON.parse(localStorage.getItem(PKEY)||'null')}catch(e){}
  if(!cached)return [];
  try{await connect()}catch(e){return []}
  if(!profile)return [];
  const out=[];
  await Promise.all((await friendUids()).map(async u=>{try{
    const p=(await api.db.collection('profiles').doc(u).get()).data();const a=await activityOf(u,p);const x=a&&a.recent&&a.recent[0];if(!x)return;
    out.push({uid:u,username:p.username,photo:avatarOf(p),title:x.title,artist:x.artist,artworkUrl:x.artworkUrl||'',at:toMs(x.listenedAt)});
  }catch(e){}}));
  return out.sort((a,b)=>b.at-a.at);
}
function tasteMatch(mine,theirs){
  const a=(mine||[]).map(x=>x.toLowerCase()),b=new Set((theirs||[]).map(x=>x.toLowerCase()));
  if(!a.length||!b.size)return null;
  const shared=a.filter(x=>b.has(x));
  return {pct:Math.round(200*shared.length/(a.length+b.size)),shared:(mine||[]).filter(x=>b.has(x.toLowerCase()))};
}
async function socialRows(uid,p){
  const a=await activityOf(uid,p),rows=[];
  if(a&&a.week&&a.week.length)rows.push({label:'Top This Week',chev:1,action:()=>push(list('@'+p.username+' · This Week',
    a.week.map((x,i)=>({label:(i+1)+'. '+x.title,val:x.plays+(x.plays===1?' play':' plays'),action:()=>push(msgView(x.title,x.artist))}))))});
  const st=bridge.stats?bridge.stats():null,m=a&&st?tasteMatch(st.artists,a.artists):null;
  if(m)rows.push({label:'Taste Match',val:m.pct+'%',chev:1,action:()=>push(msgView('Taste Match · '+m.pct+'%',
    m.shared.length?'You both listen to: '+m.shared.slice(0,8).join(', ')+(m.shared.length>8?'…':''):'No artists in common yet. Send each other something!'))});
  if(cur())rows.push({label:'Send Now Playing',val:cur().title,chev:1,action:()=>push(sendOptions(uid,p.username,cur()))});
  return rows;
}
// ---- sending a song ----
// A song can go with its audio file: the file is split into ~520 KB pieces stored next to the send in Firestore
// (no paid storage needed), the friend taps Download to add it to their library, and the pieces are then deleted.
const FILE_MAX=25*1024*1024,PIECE=520*1024;
function sendOptions(toUid,username,song){
  const go_=async(note,withFile)=>{const v=loadingView(withFile?'Sending song + file…':'Sending…');replaceTop(v);
    try{await withRetry('Sending song',()=>sendSong(toUid,song,note,withFile,(d,t)=>{if(top()===v){v.title='Sending file… '+Math.round(100*d/t)+'%';bridge.render?.()}}));
      replaceTop(msgView('Sent to @'+username,'“'+song.title+'” is on its way'+(withFile?', with the song file. They can download it straight into their iPod.':'.')))}
    catch(e){replaceTop(msgView('Couldn’t Send',maybeError(e)))}};
  const canFile=!!bridge.canSendFile&&bridge.canSendFile(song);
  return list('Send to @'+username,[
    {label:song.title,val:song.artist||''},
    ...(canFile?[{label:'Send with File',icon:'download',action:()=>go_('',true)},
      {label:'Send with File + Note',chev:1,action:()=>push(inputView('Add a Note','e.g. this reminded me of you',note=>go_(note,true)))}]:[]),
    {label:'Send (no file)',action:()=>go_('',false)},
    {label:'Send with a Note',chev:1,action:()=>push(inputView('Add a Note','e.g. this reminded me of you',note=>go_(note,false)))},
  ]);
}
const b64=u8=>{let o='';for(let i=0;i<u8.length;i+=0x8000)o+=String.fromCharCode.apply(null,u8.subarray(i,i+0x8000));return btoa(o)};
async function uploadFile(toUid,blob,progress){
  if(blob.size>FILE_MAX)throw Error('That song file is over 25 MB, too big to send. It was sent without the file.');
  const type=String(blob.type||'audio/mpeg').split(';')[0].slice(0,60);
  const ext=({'audio/mpeg':'mp3','audio/mp3':'mp3','audio/mp4':'m4a','audio/x-m4a':'m4a','audio/aac':'aac','audio/wav':'wav','audio/x-wav':'wav','audio/flac':'flac','audio/ogg':'ogg'})[type]||'mp3';
  const chunks=Math.max(1,Math.ceil(blob.size/PIECE));
  const ref=api.db.collection('sendFiles').doc();
  await ref.set({from:account.uid,to:toUid,chunks,size:blob.size,type,ext,createdAt:serverTime()});
  try{
    for(let i=0;i<chunks;i++){
      const part=new Uint8Array(await blob.slice(i*PIECE,Math.min(blob.size,(i+1)*PIECE)).arrayBuffer());
      await withRetry('Sending file',()=>ref.collection('chunks').doc(String(i)).set({d:b64(part)}));
      progress&&progress(i+1,chunks);
    }
  }catch(e){try{await deleteFile(ref.id,chunks)}catch(_){}throw e}
  return {fileId:ref.id,fileSize:blob.size};
}
async function deleteFile(fileId,chunks){
  const ref=api.db.collection('sendFiles').doc(fileId);
  for(let i=0;i<chunks;i++){try{await ref.collection('chunks').doc(String(i)).delete()}catch(e){}}
  try{await ref.delete()}catch(e){}
}
async function sendSong(toUid,song,note,withFile,progress){
  await connect();
  const art=String(song.artworkUrl||song.artUrl||'');
  let file=null;
  if(withFile){const blob=await bridge.songBlob(song);if(!blob)throw Error('This song’s file isn’t on this device, so it can’t be attached.');file=await uploadFile(toUid,blob,progress)}
  await api.db.collection('sends').add({from:account.uid,to:toUid,title:String(song.title||'Untitled').slice(0,140),artist:String(song.artist||'').slice(0,140),
    album:String(song.album||'').slice(0,140),artworkUrl:art.startsWith('https://')?art.slice(0,500):'',note:String(note||'').trim().slice(0,140),
    ...(file?{fileId:file.fileId,fileSize:file.fileSize}:{}),createdAt:serverTime()});
  window.ipodAchievements?.event('sendSong');
}
async function downloadSent(x,v){
  const ref=api.db.collection('sendFiles').doc(x.fileId),meta=await withRetry('Getting file',()=>ref.get());
  if(!meta.exists)throw Error('The file isn’t available anymore. It may already have been downloaded.');
  const m=meta.data(),parts=[];
  for(let i=0;i<m.chunks;i++){
    const d=await withRetry('Getting file',()=>ref.collection('chunks').doc(String(i)).get());
    if(!d.exists)throw Error('Part of the file is missing. Ask your friend to send it again.');
    parts.push(Uint8Array.from(atob(d.data().d),c=>c.charCodeAt(0)));
    if(top()===v){v.title='Downloading… '+Math.round(100*(i+1)/m.chunks)+'%';bridge.render?.()}
  }
  const blob=new Blob(parts,{type:m.type||'audio/mpeg'});
  if(blob.size!==m.size)throw Error('The download came out the wrong size. Try again.');
  const song=await bridge.addReceived(blob,{title:x.title,artist:x.artist,album:x.album,artworkUrl:x.artworkUrl});
  try{localStorage.setItem('ipod.friends.got.'+x.id,song.id)}catch(e){}
  deleteFile(x.fileId,m.chunks).catch(()=>{});   // free the space once it's safely in the library
  return song;
}
async function pickFriendToSend(song){
  await connect();
  if(!profile)return msgView('Friends','Create your Friends profile first (main menu ▸ Friends).');
  const uids=await friendUids();
  if(!uids.length)return msgView('No Friends Yet','Add a friend first, then you can send them songs.');
  const rows=await Promise.all(uids.map(async u=>{const p=(await api.db.collection('profiles').doc(u).get()).data();
    return {label:p?'@'+p.username:'Unknown user',chev:1,thumb:avatarOf(p),avatar:1,action:()=>push(sendOptions(u,p?p.username:'friend',song))}}));
  return list('Send “'+song.title+'”',rows);
}
// ---- songs friends sent you ----
async function inbox(){
  await connect();
  const q=await api.db.collection('sends').where('to','==',account.uid).get();
  const items=(q.docs||[]).map(d=>({id:d.id,ref:d.ref||api.db.collection('sends').doc(d.id),...d.data()})).sort((a,b)=>toMs(b.createdAt)-toMs(a.createdAt));
  if(!items.length)return msgView('Songs for You','When friends send you songs, they show up here.');
  const names=new Map();
  for(const x of items)if(!names.has(x.from)){try{const p=(await api.db.collection('profiles').doc(x.from).get()).data();names.set(x.from,p?'@'+p.username:'A friend')}catch(e){names.set(x.from,'A friend')}}
  return list('Songs for You',items.map(x=>({label:(x.fileId?'⬇ ':'')+x.title,val:names.get(x.from),chev:1,action:()=>{
    const local=bridge.findSong?bridge.findSong(x.title,x.artist):null;
    push(list(x.title,[
      {label:'From',val:names.get(x.from)},
      ...(x.note?[{label:'“'+x.note+'”',action:()=>push(msgView('Note',x.note))}]:[]),
      {label:'Artist',val:x.artist||'—'},
      ...(x.fileId&&!local?[{label:'Download Song',icon:'download',val:x.fileSize?(x.fileSize/1048576).toFixed(1)+' MB':'',action:()=>{
        const v=loadingView('Downloading…');push(v);
        downloadSent(x,v).then(song=>{if(top()===v)replaceTop(list('Downloaded',[{label:'“'+x.title+'” is in your library'},{label:'Play It',action:()=>bridge.playSong(song)}]))})
          .catch(e=>{if(top()===v)replaceTop(msgView('Couldn’t Download',maybeError(e)))})}}]:[]),
      local?{label:'Play It',action:()=>bridge.playSong(local)}:x.fileId?{label:'From the file',val:'download to play'}:{label:'Not in your library',val:'add it to play'},
      {label:'Remove',action:()=>runView('Removing…',async()=>{await x.ref.delete();return inbox()})},
    ]));
  }})));
}
function watchSends(db,uid,nameOf){
  try{db.collection('sends').where('to','==',uid).onSnapshot(async q=>{for(const ch of (q.docChanges?q.docChanges():[])){
    if(ch.type!=='added')continue;const x=ch.doc.data();if(!x)continue;
    window.ipodNotify?.({id:'send:'+ch.doc.id,kind:'friendsong',title:(await nameOf(x.from))+(x.fileId?' sent you a song file':' sent you a song'),body:x.title+(x.artist?' — '+x.artist:'')+(x.note?' · “'+x.note+'”':'')});
  }},()=>{})}catch(e){}
}
/* Notifications: watch for friend requests to you, and for your requests being accepted. */
async function watchNotifications(){
  if(!window.ipodNotify)return;
  let cached=null;try{cached=JSON.parse(localStorage.getItem(PKEY)||'null')}catch(e){}
  if(!cached)return;   // no Friends profile on this device yet
  try{await connect()}catch(e){return}
  if(!profile)return;
  const db=api.db,uid=account.uid,names=new Map();
  const nameOf=async id=>{if(names.has(id))return names.get(id);
    let n='Someone';try{const d=await db.collection('profiles').doc(id).get();if(d.exists)n='@'+d.data().username}catch(e){}names.set(id,n);return n};
  const handle=async q=>{for(const ch of (q.docChanges?q.docChanges():[])){
    if(ch.type==='removed')continue;const r=ch.doc.data(),id=ch.doc.id;if(!r)continue;
    if(r.to===uid&&r.status==='pending')window.ipodNotify({id:'fr:'+id+':'+(r.updatedAt?.toMillis?.()||''),kind:'friends',
      title:'Friend Request',body:(await nameOf(r.from))+' wants to be friends'});
    if(r.from===uid&&r.status==='accepted')window.ipodNotify({id:'fa:'+id,kind:'friends',
      title:'Request Accepted',body:(await nameOf(r.to))+' accepted your friend request'});
  }};
  try{
    db.collection('friendRequests').where('to','==',uid).onSnapshot(handle,()=>{});
    db.collection('friendRequests').where('from','==',uid).onSnapshot(handle,()=>{});
  }catch(e){}
  watchSends(db,uid,nameOf);
}
setTimeout(()=>watchNotifications().catch(()=>{}),3000);

/* ================= live location: approximate, chosen friends, map, nearby ================= */
const LKEY='ipod.friends.loc';
const nat=window.webkit?.messageHandlers?.ipodStore,ncall=(op,o)=>nat.postMessage(Object.assign({op},o||{}));
const LDEF={on:false,alerts:true,ghost:false,viewers:[],close:[],exact:false};
const locPrefs=()=>{try{const p=Object.assign({},LDEF,JSON.parse(localStorage.getItem(LKEY)||'{}'));p.close=p.close.filter(u=>p.viewers.includes(u));return p}catch(e){return {...LDEF}}};
const saveLoc=p=>{try{localStorage.setItem(LKEY,JSON.stringify(p))}catch(e){}};
let friendLocs=new Map(),friendExact=new Map(),locWatch=null;   // uid -> {name,lat,lng,at,battery,charging,song}; exact: uid -> {lat,lng,at}
const myLoc={lat:null,lng:null};
async function pushViewers(){
  const p=locPrefs();await connect();
  const live=p.on&&!p.ghost;
  await api.db.collection('locations').doc(account.uid).set({uid:account.uid,name:profile.username,viewers:live?p.viewers.slice(0,60):[]},{merge:true});
  // exact spot: only while the toggle is on, only for close friends; otherwise the document is removed entirely
  const ex=api.db.collection('locationsExact').doc(account.uid);
  if(live&&p.exact&&p.close.length)await ex.set({uid:account.uid,viewers:p.close.slice(0,20)},{merge:true});
  else await ex.delete().catch(()=>{});
}
async function nativeLoc(extra){
  if(!nat)return null;const p=locPrefs();
  return ncall('locConfig',{uid:account.uid,name:profile.username,refreshToken:account.refreshToken||'',alerts:p.alerts,exact:!!(p.exact&&p.close.length),...extra}).catch(()=>null);
}
const agoText=ms=>{const m=Math.round((Date.now()-ms)/60000);return m<1?'just now':m<60?m+' min ago':m<1440?Math.round(m/60)+' h ago':Math.round(m/1440)+' d ago'};
function milesBetween(a,b){const R=3958.8,r=x=>x*Math.PI/180,dl=r(b.lat-a.lat),dn=r(b.lng-a.lng);
  const h=Math.sin(dl/2)**2+Math.cos(r(a.lat))*Math.cos(r(b.lat))*Math.sin(dn/2)**2;return 2*R*Math.asin(Math.sqrt(h))}
/** A friend's best known position: their exact spot if they share it with you and it's recent, else the rough one. */
function spotOf(f){const e=friendExact.get(f.uid);return e&&Math.abs((e.at||0)-(f.at||0))<15*60000?{...f,lat:e.lat,lng:e.lng,exact:true}:f}
function distText(f){if(myLoc.lat==null||f.lat==null)return '';const mi=milesBetween(myLoc,f);return mi<1.2?'nearby':mi<10?mi.toFixed(1)+' mi':Math.round(mi)+' mi'}
function watchLocations(){
  if(locWatch||!api||!account)return;
  try{locWatch=api.db.collection('locations').where('viewers','array-contains',account.uid).onSnapshot(q=>{
    const m=new Map();for(const d of q.docs){const x=d.data();if(x&&x.uid!==account.uid&&typeof x.lat==='number')m.set(x.uid,{...x,at:toMs(x.at)})}
    friendLocs=m;if(top()&&(top().title==='Friends Map'))bridge.render?.();
  },()=>{});
  api.db.collection('locationsExact').where('viewers','array-contains',account.uid).onSnapshot(q=>{
    const m=new Map();for(const d of q.docs){const x=d.data();if(x&&x.uid!==account.uid&&typeof x.lat==='number')m.set(x.uid,{lat:x.lat,lng:x.lng,at:toMs(x.at)})}
    friendExact=m;if(top()&&(top().title==='Friends Map'))bridge.render?.();
  },()=>{})}catch(e){}
  api.db.collection('locations').doc(account.uid).get().then(d=>{const x=d.data();if(x&&typeof x.lat==='number'){myLoc.lat=x.lat;myLoc.lng=x.lng}}).catch(()=>{});
}
async function locationMenu(){
  await connect();if(!profile)return msgView('Friends','Create your Friends profile first.');
  const st=nat?await ncall('locStatus',{}).catch(()=>null):null;
  return list('Location Sharing',()=>{const p=locPrefs();return [
    ...(!nat?[{label:'Sharing needs the iPhone app',action:()=>push(msgView('Location','Sharing your location runs in the iPod iPhone app, so it keeps working when the app is closed. You can still see friends who share with you here.'))}]:[]),
    ...(nat?[{label:'Share My Location',val:p.on?'On':'Off',action:()=>runView('Updating…',async()=>{p.on=!p.on;saveLoc(p);
      const r=await nativeLoc({on:p.on});await pushViewers();
      if(p.on&&r&&r.auth==='denied')return msgView('Location Is Off','Allow location for iPod in Settings › Privacy & Security › Location Services, and choose “Always” so it works when the app is closed.');
      if(p.on&&!p.viewers.length)return friendPicker();
      return locationMenu()})}]:[]),
    {label:'Who Can See Me',val:p.viewers.length?p.viewers.length+(p.viewers.length===1?' friend':' friends'):'Nobody',chev:1,action:()=>runView('Loading friends…',friendPicker)},
    {label:'Close Friends',val:p.close.length?String(p.close.length):'None',chev:1,action:()=>runView('Loading friends…',closePicker)},
    {label:'Exact Spot for Close Friends',val:p.exact&&p.close.length?'On':'Off',action:()=>{
      if(!p.close.length){push(msgView('Close Friends First','Pick your close friends first. Only they can ever see your exact spot; everyone else keeps seeing the rough area.'));return}
      runView('Updating…',async()=>{p.exact=!p.exact;saveLoc(p);await pushViewers();await nativeLoc({exact:p.exact});return locationMenu()})}},
    {label:'Ghost Mode',val:p.ghost?'On':'Off',action:()=>runView('Updating…',async()=>{p.ghost=!p.ghost;saveLoc(p);await pushViewers();return locationMenu()})},
    ...(nat?[{label:'Nearby Alerts',val:p.alerts?'On':'Off',action:()=>{p.alerts=!p.alerts;saveLoc(p);nativeLoc({});bridge.render?.()}}]:[]),
    ...(st?[{label:'Permission',val:{always:'Always ✓',whenInUse:'While Using',denied:'Off',notDetermined:'Not asked'}[st.auth]||st.auth,
      action:()=>push(msgView('Location Permission','For updates when the iPod app is closed, choose “Always” in Settings › Privacy & Security › Location Services › iPod.'))}]:[]),
    {label:'How It Works',action:()=>push(msgView('Live Location','Only the friends you pick can see you, and only roughly (about 1 km, never your exact spot). It updates when you move a good distance, so it’s light on battery, even with the app closed. Ghost Mode hides you from everyone at once without losing your list. Exact spot is off unless you turn it on, and only close friends ever get it.'))},
  ]});
}
async function friendPicker(){
  const uids=await friendUids();if(!uids.length)return msgView('No Friends Yet','Add a friend first.');
  const names=await Promise.all(uids.map(async u=>{try{const p=(await api.db.collection('profiles').doc(u).get()).data();return [u,p]}catch(e){return [u,null]}}));
  return list('Who Can See Me',()=>{const p=locPrefs();return names.map(([u,pr])=>({label:pr?'@'+pr.username:'Friend',thumb:avatarOf(pr),avatar:1,val:p.viewers.includes(u)?'✓ Sees you':'Off',
    action:()=>{p.viewers=p.viewers.includes(u)?p.viewers.filter(x=>x!==u):[...p.viewers,u];saveLoc(p);bridge.render?.();pushViewers().catch(()=>{})}}))});
}
async function closePicker(){
  const p0=locPrefs();if(!p0.viewers.length)return msgView('Close Friends','Close friends are picked from the friends who can see you. Add some under Who Can See Me first.');
  const names=await Promise.all(p0.viewers.map(async u=>{try{const p=(await api.db.collection('profiles').doc(u).get()).data();return [u,p]}catch(e){return [u,null]}}));
  return list('Close Friends',()=>{const p=locPrefs();return [...names.map(([u,pr])=>({label:pr?'@'+pr.username:'Friend',thumb:avatarOf(pr),avatar:1,val:p.close.includes(u)?'★ Close':'',
    action:()=>{p.close=p.close.includes(u)?p.close.filter(x=>x!==u):[...p.close,u].slice(0,20);if(!p.close.length)p.exact=false;saveLoc(p);bridge.render?.();
      pushViewers().catch(()=>{});nativeLoc({exact:!!(p.exact&&p.close.length)})}})),
    {label:'About Close Friends',action:()=>push(msgView('Close Friends','Only close friends can see your exact spot, and only while “Exact Spot for Close Friends” is on. Everyone else you share with still sees the rough area (about 1 km).'))}]});
}
async function friendsMap(){
  await connect();watchLocations();
  await new Promise(r=>setTimeout(r,600));
  const arts=new Map();
  await Promise.all([...friendLocs.values()].map(async f=>{try{const p=(await api.db.collection('profiles').doc(f.uid).get()).data();const a=await activityOf(f.uid,p);
    const x=a&&a.recent&&a.recent[0];arts.set(f.uid,{avatar:avatarOf(p),art:x&&x.artworkUrl||''})}catch(e){}}));
  return {type:'map',title:'Friends Map',sel:0,exact:true,items:()=>{
    const out=[];
    if(myLoc.lat!=null)out.push({lat:myLoc.lat,lng:myLoc.lng,me:1,label:'You',sub:locPrefs().on?(locPrefs().ghost?'Ghost Mode · hidden':'Sharing roughly'):'Not sharing',thumb:avatarOf(profile)});
    for(const f of [...friendLocs.values()].map(spotOf).sort((a,b)=>b.at-a.at)){const a=arts.get(f.uid)||{};
      out.push({lat:f.lat,lng:f.lng,label:'@'+f.name+(f.song?' · '+f.song.title:''),thumb:a.art||a.avatar,
        sub:[f.exact?'📍 exact':'',distText(f),agoText(f.at),f.battery>=0?(f.charging?'⚡':'🔋')+f.battery+'%':''].filter(Boolean).join(' · '),
        action:()=>{const local=f.song&&bridge.findSong?bridge.findSong(f.song.title,f.song.artist):null;
          if(local)bridge.playSong(local);else runView('Loading Friend…',()=>friendCard(f.uid))}})}
    return out},emptyText:'No friends are sharing with you yet.'};
}
/** Friends sharing with you who are close right now (for Pick for Me's "together" mix). */
function nearbyNow(){
  if(myLoc.lat==null)return [];
  return [...friendLocs.values()].map(spotOf).filter(f=>Date.now()-f.at<30*60000&&milesBetween(myLoc,f)<(f.exact?0.5:1.3));
}
async function togetherArtists(){
  const near=nearbyNow();if(!near.length)return null;
  const names=[],artists=new Set();
  for(const f of near.slice(0,3)){names.push('@'+f.name);try{const p=(await api.db.collection('profiles').doc(f.uid).get()).data();const a=await activityOf(f.uid,p);
    for(const x of (a&&a.artists)||[])artists.add(String(x).toLowerCase());for(const x of (a&&a.week)||[])if(x.artist)artists.add(String(x.artist).toLowerCase())}catch(e){}}
  return {names,artists:[...artists]};
}
// keep the phone's Friends sign-in handed to the app (it refreshes over time) and watch friends' spots
setTimeout(async()=>{try{if(!localStorage.getItem(PKEY))return;await connect();if(!profile)return;watchLocations();
  if(locPrefs().on)nativeLoc({})}catch(e){}},5000);
window.ipodFriends={open,map:()=>runView('Loading map…',friendsMap),location:()=>runView('Loading…',locationMenu),nearbyNow,togetherArtists,feed:friendFeed,send:song=>runView('Loading friends…',()=>pickFriendToSend(song)),inbox:()=>runView('Loading songs…',inbox)};
})();
