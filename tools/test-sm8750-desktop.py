#!/usr/bin/env python3
"""SM8750 desktop smoke test. Stream JSONL to the caller, never capture pixels."""
import ctypes as c, time, plistlib, subprocess as sp, re
import struct
import json, argparse, threading, secrets, math
from http.server import BaseHTTPRequestHandler, HTTPServer
P = c.c_void_p
I = c.c_uint32
L = c.c_long
D = c.c_double

def lib(x):
    return c.CDLL('/System/Library/Frameworks/' + x + '.framework/' + x)
cg = lib('ApplicationServices')
io = lib('IOKit')
cf = lib('CoreFoundation')

def f(l, k, r, *a):
    g = getattr(l, k)
    g.restype = r
    g.argtypes = a
    return g
release = f(cf, 'CFRelease', None, P)

def plist(o):
    if not o:
        return []
    b = f(cf, 'CFPropertyListCreateData', P, P, P, L, L, P)(None, o, 200, 0, None)
    release(o)
    dat = c.string_at(f(cf, 'CFDataGetBytePtr', P, P)(b), f(cf, 'CFDataGetLength', L, P)(b))
    release(b)
    return plistlib.loads(dat)

def wins():
    return [(a['kCGWindowOwnerName'], a['kCGWindowOwnerPID'], a['kCGWindowBounds']) for a in plist(f(cg, 'CGWindowListCopyWindowInfo', P, I, I)(17, 0)) if a['kCGWindowLayer'] == 0 and a['kCGWindowBounds']['Width'] > 150]
svc = f(io, 'IOServiceGetMatchingService', I, I, P)(0, f(io, 'IOServiceMatching', P, c.c_char_p)(b'Sm8750Dpu'))
props = f(io, 'IORegistryEntryCreateCFProperties', I, I, P, P, I)

def dp():
    x = P()
    if not svc or props(svc, c.byref(x), None, 0):
        raise RuntimeError('Sm8750Dpu properties unavailable')
    return {k[11:]: v for k, v in plist(x).items() if k.startswith('sm8750-dpu-') and type(v) == int}

class Point(c.Structure):
    _fields_ = [('x', D), ('y', D)]
wheel = f(cg, 'CGEventCreateScrollWheelEvent2', P, P, I, I, c.c_int, c.c_int, c.c_int)
loc = f(cg, 'CGEventSetLocation', None, P, Point)
post = f(cg, 'CGEventPost', None, I, P)

def send(pt, v):
    e = wheel(None, 0, 1, v, 0, 0)
    loc(e, pt)
    post(0, e)
    release(e)
clock = time.monotonic

def log(**d):
    print(json.dumps(d, ensure_ascii=False), flush=True)

def command(*a):
    return sp.check_output(a, text=True).strip()

def snapshot():
    mem = command('sysctl', '-n', 'machdep.sm8750_gpu_memory')
    rec = command('sysctl', '-n', 'machdep.sm8750_gpu_recovery')
    return dict(faults=int(re.search('faults (\\d+)', mem)[1]), **{k: int(v) for k, v in re.findall('(recoveries|watchdog|jobs_failed|failures) (\\d+)', rec)}, **{k: v for k, v in dp().items() if k in ('decode-errors', 'underruns', 'smmu-faults', 'latch-timeouts', 'refused-stores')})

def delta(a, b):
    return {k: b[k] - v for k, v in a.items()}

def jobs():
    s = command('sysctl', '-n', 'machdep.sm8750_gpu_memory')
    return {p: int(v) for p, v in re.findall('^(WindowServer|NeteaseMusic Hel|WorkBuddy Helper|System Settings|App Store|Safari|com.apple.WebKit)\\[\\d+\\].*?jobs (\\d+)', s, re.M)}

def pct(v, p):
    return round(sorted(v)[math.ceil(p * len(v)) - 1], 2) if v else None

def show(app):
    sp.run(['open', '-a', app], check=True)
    end = clock() + 8
    while clock() < end:
        w = wins()
        if w and w[0][0] in names[app]:
            return w[0]
        time.sleep(0.05)
    return None
