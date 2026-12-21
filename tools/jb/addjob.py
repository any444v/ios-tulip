#!/usr/bin/env python3
"""Add the com.tulip.jbinit job to an iOS launchd.plist cache (pulled from the phone) and point bluetoothd at the
kernel's Bluetooth socket. usage: addjob.py IN OUT"""
import plistlib, sys
src, dst = sys.argv[1], sys.argv[2]
raw = open(src, 'rb').read()
d = plistlib.loads(raw)
# launchd on iOS 16 runs only the jobs of the cache under /System/Library/LaunchDaemons (one under
# /Library/LaunchDaemons is never started); launchd_unsecure_cache=1 lets it read this edited cache.
key = '/System/Library/LaunchDaemons/com.tulip.jbinit.plist'
d['LaunchDaemons'][key] = {
    'Label': 'com.tulip.jbinit',
    'ProgramArguments': ['/var/jb/bin/sh', '/var/jb/usr/libexec/tulip-jbinit'],
    'RunAtLoad': True,
    'UserName': 'root',
    'AbandonProcessGroup': True,
}
# Without it bluetoothd wants the iPhone's Skywalk UART channel; the kernel (bt=1) has the plain one BlueTool uses.
bt = d['LaunchDaemons']['/System/Library/LaunchDaemons/com.apple.bluetoothd.plist']
bt.setdefault('EnvironmentVariables', {})['BT_HCI_TRANSPORT'] = 'H4BC:POSIX:com.apple.uart.bluetooth,3000000'
fmt = plistlib.FMT_BINARY if raw.startswith(b'bplist') else plistlib.FMT_XML
open(dst, 'wb').write(plistlib.dumps(d, fmt=fmt, sort_keys=False))
print('jobs', len(d['LaunchDaemons']), 'format', 'binary' if fmt == plistlib.FMT_BINARY else 'xml')
