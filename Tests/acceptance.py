#!/usr/bin/env python3
"""End-to-end check of every bug found in the December 2026 review, on throwaway files.

usage: [MACROBO_NFS=<new folder on an NFS share>] [MACROBO_SMB=<the same folder over SMB>] [MACROBO_DISKS=<folder>] acceptance.py <macrobo binary> [name ...]
(names pick single cases, e.g. C3 H7; the NFS case needs a share, and removes its folder)
Each case fails on v2.0.57, except L12 (there a small copy is too quick to interrupt) and R1, R2, R5
and R13, which guard against mistakes made and fixed during this work. Uses temporary disk images; removes everything it creates.
"""
import hashlib, json, os, re, shutil, stat, subprocess, sys, tempfile, threading, time
import concurrent.futures as cf

X = os.path.abspath(sys.argv[1]); ONLY = set(sys.argv[2:])
W = os.path.realpath(tempfile.mkdtemp(prefix='macrobo-acc-')); mounts = []; cases = []; T0 = 1700000000
os.chdir(W)   # a relative path must not land in the project
NFS, SMB = os.environ.get('MACROBO_NFS'), os.environ.get('MACROBO_SMB')
BIG = os.urandom(3_000_000)

def sh(*a, **k): return subprocess.run(a, capture_output=True, text=True, **k)
def run(*a, t=90, **k):
    p = sh(X, *a, *(() if any(x.startswith(('-r', '--retry')) for x in a) else ('-r', '0')),
           *(() if any(x.startswith(('-w', '--wait')) for x in a) else ('-w', '0')), timeout=t, **k)
    return p.returncode, p.stdout + p.stderr
def put(p, b=b'x', m=None, mode=None):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, 'wb') as f: f.write(b)
    if m: os.utime(p, (m, m))
    if mode is not None: os.chmod(p, mode)
def rd(p):
    try:
        with open(p, 'rb') as f: return f.read()
    except OSError as e: return f'<{e.strerror}>'
def there(p): return os.path.lexists(p)
def image(fs, name, mb):
    # A mounted set of test disks can be given, where making them is slow
    m = f"{os.environ.get('MACROBO_DISKS', '')}/mnt_{name}"
    if os.path.ismount(m):
        # Emptied, but for what others keep there
        sh('/bin/sh', '-c', 'cd "$0" && for x in * .[!.]*; do case "$x" in rev*|.fseventsd|.Trashes|.Spotlight-V100|.TemporaryItems) ;; *) [ -e "$x" -o -L "$x" ] && { chflags -R nouchg "$x"; chmod -RN "$x"; rm -rf "$x"; } ;; esac; done', m)
        return m
    f, m = f'{W}/{name}.dmg', f'{W}/mnt_{name}'
    for a in (('create', '-size', f'{mb}m', '-fs', fs, '-volname', f'm{os.getpid()}{name}'[:11], f),
              ('attach', '-nobrowse', '-mountpoint', m, f)):
        r = sh('hdiutil', *a); assert r.returncode == 0, r.stderr
    mounts.append(m); return m
gone = {}
def unplug(m):
    if m in mounts: return sh('hdiutil', 'detach', '-force', m)
    gone[m] = re.search(r'^(\S+) on ' + re.escape(m) + ' ', sh('mount').stdout, re.M)[1]; sh('umount', '-f', m)
def replug(m, dmg):
    os.makedirs(m, exist_ok=True)
    sh('mount', '-t', 'hfs', '-o', 'nobrowse', gone[m], m) if m in gone else sh('hdiutil', 'attach', '-nobrowse', '-mountpoint', m, dmg)
def later(seconds, f):
    t = threading.Timer(seconds, f); t.start(); return t
def peak(*a):
    return int(re.search(r'(\d+)\s+maximum resident', sh('/usr/bin/time', '-l', X, *a).stderr)[1])
def copied(out): m = re.search(r'([\d,]+) to copy', out); return m and m[1]
def case(name):
    def d(f): cases.append((name, f)); return f
    return d
def fill(vol):
    f = os.open(vol + '/fill', os.O_CREAT | os.O_WRONLY)
    try:
        while True: os.write(f, b'0' * 4096)
    except OSError: pass
    os.close(f)

# Each case returns a list of (what must hold, whether it does)
@case('C1')
def _(D):
    put(D+'/a/f', b'precious', T0); os.symlink(D+'/a', D+'/l'); r = [run(D+'/a', d, '--include-same')[0] for d in (D+'/a', D+'/l', D+'/A')]
    put(D+'/s/sub/f', b'mine', T0); os.makedirs(D+'/d'); os.symlink(D+'/s/sub', D+'/d/sub'); q = run(D+'/s', D+'/d', '--include-same')[0]
    return [('same folder refused', r == [1, 1, 1]), ('file kept', rd(D+'/a/f') == b'precious'), ('linked subfolder: file kept', rd(D+'/s/sub/f') == b'mine' and q == 0 and not os.path.islink(D+'/d/sub'))]
@case('C2')
def _(D):
    put(D+'/s/n', b'file'); res = []
    for d in (D+'/d', V+'/c2'):
        put(d+'/n/deep/p', b'keep'); r = run(D+'/s', d); res += [('folder kept', rd(d+'/n/deep/p') == b'keep'), ('reported', r[0] == 1 and 'folder with that name' in r[1])]
    return res
@case('C3')
def _(D):
    s = C+'/c3'; put(s+'/Foo/a', b'1'); put(s+'/foo', b'2'); r = run(s, D+'/d', '--move', '-t', '1')
    return [('folder contents exist', rd(D+'/d/Foo/a') == b'1'), ('file left out and kept', rd(s+'/foo') == b'2'), ('exit 3', r[0] == 3)]
@case('C4')
def _(D):
    put(D+'/s/a'); r = [run(D+'/s', D+'/d', m, v)[0] for m in ('--mirror', '--purge') for v in ('--move', '--move-all')]
    return [('refused', r == [1]*4), ('source kept', there(D+'/s/a'))]
@case('C5')
def _(D):
    [put(f'{D}/s/n{i}') for i in range(12)]; [put(f'{D}/d/old{i}') for i in range(10)]; r = run(D+'/s', D+'/d', '--mirror')
    return [('stopped', r[0] == 1), ('nothing deleted', all(there(f'{D}/d/old{i}') for i in range(10))), ('L8: nothing copied either', len(os.listdir(D+'/d')) == 10)]
@case('C6')
def _(D):
    put(D+'/s/n'); put(D+'/here/mine'); r = [sh(X, *a, '--mirror', '--allow-mass-delete', cwd=D+'/here').returncode for a in ((D+'/s', ''), (D+'/s', ' '), ('', D+'/s'))]
    put(D+'/c.conf', f'source: {D}/s\ndestination:\n'.encode()); r.append(sh(X, '--config', D+'/c.conf', cwd=D+'/here').returncode)
    return [('refused', r == [1]*4), ('files kept', there(D+'/here/mine') and there(D+'/s/n'))]
@case('C7')
def _(D):
    [put(f'{D}/b/k{i}') for i in range(5)]; put(D+'/b/s/f'); r = [run(D+'/b/s', D+'/b', o, '--allow-mass-delete')[0] for o in ('--mirror', '--purge')]
    return [('refused', r == [1, 1]), ('source kept', there(D+'/b/s/f')), ('plain copy still works', run(D+'/b/s', D+'/b')[0] == 0 and there(D+'/b/f'))]
@case('C8')
def _(D):
    data = os.urandom(12_000_000); put(D+'/s/f', data); a = (X, D+'/s', V+'/c8', '--move', '--bwlimit', '4M', '-r', '0')
    p = subprocess.Popen(a, stdout=-3, stderr=-3); time.sleep(1); q = sh(*a); p.wait()
    return [('first run done', p.returncode == 0), ('second says busy', q.returncode == 1 and 'another macrobo run' in q.stderr), ('file whole', rd(V+'/c8/f') == data)]
@case('C9')
def _(D):
    f = D+'/s/f'; put(f, b'a'*12_000_000)
    def grow():
        with open(f, 'ab') as h: h.write(b'b'*2_000_000)
    later(1, grow); r = run(D+'/s', V+'/c9', '--move', '--bwlimit', '4M', '-r', '2')
    g = D+'/t/f'; put(g, b'A'*12_000_000, T0)
    def edit():
        with open(g, 'r+b') as h: h.write(b'B'*1000)
    later(1, edit); run(D+'/t', V+'/c9b', '--move', '--bwlimit', '4M', '-r', '0')
    return [('grown file whole', os.path.getsize(V+'/c9/f') == 14_000_000 and not there(f) and r[0] == 0), ('edited file not lost', there(g))]
@case('C10')
def _(D):
    put(D+'/s/x', b'new!', T0+9, 0); put(D+'/d/x', b'old', T0); a = run(D+'/s', D+'/d')[0]; put(T+'/d/x', b'old', T0); put(T+'/d/y', b'old', T0); fill(T)
    put(D+'/s2/x', os.urandom(1_500_000), T0+9); put(D+'/s2/y', os.urandom(5_000_000), T0+9); r = run(D+'/s2', T+'/d')[0]
    return [('unreadable source', rd(D+'/d/x') == b'old' and a == 1), ('disk full, small', rd(T+'/d/x') == b'old' and r == 1), ('disk full, large', rd(T+'/d/y') == b'old'), ('no partial left', not [x for x in os.listdir(T+'/d') if 'partial' in x])]
@case('C11')
def _(D):
    put(D+'/s/Sub/a'); put(D+'/s/k'); put(D+'/d/sub/a'); put(D+'/d/sub/only'); put(D+'/d/k'); os.chmod(D+'/s/Sub', 0); run(D+'/s', D+'/d', '--mirror', '--allow-mass-delete'); os.chmod(D+'/s/Sub', 0o755)
    return [('kept', there(D+'/d/sub/only'))]
@case('C12')
def _(D):
    put(D+'/s/f', b'1'*9_000_000); [put(f'{D}/s/k{i}') for i in range(9)]; put(V+'/c12/cache/a'); put(V+'/c12/old')
    later(1, lambda: os.rename(D+'/s', D+'/gone')); r = run(D+'/s', V+'/c12', '--mirror', '--bwlimit', '4M', '--allow-mass-delete')
    return [('stopped', r[0] == 1 and "Can't read " in r[1]), ('nothing deleted', there(V+'/c12/cache/a') and there(V+'/c12/old'))]
@case('H1')
def _(D):
    f = D+'/s/f'; put(f, b'A'*12_000_000, T0)
    def edit():
        with open(f, 'r+b') as h: h.write(b'B'*1000)
    later(1, edit); run(D+'/s', V+'/h1', '--bwlimit', '4M'); run(D+'/s', V+'/h1')
    return [('next run fixes it', rd(V+'/h1/f') == rd(f))]
