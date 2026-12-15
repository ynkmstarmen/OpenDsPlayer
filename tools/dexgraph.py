# DEX 类引用图：解析指令里的 type/field/method/string 引用，按 csp_ 类求闭包，找宿主没有的依赖。
import struct, zipfile, io
def uleb(b, o):
    r = s = 0
    while True:
        x = b[o]; o += 1; r |= (x & 0x7f) << s; s += 7
        if x < 0x80: return r, o
# opcode -> (单元数, 引用种类)；种类 t=type f=field m=method s=string
SZ = [1]*256; REF = {}
def rng(a, b, n, k=None):
    for i in range(a, b+1):
        SZ[i] = n
        if k: REF[i] = k
rng(0x02,0x02,2); rng(0x03,0x03,3); rng(0x05,0x05,2); rng(0x06,0x06,3); rng(0x08,0x08,2); rng(0x09,0x09,3)
rng(0x13,0x13,2); rng(0x14,0x14,3); rng(0x15,0x16,2); rng(0x17,0x17,3); rng(0x18,0x18,5); rng(0x19,0x19,2)
rng(0x1a,0x1a,2,'s'); rng(0x1b,0x1b,3,'S'); rng(0x1c,0x1c,2,'t'); rng(0x1f,0x20,2,'t'); rng(0x22,0x23,2,'t'); rng(0x24,0x25,3,'t')
rng(0x26,0x26,3); rng(0x29,0x29,2); rng(0x2a,0x2c,3); rng(0x2d,0x3d,2); rng(0x44,0x51,2)
rng(0x52,0x6d,2,'f'); rng(0x6e,0x72,3,'m'); rng(0x74,0x78,3,'m'); rng(0x90,0xaf,2); rng(0xd0,0xe2,2)
rng(0xfa,0xfb,4,'m'); rng(0xfc,0xfd,3); rng(0xfe,0xff,2)
class Dex:
    def __init__(s, d):
        s.d = d; u = lambda o: struct.unpack_from('<I', d, o)[0]; h = lambda o: struct.unpack_from('<H', d, o)[0]
        s.u, s.h = u, h
        sid_n, sid_o, tid_n, tid_o = u(56), u(60), u(64), u(68)
        pid_o, fid_n, fid_o, mid_n, mid_o, cd_n, cd_o = u(76), u(80), u(84), u(88), u(92), u(96), u(100)
        s.sid_o = sid_o; s._str = {}
        s.types = [s.string(u(tid_o + 4*i)) for i in range(tid_n)]
        s.fields = [(s.types[h(fid_o+8*i)], s.types[h(fid_o+8*i+2)], u(fid_o+8*i+4)) for i in range(fid_n)]
        s.methods = [(s.types[h(mid_o+8*i)], h(mid_o+8*i+2), u(mid_o+8*i+4)) for i in range(mid_n)]
        s.classes = {}
        for i in range(cd_n):
            o = cd_o + 32*i; c = s.types[u(o)]; sup = u(o+8); ifo = u(o+12); cdo = u(o+24)
            meths = {}
            sups = [s.types[sup]] if sup != 0xffffffff else []
            if ifo: sups += [s.types[h(ifo+4+2*k)] for k in range(u(ifo))]
            if cdo: s._code(cdo, meths)
            s.classes[c] = (sups, meths)
    def string(s, i):
        if i not in s._str:
            o = s.u(s.sid_o + 4*i); _, o = uleb(s.d, o); e = s.d.index(b'\0', o); s._str[i] = s.d[o:e].decode('utf8', 'replace')
        return s._str[i]
    def _code(s, o, meths):
        d = s.d; counts = []
        for _ in range(4): v, o = uleb(d, o); counts.append(v)
        sf, inf, dm, vm = counts
        for _ in range(sf + inf):
            idx_d, o = uleb(d, o); _, o = uleb(d, o)  # 字段：只要定义里的类型不重要
        for n in (dm, vm):
            mi = 0
            for _ in range(n):
                diff, o = uleb(d, o); _, o = uleb(d, o); co, o = uleb(d, o); mi += diff
                refs = set(); strs = set(); mrefs = set()
                if co: s._insns(co, refs, strs, mrefs)
                nm = s.string(s.methods[mi][2]); old = meths.get(nm)
                meths[nm] = (refs | old[0], strs | old[1], mrefs | old[2]) if old else (refs, strs, mrefs)
    def _insns(s, co, refs, strs, mrefs):
        d = s.d; n = s.u(co + 12); p = co + 16; end = p + 2*n
        while p < end:
            w = s.h(p); op = w & 0xff
            if op == 0 and w in (0x100, 0x200, 0x300):
                if w == 0x100: ln = s.h(p+2)*2 + 4
                elif w == 0x200: ln = s.h(p+2)*4 + 2
                else: ln = (s.u(p+4)*s.h(p+2) + 1)//2 + 4
                p += 2*ln; continue
            k = REF.get(op)
            if k:
                i = s.h(p+2) if k != 'S' else s.u(p+2)
                try:
                    if k == 't': refs.add(s.types[i])
                    elif k == 'f': c, t, nm = s.fields[i]; refs.add(c); refs.add(t)
                    elif k == 'm': c, _, nm = s.methods[i]; refs.add(c); mrefs.add((c, s.string(nm)))
                    else: strs.add(s.string(i))
                except IndexError: pass
            p += 2*SZ[op]
