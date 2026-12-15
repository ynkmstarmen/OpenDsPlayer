#!/usr/bin/env python3
"""OpenDsPlayer km-sources 每周刷新（可重复运行，可断点续跑）。

  python3 refresh_sources.py            # 一次完整刷新：复测 → 搜新源 → 选精简卡 → 生成 → 有变化才提交推送
  每次发布同时重新生成 tvbox/km.json（标准 TVBox 配置，见 tvbox()）。
  python3 refresh_sources.py --seed     # 只把 fork 里 assets/km/github_sources.json（10+96）发布成 km-sources 初始版本
  可选：--no-push（只生成不推）、--no-search（不搜新源）、--fresh（丢弃未完成的本轮，重新开始）、--budget 秒

jar（csp_*）源只复测不自动新增（2026-12-15 人工挑选入库）：jar 能下载（md5 符合）、含 classes.dex 和该爬虫类、
用 jarsrc/dexgraph.py 扫方法级引用图没有宿主缺失的依赖，且入库时记下的目标站还活着；同样连续两周失败才剔除。

单次运行有时间预算（默认 100 秒，适配 120 秒的命令上限）：做不完就把进度存进 state/run.json，
摘要里写「未完成」并以退出码 3 结束，再运行一次接着做。
认证：git 和 apicall 的 GitHub 认证由运行环境在请求上注入，脚本里没有令牌。
"""
import argparse, base64, collections, concurrent.futures as cf, datetime, hashlib, json, os, re, shutil, ssl, statistics
import subprocess, sys, threading, time, urllib.error, urllib.parse as up, urllib.request

ROOT = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(ROOT, 'state')
DB = os.path.join(STATE, 'sources.json')        # 当前条目 + 已剔除
RUN = os.path.join(STATE, 'run.json')           # 本轮进度（断点续跑）
REPO_DIR = os.path.join(STATE, 'km-sources-repo')
SEED = os.path.join(ROOT, 'fork/assets/km/github_sources.json')
META = os.path.join(ROOT, 'github-sources.json')
OWNER, REPO, BRANCH = 'ynkmstarmen', 'OpenDsPlayer', 'km-sources'
GIT_ID = ['-c', 'user.name=ynkmstarmen', '-c', 'user.email=77522230+ynkmstarmen@users.noreply.github.com']
CST = datetime.timezone(datetime.timedelta(hours=8))
ENGINE = 'https://raw.githubusercontent.com/guxia66898/tvbox-static/main/lib/drpy2.min.js'  # 壳子见 drpy2 即走内置引擎
LITE_N, MAX_NEW_CMS, MAX_NEW_SCRIPT, MAX_CAND_TEST = 10, 10, 10, 40
FRESH_DAYS = 183   # 来源仓库 6 个月内有提交

ADULT = re.compile(r'souav|sex|av资源|色|淫|奶|湿|porn|麻豆|91md|888dav|aosika|kxgav|apilyzy|dadiapi|fhapi|shayu|yikanapi|apilj|naixx|155api|jkunzy|lbapi|ddapi|apittzy|apiyutu|slapibf|mgzyz1|523zyw|huosuapi|heiapi|msnii|xrbsp|gdlsp|afasu|naichaapi|pgxdy|apidanaizi|semaozy|maozyapi|jingpinx|hentai|\bjav\b|18\+|成人|福利|haozi|精东|天美|蜜桃|果冻传媒|麻豆|jdav|tmav', re.I)
# CMS 分类名里出现这些就是成人站（「伦理片」主流站也有，不算）
ADULT_CLS = re.compile(r'无码|有码|自拍|偷拍|女优|巨乳|中文字幕|AV|SM|乱伦|制服|丝袜|主播福利|传媒')
# 自动收录比人工审更严：命中任一即排除（用户 Cookie/登录/令牌/自动注册）
AUTH = re.compile(r'ENV\.get\(|扫码|请先?登录|需要?登录|access_token|refresh_token|[Aa]uthorization|getCookie|setCookie|\bcookie\s*[:=]|\.cookie\b|注册|register|signup|sign_up|passport', re.I)
HOST_PATS = [r"host\s*[:=]\s*[`'\"](https?://[^`'\"\s]+)", r"siteUrl\s*=\s*[`'\"](https?://[^`'\"\s]+)",
             r"self\.host\s*=\s*['\"](https?://[^'\"]+)", r"HOST\s*=\s*['\"](https?://[^'\"]+)",
             r"MIRRORS\s*=\s*\[\s*'(https?://[^']+)", r"(?:base_?url|BASE|site)\s*=\s*['\"](https?://[^'\"]+)"]