APPS = ('App Store', 'NeteaseMusic', 'WorkBuddy', 'System Settings', 'Safari')
names = {'App Store': ['App Store'], 'Safari': ['Safari', 'Safari浏览器'], 'WorkBuddy': ['WorkBuddy'], 'NeteaseMusic': ['网易云音乐', 'NeteaseMusic'], 'System Settings': ['系统设置', 'System Settings']}
absolute = f(c.CDLL(None), 'mach_absolute_time', c.c_uint64)

def measure(tag, duration, act=None):
    before = jobs()
    start = clock()
    begin = absolute()
    while clock() - start < duration:
        if act:
            act(clock() - start)
        time.sleep(0.003 if act else 0.01)
    end = absolute()
    time.sleep(0.06)
    raw = sp.check_output(['sysctl', '-b', 'machdep.erhai_trace_display'])
    magic, ver, size, cap, on, num, den, _, count, now = struct.unpack_from('<8I2Q', raw)
    if (magic, ver, size, on) != (0x31525445, 2, 24, 1):
        raise RuntimeError('need active FrameTrace v2')
    entries = list(struct.iter_unpack('<Q4I', raw[48:]))
    if count >= cap and min((x[0] for x in entries)) > begin:
        raise RuntimeError('trace overflow')
    ms = num / den / 1000000.0
    # FrameTrace v2 kErhaiTraceShown, bit 1 indicates full content.
    ticks = sorted((round((t - begin) * ms, 3) for t, k, a, b, c0 in entries if begin <= t < end and k == 21 and b & 2))
    elapsed = (end - begin) * ms / 1000
    intervals = [b - a for a, b in zip(ticks, ticks[1:])]
    log(case=tag, seconds=round(elapsed, 3), flips=len(ticks), hz=round(len(ticks) / elapsed, 1), p50_ms=pct(intervals, 0.5), p95_ms=pct(intervals, 0.95), p99_ms=pct(intervals, 0.99), over50=sum((x > 50 for x in intervals)), max_ms=round(max(intervals or [0]), 2), ticks_ms=ticks, jobs0=before, jobs1=jobs())
    return len(ticks)

page="""<!doctype html><meta charset=utf-8><title>Erhai scroll test</title>
<style>body{margin:0;font:24px system-ui}div{height:90px;padding:10px;background:#def}div:nth-child(odd){background:#fefefe}</style>
<script>
let n=0, wheels=0, scrolls=0, frames=[],start,auto=false;
addEventListener('wheel',()=>wheels++,{passive:true});
addEventListener('scroll',()=>scrolls++);
function frame(t){
 if(!auto)return;
 if(!start)start=t;
 let dt=t-start;
 frames.push(Math.round(dt*10)/10);
 scrollTo(0,Math.max(0,3000-Math.abs(dt-2500)*1.2));
 if(dt<5000)requestAnimationFrame(frame);else{auto=false;report()}
}
function report(){fetch(location.pathname,{method:'POST',body:JSON.stringify({wheels,scrolls,y:scrollY,frames})}).then(r=>r.text()).then(v=>{if(v==='go'&&!start){auto=true;requestAnimationFrame(frame)}}).catch(()=>clearInterval(timer))}
onload=()=>{for(let i=0;i<180;i++){let d=document.createElement('div');d.textContent='Erhai · '+i;document.body.append(d)}window.timer=setInterval(report,250);report()}
</script>"""
token = '/' + secrets.token_hex(16)
state = {}
go = False

class Handler(BaseHTTPRequestHandler):

    def log_message(self, *a):
        pass

    def reply(self, b, mime):
        self.send_response(200)
        self.send_header('Content-Type', mime)
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path != token:
            return self.send_error(404)
        self.reply(page.encode(), 'text/html')

    def do_POST(self):
        if self.path != token:
            return self.send_error(404)
        state.update(json.loads(self.rfile.read(min(16384, int(self.headers['Content-Length'])))))
        self.reply(b'go' if go else b'wait', 'text/plain')

