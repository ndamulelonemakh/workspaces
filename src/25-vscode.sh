# Keep the JSONC reader in the distributed single-file executable.
vscode() {
  command -v python3 >/dev/null || die "python3 is required for VS Code sync (install Python 3 or Xcode Command Line Tools)"
  local runner=(python3)
  if [[ "$1" == watch ]]; then runner=(exec python3); fi
  "${runner[@]}" -I - "$@" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile

def parse(text):
    # Mask comments and trailing commas without changing offsets. Let the
    # JSON decoder consume strings (including escapes) and validate syntax.
    chars = list(text)
    i, previous, before = 0, None, None
    while i < len(text):
        if text.startswith('//', i) or text.startswith('/*', i):
            if text[i+1] == '/':
                end = text.find('\n', i)
                if end < 0:
                    end = len(text)
            else:
                end = text.index('*/', i+2) + 2
            chars[i:end] = ' ' * (end-i)
            i = end
            continue
        if text[i] in ']}' and previous is not None and text[previous] == ',':
            if before is None or text[before] in '[{,:':
                raise ValueError('unexpected comma')
            chars[previous] = ' '
        if not text[i].isspace():
            before, previous = previous, i
        if text[i] == '"':
            _, i = json.decoder.scanstring(text, i+1)
        else:
            i += 1
    clean = ''.join(chars)
    def unique(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise ValueError('duplicate JSON key')
        return result

    data = json.loads(clean, object_pairs_hook=unique)
    if not isinstance(data, dict) or not isinstance(data.get('folders'), list):
        raise ValueError('expected a folders array')
    # Locate exactly the top-level value, including when nested keys share its name.
    decoder = json.JSONDecoder()
    pos = clean.index('{') + 1
    span = None
    for _ in data:
        while clean[pos] in ' \t\r\n,':
            pos += 1
        key, pos = decoder.raw_decode(clean, pos)
        pos = clean.index(':', pos) + 1
        while clean[pos].isspace():
            pos += 1
        start = pos
        _, pos = decoder.raw_decode(clean, pos)
        if key == 'folders':
            span = start, pos
    return data['folders'], span

def replace(path, content):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(content)
    try:
        os.replace(tmp.name, path)
    finally:
        if os.path.exists(tmp.name):
            os.unlink(tmp.name)

def digest(folders):
    return hashlib.sha256(json.dumps(folders, sort_keys=True).encode()).hexdigest()

def projects(folders, base, directory):
    wanted = {}
    for item in folders:
        path = item.get('path') if isinstance(item, dict) else None
        if not isinstance(path, str) or not path:
            raise ValueError('each folder needs a local path')
        candidate = base / path
        # VS Code can still be editing through the original loose link.
        alias = directory.with_suffix(directory.suffix + '.code-workspace')
        if not candidate.exists() and alias.is_symlink() and alias.resolve() == directory / alias.name:
            candidate = alias.parent / path
        target = candidate.resolve(strict=True)
        if target == directory.resolve():
            continue  # older ws versions emitted a placeholder for empty workspaces
        name = item.get('name', target.name)
        if (not isinstance(name, str) or not name or '/' in name or name.startswith('.')
                or name.lower() in ('workspace.conf', 'agents.md', 'claude.md', 'readme.md')
                or name.endswith('.code-workspace') or not target.is_dir()
                or any(ord(c) < 32 for c in name + str(target))):
            raise ValueError('invalid project name or directory')
        if name.casefold() in {n.casefold() for n in wanted} or target in wanted.values():
            raise ValueError('duplicate project name or target')
        link = directory / name
        if link.is_symlink() and not link.is_dir():
            raise ValueError('link conflicts with ' + str(link))
        if link.exists() and not link.is_symlink() and link.resolve() != target:
            raise ValueError('refusing to replace ' + str(link))
        wanted[name] = target
    return wanted

def reconcile(directory, wanted):
    for link in directory.iterdir():
        if link.name.startswith('.') or link.name.endswith('.code-workspace') or not link.is_dir():
            continue
        if link.name in wanted and link.resolve() == wanted[link.name]:
            continue
        if link.is_symlink():
            link.unlink()
        else:
            print('ws: keeping real directory', link, file=sys.stderr)
    for name, target in wanted.items():
        link = directory / name
        if not link.exists():
            link.symlink_to(target)

def watch(root, executable, monitor):
    import select
    import signal
    import subprocess
    import time

    def stop(*_):
        raise SystemExit

    signal.signal(signal.SIGTERM, stop)
    command = [executable, '--root', str(root)]
    def directories():
        return sorted(str(p) for p in root.iterdir()
                      if not p.name.startswith('.') and not p.is_symlink() and p.is_dir())

    def observe(paths):
        if monitor == 'fswatch':
            events = [monitor, '-r', '-l', '0.2', '-e', '.*', '-i', r'\.code-workspace$', str(root)]
        else:
            # Watch just two levels. Recursive inotify watches can exhaust the
            # user's limit on clones and miss newly imported directories.
            events = [monitor, '-mq', '-e', 'close_write,moved_to,moved_from,create,delete',
                      str(root)] + paths
        return subprocess.Popen(events, stdout=subprocess.PIPE)

    paths = directories()
    process = observe(paths)
    seen = {}
    try:
        # Scan once after startup too. Never follow loose links or descend into projects.
        while True:
            time.sleep(0.8)
            current = {}
            for entry in root.iterdir():
                if entry.name.startswith('.') or entry.is_symlink():
                    continue
                loose = entry.is_file() and entry.suffix == '.code-workspace'
                file = entry if loose else entry / (entry.name + '.code-workspace')
                if file.is_symlink() or not file.is_file():
                    continue
                try:
                    info = file.stat()
                    current[file] = (info.st_ino, info.st_mtime_ns, info.st_size)
                    if seen.get(file) == current[file]:
                        continue
                    if loose:
                        subprocess.run(command + ['--import', str(file)])
                    elif run('changed', file):
                        subprocess.run(command + ['--sync', entry.name])
                except (OSError, ValueError) as error:
                    print('ws:', file, error, file=sys.stderr)
            seen = current
            if monitor == 'inotifywait' and paths != directories():
                paths = directories()
                previous, process = process, observe(paths)
                previous.terminate()
                previous.wait()
                continue  # cover saves made while changing watches
            select.select([process.stdout], [], [])
            if not os.read(process.stdout.fileno(), 65536):
                sys.exit('ws: ' + monitor + ' stopped')
    finally:
        process.terminate()
        process.wait()

def run(action, file, *args):
    file = Path(file)
    if action == 'watch':
        return watch(file, *args)
    directory = file.parent
    source = Path(args[0]) if action == 'import' else file
    if source.is_symlink() or directory.is_symlink():
        raise ValueError('refusing symlink: ' + str(source))
    stamp = directory / '.ws/folders.sha256'
    if source.exists():
        original = source.read_bytes()
        encoding = 'utf-8-sig' if original.startswith(b'\xef\xbb\xbf') else 'utf-8'
        text = original.decode(encoding)
        folders, (start, end) = parse(text)
    elif action == 'write':
        folders = None
    else:
        raise ValueError('workspace file missing')
    if action == 'changed':
        return not (stamp.is_file() and stamp.read_text() == digest(folders))
    if action == 'write':
        rows = Path(args[0]).read_text().splitlines()
        output = [dict(zip(('name','path'), row.split('\t'))) for row in rows]
        if folders is not None:
            # Keep editor order stable when new links appear or the workspace moves.
            order = {item.get('name', ''): i for i, item in enumerate(folders)
                     if isinstance(item, dict) and isinstance(item.get('name'), str)}
            output.sort(key=lambda item: order.get(item['name'], len(folders)))
            if len(args) > 1 and args[1] and args[1] != digest(folders):
                raise ValueError('folders changed during sync, retry')
        if folders is None:
            data = dict(folders=output, settings={'git.autoRepositoryDetection': True,
                                                  'git.repositoryScanMaxDepth': 1})
            replace(file, (json.dumps(data, indent=2)+'\n').encode())
        elif folders != output:
            if file.read_bytes() != original:
                raise ValueError('workspace changed during sync, retry')
            content = text[:start] + json.dumps(output, indent=2) + text[end:]
            replace(file, content.encode(encoding))
        replace(stamp, digest(output).encode())
        return
    wanted = projects(folders, source.parent, directory)
    if action == 'import':
        directory.mkdir()
        # Absolute paths work through both the original link and canonical file.
        output = [dict(name=k, path=str(v)) for k,v in wanted.items()]
        content = text[:start] + json.dumps(output, indent=2) + text[end:]
        replace(file, content.encode(encoding))
        if source.read_bytes() != original:
            raise ValueError('workspace changed during import')
        with tempfile.TemporaryDirectory(dir=source.parent) as staging:
            alias = Path(staging) / 'link'
            alias.symlink_to(file)
            os.replace(alias, source)
        (directory / '.ws').mkdir()
        (directory / '.ws/original').write_text(str(source))
    reconcile(directory, wanted)
    if action == 'reconcile':
        print(digest(folders))

try:
    run(*sys.argv[1:])
except (ValueError, OSError, RuntimeError) as error:
    sys.exit('ws: ' + str(error))
PY
}

cmd_import() {
  [[ $# -ge 1 && $# -le 2 && "$1" == *.code-workspace && -f "$1" ]] ||
    die "usage: ws --import <file.code-workspace> [name]"
  local file name
  file=$(abs_path "$1")
  name=${file##*/}
  name=${2:-${name%.code-workspace}}
  valid_name "$name"
  [[ "$name" != .* ]] || die "hidden workspace name"
  vscode import "$WS_ROOT/$name/$name.code-workspace" "$file"
  sync_one "$name"
}