@case('H2')
def _(D):
    put(D+'/s/f', b'N'*3_000_000); os.utime(D+'/s/f', (T0, T0)); put(V+'/h2/f.macrobo-partial', b'O'*2_500_000, time.time()+60); run(D+'/s', V+'/h2')
    big = os.urandom(8_000_000); put(D+'/t/f', big, T0); time.sleep(1.1); put(V+'/h2b/f.macrobo-partial', big[:7_000_000]); i = os.stat(V+'/h2b/f.macrobo-partial').st_ino; r = run(D+'/t', V+'/h2b')
    return [('not joined', rd(V+'/h2/f') == b'N'*3_000_000), ('good partial resumed', rd(V+'/h2b/f') == big and r[0] == 0 and os.stat(V+'/h2b/f').st_ino == i)]
@case('H3')
def _(D):
    os.mkdir(D+'/s')
    with open(D+'/s/f', 'wb') as h:
        for _ in range(120): h.write(os.urandom(1_000_000))
    a = peak(D+'/s', V+'/h3'); b = peak(D+'/s', V+'/h3', '--verify', '--include-same'); shutil.rmtree(V+'/h3', ignore_errors=True)
    return [(f'copy {a/1e6:.0f} MB', a < 50e6), (f'verify {b/1e6:.0f} MB', b < 50e6)]
@case('H4')
def _(D):
    put(D+'/s/f', BIG); put(D+'/s/g', b'abc'); r = run(D+'/s', V+'/h4', '--move', '--verify')
    return [('exit 0', r[0] == 0), ('moved', rd(V+'/h4/f') == BIG and rd(V+'/h4/g') == b'abc' and not os.listdir(D+'/s'))]
@case('H5')
def _(D):
    put(D+'/s/a/f'); put(D+'/s/k'); os.chmod(D+'/s/a', 0); r = [sh(X, D+'/s', D+'/d', *o) for o in ((), ('-q',), ('--progress', 'json'))]; os.chmod(D+'/s/a', 0o755)
    return [('exit 1', [p.returncode for p in r] == [1]*3), ('said on stderr', all("Can't read" in p.stderr for p in r)), ('the rest is copied', there(D+'/d/k'))]
@case('H6')
def _(D):
    put(D+'/ro/f', b'1', None, 0); put(D+'/s/f'); c = lambda b, *a: (put(D+'/j.conf', b.encode()), sh(X, '--config', D+'/j.conf', *a, timeout=40))[1]
    t = time.time(); c(f'source: {D}/ro\ndestination: {D}/x\nretry: 0\nwait: 0'); e = time.time()-t; base = f'source: {D}/s\ndestination: {D}/dk\n'
    r = [c(base+'dry-run: true').returncode, c(base+'dry-run: ture').returncode, c(base+'nonsense: 1').returncode, c(base+'mirror').returncode]
    return [('retry and wait used', e < 4), ('dry run and bad files change nothing', not there(D+'/dk')), ('exits', r == [0, 1, 1, 1]), ('command line wins', c(base+'threads: 0', '-t', '2').returncode == 0)]
@case('H7')
def _(D):
    put(D+'/s/long', b'1'*5000); put(D+'/s/short', b'1'*10); res = []
    for v in ('1.5K', '1KB', '1 kb', '0.001M'):
        shutil.rmtree(D+'/d', ignore_errors=True); r = run(D+'/s', D+'/d', '--max-size', v); res.append((v, r[0] == 0 and os.listdir(D+'/d') == ['short']))
    shutil.rmtree(D+'/d'); bad = [run(D+'/s', D+'/d', *a)[0] for a in (('--max-size', 'big'), ('--min-size', '1X'), ('--bwlimit', 'fast'), ('--progress', 'bogus'), ('--max-size', '99999999999999T'))]
    return res + [('bad values stop', bad == [1]*5 and not there(D+'/d'))]
@case('H10')
def _(D):
    put(D+'/s/k'); put(D+'/s/k2'); put(D+'/d/k'); put(D+'/d/extra'); os.symlink(D+'/d', D+'/l'); r = run(D+'/s', D+'/l', '--mirror')
    return [('extra deleted', not there(D+'/d/extra')), ('copied', there(D+'/d/k2') and r[0] == 0), ('link still a link', os.path.islink(D+'/l'))]
@case('M1')
def _(D):
    os.makedirs(D+'/s/d/sub'); put(D+'/s/k'); put(D+'/d/d', b'file'); r = run(D+'/s', D+'/d', '--move-all')
    return [('M1: folder kept', os.path.isdir(D+'/s/d/sub')), ('M2: reported', r[0] == 1)]
@case('M3')
def _(D):
    f = D+'/s/f'; put(f, BIG, T0); sh('xattr', '-w', 'com.test.x', 'v', f); os.chmod(f, 0o444); r = run(D+'/s', V+'/m3'); g = V+'/m3/f'
    return [('copied', r[0] == 0 and rd(g) == BIG), ('attribute, permissions and date', sh('xattr', '-p', 'com.test.x', g).stdout.strip() == 'v' and os.stat(g).st_mode & 0o777 == 0o444 and os.stat(g).st_mtime == T0)]
@case('M4')
def _(D):
    n = 'n'*250; e = 'é'*85; put(f'{D}/s/{n}', BIG, T0); put(f'{D}/s/{e}', BIG, T0); a = run(D+'/s', V+'/m4')[0]
    put(f'{D}/s/{n}', BIG+b'2', T0+9); b = run(D+'/s', V+'/m4')[0]
    return [('copied', a == 0), ('replaced', b == 0 and rd(f'{V}/m4/{n}') == BIG+b'2'), ('only the files left', len(os.listdir(V+'/m4')) == 2)]
@case('M5')
def _(D):
    for q in ('s/a.txt.macrobo-partial', 's/a.txt'): put(D+'/'+q, b'1', T0)
    r = [copied(run(D+'/s', D+'/d')[1]) for _ in range(3)]
    return [(f'settles {r}', r == ['1', '0', '0'])]
@case('M6')
def _(D):
    [put(f'{D}/{q}') for q in ('s/k', 's/k2', 'd/k', 'd/k2', 'd/f.macrobo-partial', 'd/g.macrobo-partial')]; os.utime(D+'/d/g.macrobo-partial', (T0, T0)); run(D+'/s', D+'/d', '--mirror')
    return [('recent kept', there(D+'/d/f.macrobo-partial')), ('old one is an extra', not there(D+'/d/g.macrobo-partial'))]
@case('M7')
def _(D):
    [put(f'{D}/s/f{i}', os.urandom(1_000_000)) for i in range(8)]; t = time.time(); r = run(D+'/s', V+'/m7', '--bwlimit', '2M'); e = time.time()-t
    return [(f'8 MB at 2 MB/s took {e:.1f} s', r[0] == 0 and e >= 2.5)]
@case('M9')
def _(D):
    put(D+'/s/p/f', b'a'*12_000_000, None, 0o600); os.chmod(D+'/s/p', 0o700); p = subprocess.Popen((X, D+'/s', V+'/m9', '--bwlimit', '4M'), stdout=-3); time.sleep(1)
    m = os.stat(V+'/m9/p/f.macrobo-partial').st_mode & 0o777; d = os.stat(V+'/m9/p').st_mode & 0o777; p.wait()
    return [(f'partial {oct(m)}', m & 0o077 == 0), (f'folder {oct(d)}', d == 0o700)]
@case('M10')
def _(D):
    for n, b in (('big', BIG), ('small', b'1')):
        f = f'{D}/s/{n}'; put(f, b); sh('chmod', '+a', 'everyone deny delete', f); os.chflags(f, stat.UF_HIDDEN)
    run(D+'/s', V+'/m10'); res = [(n, os.stat(f'{V}/m10/{n}').st_flags & stat.UF_HIDDEN and 'deny delete' in sh('ls', '-le', f'{V}/m10/{n}').stdout) for n in ('big', 'small')]
    [put(f'{D}/s/{n}', b'changed') for n in ('big', 'small')]; r = run(D+'/s', V+'/m10')
    return res + [('updated later', r[0] == 0 and rd(V+'/m10/big') == rd(V+'/m10/small') == b'changed')]
@case('M11')
def _(D):
    for n in ('a (1).txt', 'b+c.txt', 'x[1].txt', '$h.txt', 'caf\u00e9.txt', 'keep.txt'): put(f'{D}/s/{n}')
    put(D+'/s/dir/f'); res = []
    for o, p in (('files', 'a (1).txt'), ('files', 'b+*'), ('files', 'x[1]*'), ('files', '$h*'), ('files', 'cafe\u0301*'), ('files', 'KEEP.t?t'), ('dirs', 'dir/')):
        shutil.rmtree(D+'/d', ignore_errors=True); run(D+'/s', D+'/d', '--exclude-'+o, p); res.append((p, len(os.listdir(D+'/d')) == 6))
    return res
@case('M12')
def _(D):
    put(D+'/s/f', b'1', None, 0); r = [sh(X, D+'/s', D+'/d', *a, timeout=20).returncode for a in (('-r', '1', '--wait=-1'), ('--retry', '9223372036854775807', '-w', '0'), ('--wait', '99999999999'), ('--threads', '0'))]
    return [(f'refused {r}', r == [1]*4)]
@case('M13')
def _(D):
    [put(f'{D}/s/{i}') for i in range(4)]; run(D+'/s', D+'/d'); run(D+'/s', D+'/d', '--mirror', '--log', D+'/d/logs/x/run.log') if os.makedirs(D+'/d/logs/x') is None else 0
    put(D+'/t/x', b'mine'); r = run(D+'/t', D+'/e', '--log', D+'/t/x')
    return [('log in the destination kept', there(D+'/d/logs/x/run.log')), ('source file kept', rd(D+'/t/x') == b'mine' and r[0] == 1)]
@case('M14')
def _(D):
    put(D+'/s/f'); [run(D+'/s', D+'/s/bak') for _ in range(2)]; r = run(D+'/s', D+'/s/bak', '--mirror')
    return [('copied once', sorted(p[len(D):] for p, _, f in os.walk(D+'/s') if f) == ['/s', '/s/bak']), ('mirror refused', r[0] == 1)]
@case('M15')
def _(D):
    put(D+'/s/f', b'1', None, 0); put(D+'/s/g'); r = sh(X, D+'/s', D+'/d', '-r', '0', '--progress', 'json'); j = [json.loads(l) for l in r.stdout.splitlines()]; e = [x for x in j if x['event'] == 'summary'][0]
    return [('counts', (e['completed_files'], e.get('failed')) == (1, 1)), ('event', [x['path'] for x in j if x['event'] == 'file_failed'] == ['f'])]
