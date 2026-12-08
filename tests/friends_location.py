#!/usr/bin/env python3
"""Friends live location: share settings, who-sees-me, ghost mode, map with friends' pins, play together.
Firebase is replaced by tests/fake-firebase.js; the iPhone app bridge is faked.   Run: python3 tests/friends_location.py"""
import sys, tempfile, time, json
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import cosmetics as C
from playwright.sync_api import sync_playwright
results = []
def check(n, c, d=''):
    results.append(bool(c)); print(('PASS ' if c else 'FAIL ') + n + (f'  [{d}]' if d and not c else ''))
FAKE = (Path(__file__).parent / 'fake-firebase.js').read_text()
NOW = int(time.time() * 1000)
SEED = """(()=>{window.__native=[];window.webkit={messageHandlers:{ipodStore:{postMessage:async o=>{window.__native.push(o);
   if(o.op==='locConfig'||o.op==='locStatus')return {on:!!o.on,auth:'always',alerts:true};if(o.op==='inventory')return {};if(o.op==='expiry')return {at:0};return true}}}};
 if(sessionStorage.getItem('seeded'))return;sessionStorage.setItem('seeded','1');
 sessionStorage.setItem('fakeuid:ipod-friends','me');
 const put=(p,d)=>localStorage.setItem('fakefs:'+p,JSON.stringify(d));
 put('profiles/me',{uid:'me',username:'me_1',displayName:'Me',sharing:true});
 put('profiles/alex',{uid:'alex',username:'alex_k',displayName:'Alex',sharing:true});
 put('friendRequests/alex_me',{from:'alex',to:'me',status:'accepted'});
 put('activity/alex',{uid:'alex',recent:[{title:'Golden Hour',artist:'Fixture Artist',album:'',artworkUrl:'',listenedAt:{__ts:%d}}],artists:['Fixture Artist'],updatedAt:{__ts:%d}});
 put('locations/me',{uid:'me',name:'me_1',lat:40.74,lng:-74.0,at:{__ts:%d}});
 put('locations/alex',{uid:'alex',name:'alex_k',lat:40.75,lng:-74.0,at:{__ts:%d},battery:54,charging:false,song:{title:'Golden Hour',artist:'Fixture Artist'},viewers:['me']});
 localStorage.setItem('ipod.friends.profile',JSON.stringify({uid:'me',username:'me_1',displayName:'Me',sharing:true}));
 localStorage.setItem('ipod.settings',JSON.stringify({autoArt:false}));})()""" % (NOW, NOW, NOW, NOW - 3 * 60000)
