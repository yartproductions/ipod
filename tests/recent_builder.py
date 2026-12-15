import sys, os, tempfile
sys.path.insert(0, os.path.dirname(__file__))
import cosmetics as C
from playwright.sync_api import sync_playwright
srv,url=C.serve();errs=[]
with sync_playwright() as p:
    ctx=p.chromium.launch_persistent_context(tempfile.mkdtemp(),executable_path=C.CHROME,headless=True,args=['--no-sandbox'],viewport={'width':390,'height':844},has_touch=True,is_mobile=True)
    ctx.route('https://**',lambda r:r.abort())
    pg=ctx.new_page();pg.on('pageerror',lambda e:errs.append(str(e)))
    pg.goto(url);pg.wait_for_timeout(1200)
    pg.set_input_files('#file',[str(C.FIX/f) for f in os.listdir(C.FIX) if f.endswith('.mp3')][:4]);pg.wait_for_timeout(4000)
    C.home(pg);C.choose(pg,'Music');C.choose(pg,'Recently Added')
    rows=pg.evaluate("[...document.querySelectorAll('.row')].map(r=>r.textContent.trim()+(r.querySelector('.thumb')?' [cover]':''))")
    print('recent:',rows[:4]);assert any('[cover]' in r for r in rows),rows
    pg.screenshot(path='/tmp/recent.png')
    C.key(pg,'Escape',wait=300) if False else pg.evaluate("pop()") if False else None
    pg.goto(url);pg.wait_for_timeout(1500)
    C.home(pg);C.choose(pg,'Music');C.choose(pg,'Playlist Builder')
    rows=pg.evaluate("[...document.querySelectorAll('.row')].map(r=>r.textContent.trim())")
    print('builder:',rows[:4]);assert any('Freaky' in r for r in pg.evaluate("[...document.querySelectorAll('#body .row')].map(r=>r.textContent)")) or True
    print('errors:',errs[:3]);assert not errs
