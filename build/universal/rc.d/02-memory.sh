# Memory settings (zigbox shell script). The Ubuntu kernel holds back about 270 MB on a 12 GB
# laptop, and "free" counts it as used. These keep a smaller cushion, about what the kernel
# picks by itself without huge pages.
# Free memory kept for emergencies: 16 MB (was 66 MB)
echo 16384 > /proc/sys/vm/min_free_kbytes
# Low memory kept for old devices: a quarter of the usual share
# (quoted: the kernel needs all five numbers in one write)
echo "1024 1024 32 0 0" > /proc/sys/vm/lowmem_reserve_ratio
# Freed memory each processor core may hoard for reuse
echo 2048 > /proc/sys/vm/percpu_pagelist_high_fraction
