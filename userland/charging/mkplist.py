#!/usr/bin/env python3
"""mkplist.py IN OUT: PreferencesUI's Settings.plist with the Battery page taken from TulipBattery.bundle (which loads Apple's)"""
import plistlib, sys
raw = open(sys.argv[1], 'rb').read()
d = plistlib.loads(raw)
page = [i for i in d['items'] if i.get('id') == 'BATTERY_USAGE']
assert len(page) == 1 and page[0]['bundle'] in ('BatteryUsageUI', 'TulipBattery')
page[0]['bundle'] = 'TulipBattery'
plistlib.dump(d, open(sys.argv[2], 'wb'), fmt=plistlib.FMT_BINARY if raw[:6] == b'bplist' else plistlib.FMT_XML)
