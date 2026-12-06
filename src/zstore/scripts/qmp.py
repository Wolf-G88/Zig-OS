# Tiny QMP client: python3 qmp.py SOCK cmd...   cmds: shot FILE | click X Y [right] | move X Y | key k1-k2 | type TEXT | sleep S
import socket, json, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); f = s.makefile('rw')
def rd():
    while True:
        m = json.loads(f.readline())
        if 'event' not in m: return m
def cmd(c, **a):
    f.write(json.dumps({'execute': c, 'arguments': a} if a else {'execute': c}) + '\n'); f.flush(); return rd()
rd(); cmd('qmp_capabilities')
W, H = 1280, 800
def pos(x, y): return [{'type':'abs','data':{'axis':'x','value':int(x*32767/(W-1))}},{'type':'abs','data':{'axis':'y','value':int(y*32767/(H-1))}}]
def btn(b, down): return [{'type':'btn','data':{'down':down,'button':b}}]
keymap = {' ':'spc','-':'minus','/':'slash','.':'dot','\n':'ret',':':'shift-semicolon','_':'shift-minus','=':'equal',"'":'apostrophe',',':'comma','(':'shift-9',')':'shift-0'}
args = sys.argv[2:]; i = 0
while i < len(args):
    a = args[i]
    if a == 'shot': cmd('screendump', filename=args[i+1]); i += 2
    elif a == 'move': cmd('input-send-event', events=pos(float(args[i+1]), float(args[i+2]))); i += 3
    elif a in ('click','rclick','dclick'):
        x, y = float(args[i+1]), float(args[i+2]); b = 'right' if a == 'rclick' else 'left'
        cmd('input-send-event', events=pos(x, y)); time.sleep(0.25)
        for _ in range(2 if a == 'dclick' else 1):
            cmd('input-send-event', events=btn(b, True)); time.sleep(0.12)
            cmd('input-send-event', events=btn(b, False)); time.sleep(0.15)
        i += 3
    elif a == 'key':
        keys = [{'type':'qcode','data':k} for k in args[i+1].split('-')]
        cmd('send-key', keys=keys); i += 2
    elif a == 'type':
        for ch in args[i+1]:
            k = keymap.get(ch)
            if k is None:
                k = ('shift-' + ch.lower()) if ch.isupper() else ch
            cmd('send-key', keys=[{'type':'qcode','data':p} for p in k.split('-')]); time.sleep(0.06)
        i += 2
    elif a == 'sleep': time.sleep(float(args[i+1])); i += 2
    else: raise SystemExit('bad ' + a)
