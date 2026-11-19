"""The release TMDB key for scripts/package-flayer.py --embed-release-metadata-key.

The key is read only when that option is given, from the build machine's login Keychain (service `app.flayer.release.tmdb`,
account `flayer`), through the system `security` tool. Its output is captured and never printed, logged, put in a manifest,
passed as an argument or handed on through the environment. The bundle resource it is written to is
`Contents/Resources/MetadataKeys.json`: `{"format": 1, "tmdb": "<32 hexadecimal digits>"}`; the application reads it as
the second source of its TMDB key (after a key the user saved). The source tree never contains it.

Nothing here runs on import. `read_release_key` takes the command runner as a parameter so that tests never reach a Keychain.
"""
import json
import pathlib
import re
import subprocess

SERVICE = 'app.flayer.release.tmdb'
ACCOUNT = 'flayer'
RESOURCE_NAME = 'MetadataKeys.json'
_KEY = re.compile(r'[0-9a-fA-F]{32}')


class MetadataKeyFailure(Exception):
    """A problem that can be shown: it names the service and the account, never a value."""


def system_runner(args):
    """Runs a command and returns (exit status, standard output). Standard error is dropped; nothing is echoed."""
    done = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False)
    return done.returncode, done.stdout


def looks_like_v3_key(text):
    return bool(_KEY.fullmatch(text))


def read_release_key(runner=system_runner):
    """The key as 32 lower-case hexadecimal digits. Stops with a message that names the Keychain item when it is missing or
    does not look like a TMDB v3 key; the message never contains the value."""
    status, output = runner(['security', 'find-generic-password', '-s', SERVICE, '-a', ACCOUNT, '-w'])
    value = (output or '').strip()
    if status != 0 or not value:
        raise MetadataKeyFailure(f'--embed-release-metadata-key: the login Keychain has no readable item with service {SERVICE} and account {ACCOUNT}')
    if not looks_like_v3_key(value):
        raise MetadataKeyFailure(f'--embed-release-metadata-key: the Keychain item with service {SERVICE} and account {ACCOUNT} is not a TMDB v3 key '
                                 '(32 hexadecimal digits); its value is not shown')
    return value.lower()


def write_resource(resources_dir, key):
    """Writes the bundle resource and returns its path."""
    path = pathlib.Path(resources_dir) / RESOURCE_NAME
    path.write_text(json.dumps({'format': 1, 'tmdb': key}, indent=1) + '\n', encoding='utf-8')
    path.chmod(0o644)
    return path


def check_resource(resources_dir):
    """None when the resource is absent; 'ok' when present and well formed. Raises MetadataKeyFailure (no value in the message) when it
    is present and malformed."""
    path = pathlib.Path(resources_dir) / RESOURCE_NAME
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        raise MetadataKeyFailure(f'{RESOURCE_NAME} is not valid JSON') from None
    if not (isinstance(data, dict) and data.get('format') == 1 and isinstance(data.get('tmdb'), str) and looks_like_v3_key(data['tmdb'])):
        raise MetadataKeyFailure(f'{RESOURCE_NAME} does not have the form {{"format": 1, "tmdb": <32 hexadecimal digits>}}')
    return 'ok'


def files_containing(root, key, except_path=None):
    """Relative paths of files under root (other than except_path) that contain the key. Nothing else is returned."""
    needle = key.encode('ascii')
    hits = []
    root = pathlib.Path(root)
    for file in sorted(root.rglob('*')):
        if file.is_file() and not file.is_symlink() and file != except_path and needle in file.read_bytes():
            hits.append(file.relative_to(root).as_posix())
    return hits
