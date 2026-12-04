#if os(macOS)
import Foundation

/// Shell scripts for `/bin/sh` (dash, bash, busybox). No bashisms.
/// Every value in a script went through `RemoteSafe`.
enum RemoteScripts {
    /// Shell function. `alive PID PATTERN`: PID runs and its command line contains PATTERN.
    /// A PID can be reused, so the command line is part of the test.
    static let aliveFunction = #"""
    alive() {
      p=$1
      case "$p" in ''|*[!0-9]*) return 1;; esac
      kill -0 "$p" 2>/dev/null || return 1
      c=""
      if [ -r "/proc/$p/cmdline" ]; then c=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null); fi
      if [ -z "$c" ]; then c=$(ps -o command= -p "$p" 2>/dev/null); fi
      case "$c" in *"$2"*) return 0;; esac
      return 1
    }
    """#

    /// `pingGroupRangeFile` is for the tests only.
    static func detect(bases: String, pingGroupRangeFile: String = "/proc/sys/net/ipv4/ping_group_range") -> String {
        #"""
        umask 077
        os=$(uname -s)
        echo "os=$os"
        echo "osVersion=$(uname -r)"
        echo "cpu=$(uname -m)"
        echo "user=$(id -un 2>/dev/null)"
        icmp=0
        range=""
        if [ "$os" = Linux ]; then
          if [ -r \#(pingGroupRangeFile) ]; then
            # Not "read": dash reads one byte at a time, and this file then gives only the first number.
            set -- $(cat \#(pingGroupRangeFile)); lo=$1; hi=$2
            range="$lo $hi"
            for g in $(id -G); do
              if [ "$g" -ge "$lo" ] && [ "$g" -le "$hi" ]; then icmp=1; fi
            done
          fi
        else
          icmp=1
        fi
        echo "icmp=$icmp"
        echo "pingGroupRange=$range"
        cap=0
        if [ -r /proc/self/status ]; then
          c=$(sed -n 's/^CapEff:[[:space:]]*//p' /proc/self/status)
          if [ -n "$c" ]; then cap=$(( (0x$c / 8192) % 2 )); fi
        fi
        echo "capNetRaw=$cap"
        tools=""
        for t in gunzip head sha256sum shasum mktemp; do
          if command -v "$t" >/dev/null 2>&1; then tools="$tools $t"; fi
        done
        echo "tools=$tools"
        base=""
        for b in \#(bases); do
          mkdir -p "$b" 2>/dev/null || continue
          t="$b/.hoptrace-probe-$$"
          rm -f "$t"
          if ( printf '#!/bin/sh\nexit 0\n' > "$t" ) 2>/dev/null && chmod +x "$t" 2>/dev/null && "$t" >/dev/null 2>&1; then
            rm -f "$t"
            base="$b"
            break
          fi
          rm -f "$t"
        done
        echo "baseDir=$base"
        """#
    }

    static func prepare(base: String) -> String {
        #"""
        umask 077
        d=$(mktemp -d \#(base)/hoptrace-XXXXXX) || { echo "error=mktemp failed"; exit 1; }
        echo "dir=$d"
        """#
    }

    static func finalize(dir: String, size: Int, sha256: String, runID: String, owner: String, ttl: Int) -> String {
        #"""
        umask 077
        d=\#(dir)
        n=$(wc -c < "$d/agent.gz" 2>/dev/null | tr -d ' ')
        if [ "$n" != "\#(size)" ]; then echo "error=integrity: size is $n, expected \#(size)"; exit 1; fi
        gunzip -c "$d/agent.gz" > "$d/hoptrace-agent" || { echo "error=gunzip failed"; exit 1; }
        chmod 700 "$d/hoptrace-agent" || { echo "error=chmod failed"; exit 1; }
        rm -f "$d/agent.gz"
        h=""
        if command -v sha256sum >/dev/null 2>&1; then
          h=$(sha256sum "$d/hoptrace-agent" | cut -d' ' -f1)
        elif command -v shasum >/dev/null 2>&1; then
          h=$(shasum -a 256 "$d/hoptrace-agent" | cut -d' ' -f1)
        fi
        if [ -n "$h" ] && [ "$h" != "\#(sha256)" ]; then
          rm -f "$d/hoptrace-agent"
          echo "error=integrity: SHA-256 is $h, expected \#(sha256)"
          exit 1
        fi
        now=$(date +%s)
        printf '{"runID":"%s","owner":"%s","expires":%s}\n' "\#(runID)" "\#(owner)" $((now + \#(ttl))) > "$d/run.json"
        echo "ok=1"
        echo "hashed=${h:+1}"
        """#
    }

    static func cleanup(dir: String, runID: String) -> String {
        aliveFunction + "\n" + #"""
        d=\#(dir)
        case "$d" in /*/hoptrace-?*) ;; *) echo "error=bad directory"; exit 1;; esac
        res=none
        if [ -f "$d/agent.pid" ]; then
          pid=$(cat "$d/agent.pid" 2>/dev/null)
          res=notRunning
          if alive "$pid" "\#(runID)"; then
            kill -TERM "$pid" 2>/dev/null
            res=terminated
            i=0
            while [ "$i" -lt 10 ] && alive "$pid" "\#(runID)"; do sleep 0.2; i=$((i + 1)); done
            if alive "$pid" "\#(runID)"; then kill -KILL "$pid" 2>/dev/null; res=killed; sleep 0.2; fi
          fi
        fi
        # No agent.pid yet (the agent starts slowly) or a second process: find the
        # processes by the run id in the command line. Read a snapshot with shell
        # built-ins only, so that this script does not find itself.
        others=""
        if [ -d /proc/self ]; then
          for c in /proc/[0-9]*/cmdline; do
            p=${c#/proc/}; p=${p%/cmdline}
            [ "$p" = "$$" ] && continue
            case "$(tr '\0' ' ' < "$c" 2>/dev/null)" in *"--run-id \#(runID) "*) others="$others $p";; esac
          done
        else
          snap=$(ps -axo pid=,command= 2>/dev/null)
          while read -r p c; do
            [ "$p" = "$$" ] && continue
            case "$c " in *"--run-id \#(runID) "*) others="$others $p";; esac
          done <<EOF
        $snap
        EOF
        fi
        if [ -n "$others" ]; then
          kill -TERM $others 2>/dev/null
          [ "$res" = killed ] || res=terminated
          i=0
          while [ "$i" -lt 10 ]; do
            left=""
            for p in $others; do kill -0 "$p" 2>/dev/null && left="$left $p"; done
            [ -z "$left" ] && break
            sleep 0.2; i=$((i + 1))
          done
          if [ -n "$left" ]; then kill -KILL $left 2>/dev/null; res=killed; fi
        fi
        rm -rf "$d"
        if [ -e "$d" ]; then echo "removed=0"; else echo "removed=1"; fi
        echo "process=$res"
        """#
    }

    static func sweep(bases: String) -> String {
        aliveFunction + "\n" + #"""
        now=$(date +%s)
        kept=0
        for b in \#(bases); do
          for d in "$b"/hoptrace-?*; do
            [ -d "$d" ] || continue
            exp=""
            if [ -f "$d/run.json" ]; then
              exp=$(sed -n 's/.*"expires":[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$d/run.json")
            fi
            pid=""
            if [ -f "$d/agent.pid" ]; then pid=$(cat "$d/agent.pid" 2>/dev/null); fi
            # Remove when no agent lives there and: the run expired, or the agent started
            # (pid file) and stopped (a broken run). A dir without both files can be a
            # run that is starting now: keep it.
            if ! alive "$pid" "$d" && { [ -n "$pid" ] || { [ -n "$exp" ] && [ "$exp" -lt "$now" ]; }; }; then
              rm -rf "$d"
              echo "removedDir=$d"
            else
              kept=$((kept + 1))
            fi
          done
        done
        echo "kept=$kept"
        """#
    }
}
#endif