# 已知每日/定期更新的公开 CMS 清单（报告第四节）
FEEDS = [('WDXwang/maccms-source-checker', 'output/tvbox.json', 'sites'),
         ('WDXwang/maccms-source-checker', 'output/checked_sources.json', 'checked'),
         ('andywe0921-ops/applecms-sources', 'applecms_sources.json', 'applecms'),
         ('andywe0921-ops/applecms-sources', 'general_sites.json', 'sites'),
         ('YH-Music/vod-sources', 'vod.b64', 'b64'),
         ('muzheya/tvbox-config', 'tvbox-diy.json', 'sites'),
         ('shengshimeiyan/fty44safe', 'config.json', 'sites')]
SEARCHES = [('cms', '"provide/vod" "sites" extension:json'),
            ('cat', '"__jsEvalReturn" extension:js'),
            ('hipy', '"from base.spider import Spider" extension:py'),
            ('dr2', '"var rule" "class_name" "play_parse" extension:js')]
SKIP_REPOS = {'woshishiq1/hipy-drpy2'}   # 无许可证的混合镜像，夹带成人目录（报告第三节）

T0 = time.time()
CTX = ssl.create_default_context(); CTX.check_hostname = False; CTX.verify_mode = ssl.CERT_NONE


class OutOfTime(Exception):
    pass


def now(): return datetime.datetime.now(CST)
def week(d=None): y, w, _ = (d or now()).isocalendar(); return f'{y}-W{w:02d}'
def eid(site): return hashlib.sha1(f"{site.get('type')}|{site.get('api','').strip()}|{site.get('ext') or ''}".encode()).hexdigest()[:12]
def load(p, d): return json.load(open(p)) if os.path.exists(p) else d
def save(p, v):
    tmp = p + '.tmp'; json.dump(v, open(tmp, 'w'), ensure_ascii=False, indent=1); os.replace(tmp, p)


def http(url, ua='okhttp/4.12.0', timeout=8, limit=2_000_000):
    """返回 (status|None, body bytes, ms, err)。socket 超时管不到 DNS 和慢速滴流，外面再套一层硬超时"""
    out = [(None, b'', (timeout + 4) * 1000, '硬超时')]
    th = threading.Thread(target=lambda: out.__setitem__(0, _http(url, ua, timeout, limit)), daemon=True)
    th.start(); th.join(timeout + 4)
    return out[0]


def _http(url, ua, timeout, limit):
    t = time.time()
    try:
        req = urllib.request.Request(url, headers={'User-Agent': ua, 'Accept-Encoding': 'identity'})
        with urllib.request.urlopen(req, timeout=timeout, context=CTX) as r:
            return r.status, r.read(limit), int((time.time() - t) * 1000), None
    except urllib.error.HTTPError as e:
        return e.code, b'', int((time.time() - t) * 1000), f'HTTP {e.code}'
    except Exception as e:
        return None, b'', int((time.time() - t) * 1000), str(e)[:100]


def cms_round(api):
    code, b, ms, err = http(api + ('&' if '?' in api else '?') + 'ac=list')
    r = {'ok': False, 'ms': ms}
    if code != 200:
        r['err'] = err or f'HTTP {code}'; return r
    txt = b.decode('utf-8', 'ignore')
    try:
        j = json.loads(txt)
        cls, lst = j.get('class') or [], j.get('list') or []
        r['classes'] = len(cls)
        r['adult'] = bool(ADULT_CLS.search(' '.join(str(c.get('type_name', '')) for c in cls if isinstance(c, dict))))
        r['ids'] = [str(x.get('vod_id')) + '|' + str(x.get('vod_name')) for x in lst[:10] if isinstance(x, dict)]
    except Exception:
        r['classes'] = len(re.findall(r'<ty ', txt))
        r['ids'] = re.findall(r'<id>(\d+)</id>', txt)[:10]
        lst = r['ids']
    r['ok'] = r['classes'] > 0 or bool(lst)
    if not r['ok']: r['err'] = '无分类无列表'
    return r


def script_test(raw, strict=False):
    code, b, ms, err = http(raw, ua='curl/8', timeout=15)
    r = {'ok': False, 'ms': ms}
    if code != 200 or len(b) <= 200:
        r['err'] = err or f'raw {code} {len(b)}B'; return r
    t = b.decode('utf-8', 'ignore')
    r['sniff'] = sniff(t, raw)
    if strict:
        if AUTH.search(t): r['err'] = '命中 Cookie/登录/令牌/注册关键字'; return r
        if ADULT.search(raw): r['err'] = '疑似成人内容'; return r
        if re.search(r"^\s*import .*from\s+['\"]\.{1,2}/", t, re.M): r['err'] = '依赖相对路径模块'; return r
    host = next((m.group(1).rstrip('/') for p in HOST_PATS if (m := re.search(p, t, re.I))), None)
    r['host'] = host
    if strict and host and ADULT.search(host): r['err'] = '疑似成人内容'; return r
    if host:
        hc, _, hms, herr = http(host + '/', ua='Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36', limit=100_000)
        r['host_status'] = hc or herr
        # 403 多是海外出口被 CF 拦，站点本身在；只有连不上/超时/5xx/404 才算目标站挂了
        if hc is None or hc >= 500 or hc in (404, 410):
            r['err'] = f'目标站 {hc or herr}'; return r
    elif strict:
        r['err'] = '提取不到目标站'; return r
    r['ok'] = True
    return r


