#!/var/jb/bin/sh
# On the phone, as root: install.sh DIR (TulipBattery.bundle and lvcharge in DIR) | install.sh remove
# Puts the charger's settings on Settings > Battery > Battery Health & Charging and in force at every boot.
# Apple's files stay as they are but for one word in PreferencesUI's Settings.plist (the copy .tulip-orig is kept).
set -e
UI=/System/Library/PrivateFrameworks/PreferencesUI.framework/Settings.plist
PB=/System/Library/PreferenceBundles/TulipBattery.bundle
export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin
if [ "$1" = remove ]; then
	[ ! -f $UI.tulip-orig ] || cp -p $UI.tulip-orig $UI
	rm -rf $PB /var/jb/usr/libexec/lvcharge
	echo "removed"
	exit 0
fi
D=$1
mkdir -p $PB
cp $D/TulipBattery.bundle/Info.plist $PB/Info.plist
cp $D/TulipBattery.bundle/TulipBattery $PB/TulipBattery.new && mv -f $PB/TulipBattery.new $PB/TulipBattery
cp $D/lvcharge /var/jb/usr/libexec/lvcharge.new && mv -f /var/jb/usr/libexec/lvcharge.new /var/jb/usr/libexec/lvcharge
chmod 755 $PB $PB/TulipBattery /var/jb/usr/libexec/lvcharge
chmod 644 $PB/Info.plist
chown -R root:wheel $PB
if [ -f $D/Settings.plist ]; then
	[ -f $UI.tulip-orig ] || cp -p $UI $UI.tulip-orig
	cp $D/Settings.plist $UI.new
	chmod 644 $UI.new
	chown root:wheel $UI.new
	mv -f $UI.new $UI
fi
sync
echo "installed"
