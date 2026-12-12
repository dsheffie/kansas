#!/bin/sh
# kansas_vnc.sh -- the X/VNC server kansas_arm --display draws on (Kodiak's kodiak_vnc.sh;
# henry's newport_vnc.sh owns :2, IRIX's desktop :1, Kodiak's :3).
#
#   kansas_arm (Control model) --Xlib, unix socket--> Xtightvnc :5 <--VNC 5905-- viewer
#
# X is local only (-nolisten tcp + a per-run MIT-MAGIC-COOKIE); VNC uses the
# board's VNC password file (make one with vncpasswd).  Run as root on the board.
#
# Usage:  ./kansas_vnc.sh start | stop | status
#   then: DISPLAY=:5 XAUTHORITY=/home/root/.kansasvnc.auth kansas_arm ... --mac ROM --display :5
set -u
DISP=5
VNCPORT=$((5900 + DISP))
GEOM=1280x1024                      # Control's largest mode; the Mac boots at 640x480
DEPTH=24                            # x_display.cc needs a 24-bit RGB888 visual
AUTHF=/home/root/.kansasvnc.auth
PIDF=/var/run/kansasvnc.pid
LOGF=/var/log/kansasvnc.log
PASSF=/home/root/.vnc/passwd

log() { echo "[kansas_vnc] $*"; }

running() {
	[ -f "$PIDF" ] && kill -0 "$(cat $PIDF)" 2>/dev/null \
		&& [ "$(readlink /proc/$(cat $PIDF)/exe)" = "$(command -v Xtightvnc)" ]
}

start() {
	if running; then
		log "already running (pid $(cat $PIDF))"
		return 0
	fi
	[ -f "$PASSF" ] || { log "FATAL: no VNC password file $PASSF (run vncpasswd)"; return 1; }
	cookie=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
	rm -f "$AUTHF"; touch "$AUTHF"; chmod 600 "$AUTHF"
	xauth -f "$AUTHF" add ":$DISP" MIT-MAGIC-COOKIE-1 "$cookie"
	log "starting Xtightvnc :$DISP ($GEOM x$DEPTH), VNC on 0.0.0.0:$VNCPORT"
	Xtightvnc ":$DISP" -desktop "Kansas" -geometry "$GEOM" -depth "$DEPTH" \
		-nolisten tcp -auth "$AUTHF" -rfbauth "$PASSF" -rfbport "$VNCPORT" -alwaysshared \
		> "$LOGF" 2>&1 &
	echo $! > "$PIDF"
	i=0
	while [ $i -lt 20 ]; do
		DISPLAY=":$DISP" XAUTHORITY="$AUTHF" xdpyinfo > /dev/null 2>&1 && break
		sleep 0.5; i=$((i + 1))
	done
	if ! DISPLAY=":$DISP" XAUTHORITY="$AUTHF" xdpyinfo > /dev/null 2>&1; then
		log "FATAL: X server not answering"
		tail -5 "$LOGF"
		return 1
	fi
	log "up (pid $(cat $PIDF)); run kansas_arm with DISPLAY=:$DISP XAUTHORITY=$AUTHF --display :$DISP"
}

stop() {
	if running; then
		p=$(cat "$PIDF")
		kill "$p"
		log "stopped Xtightvnc pid $p"
	else
		log "not running"
	fi
	rm -f "$PIDF"
}

status() {
	if running; then
		log "running pid $(cat $PIDF); VNC fpga.local:$VNCPORT, display :$DISP"
	else
		log "not running"
	fi
}

case "${1:-}" in
	start) start ;;
	stop) stop ;;
	status) status ;;
	*) echo "usage: $0 start|stop|status"; exit 1 ;;
esac
