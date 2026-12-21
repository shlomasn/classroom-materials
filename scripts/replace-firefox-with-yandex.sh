#!/bin/sh
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
exec /usr/bin/python3 -I - "$@" <<'PY'
import argparse
import grp
import os
from pathlib import Path
import pwd
import re
import shlex
import shutil
import socket
import stat
import subprocess
import sys
import tempfile

path = Path('/etc/xdg/mimeapps.list')
desktop = Path('/usr/share/applications/yandex-browser.desktop')
settings = ('text/html', 'application/xhtml+xml')
header = '[Default Applications]'
firefox_package = re.compile(r'firefox(?:-astra|-esr|-(?:esr-)?(?:locale|l10n)-[a-z0-9][a-z0-9+.-]*)?')


def plan_mime():
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise SystemExit(f'STOP: требуется обычный файл {path}')

    original = path.read_bytes() if path.exists() else b''
    try:
        lines = original.decode('utf-8').splitlines(keepends=True)
    except UnicodeDecodeError:
        raise SystemExit(f'STOP: файл не в UTF-8: {path}')
    sections = [i for i, line in enumerate(lines) if line.strip() == header]
    if len(sections) > 1:
        raise SystemExit(f'STOP: повторяется секция {header} в {path}')

    newline = '\r\n' if b'\r\n' in original else '\n'
    entries = [f'{key}=yandex-browser.desktop;{newline}' for key in settings]
    if sections:
        start = sections[0] + 1
        end = next((i for i in range(start, len(lines))
                    if re.fullmatch(r'\[[^\]]+\]', lines[i].strip())), len(lines))
        if not lines[start - 1].endswith('\n'):
            lines[start - 1] += newline
        keep = [line for line in lines[start:end]
                if line.partition('=')[0].strip() not in settings]
        lines[start:end] = entries + keep
    else:
        if lines and not lines[-1].endswith('\n'):
            lines[-1] += newline
        lines += ([newline] if lines else []) + [header + newline] + entries

    return original, ''.join(lines).encode('utf-8'), path.stat() if path.exists() else None


def apply_mime(original, updated, info):
    if updated == original:
        print('OK: Яндекс Браузер уже назначен для HTML')
        return

    if info:
        fd, backup = tempfile.mkstemp(prefix='mimeapps.list.before-', dir=path.parent)
        os.close(fd)
        shutil.copy2(path, backup)
        os.chown(backup, info.st_uid, info.st_gid)
        print(f'Резервная копия: {backup}')

    fd, temporary = tempfile.mkstemp(prefix='.mimeapps.list.', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(updated)
            if info:
                os.fchown(stream.fileno(), info.st_uid, info.st_gid)
                shutil.copystat(path, temporary)
            else:
                os.fchmod(stream.fileno(), 0o644)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)
    print(f'OK: Яндекс Браузер назначен для HTML в {path}')

def run(args, capture=False):
    return subprocess.run(args, check=True, text=True, capture_output=capture,
                          env={**os.environ, 'LC_ALL': 'C', 'DEBIAN_FRONTEND': 'noninteractive'})


def installed_packages():
    data = run(['dpkg-query', '-W', '-f=${binary:Package}\t${db:Status-Status}\n'], True).stdout
    return {name for name, status in (line.split('\t', 1) for line in data.splitlines())
            if status == 'installed'}


def base_package(package):
    return package.split(':', 1)[0]


def check_removal_plan(packages):
    plan = run(['apt-get', '-s', 'remove', *packages], True).stdout
    removals = {base_package(line.split()[1]) for line in plan.splitlines()
                if line.startswith(('Remv ', 'Purg '))}
    unexpected = removals - {base_package(package) for package in packages}
    if unexpected or any(line.startswith(('Inst ', 'Conf ')) for line in plan.splitlines()):
        raise RuntimeError('APT предлагает затронуть другие пакеты. План:\n' + plan)


def mount_points():
    mounts = {}
    for line in Path('/proc/self/mountinfo').read_text().splitlines():
        fields, filesystem = line.split(' - ', 1)
        mount = re.sub(r'\\([0-7]{3})', lambda m: chr(int(m[1], 8)), fields.split()[4])
        mounts[Path(mount)] = filesystem.split()[0]
    return mounts


def local_directory(folder, base, mounts):
    if folder != base and base not in folder.parents:
        return False
    if '..' in folder.parts:
        return False
    for part in (folder, *folder.parents):
        if part in mounts and part != Path('/'):
            # /home may be a separate local filesystem; reject mounts inside it.
            if part == Path('/home') and mounts[part] in {'ext2', 'ext3', 'ext4', 'btrfs', 'xfs'}:
                continue
            return False
        if not part.is_dir() or part.is_symlink():
            return False
        if part == base:
            return True
    return False


def desktop_folders(home):
    yield from (home / value for value in ('Desktop', 'Рабочий стол', 'Desktops/Desktop1'))
    dirs_file = home / '.config/user-dirs.dirs'
    if dirs_file.is_file() and not dirs_file.is_symlink() and dirs_file.stat().st_size <= 16384:
        for line in dirs_file.read_text(encoding='utf-8', errors='replace').splitlines():
            match = re.fullmatch(r'XDG_DESKTOP_DIR="\$HOME/([^"\\]+)"', line)
            if match:
                yield home / match[1]