@case('M16')
def _(D):
    f = D+'/s/f'; put(f, b'1', T0); put(D+'/s/k'); os.chflags(f, stat.UF_IMMUTABLE); a = [run(D+'/s', d)[0] for d in (V+'/m16', D+'/d')]; os.chflags(f, 0); put(f, b'22', T0+50); os.chflags(f, stat.UF_IMMUTABLE)
    b = [run(D+'/s', d)[0] for d in (V+'/m16', D+'/d')]; ok = [rd(d+'/f') == b'22' and os.stat(d+'/f').st_flags & stat.UF_IMMUTABLE for d in (V+'/m16', D+'/d')]
    os.chflags(f, 0); os.unlink(f); c = run(D+'/s', D+'/d', '--mirror')[0]
    return [('updated and locked again', a+b == [0]*4 and all(ok)), ('a mirror keeps a locked extra', c == 1 and there(D+'/d/f'))]
@case('M17')
def _(D):
    put(D+'/s/dir/f'); put(D+'/s/n', b'file'); [put(f'{D}/{q}/k{i}') for q in 'sd' for i in range(9)]; put(D+'/d/dir', b'in the way'); put(D+'/d/n/old'); r = run(D+'/s', D+'/d', '--mirror')
    return [('fixed in one run', r[0] == 0 and there(D+'/d/dir/f') and rd(D+'/d/n') == b'file')]
@case('L1')
def _(D):
    put(D+'/s/f', b'1', T0+1); put(D+'/s/g', b'1', T0+1.99); run(D+'/s', F+'/l1'); r = run(D+'/s', F+'/l1')
    return [(f'second run copies {copied(r[1])}', copied(r[1]) == '0')]
@case('L2')
def _(D):
    put(D+'/s/a/f', BIG); os.chmod(D+'/s/a', 0o555); r = run(D+'/s', V+'/l2', '--move', '-r', '1'); os.chmod(D+'/s/a', 0o755)
    return [('names the source', r[0] == 1 and f"can't delete the source {D}/s/a/f" in r[1]), ('copied', rd(V+'/l2/a/f') == BIG)]
@case('L3')
def _(D):
    put(D+'/s/x', b'1'); put(D+'/s/y', BIG); res = []
    for d in (D+'/d', V+'/l3'):
        os.makedirs(d); os.symlink('nowhere', d+'/x'); os.symlink('nowhere', d+'/y'); r = run(D+'/s', d); res.append(('replaced', r[0] == 0 and rd(d+'/x') == b'1' and rd(d+'/y') == BIG and not os.path.islink(d+'/x')))
    return res
@case('L4')
def _(D):
    put(D+'/s/a/f', b'1'); os.symlink(D+'/s', D+'/l'); return [('copied', run(D+'/l', D+'/d')[0] == 0 and rd(D+'/d/a/f') == b'1')]
@case('L5')
def _(D):
    for q in 'sd': [put(f'{D}/{q}/{n}', b'1', T0) for n in ('a/f', 'k', 'x/f')]
    put(D+'/d/old'); os.chmod(D+'/d/x', 0o300); r = run(D+'/s', D+'/d', '--mirror'); os.chmod(D+'/d/x', 0o755)
    return [('reported', r[0] == 1 and f"Can't read {D}/d/x" in r[1] and there(D+'/d/old'))]
@case('L6')
def _(D):
    put(D+'/s/._lonely'); put(D+'/s/k'); run(D+'/s', D+'/d'); return [('copied', there(D+'/d/._lonely'))]
@case('L7')
def _(D):
    put(D+'/s/a/f', b'1', T0); put(D+'/d/a/f', b'1', T0); os.makedirs(D+'/s/empty'); run(D+'/s', D+'/d', '--move-all')
    return [('moved', not there(D+'/s/empty') and os.path.isdir(D+'/d/empty')), ('unchanged file moved', not there(D+'/s/a') and rd(D+'/d/a/f') == b'1')]
@case('L9')
def _(D):
    put(D+'/s/f'); r = run(D+'/s', D+'/no', '--purge'); return [('stopped, not created', r[0] == 1 and not there(D+'/no'))]
@case('L12')
def _(D):
    put(D+'/s/f', os.urandom(1_900_000), T0); p = subprocess.Popen((X, D+'/s', V+'/l12', '--exclude-older', '--bwlimit', '400K'), stdout=-3); time.sleep(1.2); p.kill(); p.wait(); r = run(D+'/s', V+'/l12', '--exclude-older')
    return [('completed', rd(V+'/l12/f') == rd(D+'/s/f'))]
@case('L13')
def _(D):
    put(f'{C}/l13/\u1c80', b'1'); put(f'{C}/l13/\u0432', b'2'); r = run(C+'/l13', D+'/d'); return [('reported as a clash', r[0] == 3)]
@case('L10')
def _(D):
    # HFS+ keeps the two names apart, also when the source (APFS) doesn't
    res = []
    for q, src, left in (('a', F+'/l10', ['k', 'k2', 'strasse']), ('b', D+'/s', ['k', 'k2', 'strasse'])):
        d = f'{H}/{q}'; put(d+'/stra\u00dfe', b'1'); [put(f'{x}/{n}') for x in (src, d) for n in ('k', 'k2')]; put(src+'/strasse', b'2'); r = run(src, d, '--mirror'); res.append((q, r[0] == 0 and sorted(os.listdir(d)) == left))
    put(C+'/l10/stra\u00dfe', b'1'); put(C+'/l10/strasse', b'2'); a = run(C+'/l10', H+'/c'); b = run(C+'/l10', D+'/d')
    return res + [('both copied to HFS+', a[0] == 0 and len(os.listdir(H+'/c')) == 2), ('one name on APFS, reported', b[0] == 3)]
# Found by the second review
def swap(D, name, change, *o):   # an item that changes while an earlier file is copied
    put(D+'/s/a', os.urandom(8_000_000)); os.makedirs(D+'/s', exist_ok=True); later(1.5, change); return run(D+'/s', f'{V}/{name}', '-t', '1', '--bwlimit', '2M', *o)
@case('R1')
def _(D):   # clearing the compressed flag would empty the file
    import ctypes, struct, zlib
    libc = ctypes.CDLL(None, use_errno=True); data = b'hello ' * 5000; res = []
    for n, f in (('hidden', stat.UF_HIDDEN), ('locked', stat.UF_IMMUTABLE)):
        p = f'{D}/s/{n}'; put(p, b''); v = struct.pack('<4sIQ', b'fpmc', 3, len(data)) + zlib.compress(data)
        libc.setxattr(p.encode(), b'com.apple.decmpfs', v, ctypes.c_size_t(len(v)), 0, 0x20); os.chflags(p, 0x20 | f)
        res.append((n+' is compressed', os.stat(p).st_flags & 0x20 and rd(p) == data))
    r = run(D+'/s', D+'/d'); return res + [('copied whole', r[0] == 0 and rd(D+'/d/hidden') == rd(D+'/d/locked') == data and os.stat(D+'/d/hidden').st_flags & stat.UF_HIDDEN)]
@case('R2')
def _(D):
    l = D+'/s/z'; os.makedirs(D+'/s'); os.symlink('old', l)
    def to_file(): os.unlink(l); put(l, b'PRECIOUS')
    r = swap(D, 'r2', to_file, '--move'); a = 'PRECIOUS' if rd(l) == b'PRECIOUS' else rd(V+'/r2/z')
    os.makedirs(D+'/2/s'); m = D+'/2/s/z'; os.symlink('old', m)
    def retarget(): os.unlink(m); os.symlink('new', m)
    swap(D+'/2', 'r2b', retarget, '--move'); n = D+'/3/s/z'; os.makedirs(D+'/3/s'); os.symlink('old', n)
    def to_file2(): os.unlink(n); put(n, b'PRECIOUS')
    swap(D+'/3', 'r2c', to_file2, '--move', '--verify'); a = a if b'PRECIOUS' in (rd(n), rd(V+'/r2c/z')) else 'lost with --verify'
    return [('file in place of the link kept', a == 'PRECIOUS'), ('link points to its new target', os.readlink(m if there(m) else V+'/r2b/z') == 'new')]
@case('R3')
def _(D):
    f = D+'/s/f'; put(f, b'v1', T0); put(D+'/s/z', os.urandom(8_000_000))
    def edit():
        with open(f, 'r+b') as h: h.write(b'version-2')   # fails if the source is gone
    later(1.5, edit); run(D+'/s', V+'/r3', '--move', '--verify', '-t', '1', '--bwlimit', '2M'); return [('newer version kept', rd(f) == b'version-2')]
@case('R4')
def _(D):
    f = D+'/s/f'; put(f, os.urandom(40_000_000), T0); p = subprocess.Popen((X, D+'/s', V+'/r4', '--bwlimit', '8M'), stdout=-3); time.sleep(2)
    with open(f, 'r+b') as h: h.seek(3_100_000); h.write(b'abc')
    time.sleep(1); p.kill(); p.wait(); run(D+'/s', V+'/r4'); return [('no old bytes', rd(V+'/r4/f') == rd(f))]
@case('R5')
def _(D):
    put(D+'/s/f'); os.mkdir(D+'/d'); sh('chmod', '+a', 'everyone allow read,file_inherit', D+'/d'); run(D+'/s', D+'/d'); return [('inherited access list kept', 'inherited' in sh('ls', '-le', D+'/d/f').stdout)]
@case('R6')
def _(D):
    s = C+'/r6'; put(s+'/backup/f'); put(s+'/g'); os.mkdir(s+'/Backup'); run(s, s+'/Backup'); return [('the other folder is copied', there(s+'/Backup/backup/f') and not there(s+'/Backup/Backup'))]
@case('R7')
def _(D):
    put(D+'/s/x'); put(D+'/s/._x', b'mine'); run(D+'/s', D+'/d'); put(F+'/r7/x'); sh('xattr', '-w', 'com.test.x', 'v', F+'/r7/x'); run(F+'/r7', D+'/e')
    return [('an ordinary file on APFS', rd(D+'/d/._x') == b'mine'), ('part of x on FAT', os.listdir(D+'/e') == ['x'] and sh('xattr', '-p', 'com.test.x', D+'/e/x').stdout.strip() == 'v')]
@case('R8')
def _(D):
    f, g = D+'/s/y', D+'/s/z'; put(f, b'1'); put(g, b'1')
    def change(): os.unlink(f); os.mkfifo(f); os.unlink(g); os.symlink('/etc/hosts', g)
    r = swap(D, 'r8', change); os.unlink(f); return [('neither hangs nor follows', r[0] == 1 and not there(V+'/r8/y') and not there(V+'/r8/z'))]