def load(path):
    z = zipfile.ZipFile(path); cl = {}
    for n in z.namelist():
        if n.endswith('.dex'): cl.update(Dex(z.read(n)).classes)
    return cl
SYS = ('Ljava/', 'Ljavax/', 'Landroid/', 'Ldalvik/', 'Lorg/json/', 'Lorg/w3c/', 'Lorg/xml/', 'Lorg/xmlpull/', 'Lorg/apache/http/', 'Lsun/misc/', 'Llibcore/')
HOST_OK = ('Lokhttp3/', 'Lokio/', 'Lcom/google/gson/')
HOST_CLS = {'Lcom/github/catvod/crawler/Spider;', 'Lcom/github/catvod/crawler/SpiderApi;', 'Lcom/github/catvod/crawler/SpiderDebug;'}
BAD_SYS = ('Landroid/webkit/', 'Landroidx/')
def base(t): return t.lstrip('[')
def _find(cl, c, nm, depth=0):
    while c in cl and depth < 20:
        sups, meths = cl[c]
        if nm in meths: return c
        c = sups[0] if sups else None; depth += 1
    return None
def closure(cl, start):
    """方法级闭包：从 start 类全部方法出发，跟随调用到的已定义方法 + 触及类的 <clinit>/<init>。"""
    ext = set(); strs = set(); mrefs = set(); seen = set(); stack = []
    def touch_class(c):
        while c in cl:
            for nm in ('<clinit>',): stack.append((c, nm))
            sups, _ = cl[c]
            for x in sups[1:]: 
                if x not in cl: ext.add(x)
            c = sups[0] if sups else None
            if c and c not in cl: ext.add(c)
    for nm in cl[start][1]: stack.append((start, nm))
    touch_class(start)
    while stack:
        c, nm = stack.pop()
        if (c, nm) in seen: continue
        seen.add((c, nm))
        meths = cl.get(c, (None, {}))[1]
        if nm not in meths: continue
        r, s_, m = meths[nm]; strs |= s_; mrefs |= m
        for t in r:
            t = base(t)
            if not t.startswith('L'): continue
            if t in cl:
                if (t, '<clinit>') not in seen: touch_class(t)
            else: ext.add(t)
        for mc, mn in m:
            mc = base(mc)
            if not mc.startswith('L'): continue
            if mc in cl:
                f = _find(cl, mc, mn)
                if f: stack.append((f, mn))
                # 虚调用：同名方法在子类里也可能被调——只追 run/call 等匿名类回调
                if mn in ('run', 'call', 'invoke', 'apply', 'accept', 'onResponse', 'onFailure'):
                    for sc, (sups, meths2) in cl.items():
                        if mc in sups and mn in meths2: stack.append((sc, mn))
            else: ext.add(mc)
    return seen, ext, strs, mrefs
def problems(ext, mrefs):
    bad = set()
    for t in ext:
        if t.startswith(('Landroid/webkit/WebView', 'Landroidx/')): bad.add(t)
        elif t.startswith(SYS): continue
        elif t.startswith(HOST_OK):
            if len(t.split('/')[-1].rstrip(';')) <= 2: bad.add(t)  # R8 混淆名，宿主没有
        elif t in HOST_CLS: continue
        else: bad.add(t)
    for c, nm in mrefs:
        if c.startswith('Lokhttp3/') and len(nm) <= 2 and nm not in ('of',): bad.add(f'{c}.{nm}')
        if c == 'Lcom/github/catvod/crawler/SpiderApi;' and nm == 'webParse': bad.add('webParse')
    return bad
if __name__ == '__main__':
    import sys
    cl = load(sys.argv[1])
    for n in sys.argv[2:]:
        seen, ext, strs, m = closure(cl, 'Lcom/github/catvod/spider/' + n + ';'); print(n, len(seen), sorted(problems(ext, m))[:20])
