import sys, os, tempfile
sys.path.insert(0, os.path.dirname(__file__))
import cosmetics as C
from playwright.sync_api import sync_playwright
srv,url=C.serve();errs=[]
with sync_playwright() as p:
    ctx=p.chromium.launch_persistent_context(tempfile.mkdtemp(),executable_path=C.CHROME,headless=True,args=['--no-sandbox'],viewport={'width':390,'height':844})
    ctx.route('https://**',lambda r:r.abort());pg=ctx.new_page();pg.on('pageerror',lambda e:errs.append(str(e)))
    pg.add_init_script("localStorage.setItem('ipod.tour.force','true')")
    pg.goto(url);pg.wait_for_timeout(3500)
    print('first launch:',pg.evaluate("document.querySelector('.tour b')?.textContent"))
    pg.screenshot(path='/tmp/welcome.png')
    C.home(pg)
    print('main:',pg.evaluate("[...document.querySelectorAll('#body .row .lt')].map(x=>x.textContent)"))
    C.choose(pg,'Settings');print('settings:',pg.evaluate("[...document.querySelectorAll('#body .row .lt')].map(x=>x.textContent)"))
    C.choose(pg,'Look');n=pg.evaluate("document.querySelectorAll('#body .row').length");print('look items:',n);assert n>5
    C.home(pg);C.choose(pg,'Help');C.choose(pg,'How do I…?');print('howto:',pg.evaluate("document.querySelectorAll('#body .row').length"))
    print('errors:',errs[:3]);assert not errs