@case('R10')
def _(D):
    for q in ('s/p/f', 'd/p/f', 'd/p/f.macrobo-partial'): put(D+'/'+q, b'1', T0)
    [os.utime(D+q, (T0, T0)) for q in ('/s/p', '/d/p')]; run(D+'/s', D+'/d'); a = os.stat(D+'/d/p').st_mtime == T0 and not there(D+'/d/p/f.macrobo-partial')
    os.utime(D+'/s', (T0, T0)); put(D+'/m/f'); os.utime(D+'/m', (T0, T0)); run(D+'/m', D+'/n', '--move'); return [('folder date kept', a), ('new destination has the source date', os.stat(D+'/n').st_mtime == T0)]
@case('R11')
def _(D):   # the destination disk disconnects during a run, at different moments
    res = []
    for k, o in enumerate(((), ('--move',), ('--move', '--verify'), ('--move', '-r', '3', '-w', '1'))):
        n = f'gone{k}'; m = image('HFS+', n, 60); s = f'{D}/{n}/sub'; data = {f'f{i}': os.urandom(1_000_000) for i in range(8)}; [put(f'{s}/{f}', b) for f, b in data.items()]
        t = later(1.2 + k / 5, lambda: unplug(m)); r = run(f'{D}/{n}', m, '-t', '1', '--bwlimit', '2M', *o); t.join()
        res.append((f'{n} stopped, says why', r[0] == 1 and 'disappeared' in r[1])); res.append((f'{n} nothing on the Mac', not os.path.isdir(m) or os.listdir(m) == []))
        replug(m, f'{W}/{n}.dmg')
        res.append((f'{n} every file still in one place', all(b in (rd(f'{s}/{f}'), rd(f'{m}/sub/{f}')) for f, b in data.items())))
    return res
@case('R12')
def _(D):
    put(C+'/r12/Big.mov', b'1'*5000); [put(f'{q}/k{i}') for q in (C+'/r12', D+'/d') for i in range(3)]; put(D+'/d/big.mov', b'1'*5000); run(C+'/r12', D+'/d', '--mirror', '--max-size', '1K')
    return [('kept', there(D+'/d/big.mov'))]
@case('R13')
def _(D):
    put(D+'/s/f'); os.chmod(D+'/s', 0o555); a = run(D+'/s', D+'/d')[0]; os.chmod(D+'/s', 0o755); put(D+'/s/g'); os.chmod(D+'/s', 0o555); b = run(D+'/s', D+'/d')[0]; return [('read-only source folder, twice', a == b == 0 and there(D+'/d/g'))]
@case('R14')
def _(D):   # -v: the source changes or goes after its copy, before the check
    put(D+'/s/a', b'1'); put(D+'/s/b', b'1'); [put(f'{D}/{q}/k{i}', b'1', T0) for q in 'sd' for i in range(3)]; put(D+'/d/old'); os.makedirs(V+'/r14'); [put(f'{V}/r14/k{i}', b'1', T0) for i in range(3)]; put(V+'/r14/old')
    def change(): os.unlink(D+'/s/a'); put(D+'/s/b', b'22')
    put(D+'/s/z', os.urandom(8_000_000)); later(1.5, change); r = run(D+'/s', V+'/r14', '-t', '1', '--bwlimit', '2M', '--mirror', '--verify')
    return [('both reported', r[0] == 1 and 'Nothing was deleted because 2 items failed' in r[1]), ('nothing deleted', there(V+'/r14/old') and rd(D+'/s/b') == b'22'), ('only z counted as copied', 'Files copied: 1' in r[1])]
@case('R15')
def _(D):
    [put(f'{D}/d/o{i}') for i in range(9)]; put(D+'/s/f', b'same', T0); put(D+'/d/f', b'same', T0+50); r = sh(X, D+'/s', D+'/d', '--mirror', '-c', '-q', '--log', D+'/l')
    return [('stopped before changing anything', r.returncode == 1 and os.stat(D+'/d/f').st_mtime == T0+50), ('reason in the log', b'Mirroring would delete' in rd(D+'/l'))]
@case('R16')
def _(D):
    put(C+'/r16/Foo/a', b'1'); put(C+'/r16/foo', b'2'); [put(f'{q}/k{i}') for q in (C+'/r16', D+'/d') for i in range(3)]; put(D+'/d/foo', b'2'); r = run(C+'/r16', D+'/d', '--mirror')
    put(D+'/s/Run.log', b'mine'); run(D+'/s', D+'/e', '--log', D+'/e2') ; os.makedirs(D+'/f'); q = run(D+'/s', D+'/f', '--log', D+'/f/run.log')
    n = 'n'*250; [put(f'{D}/{x}/{y}') for x in ('p', 'q') for y in ('k', n)]; h = hashlib.sha256(n.encode()).hexdigest()[:12]; w = n[:255-16-13]+'.'+h+'.macrobo-partial'; put(D+'/q/'+w, b'1', T0); run(D+'/p', D+'/q', '--purge')
    return [('file in the way of a folder', r[0] == 3 and rd(D+'/d/Foo/a') == b'1'), ('log not replaced', q[0] == 1 and not rd(D+'/f/run.log') == b'mine'), ('short partial kept', there(D+'/q/'+w))]
@case('R17')
def _(D):   # "._x" is x's attributes on FAT: an ordinary file of that name can't go there
    res = []; F2 = E
    for n, d in (('fat', F), ('exfat', F2)):
        s = f'{D}/{n}'
        for x in 'abc': put(f'{s}/{x}', x.encode()); sh('xattr', '-w', 'com.test.x', 'v', f'{s}/{x}'); put(f'{s}/._{x}', b'mine '+x.encode())
        q = d+'/r17'; a = run(s, q); b = run(s, q); v = [sh('xattr', '-p', 'com.test.x', f'{q}/{x}').stdout.strip() for x in 'abc']
        res += [(n+' copied once, attributes kept', a[0] == b[0] == 3 and copied(b[1]) == '0' and v == ['v']*3), (n+' says so', 'Name clashes' in a[1])]
        run(s, q+'m', '--move'); res.append((n+' move keeps them', all(rd(f'{s}/._{x}') == b'mine '+x.encode() and rd(f'{q}m/{x}') == x.encode() for x in 'abc')))
        for x, b in (('j', b'junk'), ('e', b''), ('z', bytes(4096))): put(f'{d}/bad/{x}', b'data'); put(f'{d}/bad/._{x}', b)
        r = run(d+'/bad', f'{D}/{n}bad'); res.append((n+' file beside a broken ._ file copied', r[0] == 0 and all(rd(f'{D}/{n}bad/{x}') == b'data' for x in 'jez')))
    return res
@case('R18')
def _(D):   # the disk disconnects while extras are deleted
    m = image('HFS+', 'del', 60); put(D+'/s/k', b'1'); [put(f'{m}/e{i:05}', b'') for i in range(15000)]
    def go():
        while there(m+'/e00000') and time.time() < end: time.sleep(.002)
        unplug(m)
    end = time.time() + 20; t = later(0, go); r = run(D+'/s', m, '--mirror', '--allow-mass-delete', '-t', '1', '-r', '0'); t.join()
    replug(m, W+'/del.dmg'); left = len([x for x in os.listdir(m) if x[0] == 'e'])
    return [(f'stopped with an error ({left} left)', left > 0 and r[0] == 1 and 'disappeared' in r[1])]
@case('R19')
def _(D):   # a file becomes a pipe after its copy, before its check
    f = D+'/s/a'; put(f, b'1')
    def change(): os.unlink(f); os.mkfifo(f)
    put(D+'/s/z', os.urandom(8_000_000)); later(1.5, change); p = subprocess.Popen((X, D+'/s', V+'/r19', '-t', '1', '--bwlimit', '2M', '--verify'), stdout=-3, stderr=-3)
    try: ok = p.wait(15) is not None
    except subprocess.TimeoutExpired: ok = False; p.kill(); p.wait()
    os.unlink(f); return [('no hang', ok)]
@case('R20')
def _(D):
    put(D+'/s/movie', b'1'*5000); put(D+'/d/movie/keep'); [put(f'{D}/{q}/k{i}') for q in 'sd' for i in range(4)]; run(D+'/s', D+'/d', '--mirror', '--max-size', '1K')
    return [('folder with a left-out name kept', there(D+'/d/movie/keep'))]