sys.path.insert(0, os.path.join(ROOT, 'jarsrc'))
import dexgraph   # noqa: E402  DEX 方法级引用图（jar 源静态检查）
JARS, JAR_LOCKS = {}, {}


def jar_load(spec):
    """按 KmJarBridge 同口径下载并解析 jar，返回 dex 类表或错误串（同一轮内缓存）"""
    lock = JAR_LOCKS.setdefault(spec, threading.Lock())   # dict.setdefault 在 CPython 里是原子的
    with lock:
        if spec in JARS: return JARS[spec]
        parts = spec.split(';'); url = parts[0].strip()
        md5 = parts[2].strip().lower() if len(parts) >= 3 and parts[1].lower() == 'md5' else None
        img = url.startswith('img+'); url = url[4:] if img else url
        code, b, _, err = http(url, timeout=25, limit=60_000_000)
        r = None
        if code != 200: r = err or f'jar HTTP {code}'
        elif md5 and hashlib.md5(b).hexdigest() != md5: r = 'jar MD5 不符'
        else:
            if img:
                i = b.rfind(b'**')
                b = base64.b64decode(b[i + 2:].strip() + b'==') if i >= 0 else b''
            try:
                import io, zipfile
                if 'classes.dex' not in zipfile.ZipFile(io.BytesIO(b)).namelist(): r = 'jar 里没有 classes.dex'
                else:
                    tmp = os.path.join(STATE, hashlib.sha1(spec.encode()).hexdigest()[:12] + '.jar.tmp')
                    open(tmp, 'wb').write(b); r = dexgraph.load(tmp); os.remove(tmp)
            except Exception as e:
                r = f'jar 解析失败 {str(e)[:60]}'
        JARS[spec] = r
        return r


def jar_test(e):
    cls, spec = e['site']['api'].split('@', 1)
    r = {'ok': False, 'ms': 0}
    cl = jar_load(spec)
    if isinstance(cl, str): r['err'] = cl; return r
    k = 'Lcom/github/catvod/spider/' + cls[4:] + ';'
    if k not in cl or 'Lcom/github/catvod/spider/Init;' not in cl: r['err'] = 'jar 里没有该爬虫类/Init'; return r
    bad = set()
    for c in (k, 'Lcom/github/catvod/spider/Init;'):
        _, ext, _, m = dexgraph.closure(cl, c); bad |= dexgraph.problems(ext, m)
    if bad: r['err'] = '依赖宿主没有的类：' + ','.join(sorted(bad)[:3]); return r
    for h in e.get('hosts') or []:
        hc, _, hms, herr = http(h + '/', ua='Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36', limit=100_000)
        r['host'], r['host_status'], r['ms'] = h, hc or herr, hms
        if hc is None or hc >= 500 or hc in (404, 410):   # 同脚本源口径：403 不算挂
            r['err'] = herr if blocked(herr) else f'目标站 {hc or herr}'; return r
    r['ok'] = True
    return r


def sniff(t, path):
    if path.split('?')[0].endswith('.py'): return 'hipy'
    if 'export default new Spider' in t or '__jsEvalReturn' in t or 'extends BaseSpider' in t: return 'cat'
    if "lang:'ds'" in t or "lang: 'ds'" in t or ('var rule' in t and re.search(r'\basync\b|\bawait\b', t)): return 'ds'
    if 'export default' in t and ('defineSource' in t or 'meta:' in t): return 'dr3'
    if 'var rule' in t: return 'dr2'
    return 'unknown'


def raw_of(site):
    """脚本源的规则文件地址（dr2 在 ext，cat/py 在 api）；CMS 返回 None"""
    if site.get('type') in (0, 1): return None
    ext = site.get('ext')
    return ext if isinstance(ext, str) and ext.startswith('http') else site.get('api')


def norm_api(api):
    u = up.urlsplit(api.strip())
    return u.netloc.lower() + re.sub(r'/+$', '', re.sub(r'//+', '/', u.path)).lower()


def blocked(err):
    # 沙箱出口代理拦截，不代表站点挂了：不计成功也不计失败
    return 'Tunnel connection failed' in str(err or '')


def brand(name):
    return re.sub(r'(资源|采集|影视|云|网|站|api|API|\d+|\W)', '', name or '')[:4]


# ---------------------------------------------------------------- 状态