def firefox_shortcut(entry):
    if entry.name.lower() in {'firefox.desktop', 'firefox-esr.desktop', 'firefox-astra.desktop',
                               'mozilla-firefox.desktop', 'org.mozilla.firefox.desktop'}:
        return entry.is_symlink() or entry.is_file()
    if entry.suffix.lower() != '.desktop' or entry.is_symlink() or not entry.is_file():
        return False
    fd = os.open(entry, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            return False
        data = stream.read(16385)
    if len(data) > 16384:
        return False
    in_entry = False
    for line in data.decode('utf-8', errors='replace').splitlines():
        if line.startswith('['):
            in_entry = line == '[Desktop Entry]'
        if in_entry and line.startswith('Exec='):
            try:
                fields = shlex.split(line[5:])
            except ValueError:
                return False
            return bool(fields) and Path(fields[0]).name in {'firefox', 'firefox-esr', 'firefox-astra'}
    return False


def clean_desktop(home, mounts, dry_run):
    for folder in dict.fromkeys(desktop_folders(home)):
        if not local_directory(folder, home, mounts):
            continue
        for entry in folder.iterdir():
            if entry in mounts or not firefox_shortcut(entry):
                continue
            if dry_run:
                print(f'Будет удалён ярлык: {entry}', flush=True)
            else:
                entry.unlink(missing_ok=True)
                print(f'Удалён ярлык: {entry}', flush=True)


def clean_students(student_gid, dry_run):
    mounts = mount_points()
    home_root = Path('/home')
    if home_root.is_symlink():
        raise RuntimeError('/home является ссылкой')
    if home_root in mounts and mounts[home_root] not in {'ext2', 'ext3', 'ext4', 'btrfs', 'xfs'}:
        raise RuntimeError('Для обработки ярлыков требуется локальный /home')
    for home in sorted(home_root.iterdir()):
        if not local_directory(home, home, mounts):
            continue
        try:
            account = pwd.getpwnam(home.name)
            info = home.stat()
            if account.pw_uid == 0 or account.pw_uid != info.st_uid or Path(account.pw_dir) != home:
                continue
            groups = os.getgrouplist(account.pw_name, account.pw_gid)
            if student_gid not in groups:
                continue
        except (KeyError, FileNotFoundError):
            continue
        # Work with paths controlled by the account using that account's UID.
        pid = os.fork()
        if pid == 0:
            try:
                os.setgroups(groups)
                os.setgid(account.pw_gid)
                os.setuid(account.pw_uid)
                clean_desktop(home, mounts, dry_run)
            except Exception as error:
                print(f'Не удалось проверить рабочий стол {home}: {error}', file=sys.stderr, flush=True)
                os._exit(1)
            os._exit(0)
        if os.waitpid(pid, 0)[1] != 0:
            raise RuntimeError(f'Ошибка обработки рабочего стола {home}')
    clean_desktop(Path('/etc/skel'), mounts, dry_run)


def main():
    parser = argparse.ArgumentParser(description='Настройка открытия HTML на ученическом ПК Astra Linux 1.8.4')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--check', action='store_true', help='показать план')
    mode.add_argument('--apply', action='store_true', help='применить изменения')
    parser.add_argument('--host', required=True, help='точный вывод команды hostname на выбранном ПК')
    parser.add_argument('--student-group', required=True, help='имя группы только ученических учётных записей')
    args = parser.parse_args()
    if os.geteuid() != 0:
        raise RuntimeError('Запустите через sudo')
    host = socket.gethostname()
    if args.host != host:
        raise RuntimeError(f'Текущий компьютер {host} не совпадает с указанным')
    try:
        student_gid = grp.getgrnam(args.student_group).gr_gid
    except KeyError:
        raise RuntimeError('Ученическая группа не найдена') from None
    if student_gid == 0:
        raise RuntimeError('Укажите отдельную ученическую группу')
    version = Path('/etc/astra/build_version').read_text().strip()
    if not re.match(r'^1\.8\.4(?:\.|$)', version):
        raise RuntimeError('Скрипт предназначен для Astra Linux 1.8.4')
    packages = installed_packages()
    if not any(base_package(p) == 'yandex-browser-stable' for p in packages) or not desktop.is_file():
        raise RuntimeError('Яндекс Браузер или его системный ярлык не установлен')
    if run(['dpkg', '--audit'], True).stdout.strip():
        raise RuntimeError('Сначала исправьте незавершённые операции dpkg')
    plan_mime()
    firefox = sorted(p for p in packages if firefox_package.fullmatch(base_package(p)))
    if firefox:
        check_removal_plan(firefox)
        print('Пакеты Firefox: ' + ', '.join(firefox), flush=True)
    else:
        print('Пакеты Firefox уже отсутствуют', flush=True)
    if args.check:
        clean_students(student_gid, dry_run=True)
        print(f'CHECK_OK: {host}')
        return
    # dpkg limits the removal to these explicit package names and enforces dependencies.
    # APT simulation was used to detect any additional dependent packages first.
    if firefox:
        run(['dpkg', '--remove', *firefox])
        if set(firefox) & installed_packages():
            raise RuntimeError('Удаление пакетов Firefox не подтверждено')
    apply_mime(*plan_mime())
    clean_students(student_gid, dry_run=False)
    print(f'APPLY_OK: {host}. Проверьте открытие HTML в новом ученическом сеансе.')


try:
    main()
except subprocess.CalledProcessError as error:
    details = (error.stderr or error.stdout or '').strip()
    print(f'STOP: команда завершилась с кодом {error.returncode}: {shlex.join(error.cmd)}', file=sys.stderr)
    if details:
        print(details, file=sys.stderr)
    sys.exit(1)
except (RuntimeError, OSError) as error:
    print(f'STOP: {error}', file=sys.stderr)
    sys.exit(1)
PY