SHIM = """

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>
#include <stdlib.h>
#include <dirent.h>
#include <unistd.h>
#include <stdio.h>
#include <sys/stat.h>
// A NAS as macOS shows it once a folder was listed: a name in other capitals "doesn't exist", yet
// can't be created, and the folder itself can be opened (measured December 2026 on a UNAS Pro)
#include <pthread.h>
#include <sys/attr.h>
static pthread_mutex_t M=PTHREAD_MUTEX_INITIALIZER; static char L[4096][1024]; static int N;
// Without SHIM_ALWAYS, only a folder that was listed answers this way
static int listed(const char*p){int r=0;if(getenv("SHIM_ALWAYS"))return 1;pthread_mutex_lock(&M);for(int i=0;i<N&&!r;i++)r=!strcasecmp(L[i],p);pthread_mutex_unlock(&M);return r;}
static int g(int fd,void*a,void*b,size_t s,uint64_t o){int r=getattrlistbulk(fd,a,b,s,o);int e=errno;char p[1024];if(!fcntl(fd,F_GETPATH,p)&&!listed(p)){pthread_mutex_lock(&M);if(N<4096)strlcpy(L[N++],p,1024);pthread_mutex_unlock(&M);}errno=e;return r;}
static int bad(const char *p, int last) {   // is some part of the path stored in other capitals?
    char b[1024]; const char *s = strstr(p, getenv("SHIM_ROOT")); if (!s) return 0; s += strlen(getenv("SHIM_ROOT"));
    while (*s == '/') { const char *e = strchr(s + 1, '/'); if (!e) { if (!last) return 0; e = s + strlen(s); }
        size_t n = s - p, m = e - s - 1; memcpy(b, p, n); b[n] = 0; DIR *d = opendir(b); struct dirent *x; int near = 0, same = 0;
        if (!d) return 0;
        while ((x = readdir(d))) if (strlen(x->d_name) == m) { if (!strncmp(x->d_name, s + 1, m)) same = 1; else if (!strncasecmp(x->d_name, s + 1, m)) near = 1; }
        closedir(d); if (near && !same && listed(b)) { errno = ENOENT; return 1; } s = e; }
    return 0; }
static int o(const char *p, int f, ...) { va_list a; va_start(a, f); int m = va_arg(a, int); va_end(a); return bad(p, !(f & (O_DIRECTORY | O_CREAT))) ? -1 : open(p, f, m); }
static int l(const char *p, struct stat *s) { return bad(p, 1) ? -1 : lstat(p, s); }
static int t(const char *p, struct stat *s) { return bad(p, 1) ? -1 : stat(p, s); }
static int k(const char *p, mode_t m) { return bad(p, 0) ? -1 : mkdir(p, m); }
static int n(const char *p, const char *q) { return bad(p, 1) || bad(q, 0) ? -1 : rename(p, q); }
static int u(const char *p) { return bad(p, 1) ? -1 : unlink(p); }
#define I(a, b) __attribute__((used, section("__DATA,__interpose"))) static const void *i_##b[2] = {(void *)a, (void *)b};
I(o, open) I(l, lstat) I(t, stat) I(k, mkdir) I(n, rename) I(u, unlink) I(g, getattrlistbulk)
"""
@case('R21')
def _(D):   # folders that the NAS stores in other capitals
    put(D+'/x.c', SHIM.encode()); c = sh('clang', '-Wno-deprecated', '-include', 'strings.h', '-dynamiclib', '-o', D+'/x.dylib', D+'/x.c'); assert c.returncode == 0, c.stderr
    s, d = D+'/s', H+'/r21'
    for p in ('Folder/g', 'Folder/Sub/h', 'Folder/Sub/New/i', 'Caps.txt'): put(f'{s}/{p}', b'fresh', T0)
    for p in ('FOLDER/G', 'FOLDER/SUB/H', 'FOLDER/SUB/old', 'CAPS.txt'): put(f'{d}/{p}', b'old', T0-900)
    [os.utime(f'{s}/{p}', (T0, T0)) for p in ('Folder/Sub/New', 'Folder/Sub', 'Folder')]; env = dict(os.environ, DYLD_INSERT_LIBRARIES=D+'/x.dylib', SHIM_ROOT=d, SHIM_ALWAYS='1')
    a = run(s, d, '--verify', '-t', '1', env=env); b = run(s, d, '--mirror', env=env); files = sorted(os.path.relpath(os.path.join(p, f), d).lower() for p, _, fs in os.walk(d) for f in fs)
    ok = all(rd(f'{d}/{p}') == b'fresh' for p in ('Folder/g', 'Folder/Sub/h', 'Folder/Sub/New/i', 'Caps.txt')); date = [os.stat(f'{d}/{p}').st_mtime for p in ('Folder/Sub/New', 'Folder/Sub', 'Folder')] == [T0]*3
    m = run(s, d, '--move-all', env=env)
    w, e = C+'/r21', H+'/r21e'; put(w+'/a/Foo/1', b'1'); put(w+'/a/foo/2', b'2'); os.mkdir(e); x = run(w, e, '-t', '1', env=dict(env, SHIM_ROOT=e)); y = run(w, e, env=dict(env, SHIM_ROOT=e))
    return [('replaced in place', a[0] == 0 and ok), ('second run copies nothing, mirror deletes the extra', b[0] == 0 and copied(b[1]) == '0' and files == ['caps.txt', 'folder/g', 'folder/sub/h', 'folder/sub/new/i']), ('folder dates', date), ('move', m[0] == 0), ('two source folders merged into one', x[0] == y[0] == 0 and copied(y[1]) == '0' and sorted(os.listdir(e+'/a/Foo')) == ['1', '2'])]
@case('R22')
def _(D):   # the same, once macOS has listed a folder; and many files at once into merged folders
    put(D+'/x.c', SHIM.encode()); c = sh('clang', '-Wno-deprecated', '-include', 'strings.h', '-dynamiclib', '-o', D+'/x.dylib', D+'/x.c'); assert c.returncode == 0, c.stderr
    env = dict(os.environ, DYLD_INSERT_LIBRARIES=D+'/x.dylib'); s = D+'/s'; res = []
    for f in ('Folder', 'Folder/Sub'): [put(f'{s}/{f}/{i}', b'same', T0) for i in range(6)]
    for n, t, o in (('same', T0, ('--mirror',)), ('dates', T0-900, ('--checksum',))):
        d = f'{H}/r22{n}'; [put(f'{d}/{f}/{i}', b'same', t) for f in ('FOLDER', 'FOLDER/SUB') for i in range(6)]; r = run(s, d, *o, env=dict(env, SHIM_ROOT=d)); res.append((n, r[0] == 0 and re.search(r'Files copied: 0\b', r[1]) and copied(r[1]) == '0'))
    [put(f'{s}/Folder/Sub/n{i}', b'new', T0) for i in range(30)]; d = H+'/r22same'; r = run(s, d, '--mirror', '-t', '8', env=dict(env, SHIM_ROOT=d)); res.append(('new files', r[0] == 0 and len(os.listdir(d+'/FOLDER/SUB')) == 36))
    w = C+'/r22'; put(w+'/a/Foo/1'); [put(f'{w}/a/foo/f{i}') for i in range(40)]
    for k in range(3): e = f'{H}/r22m{k}'; os.mkdir(e); r = run(w, e, '-t', '8', '--move', env=dict(env, SHIM_ROOT=e, SHIM_ALWAYS='1')) if k == 2 else run(w, e, '-t', '8', env=dict(env, SHIM_ROOT=e, SHIM_ALWAYS='1')); n = len(os.listdir(e+'/a/Foo')); res.append((f'merged {k}' if r[0] == 0 and n == 41 else f'merged {k}: exit {r[0]}, {n} files, {len(os.listdir(w+"/a/Foo"))+len(os.listdir(w+"/a/foo"))} left in the source, {r[1][-160:]!r}', r[0] == 0 and n == 41)); os.environ.get('R22_KEEP') or shutil.rmtree(e)
    return res
@case('R23')
def _(D):   # "._Foo" is foo's attribute file on FAT, and folders can merge there
    s = C+'/r23'; put(s+'/foo', b'data'); put(s+'/a/x', b'data'); [sh('xattr', '-w', 'com.test.x', 'v', s+p) for p in ('/foo', '/a/x')]; put(s+'/._Foo', b'mine'); put(s+'/A/._x', b'mine')
    r = run(s, F+'/r23', '--move', '-t', '1'); return [('kept in the source', r[0] == 3 and rd(s+'/._Foo') == rd(s+'/A/._x') == b'mine' and rd(F+'/r23/foo') == rd(F+'/r23/a/x') == b'data' and r[1].count('Not copied:') == 2)]
@case('R24')
def _(D):   # a folder in other capitals keeps its date when a leftover or an extra is removed
    s, d = C+'/r24', H+'/r24'; [put(f'{q}/{p}', b'1', T0) for q, p in ((s, 'Fo/f'), (s, 'Fo/k'), (d, 'FO/f'), (d, 'FO/k'), (d, 'FO/f.macrobo-partial'), (d, 'FO/old'))]
    [os.utime(p, (T0, T0)) for p in (s+'/Fo', d+'/FO')]; r = run(s, d); a = os.stat(d+'/FO').st_mtime; r = run(s, d, '--mirror'); return [('after both', a == T0 and os.stat(d+'/FO').st_mtime == T0 and sorted(os.listdir(d+'/FO')) == ['f', 'k'])]
@case('R25')
def _(D):   # the destination tells capitals apart, the source doesn't: a mirror is exact
    s, d = D+'/s', C+'/r25'; [put(f'{q}/k{i}') for q in (s, d) for i in range(5)]; put(s+'/Foo', b'new'); put(s+'/Dir/x', b'new'); put(d+'/foo', b'old'); put(d+'/dir/x', b'old'); put(s+'/skip.tmp'); put(d+'/SKIP.tmp')
    r = run(s, d, '--mirror', '--exclude-files', '*.tmp'); names = sorted(n for n in os.listdir(d) if n[0] != 'k'); return [('exact', r[0] == 0 and names == ['Dir', 'Foo', 'SKIP.tmp'] and rd(d+'/Foo') == b'new')]
@case('R26')
def _(D):   # two names that are one at the destination, moved twice: neither file may be lost
    res = []
    for k, o in enumerate(((), ('--verify',), ('--move-all',))):
        s, d = f'{C}/r26{k}', f'{D}/{k}'; put(s+'/a/Song', b'one'); put(s+'/a/song', b'two'); put(s+'/b', b'b'); codes = [run(s, d, *(o if '--move-all' in o else ('--move', *o)))[0] for _ in range(2)]
        have = {rd(p) for p in (s+'/a/Song', s+'/a/song', d+'/a/Song')}; res.append((f'{o} {codes}', {b'one', b'two'} <= have and codes == [3, 3] and not there(s+'/b') and rd(d+'/b') == b'b'))
    return res