def seed_db():
    g = json.load(open(SEED))
    meta = {}
    for m in load(META, []):
        for k in ('api', 'url'):
            if m.get(k): meta[m[k]] = m
    entries = {}
    for tier in ('lite', 'full'):
        for s in g[tier]:
            s = dict(s)
            raw = raw_of(s); m = meta.get(raw or s['api'], {})
            entries[eid(s)] = {'site': s, 'kind': 'cms' if s['type'] in (0, 1) else 'script', 'raw': raw,
                               'origin': m.get('repos', []), 'added': '2026-12-14', 'fail_streak': 0, 'fail_week': None,
                               'seed_tier': tier}
    return {'entries': entries, 'removed': {}, 'version': 0}


# ---------------------------------------------------------------- 搜新源

def apicall(*args):
    p = subprocess.run(['apicall', 'github', *args], capture_output=True, text=True, timeout=60)
    if p.returncode: raise RuntimeError(p.stderr.strip()[:200] or p.stdout.strip()[:200])
    return json.loads(p.stdout)


def repo_info(repo, cache):
    if repo not in cache:
        try:
            d = apicall('repo_get', f'owner={repo.split("/")[0]}', f'repo={repo.split("/")[1]}')
            m = re.search(r'(\d{4}-\d{2}-\d{2})', str(d.get('pushed_at')))
            cache[repo] = {'pushed': m.group(1) if m else None, 'branch': d.get('default_branch') or 'main',
                           'license': (d.get('license') or {}).get('spdx_id') or 'NOASSERTION', 'archived': d.get('archived')}
        except Exception as e:
            cache[repo] = {'err': str(e)[:100]}
    return cache[repo]


def fresh(info):
    if not info.get('pushed') or info.get('archived'): return False
    return (now().date() - datetime.date.fromisoformat(info['pushed'])).days <= FRESH_DAYS


def cms_from_config(d, repo, out):
    for s in (d.get('sites') or []) if isinstance(d, dict) else []:
        if not isinstance(s, dict): continue
        api, t = str(s.get('api', '')).strip(), str(s.get('type'))
        if api.startswith('csp_') or api.endswith('.jar'): continue   # jar 跳过
        if t in ('0', '1') or (t == '3' and 'provide/vod' in api and not api.endswith(('.js', '.py'))):
            add_cms(out, s.get('name', ''), api, repo, 0 if (t == '0' or '/xml' in api) else 1)


def add_cms(out, name, api, repo, typ=1):
    api = api.split('?')[0].strip()
    name = re.sub(r'[┃|🍀🥬️\s]+', '', str(name or ''))
    if not api.startswith('http') or '127.0.0.1' in api or ADULT.search(api + name): return
    out.setdefault(api, {'name': name or up.urlsplit(api).netloc, 'api': api, 'type': typ, 'repos': []})
    if repo not in out[api]['repos']: out[api]['repos'].append(repo)


def search_candidates(known_apis, known_raws, errors):
    cms, scripts, rcache = {}, {}, {}
    for repo, path, fmt in FEEDS:
        code, b, _, err = http(f'https://raw.githubusercontent.com/{repo}/HEAD/{path}', ua='curl/8', timeout=20, limit=20_000_000)
        if code != 200: errors.append(f'清单 {repo}/{path}: {err or code}'); continue
        try:
            if fmt == 'b64':
                for line in base64.b64decode(b).decode('utf-8', 'ignore').splitlines():
                    if m := re.match(r'(https?://\S+)\s*#\s*(.*)', line): add_cms(cms, m.group(2), m.group(1), repo)
                continue
            d = json.loads(b.decode('utf-8-sig', 'ignore'))
            if fmt == 'sites': cms_from_config(d, repo, cms)
            elif fmt == 'checked':
                for r in d.get('results', []):
                    if r.get('status') in (None, 'ok'): add_cms(cms, r.get('name'), r.get('api', ''), repo)
            elif fmt == 'applecms':
                for s in d.get('sources', []): add_cms(cms, s.get('name'), s.get('url', ''), repo)
                for s in d.get('xml_sources', []): add_cms(cms, s.get('name'), s.get('url', ''), repo, 0)
        except Exception as e:
            errors.append(f'清单 {repo}/{path} 解析: {str(e)[:60]}')
    for kind, q in SEARCHES:
        try:
            items = apicall('search_code', f'q={q}', 'per_page=40').get('items', [])
        except Exception as e:
            errors.append(f'搜索 {kind}: {e}'); continue
        for it in items:
            repo, path = it.get('repository_full_name'), it.get('path', '')
            if not repo or repo in SKIP_REPOS or ADULT.search(repo + path): continue
            info = repo_info(repo, rcache)
            if not fresh(info): continue
            raw = f"https://raw.githubusercontent.com/{repo}/{info['branch']}/{up.quote(path)}"
            if kind == 'cms':
                code, b, _, _ = http(raw, ua='curl/8', timeout=15)
                if code == 200:
                    try: cms_from_config(json.loads(b.decode('utf-8-sig', 'ignore')), repo, cms)
                    except Exception: pass
            elif raw not in known_raws:
                stem = re.sub(r'\.(js|py)$', '', path.split('/')[-1])
                scripts.setdefault(raw, {'name': f'{stem}({kind})', 'kind': kind, 'raw': raw, 'repos': [repo], 'license': info['license']})
        time.sleep(7)   # code search 限 10 次/分钟
    known = {norm_api(a) for a in known_apis}
    uniq = {}
    for a, c in cms.items():
        if norm_api(a) not in known: uniq.setdefault(norm_api(a), c)
    cms = uniq
    return list(cms.values()), list(scripts.values())


