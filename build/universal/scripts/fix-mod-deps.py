"""Add back every module that a kept module depends on (pruning dropped e.g. rc-core, needed by cec -> i915)."""
import os, shutil, sys
src, dst = sys.argv[1], sys.argv[2]   # full module tree (kx), pruned tree (mods)
dep = {}
for line in open(sys.argv[3] if len(sys.argv) > 3 else os.path.join(src, 'modules.dep')):
    k, _, v = line.partition(':'); dep[k.strip()] = v.split()
norm = lambda p: p[:-4] if p.endswith('.zst') else p
have = set()
for root, _, files in os.walk(os.path.join(dst, 'kernel')):
    for f in files:
        have.add(norm(os.path.relpath(os.path.join(root, f), dst)))
added = 0
changed = True
while changed:
    changed = False
    for k, deps in dep.items():
        if norm(k) not in have: continue
        for d in deps:
            if norm(d) in have: continue
            s = os.path.join(src, d); t = os.path.join(dst, d)
            os.makedirs(os.path.dirname(t), exist_ok=True); shutil.copy2(s, t)
            have.add(norm(d)); added += 1; changed = True; print('added', d)
print(added, 'modules added')
