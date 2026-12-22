#!/usr/bin/env python3
"""Put the cellular CommCenter job back into an iOS launchd.plist cache (pulled from the phone; sweet-root-tweaks.py
took it out). usage: addcell.py LAUNCHD.plist com.apple.CommCenter.plist OUT

The job keeps its _LimitLoadToDeviceTree = baseband: launchd starts it only with an image whose device tree has the
/baseband node (mkboot-mixed-dualboot.sh CELL=1), so older images run as before."""
import plistlib, sys

src, job, dst = sys.argv[1:4]
raw = open(src, 'rb').read()
d = plistlib.loads(raw)
j = plistlib.load(open(job, 'rb'))
assert j['Label'] == 'com.apple.CommCenter' and j.get('_LimitLoadToDeviceTree') == 'baseband'
j.pop('_PanicOnCrash', None)
d['LaunchDaemons']['/System/Library/LaunchDaemons/com.apple.CommCenter.plist'] = j
fmt = plistlib.FMT_BINARY if raw.startswith(b'bplist') else plistlib.FMT_XML
open(dst, 'wb').write(plistlib.dumps(d, fmt=fmt, sort_keys=False))
print('jobs', len(d['LaunchDaemons']))