@case('NFS')
def _(D):   # accents: every byte of a name counts there, and Linux stores them another way than macOS
    import unicodedata as u
    if not NFS: return [('not run: set MACROBO_NFS to a new folder on an NFS share', True)]
    os.mkdir(NFS); os.chmod(NFS, 0o777); c = lambda t: u.normalize('NFC', t); d = lambda t: u.normalize('NFD', t); res = []; b = os.fsencode
    def raw(p, v, t=T0): os.makedirs(os.path.dirname(b(p)), exist_ok=True); f = open(b(p), 'wb'); f.write(v); f.close(); os.utime(b(p), (t, t))
    def names(p): return sorted(x.decode() for x in os.listdir(b(p)))
    try:
        n1, n2, f1 = 'caf\u00e9.txt', 'na\u00efve.txt', 'dossi\u00e9'
        s, t = D+'/s', NFS+'/1'
        for i, (p, e) in enumerate(((n1, c), (n2, d), (f1+'/'+n1, c), (f1+'/'+n2, d), (f1+'/\u00fcber/x', d), ('same \u00e9', c), ('k', c), ('k2', c), ('k3', c), ('k4', c))): raw(f'{s}/{e(p)}', b'fresh')
        for p in (n1, n2, f1+'/'+n1, f1+'/'+n2, 'gone \u00e9'): raw(f'{t}/{c(p)}', b'old', T0-900)
        raw(f"{t}/{c('same \u00e9')}", b'fresh'); os.symlink('old', b(f"{t}/{c('l\u00efnk')}")); os.symlink('new', b(f"{s}/{c('l\u00efnk')}"))
        r = run(s, t, '--verify'); top = names(t)
        res += [('replaced, not doubled', r[0] == 0 and len(top) == len(set(map(c, top))) == 10 and rd(f'{t}/{d(n1)}') == rd(f'{t}/{d(n2)}') == b'fresh' and os.readlink(b(f"{t}/{d('l\u00efnk')}")) == b'new'),
                ('unchanged one left alone', c('same \u00e9') in top), ('inside a Linux folder', c(f1) in top and len(names(f'{t}/{c(f1)}')) == 3 and all(rd(f'{t}/{c(f1)}/{d(n)}') == b'fresh' for n in (n1, n2)))]
        r = run(s, t); res.append(('second run copies nothing', r[0] == 0 and copied(r[1]) == '0'))
        raw(f'{t}/{c(n1)}', b'stale'); r = run(s, t, '--mirror'); top = names(t); res.append((f'mirror removes the second one and the extra {[ascii(x) for x in top]}', r[0] == 0 and len(top) == 9 and rd(f'{t}/{d(n1)}') == b'fresh' and c(n1) not in top))
        q = NFS+'/2'; [raw(f'{q}/{x}', b'fresh', T0-900) for x in (c(n1), 'k')]; raw(D+'/s2/'+c(n1), b'fresh'); raw(D+'/s2/k', b'fresh'); r = run(D+'/s2', q, '--checksum'); res.append(('checksum: nothing copied, date set', r[0] == 0 and 'Files copied: 0' in r[1] and os.lstat(b(f'{q}/{c(n1)}')).st_mtime == T0))
        m = NFS+'/'+c('M\u00fasica'); raw(m+'/k', b'old', T0-900); r = run(s, NFS+'/'+d('M\u00fasica'), '--log', NFS+'/'+d('M\u00fasica')+'/l.log'); res.append(('destination folder itself', r[0] == 0 and names(NFS).count(d('M\u00fasica')) == 0 and len(names(m)) == 10 and rd(m+'/k') == b'fresh'))
        r = run(NFS+'/'+d('M\u00fasica'), D+'/back', '--move-all', '--exclude-files', 'l.log'); res.append(('move out of it', r[0] == 0 and len(names(D+'/back')) == 9 and rd(f'{D}/back/{f1}/{n1}') == b'fresh' and names(m) == ['l.log']))
        w = NFS+'/3'; raw(f'{w}/{c(n1)}', b'one'); raw(f'{w}/{d(n1)}', b'two'); r = run(w, D+'/tw', '--move'); have = [rd(b(f'{w}/{x}')) for x in names(w)] + [rd(f'{D}/tw/{n1}')]; res.append(('same name twice in the source: reported, nothing lost', r[0] == 3 and set(have) == {b'one', b'two'} and len(names(w)) == 2))
        z = NFS+'/4'; raw(C+'/nfs/Foo', b'1'); raw(C+'/nfs/foo', b'2'); r = run(C+'/nfs', z); res.append(('capitals kept apart', r[0] == 0 and names(z) == ['Foo', 'foo']))
        o = NFS+'/5'; raw(f'{o}/{c(n1)}', b'newer', T0+900); raw(D+'/s5/'+n1, b'old'); r = run(D+'/s5', o, '--exclude-older'); res.append(('newer one kept', r[0] == 0 and names(o) == [c(n1)] and rd(b(f'{o}/{c(n1)}')) == b'newer'))
        y = NFS+'/6'; raw(y+'/k', b'1'); [raw(f'{D}/s6/{x}', os.urandom(3_000_000)) for x in (c(n1), 'k', 'z')]; a = run(D+'/s6', y, '--verify'); g = run(D+'/s6', y, '--move', '--verify', '--include-same'); res.append(('large files, checked and moved', a[0] == g[0] == 0 and os.listdir(D+'/s6') == [] and len(names(y)) == 3))
        v = NFS+'/7'; raw(f"{v}/{c('M\u00fasica')}/a", b'1'); raw(f"{v}/{d('M\u00fasica')}/b", b'2'); raw(D+'/s7/x', b'x'); a = run(D+'/s7', v+'/M\u00fasica', '--mirror'); g = run(v+'/M\u00fasica', D+'/b7', '--move'); res.append((f'a folder there twice is refused {a[0], g[0]}', a[0] == g[0] == 1 and rd(b(f"{v}/{c('M\u00fasica')}/a")) == b'1' and rd(b(f"{v}/{d('M\u00fasica')}/b")) == b'2' and not there(D+'/b7/a')))
        for one, two in ((NFS, SMB), (SMB, NFS)) if SMB else ():
            for n, (x, y, *o) in enumerate((('/sub', '', '--mirror'), ('/sub', '/sub', '--move', '--include-same'), ('', '/sub', '--move'), ('', '/sub/new'), ('/sub', '/other', '--move'))):
                w = f'/w{len(res)}'; [os.makedirs(NFS+w+q) or os.chmod(NFS+w+q, 0o777) for q in ('', '/sub')]; [raw(f'{NFS}{w}/{q}{i}', b'1') or os.chmod(f'{NFS}{w}/{q}{i}', 0o666) for q in ('k', 'sub/f') for i in range(6)]
                r = run(one+w+x, two+w+y, *o); time.sleep(3 if n == 4 else 0); res.append((f'mounted twice {n} {r[0]}', len([1 for _, _, f in os.walk(NFS+w) for _ in f]) == 12 and (r[0] == 0 if n == 4 else r[0] == 1 and 'two mounts' in r[1] and not there(NFS+w+'/sub/new'))))
    finally:
        os.path.isdir(NFS) and shutil.rmtree(b(NFS), ignore_errors=True); time.sleep(1); os.path.isdir(NFS) and shutil.rmtree(b(NFS))
    return res + [('test folder removed', not os.path.exists(NFS))]
# Found by the reviews of 25 December
def tree(d): return sorted(os.path.relpath(os.path.join(a, x), d) for a, ds, f in os.walk(d) for x in ds + f)
@case('S1')
def _(D):   # "İ" and its small form are one name on a Mac disk
    import unicodedata as u
    s, d = C+'/s1', H+'/s1'; up, low = '\u0130zmir.txt', 'i\u0307zmir.txt'; put(f'{s}/{up}', b'new'); put(f'{d}/{low}', b'old', T0); [put(f'{q}/k{i}') for q in (s, d) for i in range(4)]
    a = run(s, d, '--mirror'); kept = len(os.listdir(d)) == 5 and rd(f'{d}/{up}') == b'new'
    put(f'{s}/{low}', b'two'); b = run(s, H+'/s1m', '--move'); left = {rd(f'{s}/{x}') for x in os.listdir(s)}
    return [('mirror keeps the copy', a[0] == 0 and kept), ('move loses nothing', b[0] == 3 and left == {b'new', b'two'})]
@case('S2')
def _(D):   # the source inside the destination, and a copy that would land on the source
    res = []
    for o in ((), ('--move',), ('--move-all',)):
        P = f'{D}/{"".join(o)}P'; put(P+'/P/f', b'one'); put(P+'/P/P/f', b'two-two'); r = run(P+'/P', P, '-t', '1', *o); res.append((f'refused {o}', r[0] == 1 and rd(P+'/P/f') == b'one' and rd(P+'/P/P/f') == b'two-two' and not there(P+'/f')))
    put(D+'/q/in/f', b'1'); r = run(D+'/q/in', D+'/q'); return res + [('a plain copy one level up still works', r[0] == 0 and rd(D+'/q/f') == b'1')]
@case('S3')
def _(D):   # "._x" on FAT that isn't x's attribute file; the attribute file of "foo" named "._Foo"
    s = F+'/s3'; put(s+'/x', b'data'); put(s+'/._x', b'MY OWN CONTENT, NOT ATTRIBUTES'); a = run(s, D+'/d', '--move'); have = [rd(p) for p in (s+'/._x', D+'/d/._x')]
    q, d = D+'/t', F+'/s3d'; put(q+'/foo', b'1'); [put(f'{q}/k{i}') for i in range(5)]; sh('xattr', '-w', 'com.t', 'v', q+'/foo'); run(q, d); os.rename(d+'/._foo', d+'/tmp'); os.rename(d+'/tmp', d+'/._Foo'); b = run(q, d, '--mirror')
    return [('own content kept', b'MY OWN CONTENT, NOT ATTRIBUTES' in have and rd(D+'/d/x') == b'data' and a[0] == 0), ('attributes kept', b[0] == 0 and sh('xattr', '-p', 'com.t', d+'/foo').stdout.strip() == 'v')]
@case('S4')
def _(D):   # what the options leave out isn't deleted
    k = [f'k{i}' for i in range(5)]; [put(f'{D}/{q}/{x}') for q in ('s', 'd') for x in k]
    put(D+'/s/cache'); put(D+'/d/cache/mine', b'm'); put(D+'/s/x.tmp/in'); put(D+'/d/x.tmp', b'mine'); put(D+'/s/movie.tmp'); put(D+'/d/movie.tmp/keep', b'k'); os.mkfifo(D+'/s/pipe'); put(D+'/d/pipe/keep', b'k')
    r = run(D+'/s', D+'/d', '--mirror', '--exclude-dirs', 'cache', '--exclude-files', '*.tmp'); os.unlink(D+'/s/pipe')
    return [('left alone', [rd(D+'/d/'+p) for p in ('cache/mine', 'x.tmp', 'movie.tmp/keep', 'pipe/keep')] == [b'm', b'mine', b'k', b'k']), ('conflict reported', r[0] == 1 and 'cache' in r[1])]
@case('S5')
def _(D):   # a move that leaves the clashing file out by size, name or kind, then one that doesn't
    res = []
    for i, o in enumerate((('--max-size', '5B'), ('--exclude-files', 'So?g.big'), ('--exclude-dirs', 'none'))):
        s, d = f'{C}/s5{i}', f'{D}/{i}'; n = ('Song', 'song') if i != 1 else ('Song.big', 'song.big')
        put(f'{s}/{n[0]}', b'one-one-one'); put(f'{s}/{n[1]}', b'two') if i != 1 else put(f'{s}/Dir/{n[1]}', b'two'); a = run(s, d, '--move', *o); b = run(s, d, '--move'); have = {rd(p) for x in (s, d) for p in (f'{x}/{n[0]}', f'{x}/{n[1]}', f'{x}/Dir/{n[1]}')}; res.append((f'{o} {a[0]} {b[0]}', {b'one-one-one', b'two'} <= have))
    return res
@case('S6')
def _(D):   # a mirror into a folder of the source is refused
    [put(f'{D}/s/{x}') for x in 'abcde']; put(D+'/s/bak/keep'); r = run(D+'/s', D+'/s/bak', '--mirror'); return [('refused', r[0] == 1 and tree(D+'/s/bak') == ['keep'])]
