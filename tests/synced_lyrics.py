import sys, os, tempfile
sys.path.insert(0, os.path.dirname(__file__))
import cosmetics as C
from playwright.sync_api import sync_playwright
srv,url=C.serve();errs=[]
with sync_playwright() as p:
    ctx=p.chromium.launch_persistent_context(tempfile.mkdtemp(),executable_path=C.CHROME,headless=True,args=['--no-sandbox','--autoplay-policy=no-user-gesture-required'],viewport={'width':390,'height':844})
    ctx.route('https://**',lambda r:r.abort());pg=ctx.new_page();pg.on('pageerror',lambda e:errs.append(str(e)))
    pg.goto(url);pg.wait_for_timeout(1200)
    pg.set_input_files('#file',[str(C.FIX/'song1.mp3')]);pg.wait_for_timeout(3000)
    C.home(pg);C.choose(pg,C.music_label(pg));C.choose(pg,'Songs');C.key(pg,'Enter',wait=800)
    # give the playing song timed lyrics, then open the Lyrics screen through the song's Lyrics action
    pg.evaluate("""(()=>{const s=window.ipodFriendsBridge.cur();s.onlineLyrics={text:'a',source:'test',lines:Array.from({length:30},(_,i)=>({at:i<20?-1+i*0.01:900+i,text:'Line '+(i+1)}))};})()""")
    pg.evaluate("window.ipodOpenLyrics()")
    pg.wait_for_timeout(1500)
    # jump the clock to line 20 and check that line sits in the middle of the window
    pg.evaluate("(()=>{const a=[...document.querySelectorAll('audio')].find(x=>x.duration)||document.querySelector('audio');if(a){a.currentTime=2.95;a.dispatchEvent(new Event('timeupdate'))}})()")
    pg.wait_for_timeout(900)
    pos=pg.evaluate("(()=>{const a=document.querySelector('#lyr-lines .lrc-line.active'),b=document.querySelector('#lyr');if(!a||!b)return null;const r=a.getBoundingClientRect(),q=b.getBoundingClientRect();return [a.textContent,(r.top+r.height/2-q.top)/q.height]})()")
    print('active/position:',pos);assert pos and 0.3<pos[1]<0.55,pos
    act=pg.evaluate("document.querySelector('#lyr-lines .lrc-line.active')?.textContent||''")
    print('active line:',act); pg.screenshot(path='/tmp/lyrics_sync.png')
    assert pg.query_selector('#lyr-lines'), 'synced lyrics screen missing'
    print('errors:',errs[:3]);assert not errs
