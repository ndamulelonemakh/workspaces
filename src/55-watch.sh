
cmd_watch() {
  local label=local.ws.watch unit domain monitor executable
  [[ $# -le 1 ]] || die "usage: ws --watch [--install|--uninstall|--status]"
  case "$(uname -s)" in
    Darwin)
      monitor=fswatch
      domain="gui/$(id -u)"
      unit="$HOME/Library/LaunchAgents/$label.plist" ;;
    Linux)
      monitor=inotifywait
      unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$label.service" ;;
    *) die "watch requires macOS or Linux" ;;
  esac
  case "${1:-}" in
    --status)
      if [[ "$monitor" == fswatch ]]; then
        launchctl print "$domain/$label" || die "watch service inactive"
      else
        systemctl --user status "$label.service"
      fi
      return ;;
    --uninstall)
      [[ -f "$unit" && ! -L "$unit" ]] || die "no watch service at $unit"
      grep -Fq 'Watch VS Code workspaces' "$unit" || die "refusing unrelated service file"
      if [[ "$monitor" == fswatch ]]; then
        if launchctl print "$domain/$label" >/dev/null 2>&1; then
          launchctl bootout "$domain/$label"
          # bootout returns while launchd can still report the old job.
          local tries=0
          while launchctl print "$domain/$label" >/dev/null 2>&1; do
            tries=$((tries + 1))
            [[ $tries -lt 100 ]] || die "watch service is still stopping"
            sleep 0.1
          done
        fi
      else
        systemctl --user disable --now "$label.service"
      fi
      rm "$unit"
      if [[ "$monitor" != fswatch ]]; then systemctl --user daemon-reload; fi
      return ;;
    --install|"") ;;
    *) die "usage: ws --watch [--install|--uninstall|--status]" ;;
  esac
  [[ -d "$WS_ROOT" ]] || die "$WS_ROOT missing; run: ws --setup"
  command -v python3 >/dev/null || die "watch requires python3"
  command -v "$monitor" >/dev/null || die "install $monitor (brew install fswatch on macOS, install inotify-tools on Linux)"
  executable=$(realpath "$0")
  if [[ $# -eq 0 ]]; then
    vscode watch "$WS_ROOT" "$executable" "$monitor"
    return
  fi
  [[ ! -L "$WS_ROOT/.ws" && ! -L "$WS_ROOT/.ws/watch.log" ]] || die "unsafe watch log path"
  mkdir -p "$(dirname "$unit")" "$WS_ROOT/.ws"
  python3 -I - "$unit" "$label" "$executable" "$WS_ROOT" "$(dirname "$(command -v "$monitor")")" "$(dirname "$(command -v python3)")" <<'PY'
import plistlib
import sys

unit, label, executable, root, monitor, python = sys.argv[1:]
path = ':'.join([monitor, python, '/usr/local/bin', '/usr/bin', '/bin'])
args = [executable, '--root', root, '--watch']
log = root + '/.ws/watch.log'
if unit.endswith('.plist'):
    content = plistlib.dumps(dict(Label=label, ProgramArguments=args, KeepAlive=True,
                                 ProcessType='Background', Comment='Watch VS Code workspaces',
                                 EnvironmentVariables={'PATH': path},
                                 StandardOutPath=log, StandardErrorPath=log))
else:
    def quote(value):
        if '\n' in value or '\r' in value:
            sys.exit('ws: invalid service path')
        return '"' + value.replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%') + '"'
    content = ('[Unit]\nDescription=Watch VS Code workspaces\n[Service]\n'
               'Environment=' + quote('PATH=' + path) + '\nExecStart=:' +
               ' '.join(map(quote, args)) + '\nRestart=always\nRestartSec=3\n'
               '[Install]\nWantedBy=default.target\n').encode()
try:
    with open(unit, 'xb') as out:
        out.write(content)
except FileExistsError:
    sys.exit('ws: service already exists, uninstall first')
PY
  if [[ "$monitor" == fswatch ]]; then
    launchctl bootstrap "$domain" "$unit"
  else
    systemctl --user daemon-reload
    systemctl --user enable --now "$label.service"
  fi
}
