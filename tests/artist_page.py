import sys, tempfile
sys.path.insert(0,__import__('os').path.dirname(__file__))
import cosmetics as C
from playwright.sync_api import sync_playwright
srv,url=C.serve();errs=[]
with sync_playwright() as p:
    ctx=p.chromium.launch_persistent_context(tempfile.mkdtemp(),executable_path=C.CHROME,headless=True,args=['--no-sandbox'],viewport={'width':390,'height':844},has_touch=True,is_mobile=True)
    ctx.route('https://**',lambda r:r.abort())
    pg=ctx.new_page();pg.on('pageerror',lambda e:errs.append(str(e)))
    pg.add_init_script("localStorage.setItem('ipod.settings',JSON.stringify({autoArt:false}))")
    pg.goto(url);pg.wait_for_timeout(1200)
    pg.set_input_files('#file',[str(C.FIX/'song1.mp3')]);pg.wait_for_timeout(3000)
    pg.evaluate("window.ipodOpenArtist(window.ipodSmart.songs()[0].artist||'Unknown Artist')");pg.wait_for_timeout(2500)
    pg.evaluate("(()=>{const v=window.__apv||null})()")
    for k in range(5): C.key(pg,"ArrowDown",wait=150)
    pg.screenshot(path='/tmp/artist_page.png');print(pg.evaluate("document.querySelector('.ap')?.innerText.slice(0,200)"));print(errs[:3])
