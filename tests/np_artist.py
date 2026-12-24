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
    pg.set_input_files('#file',[str(C.FIX/f) for f in sorted(os.listdir(C.FIX)) if f.endswith('.mp3')][:5]);pg.wait_for_timeout(4000)
    C.home(pg);C.choose(pg,'Settings');C.choose(pg,'Interface Pack');C.choose(pg,'Modern');pg.wait_for_timeout(300)
    C.home(pg);C.choose(pg,C.music_label(pg));C.choose(pg,'Songs');C.key(pg,'Down',wait=100) if False else None;C.key(pg,'ArrowDown',wait=150);C.key(pg,'Enter',wait=900)
    assert pg.query_selector('.anp'),'artist now playing not shown'
    pg.screenshot(path='/tmp/np_artist.png')
    for _ in range(2): C.key(pg,'ArrowDown',wait=200)
    pg.screenshot(path='/tmp/np_artist_flip.png')
    for _ in range(6): C.key(pg,'ArrowDown',wait=120)
    pg.screenshot(path='/tmp/np_artist_pills.png')
    C.key(pg,'Escape',wait=100) if False else None
    pg.keyboard.press('ArrowRight');pg.wait_for_timeout(60);pg.screenshot(path='/tmp/skip_mid.png');pg.wait_for_timeout(600)
    # wind the middle cover a full turn → loop on
    C.key(pg,'Escape',wait=300)
    box=pg.locator('#np.anp .cv:not(.side)').bounding_box();import math
    cx,cy,r=box['x']+box['width']/2,box['y']+box['height']/2,box['width']*.4
    pg.mouse.move(cx+r,cy);pg.mouse.down()
    for k in range(1,60):
        a=math.radians(k*7);pg.mouse.move(cx+r*math.cos(a),cy+r*math.sin(a));pg.wait_for_timeout(8)
    pg.mouse.up();pg.wait_for_timeout(1200)
    rep=pg.evaluate("JSON.parse(localStorage.getItem('ipod.settings')).repeat")
    print('repeat after wind:',rep);assert rep=='One',rep
    assert '⟲' in pg.text_content('#np .mt b')
    print('errors:',errs[:3]);assert not errs
