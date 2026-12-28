# Memory settings (zigbox shell script). The Ubuntu kernel holds back about 270 MB on a 12 GB
# laptop, and "free" counts it as used. These keep a much smaller cushion.
# Free memory kept for emergencies: 8 MB (was 66 MB), or 16 MB on PCs with more than 16 GB,
# which tend to have faster networks and disks
echo 8192 > /proc/sys/vm/min_free_kbytes
/usr/bin/awk '/^MemTotal/ && $2 > 17000000 { big = 1 } END { exit !big }' /proc/meminfo && echo 16384 > /proc/sys/vm/min_free_kbytes
# Extra free memory the kernel makes ahead of need: 0.01% of the total (was 0.1%)
echo 1 > /proc/sys/vm/watermark_scale_factor
# Low memory kept for old devices: 1/32 of the usual share
# (quoted: the kernel needs all five numbers in one write)
echo "8192 8192 32 0 0" > /proc/sys/vm/lowmem_reserve_ratio
# Freed memory each processor core may hoard for reuse
echo 2048 > /proc/sys/vm/percpu_pagelist_high_fraction
