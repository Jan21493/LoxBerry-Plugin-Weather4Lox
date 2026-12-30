#!/bin/bash

pluginname=weather4lox

PATH="/sbin:/bin:/usr/sbin:/usr/bin:$LBHOMEDIR/bin:$LBHOMEDIR/sbin"

# Load LoxBerry environment variables correctly
set -a
. /etc/environment
set +a

# Root operations: everything that needs root goes through one fixed helper,
# installed root-owned by postroot.sh; sudoers allows only that program.
# This script itself must run unprivileged ("loxberry"); root callers (daemon,
# uninstall) start it via runuser because this file is writable by loxberry.
W4L_ROOT_BIN="$LBHOMEDIR/sbin/plugins/$pluginname/w4l-root"
# Output goes to the log. A failing call is logged as error and counted, so the
# script can no longer report "enabled"/"disabled" after a refused root action.
W4L_ERRORS=0
function W4L_ROOT {
    local rc
    if [ "$(id -u)" -eq 0 ]; then
        "$W4L_ROOT_BIN" "$@" 2>&1 | PIPE_TO_LOG
    else
        sudo -n "$W4L_ROOT_BIN" "$@" 2>&1 | PIPE_TO_LOG
    fi
    rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ]; then
        LOGERR "Root helper action '$1' failed with exit code $rc (see lines above)."
        W4L_ERRORS=$((W4L_ERRORS + 1))
    fi
    return "$rc"
}

# ── Verbose option for logging to standard output ───────────────────────────────────────────
# Argument parsing for the --verbose switch (before log start)
# LoxBerry Bashlib reacts to the set ENVIRONMENT="terminal" to display output directly on the shell
VERBOSE=0
ACTION=""
# What to do with dnsmasq on "disable": keep, remove or auto (see below)
DNSMASQ_ON_DISABLE=auto

for arg in "$@"; do
    case $arg in
        --verbose)
            VERBOSE=1
            # These variables force LoxBerry's LOGSTART to mirror output to the console
            export STDERR=1
            export ADDTIME=1
            shift
            ;;
        --keep-dnsmasq)
            DNSMASQ_ON_DISABLE=keep
            shift
            ;;
        --remove-dnsmasq)
            DNSMASQ_ON_DISABLE=remove
            shift
            ;;
        enable|disable|dnsmasq-entries)
            ACTION=$arg
            shift
            ;;
    esac
done

# The configuration file exists only while the emulator is enabled.
DNSMASQ_CONF="/etc/dnsmasq.d/$pluginname.conf"

