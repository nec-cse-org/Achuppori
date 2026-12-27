"""Exercise the actual Bash dispatcher without modifying the host or starting services."""
import os
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
NAME = 'achuppori-deny-sensitive.conf'
pytestmark = pytest.mark.skipif(os.name == 'nt', reason='Linux permissions and Apache symlinks')


@pytest.fixture
def server(tmp_path):
    source = (ROOT / 'deploy/server/achuppori').read_text()
    for before, after in [
        ('/opt/achuppori', '$PWD/app'), ('/etc/apache2/', '$PWD/apache/'),
        ('/run/lock/achuppori-update.lock', 'test.lock'),
        ('/root/achuppori-policy', '$PWD/achuppori-policy'),
        ('/usr/local/bin/achuppori', '$PWD/command.sh'), ('$SRC/.git', '$SRC/metadata'),
    ]:
        assert before in source
        source = source.replace(before, after)
    # Use real files, permissions and locks. Simulate root ownership and a local Git snapshot.
    doubles = r"""
need_root() { :; }
stat() {
    case "$2" in
        %u) echo 0 ;;
        %u:%a) command stat -c '0:%a' "$3" ;;
        *) command stat "$@" ;;
    esac
}
apache2ctl() {
    [[ $1 == -t ]] && ! grep -qs broken apache/conf-enabled/achuppori-deny-sensitive.conf
}
systemctl() {
    echo "$*" >> actions
    [[ "$*" == "reload apache2" ]] || exit 72
    [[ $FAULT != reload || $(wc -l < actions) != 1 ]]
}
a2enconf() { ln -sfn "$PWD/apache/conf-available/$2.conf" "apache/conf-enabled/$2.conf"; }
a2disconf() { unlink "apache/conf-enabled/$2.conf"; }
git() {
    [[ $1 == -C && $2 == "$SRC" ]] || exit 73
    shift 2
    case "$*" in
        'rev-parse --verify HEAD^{commit}') echo revision ;;
        'diff --quiet revision refs/remotes/origin/main -- '*) [[ $FAULT != stale ]] ;;
        'diff --quiet revision -- '*) [[ $FAULT != dirty ]] ;;
        'cat-file blob revision:deploy/server/achuppori')
            if [[ $FAULT == mismatch ]]; then echo outdated; else cat "$BIN"; fi ;;
        'cat-file blob revision:deploy/apache/achuppori-deny-sensitive.conf')
            [[ $FAULT != missing ]] && cat bundled.conf ;;
        *) exit 74 ;;
    esac
}
docker() { exit 75; }
"""
    marker = 'COMMAND=${1:-help}'
    assert marker in source
    (tmp_path / 'command.sh').write_text(source.replace(marker, doubles + marker))
    (tmp_path / 'bundled.conf').write_bytes((ROOT / 'deploy/apache' / NAME).read_bytes())
    for path in ['app/source/metadata', 'apache/conf-available', 'apache/conf-enabled']:
        (tmp_path / path).mkdir(parents=True)
    for path in ['app/source', 'app/source/metadata']:
        (tmp_path / path).chmod(0o755)

    def run(*args, fault='', ok=True):
        result = subprocess.run(['bash', 'command.sh', *args], cwd=tmp_path, capture_output=True,
                                env={**os.environ, 'FAULT': fault}, text=True)
        assert result.returncode == (0 if ok else 1), result.stdout + result.stderr
        return result.stdout

    return run


@pytest.mark.parametrize('initial', ['absent', 'disabled', 'enabled'])
def test_apply_and_undo(server, tmp_path, initial):
    conf = tmp_path / 'apache/conf-available' / NAME
    link = tmp_path / 'apache/conf-enabled' / NAME
    if initial != 'absent':
        conf.write_text('original')
        conf.chmod(0o640)
    if initial == 'enabled':
        link.symlink_to(conf)
    output = server('harden')
    saved, = tmp_path.glob('achuppori-policy.*')
    assert f'Undo: sudo achuppori harden-undo {saved}' in output
    assert link.read_bytes() == (tmp_path / 'bundled.conf').read_bytes()
    for path in [saved, tmp_path / 'app/source', tmp_path / 'app/source/metadata']:
        assert path.stat().st_mode & 0o777 == 0o700
    server('harden-undo', str(saved))
    assert link.is_symlink() == (initial == 'enabled')
    assert conf.exists() == (initial != 'absent')
    if conf.exists():
        assert conf.read_text() == 'original' and conf.stat().st_mode & 0o777 == 0o640
    for path in ['app/source', 'app/source/metadata']:
        assert (tmp_path / path).stat().st_mode & 0o777 == 0o755
    assert (tmp_path / 'actions').read_text().splitlines() == ['reload apache2'] * 2