def scroll(app, seconds):
    w = show(app)
    if not w:
        log(case=app, error='no front window')
        return False
    time.sleep(0.8)
    visible = wins()
    if not visible or visible[0] != w:
        return False
    r = w[2]
    pt = Point(r['X'] + 0.64 * r['Width'], r['Y'] + 0.5 * r['Height'])
    sent = [0]
    aborted = [False]

    def act(t):
        if aborted[0] or t < sent[0] / 60:
            return
        if sent[0] % 6 == 0:
            visible = wins()
            if not visible or visible[0] != w:
                aborted[0] = True
                return
        send(pt, -12 if int(t / (seconds / 4)) % 2 == 0 else 12)
        sent[0] += 1
    measure(app + '-idle', 1)
    n = measure(app + '-scroll', seconds, act)
    log(case=app, sent=sent[0], aborted=aborted[0], response='check visually' if n > 20 else 'inconclusive')
    return not aborted[0]

def main():
    global go
    parser = argparse.ArgumentParser()
    parser.add_argument('--switches', type=int, default=50)
    parser.add_argument('--seconds', type=float, default=6)
    args = parser.parse_args()
    assert 0 <= args.switches <= 200 and 2 <= args.seconds <= 30
    initial = snapshot()
    if len(initial) != 10:
        raise RuntimeError('missing health counters')
    log(case='start', apps=APPS, os_build=command('sw_vers','-buildVersion'), time=time.strftime('%F %T'), refresh=dp()['refresh-mhz'] / 1000, stage=command('defaults', 'read', 'com.apple.WindowManager', 'GloballyEnabled'), post=cg.CGPreflightPostEventAccess(), health=initial)
    server = HTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    sp.run(['open', '-a', 'Safari', 'http://127.0.0.1:%d%s' % (server.server_port, token)], check=True)
    for i in range(120):
        if state:
            break
        time.sleep(0.1)
    if state and show('Safari'):
        go = True
        measure('Safari-auto', 5.6)
        time.sleep(0.4)
        fr = state.get('frames', [])
        log(case='raf', fps=round(1000 * (len(fr) - 1) / fr[-1], 1) if fr and fr[-1] else None, frames=fr, y=state.get('y'), scrolls=state.get('scrolls'))
        if fr and fr[-1] >= 5000:
            scroll('Safari', 4)
            time.sleep(0.5)
    log(case='wheel', wheels=state.get('wheels'), scrolls=state.get('scrolls'))
    server.shutdown()
    server.server_close()
    apps = []
    for app in APPS:
        w = show(app)
        log(case='activate', app=app, ok=bool(w))
        if w:
            apps.append(app)
            if any(delta(initial, snapshot()).values()):
                break
            if app != 'Safari' and state.get('wheels', 0) > 10:
                scroll(app, args.seconds)
        if any(delta(initial, snapshot()).values()):
            break
    if len(apps) >= 2:
        for i in range(args.switches):
            if any(delta(initial, snapshot()).values()):
                break
            # Each nonzero stride visits all five apps, starting from Safari.
            stride = 1 + (i // 5) % 4
            dest = (stride * (i % 5 + 1) - 1) % 5
            app = apps[dest] if len(apps) == 5 else apps[i % len(apps)]
            t = []
            result = []

            def switch(dt):
                if not result:
                    t.append(clock())
                    result.append(sp.Popen(['open', '-a', app]))
                if len(result) == 1:
                    visible = wins()
                    if visible and visible[0][0] in names[app]:
                        result.append(round((clock() - t[0]) * 1000, 1))
            measure('switch-%02d-%s' % (i, app), 0.85, switch)
            proc = result[0]
            w = wins()
            ok = proc.wait() == 0 and bool(w) and (w[0][0] in names[app])
            log(case='front', i=i, app=app, ok=ok, front_ms=result[1] if len(result) > 1 else None)
            if not ok:
                break
    time.sleep(2)
    log(case='end', delta=delta(initial, snapshot()), jobs=jobs())
def touch(app, tag=None, window=None):
    tag = tag or app
    w = window or show(app)
    if window is None:
        time.sleep(1.3)
    visible = wins()
    if not w or not visible or visible[0][:2] != w[:2]:
        log(case=app, aborted=True)
        return False
    w = visible[0]
    r = w[2]
    x = round(2 * (r['X'] + .66 * r['Width']))
    y = round(2 * (r['Y'] + .5 * r['Height']))
    if r['Width'] < 600 or r['Height'] < 550 or not (500 <= x <= 3000 and 550 <= y <= 1850):
        log(case=app, aborted=True)
        return False
    def played():
        return int(re.search(r'played=(\d+)', command('sysctl','-n','machdep.erhai_touch_inject'))[1])
    measure(tag+'-idle', 1)
    for i in range(2):
        visible = wins()
        if not visible or visible[0] != w:
            return False
        base = played()
        start = state.get('scrolls',0)
        def gesture(t):
            if not sent:
                print('SWIPE',x,y,flush=True)
                sent.append(True)
        sent = []
        measure(tag+'-touch-'+str(i), 3.25, gesture)
        time.sleep(.25)
        for _ in range(100):
            if played() > base: break
            time.sleep(.1)
        if played() == base: raise RuntimeError("touch did not finish")
        valid = played() == base + 1
        if app == 'Safari':
            valid = valid and state.get('scrolls',0)-start > 20
        log(case='gesture',app=app,played=played()-base,valid=valid,
            web_scroll_delta=state.get('scrolls',0)-start)
        if not valid or any(delta(initial,snapshot()).values()):
            return False
    return True

def touch_suite():
    global initial
    initial = snapshot()
    log(case='touch-start',apps=APPS,time=time.strftime('%F %T'),health=initial,refresh=dp()['refresh-mhz']/1000)
    if len(initial) != 10:
        raise RuntimeError('missing health counters')
    server = HTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    sp.run(['open','-a','Safari','http://127.0.0.1:%d%s'%(server.server_port,token)],check=True)
    for i in range(100):
        if state:
            break
        time.sleep(.1)
    if state and touch('Safari'):
        for app in APPS[:-1]:
            touch(app)
            if any(delta(initial,snapshot()).values()):
                break
    server.shutdown()
    time.sleep(2)
    log(case='touch-end',delta=delta(initial,snapshot()))

def workbuddy_trial():
    """Compare identical gestures before and after settling, without restarting the app."""
    global initial
    initial = snapshot()
    if len(initial) != 10:
        raise RuntimeError('missing health counters')
    app = 'WorkBuddy'
    def front():
        v = wins()
        return v[0] if v else None

    def check(w):
        if front() != w or any(delta(initial, snapshot()).values()):
            raise RuntimeError('window changed or new GPU/display error')

    def idle(w, stage, seconds):
        for n in range(seconds // 4):
            check(w)
            measure(stage + '-rest-' + str(n), 4)
        check(w)

    log(case='wb-start', time=time.strftime('%F %T'), health=initial)
    w = front()
    if w and w[0] == app:
        idle(w, 'existing', 8)
        if not touch(app, 'existing', w):
            raise RuntimeError('existing window sample failed')
    if not show('Safari'):
        raise RuntimeError('cannot stage Safari')
    time.sleep(3)
    t = clock()
    w = show(app)
    if not w:
        raise RuntimeError('no WorkBuddy window')
    log(case='wb-front', seconds=round(clock()-t, 3))
    time.sleep(1.3)
    settled = front()
    if not settled or settled[:2] != w[:2]:
        raise RuntimeError('front process changed during animation')
    log(case='wb-bounds', first=w[2], settled=settled[2])
    w = settled
    for stage, wait in [('early', 0), ('late', 32)]:
        idle(w, stage, wait)
        log(case='wb-phase', stage=stage, elapsed=round(clock()-t, 3))
        if not touch(app, stage, w):
            raise RuntimeError('WorkBuddy sample failed')
    idle(w, 'after', 8)
    log(case='wb-end', delta=delta(initial, snapshot()))

if __name__ == '__main__':
    import sys
    if sys.argv[1:] == ['--workbuddy']:
        workbuddy_trial()
    elif sys.argv[1:] == ['--touch']:
        touch_suite()
    else:
        main()
