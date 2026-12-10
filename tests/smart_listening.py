#!/usr/bin/env python3
"""Smart shuffle, Moods, Pick for Me, Search up front, HD Lock Screen art.   Run: python3 tests/smart_listening.py"""
import sys, tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import cosmetics as C
from playwright.sync_api import sync_playwright
ok = []
def check(n, c, d=''):
    ok.append(bool(c)); print(('PASS ' if c else 'FAIL ') + n + (f'  [{d}]' if d and not c else ''))
srv, url = C.serve(); errors = []
with sync_playwright() as p:
    ctx = p.chromium.launch_persistent_context(tempfile.mkdtemp(), executable_path=C.CHROME, headless=True, args=['--no-sandbox', '--autoplay-policy=no-user-gesture-required'],
          viewport={'width': 390, 'height': 844}, service_workers='block')
    ctx.route('https://**', lambda r: r.abort())
    pg = ctx.new_page(); pg.on('pageerror', lambda e: errors.append(str(e)))
    pg.add_init_script("localStorage.setItem('ipod.settings',JSON.stringify({autoArt:false,accel:false}))")
    pg.goto(url); pg.wait_for_timeout(1200)
    C.home(pg)
    rows = C.all_rows(pg)
    check('Search is on the main menu', any(r.startswith('Search') for r in rows[:3]), rows)
    check('Pick for Me is on the main menu', any(r.startswith('Pick for Me') for r in rows[:3]), rows)
    S = "window.ipodSmart"
    r = pg.evaluate(S + """&&(()=>{const s=window.ipodSmart;
      const pool=[];for(let i=0;i<48;i++)pool.push({id:'x'+i,title:'T'+i,artist:'A'+(i%4),album:'L'+(i%8)});
      const o=s.smartShuffle(pool);let clump=0;for(let i=1;i<o.length;i++)if(o[i].artist===o[i-1].artist)clump++;
      return {n:o.length,uniq:new Set(o.map(x=>x.id)).size,clump,
        hd:[s.hdArtUrl('https://is1-ssl.mzstatic.com/image/thumb/a/b/600x600bb.jpg'),s.hdArtUrl('https://i.ytimg.com/vi/abc/hqdefault.jpg')]}})()""")
    check('smart shuffle keeps every song exactly once', r['n'] == 48 and r['uniq'] == 48, r)
    check('smart shuffle keeps the same artist apart', r['clump'] <= 4, r)   # pure random gives ~12 of 47; a few can land at the very end
    check('cover art is asked for at 1200 px for the Lock Screen', r['hd'][0].endswith('/1200x1200bb.jpg') and r['hd'][1].endswith('maxresdefault.jpg'), r['hd'])
    r = pg.evaluate("""(()=>{const s=window.ipodSmart;
      for(let i=0;i<40;i++)s.moodData['m'+i]={rms:i/40,zcr:(i*137)%4000,bpm:70+(i*7)%100,punch:(i%10)/10};
      s.resetMoods();const ms=[];for(let i=0;i<40;i++)ms.push(s.moodOf({id:'m'+i}));
      const loud=s.moodOf({id:'m39'}),quiet=s.moodOf({id:'m0'});
      for(let i=0;i<40;i++)delete s.moodData['m'+i];s.resetMoods();
      return {kinds:[...new Set(ms)],loud,quiet,moment:s.currentMoment()}})()""")
    check('songs are sorted into several moods', len(r['kinds']) >= 3, r)
    check('the loudest, fastest song is high energy and the quietest is calm', r['loud'] in ('Hype', 'Intense', 'Upbeat') and r['quiet'] in ('Chill', 'Mellow', 'Sleepy', 'Moody', 'Dreamy'), r)
    check('there is always a moment for right now', r['moment']['name'] and r['moment']['moods'], r)
    pg.set_input_files('#file', sorted(str(f) for f in C.FIX.glob('album-*.mp3'))[:3]); pg.wait_for_timeout(4000); C.wait_sync(pg)
    pg.evaluate("window.ipodSmart.runMoodScan()"); pg.wait_for_timeout(6000)
    st = pg.evaluate("(()=>{const s=window.ipodSmart;return {done:s.moodState.done,total:s.moodState.total,measured:s.songs().filter(x=>s.moodData[x.id]).length,n:s.songs().length}})()")
    check('downloaded songs get measured in the browser', st['measured'] == st['n'] and st['n'] >= 3, st)
    C.home(pg); C.choose(pg, 'Pick for Me'); pg.wait_for_timeout(2500)
    q = pg.evaluate("(()=>{const s=window.ipodSmart;return {q:s.queue().length,m:!!s.momentMode()}})()")
    check('Pick for Me starts a mix for the moment', q['q'] >= 3 and q['m'], q)
    C.home(pg); C.choose(pg, 'Music'); C.choose(pg, 'Moods')
    rows = C.all_rows(pg)
    check('Music › Moods lists the moods', all(any(r.startswith(m) for r in rows) for m in ['Hype', 'Upbeat', 'Intense', 'Chill', 'Mellow']), rows)
    check('no page errors', not errors, errors)
    ctx.close()
srv.shutdown(); print(f'\n{sum(ok)}/{len(ok)} passed'); sys.exit(0 if all(ok) else 1)
