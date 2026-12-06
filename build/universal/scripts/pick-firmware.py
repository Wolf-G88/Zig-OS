# Copy the firmware the universal ISO bundles (Wi-Fi, Bluetooth, Intel graphics, audio, Ethernet)
# from an extracted linux-firmware tree. Everything else is fetched online by the Drivers panel.
import os, re, shutil, sys
src, dst = sys.argv[1], sys.argv[2]
keep_dirs = ['rtw88','rtw89','rtlwifi','rtl_bt','rtl_nic','realtek','brcm','cypress','qca','ath9k_htc','ath3k','ath6k',
  'ath10k/QCA6174','ath10k/QCA9377','ath10k/QCA988X','ath10k/QCA9887','ath10k/QCA9888',
  'ath11k/QCA6390','ath11k/WCN6855','ath11k/QCA2066','ath11k/QCA6698AQ','ath12k/WCN7850',
  'i915','xe','intel/sof','intel/sof-tplg','radeon','mrvl/prestera__skip']
keep_files_re = [r'^regulatory\.db', r'^ar3k/', r'^ath3k', r'^htc_', r'^mt7', r'^rt2', r'^rt3', r'^rt7', r'^intel/ibt-',
  r'^mediatek/(BT_|WIFI_|mt7[0-9]{3}[a-z_]*\.bin|mt7925/|mt7920|mt7921|mt7922)', r'^mediatek/mt76', r'^iwlwifi-', r'^intel/iwlwifi/']
drop_re = [r'^mediatek/mt79(15|16|96|81|86)', r'^mediatek/mt7622', r'^mediatek/mt8']
def wanted(rel):
    if any(re.match(p, rel) for p in drop_re): return False
    if any(rel == d or rel.startswith(d + '/') for d in keep_dirs): return True
    return any(re.match(p, rel) for p in keep_files_re)
files = []
for root, ds, fs in os.walk(src):
    for f in fs:
        rel = os.path.relpath(os.path.join(root, f), src)
        if wanted(rel): files.append(rel)
# iwlwifi: keep only the newest API version of each chip's ucode
best = {}
for rel in files:
    m = re.match(r'(.*iwlwifi-[^/]*?)-(\d+)\.ucode', rel)
    if m:
        k = m.group(1)
        if k not in best or int(m.group(2)) > best[k][0]: best[k] = (int(m.group(2)), rel)
keep_iwl = {v[1] for v in best.values()}
n = 0
for rel in files:
    if re.search(r'iwlwifi-.*-\d+\.ucode', rel) and rel not in keep_iwl: continue
    s, d = os.path.join(src, rel), os.path.join(dst, rel)
    os.makedirs(os.path.dirname(d), exist_ok=True)
    if os.path.islink(s):
        os.symlink(os.readlink(s), d)
    else:
        shutil.copy2(s, d); n += 1
# drop dangling links (targets we did not keep)
for root, ds, fs in os.walk(dst):
    for f in fs:
        p = os.path.join(root, f)
        if os.path.islink(p) and not os.path.exists(p): os.unlink(p)
print('files', n)