@case('S7')
def _(D):   # what a log may write to
    put(D+'/s/n.txt', b'new', T0); put(D+'/d/n.txt', b'PRECIOUS', T0-9); put(D+'/d/mine.txt', b'MINE'); res = []
    for o in (('--log', D+'/d/n.txt'), ('--log', D+'/d/n.txt', '--dry-run'), ('--log', D+'/d/mine.txt')):
        r = run(D+'/s', D+'/d', *o); res.append((f'{o[0]} {len(o)} refused', r[0] == 1 and rd(D+'/d/n.txt') == b'PRECIOUS' and rd(D+'/d/mine.txt') == b'MINE'))
    put(D+'/m/f'); r = run(D+'/m', D+'/md', '--move', '--log', D+'/m/run.log'); log = repr(rd(D+'/m/run.log')); res.append(('log in the source stays whole', r[0] == 0 and 'Summary' in log and 'Finished' in log and not there(D+'/md/run.log') and not there(D+'/m/f')))
    os.mkfifo(D+'/p'); a = run(D+'/s', D+'/d2', '--log', D+'/p', t=15); got = []
    th = threading.Thread(target=lambda: got.append(open(D+'/p', 'rb').read())); th.start(); time.sleep(.3); b = run(D+'/s', D+'/d3', '--log-append', D+'/p', t=15); th.join(5)
    c = run(D+'/s', D+'/d4', '--log-append', '/dev/stdout', t=15); os.unlink(D+'/p')
    res += [('pipe without a reader refused', a[0] == 1 and 'as the log: ' in a[1]), ('pipe with one works', b[0] == 0 and b'Finished' in (got or [b''])[0]), ('/dev/stdout works', c[0] == 0 and 'macrobo - Finished' in c[1])]
    [put(f'{D}/l{k}/f{i:03}') for k in (1, 2) for i in range(200)]; ps = [subprocess.Popen([X, f'{D}/l{k}', f'{D}/lo{k}', '--log-append', D+'/both.log', '-q']) for k in (1, 2)]; [p.wait() for p in ps]; t = rd(D+'/both.log').decode()
    return res + [('two runs share a log', t.count('COPY: ') == 400 and t.count('Started') == 2)]
@case('S8')
def _(D):   # a bad copy found by --verify, and a partial with a hole a power cut left
    data = os.urandom(120_000_000); put(D+'/s/big', data, T0); d = V+'/s8'; hit = []
    def spoil():
        while not there(d+'/big'): time.sleep(.0005)
        with open(d+'/big', 'r+b') as f: f.seek(118_000_000); f.write(b'BADBYTES')
        os.utime(d+'/big', (T0, T0)); hit.append(1)
    # hdiutil's volume is another one than D's, so bytes are copied
    th = threading.Thread(target=spoil); th.start(); a = run(D+'/s', d, '--verify'); th.join(20); b = run(D+'/s', d, '--verify')
    res = [('bad copy found, next run repairs it', bool(hit) and a[0] == 1 and b[0] == 0 and rd(d+'/big') == data)]
    e = V+'/s8b'; bad = bytearray(data[:90_000_000]); bad[33_400_000:33_500_000] = bytes(100_000); put(e+'/big.macrobo-partial', bytes(bad)); c = run(D+'/s', e); res.append(('damaged partial not trusted', c[0] == 0 and rd(e+'/big') == data))
    put(V+'/s8c/big.macrobo-partial', data[:90_000_000]); c = run(D+'/s', V+'/s8c'); res.append(('good partial resumed', c[0] == 0 and rd(V+'/s8c/big') == data)); [shutil.rmtree(V+x) for x in ('/s8', '/s8b', '/s8c')]; return res
@case('S9')
def _(D):   # folders keep their tags, hidden flag and access list, also in a move
    res = []
    for o in ((), ('--move-all',)):
        s, d = f'{D}/s{len(o)}', f'{V}/s9{len(o)}'; put(s+'/f/x'); os.mkdir(s+'/empty')
        for x in ('f', 'empty'): sh('xattr', '-w', 'com.t', 'tag', f'{s}/{x}'); sh('chflags', 'hidden', f'{s}/{x}'); sh('chmod', '+a', 'everyone deny delete', f'{s}/{x}')
        r = run(s, d, *o); res.append((f'kept {o}', r[0] == 0 and all(sh('xattr', '-p', 'com.t', f'{d}/{x}').stdout.strip() == 'tag' and os.stat(f'{d}/{x}').st_flags & stat.UF_HIDDEN and 'deny delete' in sh('ls', '-led', f'{d}/{x}').stdout for x in ('f', 'empty'))))
    s, d = D+'/a', V+'/s9a'; put(s+'/f/x', b'1', T0); sh('chmod', '+a', 'everyone deny add_file,delete_child', s+'/f'); a = run(s, d); sh('chmod', '-N', s+'/f'); put(s+'/f/x', b'22'); put(s+'/f/y'); sh('chmod', '+a', 'everyone deny add_file,delete_child', s+'/f'); b = run(s, d)
    return res + [(f'a folder closed by its list is still updated {a[0], b[0], b[1][-400:] if b[0] else rd(d+"/f/x")}', a[0] == b[0] == 0 and rd(d+'/f/x') == b'22' and there(d+'/f/y') and 'deny' in sh('ls', '-led', d+'/f').stdout)]
@case('S10')
def _(D):   # many threads under macOS's usual limit of 256 open files
    [put(f'{D}/s/f{i:04}', os.urandom(3000)) for i in range(900)]; q = lambda n: sh('/bin/sh', '-c', f'ulimit -Sn 256; exec "$0" "$@"', X, D+'/s', f'{V}/s10{n}', '-t', str(n), '-r', '0', timeout=60)
    a, b = q(300), run(D+'/s', D+'/d', '-t', '5000', t=20); return [('300 threads', a.returncode == 0 and len(os.listdir(V+'/s10300')) == 900), ('5000 run, no cap', b[0] == 0)]
@case('S11')
def _(D):   # a full disk stops the copy, without retrying every file
    if there(T+'/fill'): os.truncate(T+'/fill', 0)   # left full by C10
    [put(f'{D}/s/f{i:02}', os.urandom(3_000_000)) for i in range(30)]; t = time.time(); r = sh(X, D+'/s', T+'/s11', '-w', '3', '-r', '3', timeout=60); took = time.time() - t; shutil.rmtree(T+'/s11', ignore_errors=True)
    return [(f'stopped at once ({took:.0f} s)', r.returncode == 1 and took < 9 and 'Files not tried' in r.stdout and 'No space left' in r.stdout + r.stderr)]
@case('S12')
def _(D):   # a file written to while it's copied fails
    put(D+'/s/live', os.urandom(150_000_000)); stop = []
    def write():
        with open(D+'/s/live', 'r+b') as f:
            while not stop: f.seek(5); f.write(os.urandom(8)); f.flush(); time.sleep(.002)
    th = threading.Thread(target=write); th.start(); a = sh(X, D+'/s', V+'/s12', '-q', '-r', '0'); b = sh(X, D+'/s', V+'/s12b', '-q', '--verify', '-r', '0'); stop.append(1); th.join()
    left = [x for x in ('/s12', '/s12b') if there(V+x+'/live')]
    [shutil.rmtree(V+x, ignore_errors=True) for x in ('/s12', '/s12b')]
    return [('reported', all(r.returncode == 1 and 'the file changed while it was being copied' in r.stderr for r in (a, b))), ('no mixed copy left', not left)]
@case('S13')
def _(D):   # set-user-ID isn't copied by either way of copying; sparse files stay sparse
    put(D+'/s/tool', b'x', mode=0o755); os.chmod(D+'/s/tool', 0o4755); f = os.open(D+'/s/sparse', os.O_CREAT | os.O_RDWR); os.pwrite(f, b'start', 0); os.pwrite(f, b'mid', 50_000_000); os.ftruncate(f, 200_000_000); os.close(f)
    a = run(D+'/s', D+'/d'); b = run(D+'/s', V+'/s13', '--verify'); m = [os.stat(p+'/tool').st_mode & 0o7777 for p in (D+'/d', V+'/s13')]; st = os.stat(V+'/s13/sparse')
    return [('mode', a[0] == b[0] == 0 and m == [0o755]*2), ('sparse', st.st_size == 200_000_000 and st.st_blocks * 512 < 10_000_000 and sh('cmp', D+'/s/sparse', V+'/s13/sparse').returncode == 0)]
@case('S14')
def _(D):   # dates FAT and exFAT can't hold
    res = []
    for n, d in (('FAT', F+'/s14'), ('exFAT', E+'/s14'), ('HFS+', H+'/s14')):
        s = f'{D}/{n}'; [put(f'{s}/y{y}', b'1') or os.utime(f'{s}/y{y}', (T0, int((y - 1970) * 31556952))) for y in (1901, 1960, 1975, 1980, 2041, 2099, 2101, 2106, 2108, 2200)]; a = run(s, d); b = run(s, d); put(s+'/y1960', b'2') ; os.utime(s+'/y1960', (T0, T0)); c = run(s, d, '--exclude-older'); res.append((f'{n}: second run copies {copied(b[1])}', a[0] == b[0] == c[0] == 0 and copied(b[1]) == '0' and rd(d+'/y1960') == b'2'))
    return res
@case('S15')
def _(D):   # a dry run fails where the real run would
    put(D+'/s/a/x'); put(D+'/s/b'); put(D+'/s/c'); put(D+'/d/a', b'file'); put(D+'/d/b/in'); a = run(D+'/s', D+'/d', '--dry-run'); b = run(D+'/s', D+'/d'); put(D+'/ro/k'); os.chmod(D+'/ro', 0o555); c = run(D+'/s', D+'/ro', '--dry-run'); os.chmod(D+'/ro', 0o755); m = run(D+'/s', D+'/n', '--dry-run', '--move')
    put(D+'/s2/a/x'); [put(f'{D}/{q}/k{i}') for q in ('s2', 'd2') for i in range(5)]; put(D+'/d2/a'); e = run(D+'/s2', D+'/d2', '--mirror', '--dry-run'); return [('in the way', a[0] == b[0] == 1 and '1 file ' in re.search('Would copy: .*', a[1])[0]), ('read-only', c[0] == 1), ('mirror clears the way', e[0] == 0)]
