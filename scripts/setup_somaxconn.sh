#!/bin/bash
# One-time setup: raise the kernel's listen-queue cap and keep it raised
#
# The proxy listens with backlog 1024 (Defaults.server_backlog/0), but the
# kernel caps every listen queue at somaxconn: 128 by default on macOS. A
# burst above that is reset (:econnreset on connect, :closed on the first
# request), which fails the load test's Peak and Overload scenarios. See
# load_test/TUNING.md, "Listen Queue Cap (somaxconn)".
#
# `sysctl -w` needs root and lasts only until reboot, so this installs the
# setting where the system applies it at every boot:
#   macOS: a LaunchDaemon that runs sysctl at boot
#   Linux: a file in /etc/sysctl.d
# It asks for the sudo password once, here; scripts/start_server.sh then
# only checks the value. Safe to run again.
#
# Usage:
#   ./scripts/setup_somaxconn.sh             # install
#   ./scripts/setup_somaxconn.sh --uninstall # remove (the value resets at reboot)

set -euo pipefail

SOMAXCONN_TARGET=1024
LAUNCHD_LABEL=se.10e.alternera-proxy.somaxconn
LAUNCHD_PLIST=/Library/LaunchDaemons/$LAUNCHD_LABEL.plist
SYSCTL_CONF=/etc/sysctl.d/90-alternera-proxy-somaxconn.conf

case "$(uname -s)" in
    Darwin)
        if [ "${1:-}" = "--uninstall" ]; then
            sudo launchctl bootout system "$LAUNCHD_PLIST" 2>/dev/null || true
            sudo rm -f "$LAUNCHD_PLIST"
            echo "Removed $LAUNCHD_PLIST"
            exit 0
        fi

        sudo tee "$LAUNCHD_PLIST" >/dev/null <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LAUNCHD_LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/sbin/sysctl</string>
        <string>-w</string>
        <string>kern.ipc.somaxconn=$SOMAXCONN_TARGET</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
EOF
        sudo chown root:wheel "$LAUNCHD_PLIST"
        sudo chmod 644 "$LAUNCHD_PLIST"

        # Reload so a changed plist takes effect; RunAtLoad applies it now.
        sudo launchctl bootout system "$LAUNCHD_PLIST" 2>/dev/null || true
        sudo launchctl bootstrap system "$LAUNCHD_PLIST"
        SOMAXCONN_KEY=kern.ipc.somaxconn
        ;;
    Linux)
        if [ "${1:-}" = "--uninstall" ]; then
            sudo rm -f "$SYSCTL_CONF"
            echo "Removed $SYSCTL_CONF"
            exit 0
        fi

        # Modern kernels default to 4096; never lower it.
        CURRENT=$(sysctl -n net.core.somaxconn)
        if [ "$CURRENT" -ge "$SOMAXCONN_TARGET" ]; then
            echo "Nothing to do: net.core.somaxconn is already $CURRENT (>= $SOMAXCONN_TARGET)."
            exit 0
        fi

        echo "net.core.somaxconn = $SOMAXCONN_TARGET" | sudo tee "$SYSCTL_CONF" >/dev/null
        sudo sysctl -q -p "$SYSCTL_CONF"
        SOMAXCONN_KEY=net.core.somaxconn
        ;;
    *)
        echo "Unsupported OS: $(uname -s)"
        exit 1
        ;;
esac

# launchd runs the job asynchronously; give it a moment.
sleep 1
echo "Done: $SOMAXCONN_KEY = $(sysctl -n "$SOMAXCONN_KEY")."
echo "This setting will be applied automatically after every reboot."
echo "Restart the proxy server so it picks up the new limit."
