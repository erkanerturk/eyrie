/// The shell program behind the one long-lived child Eyrie owns.
///
/// It is the *only* code that writes `disablesleep`. Set and clear run in this
/// one process, in order, so a late `1` can never land after a `0`. It holds
/// the setting as a lease: it restores normal sleep when told to (`off`), when
/// Eyrie dies (EOF on stdin), and when Eyrie hangs (no `beat` within the lease
/// time). That last case matters because `disablesleep` also blocks the
/// kernel's own low-battery and overheating sleep.
///
/// Always run under `lockf`, so two copies of Eyrie can't fight over the flag.
///
/// Input lines: `beat <0|1>` and `off <0|1>`; the digit says whether a closed
/// lid should put the Mac to sleep once the setting is cleared.
/// Output lines: `on`, `released`, `foreign`, `failed`, `stuck`.
enum LidSleepGuardScript {
    /// How the body reaches the system. Tests swap this for file-backed fakes,
    /// so they never touch the real setting.
    static let systemCommands = """
    root_key() { /usr/sbin/ioreg -rc IOPMrootDomain -d1 2>/dev/null | /usr/bin/awk -F' = ' -v k="\\"$1\\"" 'index($0, k) { print $2; exit }'; }
    set_flag() { /usr/bin/sudo -n /usr/bin/pmset -a disablesleep "$1" >/dev/null 2>&1; }
    flag() { root_key SleepDisabled; }
    lid_closed() { [ "$(root_key AppleClamshellState)" = Yes ]; }
    sleep_now() { /usr/bin/pmset sleepnow >/dev/null 2>&1; }
    last_sleep() { /usr/sbin/sysctl -n kern.sleeptime 2>/dev/null; }
    note() { /usr/bin/logger -t eyrie-lid-guard "$1"; }
    """

    /// Arguments: mode (`hold` | `reconcile`), ownership marker path, lease seconds.
    static let body = """
    mode=$1 marker=$2 lease=$3
    sleep_ok=0 stop=
    trap : PIPE
    trap 'stop=1' TERM INT HUP

    # Not the builtin echo: once Eyrie is dead the pipe is broken, and bash keeps
    # the unwritten line and leaks it into the next $(...), corrupting whatever
    # is read there.
    say() { /bin/echo "$1" 2>/dev/null; }

    confirm() {
      i=0
      while [ $i -lt 20 ]; do
        [ "$(flag)" = "$1" ] && return 0
        /bin/sleep 0.1
        i=$((i + 1))
      done
      return 1
    }

    release() {
      n=0
      until set_flag 0 && confirm No; do
        n=$((n + 1))
        if [ $n -ge 5 ]; then say stuck; exit 12; fi
        /bin/sleep 1
      done
      /bin/rm -f "$marker"
      say released
      note "normal sleep restored, sleep_ok=$sleep_ok"
      # The kernel does not re-evaluate a closed lid when the flag clears, so
      # ask for sleep. Success only means the request was queued; the kernel
      # can still drop it. Repeat until the Mac really slept or the lid opens.
      [ "$sleep_ok" = 1 ] || return 0
      slept=$(last_sleep)
      n=0
      while [ $n -lt 60 ] && lid_closed && [ "$(last_sleep)" = "$slept" ]; do
        if [ $((n % 5)) -eq 0 ]; then
          if sleep_now; then note "sleep requested"; else note "sleep refused"; fi
        fi
        n=$((n + 1))
        /bin/sleep 1
      done
      note "done after $n checks"
    }

    # A marker means an earlier run set the flag and never confirmed clearing it.
    if [ -e "$marker" ]; then
      if [ "$(flag)" = No ]; then /bin/rm -f "$marker"; else release; fi
    fi
    if [ "$mode" = reconcile ]; then exit 0; fi

    case "$(flag)" in
      No) ;;
      Yes) say foreign; exit 10 ;;
      *) say failed; exit 11 ;;
    esac

    # Ownership reaches the disk before the setting can.
    : > "$marker" || { say failed; exit 11; }
    /bin/sync
    if ! set_flag 1; then
      if [ "$(flag)" = No ]; then /bin/rm -f "$marker"; else release; fi
      say failed
      exit 11
    fi
    if ! confirm Yes; then
      release
      say failed
      exit 11
    fi
    say on

    while [ -z "$stop" ] && IFS=' ' read -r -t "$lease" verb arg; do
      case "$verb" in
        beat) sleep_ok=$arg ;;
        off) sleep_ok=$arg; break ;;
      esac
    done
    release
    """
}