def site_for_script(c):
    if c['kind'] == 'dr2': return {'key': c['name'], 'name': c['name'], 'type': 3, 'api': ENGINE, 'ext': c['raw'], 'searchable': 1}
    return {'key': c['name'], 'name': c['name'], 'type': 3, 'api': c['raw'], 'searchable': 1}


# ---------------------------------------------------------------- 测试（带断点）

def run_tests(jobs, results, fn, run, label):
    """jobs: {id: arg}；已在 results 里的跳过；超预算抛 OutOfTime"""
    todo = [(k, a) for k, a in jobs.items() if k not in results]
    with cf.ThreadPoolExecutor(8) as ex:
        futs = {ex.submit(fn, a): k for k, a in todo}
        for f in cf.as_completed(futs):
            results[futs[f]] = f.result()
            if time.time() - T0 > run['budget']:
                for x in futs: x.cancel()
                save(RUN, run); raise OutOfTime(label)
    save(RUN, run)


def overlap(a, b): return len(set(a or []) & set(b or []))


def pick_lite(entries, res):
    pool = []
    for k, e in entries.items():
        if e['kind'] != 'cms': continue
        rs = [res.get(f'{k}#{i}') for i in range(3)]
        if not all(r and r['ok'] for r in rs) or (rs[0].get('classes') or 0) < 5: continue
        pool.append((statistics.median(r['ms'] for r in rs), k, rs[0].get('ids') or [], brand(e['site'].get('name'))))
    picked = []
    for ms, k, ids, br in sorted(pool):
        if any(overlap(ids, p[2]) >= 5 or (br and br == p[3]) for p in picked): continue   # 同一后端只留一个
        picked.append((ms, k, ids, br))
        if len(picked) == LITE_N: break
    return [p[1] for p in picked]


# ---------------------------------------------------------------- 仓库

def git(*args, cwd=REPO_DIR, check=True):
    ca = ['-c', f'http.sslCAInfo={os.environ["SSL_CERT_FILE"]}'] if os.environ.get('SSL_CERT_FILE') else []
    p = subprocess.run(['git', *ca, *GIT_ID, *args], cwd=cwd, capture_output=True, text=True, timeout=90)
    if check and p.returncode: raise RuntimeError(f'git {args[0]}: {p.stderr.strip()[:300]}')
    return p


def prepare_repo():
    url = f'https://github.com/{OWNER}/{REPO}.git'
    exists = git('ls-remote', '--heads', url, BRANCH, cwd=ROOT).stdout.strip() != ''
    if os.path.isdir(os.path.join(REPO_DIR, '.git')) and exists:
        git('fetch', '--depth', '1', 'origin', BRANCH); git('reset', '--hard', 'FETCH_HEAD'); git('clean', '-fdx')
    elif exists:
        shutil.rmtree(REPO_DIR, ignore_errors=True)
        git('clone', '--depth', '1', '--branch', BRANCH, '--single-branch', url, REPO_DIR, cwd=ROOT)
    else:   # 孤儿分支：独立历史，只放源数据
        shutil.rmtree(REPO_DIR, ignore_errors=True); os.makedirs(REPO_DIR)
        git('init', '-q', '-b', BRANCH); git('remote', 'add', 'origin', url)
    os.makedirs(os.path.join(REPO_DIR, 'sources'), exist_ok=True)


def dump(v): return (json.dumps(v, ensure_ascii=False, indent=1) + '\n').encode()


TVBOX = 'tvbox/km.json'   # 标准 TVBox 配置（每站单独 jar，面向 FongMi 影视等支持站点级 jar 的分支）


