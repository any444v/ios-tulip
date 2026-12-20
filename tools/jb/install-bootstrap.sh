#!/bin/bash
# Jailbreak the iOS root of tulip: the Procursus rootless bootstrap in /var/jb (apt, sshd), Sileo,
# TrollStore, and a launchd job that starts them at every boot (tools/jb/tulip-jbinit).
#
# Needs: a kernel with xnu 2018 (lv_fs) booted with lv_usb_mux=1; in DL (default out/jb-dl):
#   bootstrap-ssh-iphoneos-arm64.tar.zst  (apt.procurs.us/bootstraps/1900)
#   org.coolstar.sileo_*_iphoneos-arm64.deb, com.opa334.trollstorehelper_*_iphoneos-arm64.deb, TrollStore.tar
# Run from the xnu-tulip directory. Step 1 pushes files and needs a reboot (fastboot boot the same image);
# step 2 (after the reboot) installs Sileo and TrollStore over SSH:
#   install-bootstrap.sh push       then reboot
#   install-bootstrap.sh apps
set -euo pipefail
J=ios-tulip-fork/tools/jb
DL=${DL:-out/jb-dl}
W=${W:-out/jb-files}             # launchd.plist copies (Apple's file: never commit it)
K=${K:-out/jb-ssh}               # the SSH key for root and an ssh config (Host tulip, port 2222)
M(){ sudo python3 -I ios-tulip-fork/tools/lvmux_linux.py "$@"; }
mkdir -p "$W" "$K"

case "${1:-}" in
push)
	[ -f $K/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -C tulip-ios -f $K/id_ed25519
	if [ ! -f $K/config ]; then
		printf 'Host tulip\n  HostName 127.0.0.1\n  Port 2222\n  User root\n  IdentityFile %s\n  IdentitiesOnly yes\n  StrictHostKeyChecking accept-new\n  UserKnownHostsFile %s\n' \
			"$PWD/$K/id_ed25519" "$PWD/$K/known_hosts" > $K/config
	fi
	if [ ! -f $W/launchd.orig.plist ]; then
		M fs get /System/Library/xpc/launchd.plist /tmp/lvlaunchd.plist
		sudo cat /tmp/lvlaunchd.plist > $W/launchd.orig.plist
		sudo rm -f /tmp/lvlaunchd.plist
	fi
	python3 -I -c "import plistlib,sys; d=plistlib.load(open(sys.argv[1],'rb')); assert len(d['LaunchDaemons'])>400" $W/launchd.orig.plist
	M fs put $W/launchd.orig.plist /System/Library/xpc/launchd.plist.lv-orig -m 644 -o 0:80
	M fs tar $DL/bootstrap-ssh-iphoneos-arm64.tar.zst
	M fs put $J/tulip-jbinit /var/jb/usr/libexec/tulip-jbinit -m 755
	# root's home in the bootstrap is /var/jb/var/root
	M fs mkdir /var/jb/var/root -m 700
	M fs mkdir /var/jb/var/root/.ssh -m 700
	M fs put $K/id_ed25519.pub /var/jb/var/root/.ssh/authorized_keys -m 600
	M fs put /dev/null /var/jb/.tulip_uicache -m 644
	python3 -I $J/addjob.py $W/launchd.orig.plist $W/launchd.tulip.plist
	M fs put $W/launchd.tulip.plist /System/Library/xpc/launchd.plist -m 644 -o 0:80
	M fs sync
	echo "pushed: reboot the phone (fastboot boot the same image), then: $0 apps"
	;;
apps)
	pgrep -f 'lvmux_linux.py forward 2222:22' >/dev/null || { M forward 2222:22 >/dev/null 2>&1 & sleep 3; }
	S(){ ssh -F $K/config -o BatchMode=yes tulip "$@"; }
	tmp=$(mktemp -d)
	gzip -dc $DL/TrollStore.tar > $tmp/TrollStore.tar 2>/dev/null || cp $DL/TrollStore.tar $tmp/TrollStore.tar
	scp -q -F $K/config $DL/org.coolstar.sileo_*_iphoneos-arm64.deb $DL/com.opa334.trollstorehelper_*_iphoneos-arm64.deb \
		$tmp/TrollStore.tar tulip:/var/jb/var/root/
	rm -rf "$tmp"
	# Sileo fixes:
	# - it picks its tool paths (mv, rm, cp...) by jailbreak marker files; with none it uses the
	#   rootful /bin/mv and friends, which do not exist, so refreshed repo files never land
	# - its giveMeRoot checks the parent against the hardcoded /Applications/Sileo.app/Sileo
	# - CFNetwork downloads of a non-container mobile app go to /var/mobile/tmp: without it every
	#   download fails with "No such file or directory"
	S 'set -e
	   touch /var/jb/.procursus_strapped /var/jb/.installed_dopamine
	   mkdir -p /var/mobile/tmp /Applications/Sileo.app /var/jb/var/lib/apt/sileolists/partial
	   chown mobile:mobile /var/mobile/tmp; chmod 755 /var/mobile/tmp
	   chown -R mobile:mobile /var/jb/var/lib/apt/sileolists
	   ln -sf /var/jb/Applications/Sileo.app/Sileo /Applications/Sileo.app/Sileo'
	S 'set -e; cd /var/jb/var/root
	   dpkg -i org.coolstar.sileo_*_iphoneos-arm64.deb com.opa334.trollstorehelper_*_iphoneos-arm64.deb
	   mkdir -p ts; tar -xf TrollStore.tar -C ts
	   ts/TrollStore.app/trollstorehelper install-trollstore /var/jb/var/root/TrollStore.tar >/dev/null 2>&1
	   rm -rf ts *.deb TrollStore.tar
	   uicache -l | grep -iE "troll|sileo"'
	# The bootstrap ships libkrw0 without a libkrw0-plugin provider, which leaves apt broken
	# ("unmet dependencies") and blocks every install; libkrw0-tfp0 provides it (needs Wi-Fi)
	S 'export PATH=/var/jb/usr/bin:/var/jb/usr/sbin:$PATH
	   apt-get update -qq && apt-get install -y -qq libkrw0-tfp0 && apt-get check' ||
		echo "apt: libkrw0-tfp0 not installed, run apt-get install libkrw0-tfp0 on the phone"
	;;
*)
	sed -n '2,13p' "$0"; exit 1;;
esac