# Prints all dnsmasq settings that do not belong to Weather4Lox, e.g. for DNS or
# DHCP. If there are any, dnsmasq is used for something else as well. A file that
# cannot be read is listed too, so dnsmasq is kept in case of doubt.
function DNSMASQ_ENTRIES {
    local file
    for file in /etc/dnsmasq.conf /etc/dnsmasq.d/*; do
        case "$file" in
            "$DNSMASQ_CONF"|*.dpkg-dist|*.dpkg-old|*.dpkg-new|*~|*'#') continue ;;
        esac
        [ -f "$file" ] || continue
        if [ -r "$file" ]; then
            sed -n -e '/^[[:space:]]*$/d' -e '/^[[:space:]]*#/d' -e "s|^[[:space:]]*|$file: |p" "$file"
        else
            echo "$file: ?"
        fi
    done
}

# Used by the settings page, does not write a log
if [ "$ACTION" = dnsmasq-entries ]; then
    DNSMASQ_ENTRIES
    exit 0
fi

# ── LoxBerry Logging setup ────────────────────────────────────────────────────
. $LBHOMEDIR/libs/bashlib/loxberry_log.sh

# OWN HELPER FUNCTION: Processes pipe output line by line for LoxBerry's WRITE
# Behaves like PIPE_TO_LOG but uses the existing WRITE function
function PIPE_TO_LOG {
    loadvariables
    while IFS= read -r line; do
        if [ -n "$pADDTIME" ]; then CURRTIME=$(date +"%H:%M:%S "); else CURRTIME=""; fi
        WRITE "$CURRTIME$line"
    done
}

PACKAGE=$pluginname
NAME="Emulator"
LOGDIR=$LBPLOG/$pluginname

# Reuse the Perl rotation helper while keeping the Bash logging functions.
# The emulator always uses a daily file, including verbose/debug runs.
LOG_BRIDGE="$(dirname "$0")/weather4lox_log_bridge.pl"
if ! LOG_SESSION=$(perl "$LOG_BRIDGE" start "$LOGDIR" "Loxone weather cloud emulator actions (request/enable/disable/status)" "$VERBOSE"); then
    echo "Cannot initialize cloud emulator log" >&2
    exit 1
fi

IFS=$'\t' read -r LOGFILE LOGLEVEL DBKEY STATUS VERSION <<< "$LOG_SESSION"
LOGS=1
ACTIVELOG=1
ARRLOGS["1.name"]=$NAME
ARRLOGS["1.package"]=$PACKAGE
ARRLOGS["1.logdir"]=$LOGDIR
ARRLOGS["1.append"]=1
ARRLOGS["1.filename"]=$LOGFILE
ARRLOGS["1.loglevel"]=$LOGLEVEL
ARRLOGS["1.dbkey"]=$DBKEY
ARRLOGS["1.status"]=$STATUS
ARRLOGS["1.fileid"]=200
ARRLOGS["1.addtime"]=1
if [ "$VERBOSE" -eq 1 ]; then ARRLOGS["1.stderr"]=1; fi
exec 200>>"$LOGFILE" || exit 1

# Persist the session status without closing the daily log on every invocation.
function FINISH_LOG {
    local result=$?
    LOGOK "END OF: $0. We are done. Good bye."
    if ! perl "$LOG_BRIDGE" status "$LOGFILE" "${ARRLOGS["1.status"]}"; then
        echo "Cannot save cloud emulator log status" >&2
        result=1
    fi
    trap - EXIT
    exit "$result"
}
trap FINISH_LOG EXIT

LOGOK "-------------------- START OF: $0, Version $VERSION --------------------"
LOGINF "Cloud Emulator $ACTION started ..."

LOGDEB "Log file for this session: $LOGFILE, setting ownership to loxberry:loxberry"
chown loxberry:loxberry "$LOGFILE" 2>&1 | PIPE_TO_LOG
# ─────────────────────────────────────────────────────────────────────────────

LOGOK "Loxone weather cloud emulator script started ..."

# Check for WLAN adapter
#CHECKWLAN=`ifconfig | grep -c -i wlan0`
#if [ $CHECKWLAN -eq 1 ]; then
#	echo "Found configured WLAN adapter."
#	OWNIP=`ip addr show wlan0 | grep "inet\b" | awk '{print $2}' | cut -d/ -f1`
#	PING=`ping -c1 $OWNIP`
#	if [ $? -ne 0 ]; then
#		echo "Something is wrong with wlan0. Fallback to eth0."
#		OWNIP=`ip addr show eth0 | grep "inet\b" | awk '{print $2}' | cut -d/ -f1`
#	fi
#else
#	OWNIP=`ip addr show eth0 | grep "inet\b" | awk '{print $2}' | cut -d/ -f1`
#fi

# Check if we figured out an IP
# stdout is the address only; warnings on stderr (e.g. locale) go to the log and
# must not end up in OWNIP, otherwise the root helper rejects the address.
OWNIP_STDERR=$(mktemp)
OWNIP=$(perl $LBHOMEDIR/bin/plugins/$pluginname/ownip.pl 2>"$OWNIP_STDERR")
if [ -s "$OWNIP_STDERR" ]; then
    LOGWARN "ownip.pl printed warnings:"
    PIPE_TO_LOG < "$OWNIP_STDERR"
fi
rm -f "$OWNIP_STDERR"
if [ -z "$OWNIP" ]; then
    LOGERR "Cannot figure out a valid IP address. Giving up."
    LOGERR "Cloud Emulator failed"
    exit 1
fi
if ! [[ $OWNIP =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    LOGERR "ownip.pl did not return a plain IPv4 address: '$OWNIP'. Giving up."
    LOGERR "Cloud Emulator failed"
    exit 1
fi
LOGDEB "Own IP address of Loxberry: $OWNIP"

# Check if own IP is reachable
ping -c1 $OWNIP 2>&1 | PIPE_TO_LOG
if [ "${PIPESTATUS[0]}" -ne 0 ]; then
    LOGERR "Cannot reach my own IP address $OWNIP. Giving up."
    LOGERR "Cloud Emulator failed"
    exit 1
fi

# Check for DNSMasq Plugin
CHECKDNSMASQ=$(grep -c '"title" : "DNSmasq"' "$LBSDATA/plugindatabase.json")

# Enable DNSMasq Config
case "$ACTION" in

  enable)
    if [ $CHECKDNSMASQ -ge 1 ]; then
        LOGINF "Found installed DNSMasq Plugin. Will add changes to existing DNSMasq configuration."
        LOGDEB "  address=/weather.loxone.com/$OWNIP will be added to /etc/dnsmasq.d/$pluginname.conf"
        LOGDEB "  address=/weather-beta.loxone.com/$OWNIP will be added to /etc/dnsmasq.d/$pluginname.conf"
        LOGINF "Redirecting weather.loxone.com to $OWNIP."

        W4L_ROOT dnsmasq-conf-plugin "$OWNIP"
        LOGINF "Restarting dnsmasq service"
        W4L_ROOT dnsmasq-restart
    else
        LOGINF "No DNSMasq Plugin found. Will set up standalone dnsmasq for Weather4Lox Cloud Emulator and manage its lifecycle."
        LOGINF "Installing and enabling DNSMasq, add configuration for Weather4Lox, and set upstream DNS servers."

        # 1. Install dnsmasq if not present
        if ! command -v dnsmasq > /dev/null 2>&1; then
            LOGINF "Installing dnsmasq for Cloud Emulator (this takes a moment)..."
            # Recommended before apt-get install
            W4L_ROOT dnsmasq-install
        fi
        
        # 2. enable and start dnsmasq in any case, even if it was already installed, to apply new configuration
        LOGDEB "Enable dnsmasq and stop it temporarily."
        # stop before configuring to avoid potential issues with dnsmasq running with incomplete config during setup
        W4L_ROOT dnsmasq-enable-stop

        # 3. Configure dnsmasq
        LOGDEB "Redirecting weather.loxone.com to $OWNIP."
        W4L_ROOT dnsmasq-conf-standalone "$OWNIP"
        LOGDEB "Adding Cloudflare DNS servers (1.1.1.1 and 1.0.0.1) to DNSmasq config"
        LOGINF "Restarting dnsmasq service"
        W4L_ROOT dnsmasq-restart

        # ── Check status of DNSMasq service and log details ─────────────────
        if systemctl is-active --quiet dnsmasq; then
            # If active, get the PID and the uptime
            DNSMASQ_PID=$(systemctl show -p MainPID --value dnsmasq)
            DNSMASQ_ACTIVE_SINCE=$(systemctl show -p ActiveEnterTimestamp --value dnsmasq)
            
            LOGOK "DNSMasq service status: ACTIVE (Running successfully with PID $DNSMASQ_PID since $DNSMASQ_ACTIVE_SINCE)."
        else
            # If inactive or faulty, get the exact reason (SubState)
            DNSMASQ_SUBSTATE=$(systemctl show -p SubState --value dnsmasq)
            
            LOGWARN "DNSMasq service status: NOT RUNNING (Current substate: '$DNSMASQ_SUBSTATE'). Please check systemctl status dnsmasq."
        fi
    fi
    # Enable Apache Config
    LOGINF "Enabling Apache2 Configuration for Weather4Lox"
    W4L_ROOT apache-site-enable
    LOGDEB "Reloading Apache2 to apply changes"
    W4L_ROOT apache-reload
    
    # ── Check status of Apache2 service and log details ─────────────────
    if systemctl is-active --quiet apache2; then
        # If active, get the PID and the uptime
        APACHE_PID=$(systemctl show -p MainPID --value apache2)
        APACHE_ACTIVE_SINCE=$(systemctl show -p ActiveEnterTimestamp --value apache2)
        
        LOGOK "Apache2 Webserver status: ACTIVE (Running successfully with PID $APACHE_PID since $APACHE_ACTIVE_SINCE)."
    else
        # If inactive or faulty, get the exact reason (SubState)
        APACHE_SUBSTATE=$(systemctl show -p SubState --value apache2)
        
        LOGWARN "Apache2 Webserver status: NOT RUNNING (Current substate: '$APACHE_SUBSTATE'). Please check systemctl status apache2."
    fi

    # Check if public FQDN is reachable
    ping -c1 www.google.com 2>&1 | PIPE_TO_LOG
    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        LOGERR "Cannot reach www.google.com. This might indicate a serious network issue."
    else
        LOGOK "Public FQDN is reachable, so DNS name resolution is working."
    fi

    if [ "$W4L_ERRORS" -gt 0 ]; then
        LOGERR "Loxone Cloud emulator script finished with $W4L_ERRORS failed root action(s) - emulator may not be enabled correctly."
        exit 1
    fi
    LOGOK "Loxone Cloud emulator script finished - emulator is enabled."
    exit 0
  ;;

  disable)
    # Without a decision of the user (e.g. when the plugin is uninstalled), dnsmasq
    # is only removed if nothing else is configured.
    if [ "$DNSMASQ_ON_DISABLE" = auto ]; then
        DNSMASQ_OTHER=$(DNSMASQ_ENTRIES)
        if [ -n "$DNSMASQ_OTHER" ]; then DNSMASQ_ON_DISABLE=keep; else DNSMASQ_ON_DISABLE=remove; fi
    fi
    # Disable DNSMasq Config
    if [ $CHECKDNSMASQ -ge 1 ]; then
        LOGINF "Found installed DNSMasq Plugin. Will only remove Weather4Lox specific entries:"
        LOGINF "  removing /etc/dnsmasq.d/$pluginname.conf"

        W4L_ROOT dnsmasq-conf-remove
        LOGINF "Restarting dnsmasq service"
        W4L_ROOT dnsmasq-restart
    elif [ ! -e "$DNSMASQ_CONF" ]; then
        LOGINF "The emulator was not enabled ($DNSMASQ_CONF does not exist). Leaving dnsmasq unchanged."
    elif [ "$DNSMASQ_ON_DISABLE" = keep ]; then
        LOGWARN "The dnsmasq service is kept. Only $DNSMASQ_CONF is removed."
        # Also for the log of the uninstallation, the logs of the plugin are deleted then
        echo "<WARNING> The dnsmasq service is kept. If you do not need it any more, remove it with: apt-get purge dnsmasq dnsmasq-base"
        if [ -n "$DNSMASQ_OTHER" ]; then
            LOGINF "It has settings that do not belong to Weather4Lox:"
            PIPE_TO_LOG <<< "$DNSMASQ_OTHER"
        fi
        LOGINF "If you do not need it any more, remove it with: apt-get purge dnsmasq dnsmasq-base"
        W4L_ROOT dnsmasq-conf-remove
        LOGINF "Restarting dnsmasq service"
        W4L_ROOT dnsmasq-restart
    else
        LOGINF "No DNSMasq Plugin found. Removing standalone dnsmasq for Weather4Lox."
        LOGINF "This includes removing the Weather4Lox configuration and restoring any previous DNS settings."

        # 1. Remove weather4lox dnsmasq config
        LOGDEB "Step 1: Removing /etc/dnsmasq.d/$pluginname.conf"
        W4L_ROOT dnsmasq-conf-remove

        # 2. Stop dnsmasq service
        LOGDEB "Step 2: Stopping dnsmasq service"
        W4L_ROOT dnsmasq-stop

        # 2a. Logging off dnsmasq from resolvconf 
        if command -v resolvconf >/dev/null 2>&1; then
            LOGDEB "Step 2a: resolvconf used - unregistering dnsmasq from resolvconf"
            W4L_ROOT resolvconf-unregister
        fi

        # 3. Deinstalling dnsmasq packages
        LOGDEB "Step 3: Purging dnsmasq packages"
        W4L_ROOT dnsmasq-purge

        # 4. Generate /etc/resolv.conf from configured upstream DNS servers in resolvconf if available,
        #    to restore original DNS configuration before dnsmasq was installed
        if command -v resolvconf >/dev/null 2>&1; then
            LOGDEB "Step 4: resolvconf used - updating resolv.conf"
            W4L_ROOT resolvconf-update
        fi
    fi
    # Disable Apache Config
    LOGINF "Disabling Apache2 Configuration for Weather4Lox"
    W4L_ROOT apache-site-disable
    LOGDEB "Reloading Apache2 to apply changes"
    W4L_ROOT apache-reload

    # ── Check status of Apache2 service and log details ─────────────────
    if systemctl is-active --quiet apache2; then
        # If active, get the PID and the uptime
        APACHE_PID=$(systemctl show -p MainPID --value apache2)
        APACHE_ACTIVE_SINCE=$(systemctl show -p ActiveEnterTimestamp --value apache2)
        
        LOGOK "Apache2 Webserver status: ACTIVE (Running successfully with PID $APACHE_PID since $APACHE_ACTIVE_SINCE)."
    else
        # If inactive or faulty, get the exact reason (SubState)
        APACHE_SUBSTATE=$(systemctl show -p SubState --value apache2)
        
        LOGWARN "Apache2 Webserver status: NOT RUNNING (Current substate: '$APACHE_SUBSTATE'). Please check systemctl status apache2."
    fi

    # Check if public FQDN is reachable
    ping -c1 www.google.com 2>&1 | PIPE_TO_LOG
    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        LOGERR "Cannot reach www.google.com. This might indicate a serious network issue."
    else
        LOGOK "Public FQDN is reachable, so DNS name resolution is working."
    fi

    if [ "$W4L_ERRORS" -gt 0 ]; then
        LOGERR "Loxone Cloud emulator script finished with $W4L_ERRORS failed root action(s) - emulator may not be disabled correctly."
        exit 1
    fi
    LOGOK "Loxone Cloud emulator script finished - emulator is disabled."
    exit 0
  ;;

  *)
    LOGERR "Usage: $0 [enable|disable [--keep-dnsmasq|--remove-dnsmasq]|dnsmasq-entries] [--verbose]"
    exit 3
  ;;

esac