def tvbox(sites):
    """由卡片条目生成 TVBox 配置：jar 源（csp_X@jar → api+jar）+ 采集站（type 0/1）；脚本源格式不通用，不放"""
    jars = [s for s in sites if s.get('type') == 3 and str(s.get('api', '')).startswith('csp_') and '@' in s['api']]
    spider = collections.Counter(s['api'].split('@', 1)[1] for s in jars).most_common(1)[0][0] if jars else ''
    out, keys = [], set()
    for n, s in enumerate(jars + [s for s in sites if s.get('type') in (0, 1)]):
        d = dict(s)
        if n < len(jars):
            d['api'], jar = s['api'].split('@', 1)
            if jar != spider: d['jar'] = jar
        k, i = d['key'], 2
        while d['key'] in keys: d['key'] = f'{k}_{i}'; i += 1
        keys.add(d['key']); out.append(d)
    assert all(x['api'].startswith('csp_') and '@' not in x['api'] for x in out[:len(jars)]) and len(keys) == len(out)
    return {'spider': spider, 'sites': out, 'lives': []}


KOREAN = 'tvbox/korean.json'   # 韩剧精简订阅：固定挑选，站点被剔除就跟着消失，不自动补
KR_PICK = [  # (卡片条目 api, 该站韩剧分类 type_name)；2026-12-15 按韩剧条目数、更新时间、速度挑选
    ('https://api.juliang.live/api/provide/vod', '韩剧'),
    ('https://ikunzyapi.com/api.php/provide/vod/', '韩国剧'),
    ('https://www.mdzyapi.com/api.php/provide/vod', '韩国剧'),
    ('https://api.dyttcj.com/api.php/provide/vod', '韩国剧'),
    ('https://bfzyapi.com/api.php/provide/vod', '韩国剧'),
    ('http://ffzy.tv/api.php/provide/vod', '韩国剧'),
    ('https://api.zuidapi.com/api.php/provide/vod', '韩剧'),
    ('https://cj.lzcaiji.com/api.php/provide/vod', '韩国剧'),
    ('csp_Zxzj@https://gh-proxy.com/https://raw.githubusercontent.com/YuanHsing/freed/master/TVBox/MaooXB2/XBiubiuLA4.jar', '韩剧'),
]


def korean(sites):
    """韩剧订阅：按 KR_PICK 顺序取仍在库的站，改名“韩剧·”，categories 让 FongMi 只显示韩剧分类（名字对不上时它会显示全部分类）"""
    by = {s['api']: s for s in sites}
    d = tvbox([dict(by[a], name='韩剧·' + by[a]['name'].replace('(jar)', ''), categories=[c]) for a, c in KR_PICK if a in by])
    order = [n for a, _ in KR_PICK if a in by for n in ['韩剧·' + by[a]['name'].replace('(jar)', '')]]
    d['sites'].sort(key=lambda x: order.index(x['name']))   # tvbox() 把 jar 排前面，这里还原挑选顺序（首站是 FongMi 默认首页）
    return d


def write_outputs(lite_sites, full_sites, msg, push):
    """有变化才写 manifest、提交、推送；返回 (commit|None, version|None)"""
    prepare_repo()
    d = os.path.join(REPO_DIR, 'sources')
    files = {'lite.json': dump({'sites': lite_sites}), 'full.json': dump({'sites': full_sites})}
    tvs = {TVBOX: dump(tvbox(lite_sites + full_sites)), KOREAN: dump(korean(lite_sites + full_sites))}
    same = lambda p, b: os.path.exists(p) and open(p, 'rb').read() == b
    def write_tv():
        for f, b in tvs.items():
            p = os.path.join(REPO_DIR, f); os.makedirs(os.path.dirname(p), exist_ok=True); open(p, 'wb').write(b)
    if all(same(os.path.join(d, f), b) for f, b in files.items()):
        if all(same(os.path.join(REPO_DIR, f), b) for f, b in tvs.items()): return None, None
        # 只有 tvbox 配置要补：单独提交，不动 manifest（APP 不会因此重下）
        changed = [f for f, b in tvs.items() if not same(os.path.join(REPO_DIR, f), b)]
        write_tv(); git('add', *tvs); git('commit', '-q', '-m', 'tvbox: 重新生成 ' + ' '.join(changed))
        sha = git('rev-parse', 'HEAD').stdout.strip()
        if push:
            git('push', 'origin', f'HEAD:refs/heads/{BRANCH}')
            for f in tvs: http(f'https://purge.jsdelivr.net/gh/{OWNER}/{REPO}@{BRANCH}/{f}', ua='curl/8', timeout=15)
        return sha, None
    ver = int(now().strftime('%Y%m%d%H%M'))
    manifest = {'version': ver, 'updated': now().strftime('%Y-%m-%dT%H:%M:%S+08:00'),
                'files': {f: {'sha256': hashlib.sha256(b).hexdigest(), 'count': len(json.loads(b)['sites']), 'bytes': len(b)}
                          for f, b in files.items()}}
    files['manifest.json'] = dump(manifest)
    for f, b in files.items(): open(os.path.join(d, f), 'wb').write(b)
    assert hashlib.sha256(open(os.path.join(d, 'lite.json'), 'rb').read()).hexdigest() == manifest['files']['lite.json']['sha256']
    write_tv()   # 同一次提交里一起更新
    git('add', 'sources', *tvs); git('commit', '-q', '-m', msg)
    sha = git('rev-parse', 'HEAD').stdout.strip()
    if push:
        git('push', 'origin', f'HEAD:refs/heads/{BRANCH}')
        for f in [f'sources/{f}' for f in files] + list(tvs):   # jsDelivr 分支缓存最长 12 小时，推完主动清
            http(f'https://purge.jsdelivr.net/gh/{OWNER}/{REPO}@{BRANCH}/{f}', ua='curl/8', timeout=15)
    return sha, ver


