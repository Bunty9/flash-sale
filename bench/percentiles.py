#!/usr/bin/env python
"""Transaction count and latency percentiles (ms) from pgbench per-transaction logs."""
import glob, sys
lat = sorted(int(l.split()[2]) for f in glob.glob(sys.argv[1] + "*") for l in open(f))  # field 3 = microseconds
q = lambda p: lat[min(len(lat) - 1, int(p * len(lat)))] / 1000 if lat else 0
print("\t".join(f"{x:.3f}" for x in (len(lat), q(.50), q(.95), q(.99), q(.999), (lat[-1] if lat else 0) / 1000)))
