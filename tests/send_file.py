#!/usr/bin/env python3
"""Send a song WITH its file to a friend; the friend downloads it into their library.
Firebase is replaced by tests/fake-firebase.js.   Run: python3 tests/send_file.py"""
import sys, tempfile, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import cosmetics as C
from playwright.sync_api import sync_playwright
results = []
def check(n, c, d=''):
    results.append(bool(c)); print(('PASS ' if c else 'FAIL ') + n + (f'  [{d}]' if d and not c else ''))
FAKE = (Path(__file__).parent / 'fake-firebase.js').read_text()
SEED = """(()=>{if(sessionStorage.getItem('seeded'))return;sessionStorage.setItem('seeded','1');
 sessionStorage.setItem('fakeuid:ipod-friends','me');
 const put=(p,d)=>localStorage.setItem('fakefs:'+p,JSON.stringify(d));
 put('profiles/me',{uid:'me',username:'me_1',displayName:'Me',sharing:true});
 put('profiles/alex',{uid:'alex',username:'alex_k',displayName:'Alex',sharing:true});
 put('friendRequests/alex_me',{from:'alex',to:'me',status:'accepted'});
 localStorage.setItem('ipod.friends.profile',JSON.stringify({uid:'me',username:'me_1',displayName:'Me',sharing:true}));
 localStorage.setItem('ipod.settings',JSON.stringify({autoArt:false}));})()"""
srv, url = C.serve(); errors = []
with sync_playwright() as p:
    ctx = p.chromium.launch_persistent_context(tempfile.mkdtemp(), executable_path=C.CHROME, headless=True,
          args=['--no-sandbox', '--autoplay-policy=no-user-gesture-required'], viewport={'width': 390, 'height': 844}, service_workers='block')
    ctx.route('https://**', lambda r: r.abort())
    ctx.route('https://www.gstatic.com/firebasejs/**', lambda r: r.fulfill(status=200, content_type='text/javascript',
              body=FAKE if 'app-compat' in r.request.url else '/* fake */'))
    pg = ctx.new_page(); pg.on('pageerror', lambda e: errors.append(str(e)))
    pg.add_init_script(SEED)
    pg.goto(url); pg.wait_for_timeout(1200)
    files = sorted(str(f) for f in C.FIX.glob('album-*.mp3'))
    pg.set_input_files('#file', files); pg.wait_for_timeout(3500); C.wait_sync(pg); C.home(pg)
    C.choose(pg, 'Music'); C.choose(pg, 'Offline Music'); C.choose(pg, 'Songs'); C.choose(pg, 'Blue Hour Track'); pg.wait_for_timeout(600)
    C.home(pg); C.choose(pg, 'Now Playing'); pg.wait_for_timeout(300)
    pg.keyboard.press('Enter'); pg.wait_for_timeout(60); pg.keyboard.press('Enter'); pg.wait_for_timeout(400)
    C.choose(pg, 'Send to a Friend'); pg.wait_for_timeout(1500); C.choose(pg, '@alex_k')
    rows = C.all_rows(pg)
    check('sending offers “Send with File”', 'Send with File' in rows, rows)
    C.choose(pg, 'Send with File'); pg.wait_for_timeout(2500)
    st = pg.evaluate("""(()=>{const L=k=>JSON.parse(localStorage.getItem(k));const ks=Object.keys(localStorage);
      const send=ks.filter(k=>k.startsWith('fakefs:sends/')).map(L)[0]||{};
      const meta=send.fileId?L('fakefs:sendFiles/'+send.fileId):null;
      const parts=send.fileId?ks.filter(k=>k.startsWith('fakefs:sendFiles/'+send.fileId+'/chunks/')).length:0;
      return {send,meta,parts}})()""")
    check('the send carries a file', bool(st['send'].get('fileId')) and st['send'].get('fileSize', 0) > 1000, st['send'])
    check('…stored in pieces for the friend only', st['meta'] and st['meta']['to'] == 'alex' and st['meta']['from'] == 'me' and st['parts'] == st['meta']['chunks'], st)
    check('…and it says the file went', 'Sent to @alex_k' in pg.text_content('#htitle'), pg.text_content('#htitle'))
    # Now pretend alex sent that same file to me
    pg.evaluate("""(()=>{const L=k=>JSON.parse(localStorage.getItem(k));const ks=Object.keys(localStorage);
      const send=ks.filter(k=>k.startsWith('fakefs:sends/')).map(L)[0];
      const m=L('fakefs:sendFiles/'+send.fileId);m.from='alex';m.to='me';localStorage.setItem('fakefs:sendFiles/'+send.fileId,JSON.stringify(m));
      localStorage.setItem('fakefs:sends/in1',JSON.stringify({from:'alex',to:'me',title:'A Gift Song',artist:'Alex',album:'Gifts',artworkUrl:'',note:'',
        fileId:send.fileId,fileSize:send.fileSize,createdAt:{__ts:Date.now()}}));})()""")
    before = pg.evaluate("ipodSmart.songs().length")
    C.home(pg); C.choose(pg, 'Friends'); pg.wait_for_timeout(800); C.choose(pg, 'Songs for You'); pg.wait_for_timeout(1500)
    rows = C.all_rows(pg)
    check('Songs for You marks songs that came with a file', any('A Gift Song' in r and '⬇' in r for r in rows), rows)
    C.choose(pg, next(r for r in rows if 'A Gift Song' in r)); pg.wait_for_timeout(500)
    rows = C.all_rows(pg)
    check('the friend can Download Song', any(r.startswith('Download Song') for r in rows), rows)
    C.choose(pg, 'Download Song'); pg.wait_for_timeout(3000)
    after = pg.evaluate("ipodSmart.songs().map(s=>({t:s.title,a:s.artist,size:s.blob&&s.blob.size}))")
    got = [x for x in after if x['t'] == 'A Gift Song']
    check('downloading adds the song to the library with its info', len(after) == before + 1 and got and got[0]['a'] == 'Alex' and got[0]['size'] == st['send']['fileSize'], (before, got))
    left = pg.evaluate("Object.keys(localStorage).filter(k=>k.startsWith('fakefs:sendFiles/')).length")
    check('the stored pieces are deleted once downloaded', left == 0, left)
    check('it offers to play it', 'Play It' in C.all_rows(pg), C.all_rows(pg))
    check('no page errors', not errors, errors)
    ctx.close()
srv.shutdown(); print(f'\n{sum(results)}/{len(results)} passed'); sys.exit(0 if all(results) else 1)