# ---------------------------------------------------------------- 主流程

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--seed', action='store_true'); ap.add_argument('--no-push', action='store_true')
    ap.add_argument('--no-search', action='store_true'); ap.add_argument('--fresh', action='store_true')
    ap.add_argument('--budget', type=int, default=100)
    a = ap.parse_args()
    os.makedirs(STATE, exist_ok=True)
    db = load(DB, None) or seed_db()

    if a.seed:
        g = json.load(open(SEED))
        sha, ver = write_outputs(g['lite'], g['full'], f"sources: 初始版本（精简 {len(g['lite'])} / 完整 {len(g['full'])}）", not a.no_push)
        save(DB, db)
        print(f'km-sources 初始化：精简 {len(g["lite"])}，完整 {len(g["full"])}，'
              + (f'提交 {sha[:7]} 版本 {ver}' if sha else '远端已是这份数据，无变化') + '；错误：无')
        return 0

    run = load(RUN, None)
    if a.fresh or not run or run.get('done') or time.time() - run.get('started', 0) > 86400:
        run = {'started': time.time(), 'week': week(), 'done': False, 'res': {}, 'cand': None, 'cres': {}, 'errors': []}
    run['budget'] = a.budget
    res, errors = run['res'], run['errors']
    E = db['entries']
    try:
        # (a) 复测现有条目：CMS 3 轮 ac=list（逐轮全量，拉开间隔），脚本测 raw + 目标站首页
        for i in range(3):
            run_tests({f'{k}#{i}': e['site']['api'] for k, e in E.items() if e['kind'] == 'cms'}, res, cms_round, run, f'复测 CMS 第 {i+1} 轮')
        run_tests({f'{k}#s': e['raw'] for k, e in E.items() if e['kind'] == 'script'}, res, script_test, run, '复测脚本源')
        run_tests({f'{k}#s': k for k, e in E.items() if e['kind'] == 'jar'}, res, lambda k: jar_test(E[k]), run, '复测 jar 源')
        # (b) 搜新源
        if run['cand'] is None:
            if a.no_search: run['cand'] = {'cms': [], 'scripts': []}
            else:
                c, s = search_candidates({e['site']['api'] for e in E.values()} | {r['site']['api'] for r in db['removed'].values()},
                                         {e['raw'] for e in E.values() if e['raw']}, errors)
                c = c[:MAX_CAND_TEST]; s = s[:MAX_CAND_TEST]
                run['cand'] = {'cms': c, 'scripts': s}
            save(RUN, run)
        cand, cres = run['cand'], run['cres']
        for i in range(3):
            run_tests({f"{c['api']}#{i}": c['api'] for c in cand['cms']}, cres, cms_round, run, f'测新 CMS 第 {i+1} 轮')
        run_tests({c['raw']: c['raw'] for c in cand['scripts']}, cres, lambda u: script_test(u, strict=True), run, '测新脚本源')
    except OutOfTime as e:
        print(f'km-sources 刷新：未完成（{e} 进行中，进度已存），请再运行一次继续；错误：{"；".join(errors) or "无"}')
        return 3

    # 判定现有条目
    wk = run['week']; judged = ok_n = 0; removed = []
    status = {}
    for k, e in E.items():
        rs = [res.get(f'{k}#{i}') for i in range(3)] if e['kind'] == 'cms' else [res.get(f'{k}#s')]
        if all(r and blocked(r.get('err')) for r in rs):
            e['last'] = {'ok': None, 'week': run['week'], 'err': '沙箱代理拦截，未判定'}; continue
        good = sum(bool(r and r['ok']) for r in rs) >= (2 if e['kind'] == 'cms' else 1)
        status[k] = (good, rs); judged += 1; ok_n += good
    if judged and ok_n / judged < 0.5:
        errors.append(f'本轮现有条目只有 {ok_n}/{judged} 通过，疑似网络问题，不计失败、不发布')
        run['done'] = True; save(RUN, run)
        print(f'km-sources 刷新：新增 0 条，剔除 0 条，总数 {len(E)}；出错：{"；".join(errors)}')
        return 2
    for k, (good, rs) in status.items():
        e = E[k]; r0 = next((r for r in rs if r), {}) or {}
        e['last'] = {'ok': good, 'week': wk, 'ms': [r['ms'] for r in rs if r], 'err': r0.get('err'), 'host': r0.get('host'), 'host_status': r0.get('host_status')}
        if good: e['fail_streak'], e['fail_week'] = 0, None
        elif e.get('fail_week') != wk: e['fail_streak'] = e.get('fail_streak', 0) + 1; e['fail_week'] = wk
        if e['fail_streak'] >= 2:   # 连续两周失败才剔除
            removed.append(k); db['removed'][k] = {**e, 'removed': now().strftime('%Y-%m-%d')}
    for k, e in E.items():   # 过滤规则收紧后，已收录的命中条目直接清掉
        if k not in removed and ADULT.search(e['site'].get('name', '') + e['site'].get('api', '') + str(e['site'].get('ext') or '')):
            removed.append(k); db['removed'][k] = {**e, 'removed': now().strftime('%Y-%m-%d'), 'why': '命中成人过滤'}
    for k in removed: E.pop(k)

    # 新源：CMS 3/3 通过且与现有条目不是同一后端；脚本严格通过
    names = {e['site'].get('name') for e in E.values()}
    def uniq(n):
        base, i = n, 2
        while n in names: n = f'{base}{i}'; i += 1
        names.add(n); return n
    known_ids = [res.get(f'{k}#0', {}).get('ids') for k, e in E.items() if e['kind'] == 'cms']
    added = []
    for c in cand['cms']:
        rs = [cres.get(f"{c['api']}#{i}") for i in range(3)]
        if not all(r and r['ok'] for r in rs) or (rs[0].get('classes') or 0) < 5 or rs[0].get('adult'): continue
        if any(overlap(rs[0].get('ids'), ids) >= 5 for ids in known_ids): continue
        if sum(1 for x in added if E[x]['kind'] == 'cms') >= MAX_NEW_CMS: break
        n = uniq(c['name'])
        s = {'key': n, 'name': n, 'type': c['type'], 'api': c['api'], 'searchable': 1, 'quickSearch': 1, 'filterable': 0}
        k = eid(s); known_ids.append(rs[0].get('ids'))
        res.update({f'{k}#{i}': rs[i] for i in range(3)})
        E[k] = {'site': s, 'kind': 'cms', 'raw': None, 'origin': c['repos'], 'added': now().strftime('%Y-%m-%d'), 'fail_streak': 0, 'fail_week': None}
        added.append(k)
    n_script = 0
    for c in cand['scripts']:
        r = cres.get(c['raw'])
        if not (r and r['ok']) or r.get('sniff') != c['kind'] or n_script >= MAX_NEW_SCRIPT: continue
        c = {**c, 'name': uniq(c['name'])}
        s = site_for_script(c); k = eid(s)
        if k in E: continue
        E[k] = {'site': s, 'kind': 'script', 'raw': c['raw'], 'origin': c['repos'], 'license': c.get('license'),
                'added': now().strftime('%Y-%m-%d'), 'fail_streak': 0, 'fail_week': None, 'last': {'ok': True, 'week': wk, 'host': r.get('host')}}
        added.append(k); n_script += 1

    # (c) 精简卡；(d) 生成
    lite_ids = pick_lite(E, res)
    if len(lite_ids) < LITE_N: errors.append(f'精简卡只凑到 {len(lite_ids)} 条')
    lite = sorted((E[k]['site'] for k in lite_ids), key=lambda s: s['name'])
    full = sorted((e['site'] for k, e in E.items() if k not in lite_ids),
                  key=lambda s: (s['type'], s['name'], s['api'], str(s.get('ext') or '')))
    assert len(lite) + len(full) == len(E) and len({eid(s) for s in lite + full}) == len(E)
    msg = f'sources: +{len(added)} -{len(removed)}，共 {len(E)}（精简 {len(lite)} / 完整 {len(full)}）'
    sha = ver = None
    try:
        sha, ver = write_outputs(lite, full, msg, not a.no_push)
    except Exception as ex:
        errors.append(f'发布失败：{ex}')
    if sha or not errors: db['version'] = ver or db.get('version', 0)
    save(DB, db)
    run['done'] = True; run['summary'] = {'added': added, 'removed': removed, 'commit': sha, 'version': ver}; save(RUN, run)
    print(f'km-sources 刷新：新增 {len(added)} 条，剔除 {len(removed)} 条，总数 {len(E)}（精简 {len(lite)} / 完整 {len(full)}），'
          + (f'已{"推送" if not a.no_push else "提交（未推）"} {sha[:7]} 版本 {ver}' if sha else '列表无变化未提交')
          + f'；出错：{"；".join(errors) or "无"}')
    return 1 if any(x.startswith('发布失败') for x in errors) else 0


if __name__ == '__main__':
    sys.exit(main())