@case('S16')
def _(D):   # names with line breaks and terminal codes; verbose into a file; -q -v; JSON
    put(D+'/s/evil\nERROR: fake\x1b[31m', b'1'); put(D+'/s/sub/same', b'1'); put(D+'/s/same', b'2'); a = run(D+'/s', D+'/d', '-v', '--log', D+'/log'); b = run(D+'/s', D+'/e', '-q', '-v'); lines = a[1] + rd(D+'/log').decode()
    J = lambda *o: [json.loads(l) for l in sh(X, *o, '--progress', 'json', '-r', '0').stdout.splitlines()]; j = J(D+'/s', D+'/f'); again = J(D+'/s', D+'/f'); dry = J(D+'/s', D+'/g', '--dry-run'); no = J(D+'/s', D+'/s')
    return [('one line each', not re.search(r'^ERROR: fake', lines, re.M) and '\x1b[31m' not in lines and '\r' not in a[1]), ('quiet wins', b[1] == ''), ('JSON summary, copying or not', [sum(e['event'] == 'summary' for e in x) for x in (j, again, dry)] == [1]*3)]
@case('S17')
def _(D):   # a speed limit under one byte and an empty log path stop the run
    put(D+'/s/a'); r = [run(D+'/s', D+'/d', *o)[0] for o in (('--bwlimit', '0.0001K'), ('--log', ''))]
    return [(f'refused {r}', r == [1, 1] and not there(D+'/d'))]
@case('S21')
def _(D):   # the command line wins over the config file
    put(D+'/s/a'); put(D+'/c', f'source: {D}/s\ndestination: {D}/d\nthreads: 0\nretry: -1\nwait: -1\nlog: {D}/config.log\n'.encode())
    r = sh(X, '--config', D+'/c', '-t', '2', '-r', '0', '-w', '0', '--log', D+'/line.log', timeout=30)
    return [('command line used', r.returncode == 0 and there(D+'/d/a') and there(D+'/line.log') and not there(D+'/config.log'))]
@case('S18')
def _(D):   # a move deletes what is already there, but never the destination's own file
    put(D+'/s/a', b'1', T0); put(D+'/d/a', b'1', T0); put(D+'/s/h', b'1', T0); os.link(D+'/s/h', D+'/d/h'); a = run(D+'/s', D+'/d', '--move')
    return [('moved', a[0] == 0 and not there(D+'/s/a') and rd(D+'/d/a') == b'1'), ('same file kept', there(D+'/s/h'))]
@case('S19')
def _(D):   # FAT tells most capitals apart; a private character is the one macOS stores for ":"
    s = C+'/s19'; put(s+'/\u0160um', b'1'); put(s+'/\u0161um', b'2'); a = run(s, F+'/s19'); t = C+'/s19b'; put(t+'/q:r', b'1'); put(t+'/q\uf022r', b'2'); b = run(t, H+'/s19b'); c = [run(t, x+'/s19b', '--move')[0] for x in (F, E)]
    return [('both copied', a[0] == 0 and len(os.listdir(F+'/s19')) == 2), ('HFS+ holds both', b[0] == 0 and len(os.listdir(H+'/s19b')) == 2), ('nothing lost', c == [3, 3] and {rd(p) for p in (t+'/q:r', t+'/q\uf022r')} == {b'1', b'2'})]
# The five picks
@case('D1')
def _(D):
    put(D+'/s/bad', b'1', None, 0); put(D+'/s/k'); put(D+'/d/k'); put(D+'/d/old'); r = run(D+'/s', D+'/d', '--mirror'); a = there(D+'/d/old'); os.chmod(D+'/s/bad', 0o644); q = run(D+'/s', D+'/d', '--mirror')
    return [('nothing deleted, and it says so', a and r[0] == 1 and 'Nothing was deleted because 1 item failed.' in r[1]), ('next clean run finishes', q[0] == 0 and not there(D+'/d/old'))]
@case('D2')
def _(D):
    [put(f'{D}/{q}/k{i}') for q in 'sd' for i in range(5)]; [put(D+'/d/'+n) for n in ('cache/a', 'x.tmp', '.h', 'gone/cache/a', 'old')]; r = run(D+'/s', D+'/d', '--mirror', '--exclude-dirs', 'cache', '--exclude-files', '*.tmp', '--skip-hidden')
    return [('left out names kept', all(there(D+'/d/'+n) for n in ('cache/a', 'x.tmp', '.h'))), ('the rest deleted', not there(D+'/d/old') and not there(D+'/d/gone') and r[0] == 0)]
@case('D3')
def _(D):
    put(D+'/s/k'); put(D+'/s/dir/f'); [os.symlink(t, f'{D}/s/{n}') for n, t in (('file', 'k'), ('folder', 'dir'), ('broken', 'nowhere'), ('up', '..'))]; os.makedirs(D+'/d'); res = []
    for d in (D+'/d', V+'/d3'):
        a = run(D+'/s', d); b = run(D+'/s', d, '--verify', '--mirror'); res.append(('links as links, once', [os.readlink(f'{d}/{n}') for n in ('file', 'folder', 'broken', 'up')] == ['k', 'dir', 'nowhere', '..'] and a[0] == b[0] == 0 and copied(b[1]) == '0'))
    os.unlink(D+'/s/file'); os.symlink('dir/f', D+'/s/file'); os.unlink(D+'/s/up'); r = run(D+'/s', D+'/d', '--mirror')
    return res + [('changed and removed links', r[0] == 0 and os.readlink(D+'/d/file') == 'dir/f' and not there(D+'/d/up') and there(D+'/s/dir/f'))]
@case('LINKS')
def _(D):
    res = []
    for o in ((), ('--mirror',), ('-t', '1')):
        d = f'{D}/d{len(res)}'; e = f'{D}/e{len(res)}'; put(e+'/f', b'other', T0); put(e+'/sub/g', b'same', T0); put(e+'/sub/more', b'other')
        [put(f'{q}/k{i}', b'1', T0) for q in (D+'/s', d) for i in range(4)]; put(D+'/s/x/f', b'mine'); put(D+'/s/x/sub/g', b'same', T0); os.makedirs(D+'/s/hollow', exist_ok=True)
        os.symlink(e, d+'/x'); os.symlink(e, d+'/hollow'); r = run(D+'/s', d, *o)
        outside = {p: rd(f'{e}/{p}') for p in ('f', 'sub/g', 'sub/more')} == {'f': b'other', 'sub/g': b'same', 'sub/more': b'other'}
        res.append((' '.join(o) or 'plain', r[0] == 0 and outside and not os.path.islink(d+'/x') and not os.path.islink(d+'/hollow') and rd(d+'/x/f') == b'mine' and rd(d+'/x/sub/g') == b'same' and not there(d+'/x/sub/more')))
    return res
@case('D4')
def _(D):
    put(D+'/s/p/q/f'); os.makedirs(D+'/s/empty'); [os.chmod(D+'/s/'+n, m) for n, m in (('p/q', 0o555), ('p', 0o700), ('empty', 0o750))]; [os.utime(D+'/s/'+n, (T0, T0)) for n in ('p/q', 'p', 'empty')]; a = run(D+'/s', V+'/d4')
    st = lambda d, n: (os.stat(f'{d}/{n}').st_mode & 0o777, os.stat(f'{d}/{n}').st_mtime); want = [(0o555, T0), (0o700, T0), (0o750, T0)]; ok = [st(V+'/d4', n) for n in ('p/q', 'p', 'empty')] == want
    os.chmod(D+'/s/p/q', 0o755); put(D+'/s/p/q/f', b'changed'); put(D+'/s/p/q/new/g'); os.chmod(D+'/s/p/q', 0o555); os.utime(D+'/s/p/q', (T0+9, T0+9)); b = run(D+'/s', V+'/d4', '--mirror'); ok2 = rd(V+'/d4/p/q/f') == b'changed' and there(V+'/d4/p/q/new/g') and st(V+'/d4', 'p/q') == (0o555, T0+9)
    os.chmod(D+'/s/p/q', 0o755); shutil.rmtree(D+'/s/p/q/new'); os.chmod(D+'/s/p/q', 0o555); c = run(D+'/s', V+'/d4', '--mirror', '--allow-mass-delete'); run(D+'/s', V+'/d4n', '--no-timestamps', '--no-permissions'); n = st(V+'/d4n', 'p')
    put(D+'/m/x/f'); os.utime(D+'/m/x', (T0, T0)); run(D+'/m', V+'/d4m', '--move')
    return [('dates and permissions', ok and a[0] == 0), ('read-only folder updated', ok2 and b[0] == 0), ('extra deleted in it', not there(V+'/d4/p/q/new') and c[0] == 0), ('options followed', n[0] == 0o755 and n[1] != T0), ('a move keeps the date', os.stat(V+'/d4m/x').st_mtime == T0)]
@case('D5')
def _(D):
    import pty, fcntl, struct, termios
    [put(f'{D}/s/file{i:02}') for i in range(60)]; pid, fd = pty.fork()
    if pid == 0: time.sleep(.3); os.execv(X, (X, D+'/s', V+'/d5'))
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 12, 100, 0, 0)); out = b''
    try:
        while (b := os.read(fd, 65536)): out += b
    except OSError: pass
    os.waitpid(pid, 0); ups = [int(n) for n in re.findall(rb'\x1b\[(\d+)A', out)]
    return [(f'frame at most 11 of 12 lines (was {max(ups or [0])})', ups and max(ups) <= 11), ('all copied', len(os.listdir(V+'/d5')) == 60)]

def attempt(c):
    name, f = c; D = f'{W}/{name}'; os.mkdir(D)
    try: return name, f(D)
    except Exception as e: return name, [(f'{type(e).__name__}: {e}'[:200], False)]
failed = []
try:
    V = image('APFS', 'vol', 700); C = image('Case-sensitive APFS', 'cs', 40); F = image('MS-DOS FAT32', 'fat', 60); T = image('HFS+', 'tiny', 12); H = image('HFS+', 'hfs', 12); E = image('ExFAT', 'exf', 40)
    chosen = [c for c in cases if not ONLY or c[0] in ONLY]
    # Memory, speed and terminal cases on their own; the others side by side
    alone = {'H3', 'M7', 'D5', 'S11', 'S12'}
    with cf.ThreadPoolExecutor(6) as pool: results = list(pool.map(attempt, [c for c in chosen if c[0] not in alone]))
    results += [attempt(c) for c in chosen if c[0] in alone]
    for name, checks in results:
        bad = [w for w, ok in checks if not ok]
        if bad: failed.append(name)
        print(f'{"FAIL" if bad else "ok  "} {name}: {"; ".join(bad or [w for w, _ in checks])}', flush=True)
finally:
    for m in mounts: sh('hdiutil', 'detach', '-force', m)
    sh('chflags', '-R', 'nouchg', W); sh('chmod', '-RN', W); sh('chmod', '-R', 'u+rwX', W); shutil.rmtree(W, ignore_errors=True)
print(f'{len(results) - len(failed)} of {len(results)} pass; test files removed: {not os.path.exists(W)}')
sys.exit(bool(failed))