@pytest.mark.parametrize('fault', ['stale', 'dirty', 'mismatch', 'missing', 'empty'])
def test_stop_before_host_changes(server, tmp_path, fault):
    if fault == 'empty':
        (tmp_path / 'bundled.conf').write_bytes(b'')
    server('harden', fault=fault, ok=False)
    assert not (tmp_path / 'actions').exists()
    assert not (tmp_path / 'apache/conf-available' / NAME).exists()
    assert (tmp_path / 'app/source').stat().st_mode & 0o777 == 0o755


@pytest.mark.parametrize('fault', ['syntax', 'reload'])
def test_activation_failure_restores_policy_and_keeps_checkout_private(server, tmp_path, fault):
    conf = tmp_path / 'apache/conf-available' / NAME
    conf.write_text('original')
    if fault == 'syntax':
        (tmp_path / 'bundled.conf').write_text('broken')
    server('harden', fault=fault, ok=False)
    assert conf.read_text() == 'original'
    assert not (tmp_path / 'apache/conf-enabled' / NAME).is_symlink()
    assert (tmp_path / 'app/source').stat().st_mode & 0o777 == 0o700
    assert (tmp_path / 'actions').read_text().count('reload apache2') == (1 if fault == 'syntax' else 2)


def test_explicit_policy_must_be_private(server, tmp_path):
    path = tmp_path / 'reviewed.conf'
    path.write_text('reviewed')
    path.chmod(0o644)
    server('harden', str(path), ok=False)
    path.chmod(0o600)
    server('harden', str(path))
    assert (tmp_path / 'apache/conf-enabled' / NAME).read_text() == 'reviewed'


def test_harden_respects_deployment_lock(server, tmp_path):
    import fcntl
    with (tmp_path / 'test.lock').open('w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        server('harden', ok=False)
    assert not list(tmp_path.glob('achuppori-policy.*'))


def test_repeat_and_undo_preserve_first_policy(server, tmp_path):
    server('harden')
    again = server('harden')
    backup = again.split('Backup: ')[1].splitlines()[0]
    server('harden-undo', backup)
    assert (tmp_path / 'apache/conf-enabled' / NAME).read_bytes() == (tmp_path / 'bundled.conf').read_bytes()
    assert (tmp_path / 'app/source').stat().st_mode & 0o777 == 0o700


@pytest.mark.parametrize("failure", ["syntax", "reload", "verification"])
def test_full_update_restores_both_apache_configs(server, tmp_path, failure):
    script = tmp_path / "command.sh"
    source = script.read_text().split("COMMAND=" + "${1:-help}")[0]
    script.write_text(source + """
cache=achuppori-cache-only
policy=achuppori-deny-sensitive
echo original > apache/conf-available/$cache.conf
a2enconf -q "$cache"
echo disabled > apache/conf-available/$policy.conf
save_apache
echo changed > apache/conf-available/$cache.conf
echo new > apache/conf-available/$policy.conf
a2enconf -q "$policy"
if [[ $FAULT == syntax ]]; then
    echo broken > apache/conf-available/$policy.conf
    ! apache2ctl -t
elif [[ $FAULT == reload ]]; then
    ! systemctl reload apache2
else
    systemctl reload apache2
fi
restore_apache
[[ -L apache/conf-enabled/$cache.conf && ! -L apache/conf-enabled/$policy.conf ]]
[[ $(cat apache/conf-available/$cache.conf) == original ]]
[[ $(cat apache/conf-available/$policy.conf) == disabled ]]
""")
    server(fault=failure)
