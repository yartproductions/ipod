import sys, tempfile
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import cosmetics as C
from playwright.sync_api import sync_playwright
srv,url=C.serve();errs=[]
with sync_playwright() as p:
    ctx=p.chromium.launch_persistent_context(tempfile.mkdtemp(),executable_path=C.CHROME,headless=True,args=['--no-sandbox','--autoplay-policy=no-user-gesture-required'],viewport={'width':390,'height':844},has_touch=True,is_mobile=True)
    ctx.route('https://**',lambda r:r.abort())
    pg=ctx.new_page();pg.on('pageerror',lambda e:errs.append(str(e)))
    pg.add_init_script("localStorage.setItem('ipod.settings',JSON.stringify({autoArt:false}))")
    pg.goto(url);pg.wait_for_timeout(1200)
    pg.set_input_files('#file',[str(C.FIX/'song1.mp3')]);pg.wait_for_timeout(3000)
    C.home(pg);C.choose(pg,C.music_label(pg));C.choose(pg,"Songs");C.key(pg,"Enter",wait=800);pg.wait_for_timeout(800)
    print(pg.evaluate("document.getElementById('np')?.className"))
    for sel in ['#np .art']:
        el=pg.query_selector(sel)
        if not el: continue
        b=el.bounding_box();x,y=b['x']+b['width']/2,b['y']+b['height']/2
        print(sel,b,pg.evaluate(f"document.elementFromPoint({x},{y})?.className"))
        pg.evaluate("window.__ev=[];['touchend','dblclick','click','pointerup'].forEach(t=>addEventListener(t,e=>__ev.push(t+':'+e.defaultPrevented),true))")
        pg.touchscreen.tap(x,y);pg.wait_for_timeout(120);pg.touchscreen.tap(x,y);print('right after:',pg.evaluate("!!document.querySelector('.song-notes')"));pg.wait_for_timeout(600)
        pg.screenshot(path='/tmp/notes.png')
        print(pg.evaluate('__ev'), pg.evaluate('[document.activeElement?.className, window.__dbg]'));print('notes?',pg.evaluate("!!document.querySelector('.song-notes')"))
    print(pg.evaluate("[typeof window.ipodSongNotes, !!window.ipodFriendsBridge?.cur?.()]"))
    pg.evaluate("window.ipodSongNotes.open()");pg.wait_for_timeout(500)
    print('direct open:',pg.evaluate("!!document.querySelector('.song-notes')"))
    print(errs[:3])