srv, url = C.serve(); errors = []
with sync_playwright() as p:
    ctx = p.chromium.launch_persistent_context(tempfile.mkdtemp(), executable_path=C.CHROME, headless=True,
          args=['--no-sandbox'], viewport={'width': 390, 'height': 844}, device_scale_factor=2, service_workers='block')
    ctx.route('https://**', lambda r: r.abort())
    ctx.route('https://www.gstatic.com/firebasejs/**', lambda r: r.fulfill(status=200, content_type='text/javascript', body=FAKE if 'app-compat' in r.request.url else '/* fake */'))
    pg = ctx.new_page(); pg.on('pageerror', lambda e: errors.append(str(e)))
    pg.add_init_script(SEED)
    pg.goto(url); pg.wait_for_timeout(1500)
    pg.set_input_files('#file', sorted(str(f) for f in C.FIX.glob('album-*.mp3'))); pg.wait_for_timeout(3500); C.wait_sync(pg)
    C.home(pg); C.choose(pg, 'Friends'); pg.wait_for_timeout(1500)
    rows = C.all_rows(pg)
    check('Friends has a map and location sharing', 'Friends Map' in rows and any(r.startswith('Location Sharing') for r in rows), rows)
    C.choose(pg, next(r for r in rows if r.startswith('Location Sharing'))); pg.wait_for_timeout(1200)
    rows = C.all_rows(pg)
    check('sharing starts off', 'Share My Location' in rows and 'Off' in pg.inner_text('#body'), pg.inner_text('#body'))
    C.choose(pg, 'Share My Location'); pg.wait_for_timeout(1500)
    rows = C.all_rows(pg)
    check('turning it on asks who can see you', any('alex_k' in r for r in rows), rows)
    nat = pg.evaluate("window.__native.filter(o=>o.op==='locConfig').pop()")
    check('…and starts the app’s location sharing for this account', nat and nat['on'] is True and nat['uid'] == 'me' and nat['name'] == 'me_1', nat)
    C.choose(pg, next(r for r in rows if 'alex_k' in r)); pg.wait_for_timeout(900)
    doc = pg.evaluate("JSON.parse(localStorage.getItem('fakefs:locations/me'))")
    check('picking a friend lets only them see you', doc.get('viewers') == ['alex'], doc)
    check('…without touching your spot', doc.get('lat') == 40.74, doc)
    C.key(pg, 'Escape', wait=600)
    C.choose(pg, next(r for r in C.all_rows(pg) if r.startswith('Ghost Mode'))); pg.wait_for_timeout(900)
    doc = pg.evaluate("JSON.parse(localStorage.getItem('fakefs:locations/me'))")
    check('Ghost Mode hides you from everyone', doc.get('viewers') == [], doc)
    C.choose(pg, next(r for r in C.all_rows(pg) if r.startswith('Ghost Mode'))); pg.wait_for_timeout(900)
    doc = pg.evaluate("JSON.parse(localStorage.getItem('fakefs:locations/me'))")
    check('…and turning it off brings your list back', doc.get('viewers') == ['alex'], doc)
    # exact spot: off by default, needs close friends, only close friends get it
    rows = C.all_rows(pg)
    check('exact spot is off by default', 'Exact Spot for Close Friends' in rows and not pg.evaluate("!!localStorage.getItem('fakefs:locationsExact/me')"), rows)
    C.choose(pg, 'Exact Spot for Close Friends'); pg.wait_for_timeout(600)
    check('…and asks for close friends first', 'Close Friends First' in pg.text_content('#htitle'), pg.text_content('#htitle'))
    C.key(pg, 'Escape', wait=400)
    C.choose(pg, 'Close Friends'); pg.wait_for_timeout(1200); C.choose(pg, next(r for r in C.all_rows(pg) if 'alex_k' in r)); pg.wait_for_timeout(800)
    C.key(pg, 'Escape', wait=600)
    check('still no exact spot until you turn it on', not pg.evaluate("!!localStorage.getItem('fakefs:locationsExact/me')"))
    C.choose(pg, 'Exact Spot for Close Friends'); pg.wait_for_timeout(1500)
    ex = pg.evaluate("JSON.parse(localStorage.getItem('fakefs:locationsExact/me')||'null')")
    nat = pg.evaluate("window.__native.filter(o=>o.op==='locConfig').pop()")
    check('turning it on shares the exact spot with close friends only', ex and ex.get('viewers') == ['alex'] and nat.get('exact') is True, (ex, nat))
    C.choose(pg, 'Exact Spot for Close Friends'); pg.wait_for_timeout(1500)
    check('turning it off removes the exact spot entirely', not pg.evaluate("!!localStorage.getItem('fakefs:locationsExact/me')") and pg.evaluate("window.__native.filter(o=>o.op==='locConfig').pop().exact") is False)
    pg.evaluate("""localStorage.setItem('fakefs:locationsExact/alex',JSON.stringify({uid:'alex',lat:40.74123,lng:-74.00111,at:{__ts:%d},viewers:['me']}));window.dispatchEvent(new StorageEvent('storage',{key:'fakefs:locationsExact/alex'}))""" % (NOW - 3 * 60000))
    C.home(pg); C.choose(pg, 'Friends'); pg.wait_for_timeout(800); C.choose(pg, 'Friends Map'); pg.wait_for_timeout(2500)
    pins = pg.locator('.mapv .mp').count()
    check('the map shows you and your friend', pins == 2, pins)
    pg.keyboard.press('ArrowDown'); pg.wait_for_timeout(400)
    cap = pg.inner_text('.covercap')
    check('a friend’s pin shows their song, distance, last seen and battery', 'alex_k' in cap and 'Golden Hour' in cap and 'nearby' in cap and 'min ago' in cap and '54%' in cap, cap)
    check('a close friend who shares their exact spot shows it as exact', 'exact' in cap, cap)
    pg.screenshot(path='/tmp/shots/friends-map.png', clip=pg.locator('#screen').bounding_box())
    t = pg.evaluate("window.ipodFriends.togetherArtists()")
    check('a nearby friend’s artists feed Pick for Me', t and t['names'] == ['@alex_k'] and 'fixture artist' in t['artists'], t)
    C.home(pg); C.choose(pg, 'Pick for Me'); pg.wait_for_timeout(4500)
    m = pg.evaluate("window.ipodSmart.momentMode()")
    check('Pick for Me plays “With @alex_k” when you’re together', m and m['name'] == 'With @alex_k', m)
    check('no page errors', not errors, errors)
    ctx.close()
srv.shutdown(); print(f'\n{sum(results)}/{len(results)} passed'); sys.exit(0 if all(results) else 1)
