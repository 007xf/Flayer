"""Release keys for scripts/package-flayer.py --embed-release-metadata-key.

Only the explicit packaging option reads these items. The format-1 resource in Contents/Resources
holds both validated keys; values never enter arguments, the environment, diagnostics or the manifest.
Nothing runs on import. Tests supply a runner or a fake security executable.
"""
import collections
import json
import pathlib
import re
import subprocess

RESOURCE_NAME = 'MetadataKeys.json'
_Key = collections.namedtuple('_Key', 'name service account check normalize description')
_KEYS = (
    _Key('tmdb', 'app.flayer.release.tmdb', 'flayer', re.compile(r'[0-9a-fA-F]{32}').fullmatch,
         str.lower, 'a TMDB v3 key (32 hexadecimal digits)'),
    _Key('opensubtitles', 'app.flayer.release.opensubtitles', 'flayer', re.compile(r'\s*[A-Za-z0-9]{20,64}\s*').fullmatch,
         str.strip, 'an OpenSubtitles application key (20 to 64 ASCII letters and digits)'),
)


class MetadataKeyFailure(Exception):
    """A problem that can be shown without exposing a value."""


def system_runner(args):
    """Capture stdout, including malformed text, without echoing either output stream."""
    done = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          encoding='utf-8', errors='replace', check=False)
    return done.returncode, done.stdout


def read_release_keys(runner=system_runner):
    """Read and validate both items before starting the build or creating the resource."""
    keys = {}
    for key in _KEYS:
        item = f'service {key.service} and account {key.account}'
        try:
            status, output = runner(['security', 'find-generic-password', '-s', key.service, '-a', key.account, '-w'])
        except OSError:
            raise MetadataKeyFailure(f'--embed-release-metadata-key: cannot read the login Keychain item with {item}') from None
        value = (output or '').strip()
        if status != 0 or not value:
            raise MetadataKeyFailure(f'--embed-release-metadata-key: the login Keychain has no readable item with {item}')
        if not key.check(value):
            raise MetadataKeyFailure(f'--embed-release-metadata-key: the Keychain item with {item} is not {key.description}; its value is not shown')
        keys[key.name] = key.normalize(value)
    return keys


def _resource_values(fields):
    """Return only validated, normalized fields; never write a partial pair."""
    values = {}
    for key in _KEYS:
        value = fields.get(key.name)
        if not isinstance(value, str) or not key.check(value):
            raise MetadataKeyFailure(f'{RESOURCE_NAME} needs a valid {key.name} key')
        values[key.name] = key.normalize(value)
    return values


def write_resource(resources_dir, keys):
    """Write both keys to the bundle resource and return its path."""
    path = pathlib.Path(resources_dir) / RESOURCE_NAME
    path.write_text(json.dumps({'format': 1, **_resource_values(keys)}, indent=1) + '\n', encoding='utf-8')
    path.chmod(0o644)
    return path


def check_resource(resources_dir):
    """None for an absent resource; 'ok' only for a format-1 resource with both valid keys."""
    path = pathlib.Path(resources_dir) / RESOURCE_NAME
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        raise MetadataKeyFailure(f'{RESOURCE_NAME} is not valid JSON') from None
    if not isinstance(data, dict) or type(data.get('format')) is not int or data['format'] != 1:
        raise MetadataKeyFailure(f'{RESOURCE_NAME} needs format 1')
    _resource_values(data)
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


def check_no_other_copies(root, keys, except_path):
    problems = []
    for name, value in keys.items():
        copies = files_containing(root, value, except_path)
        if copies:
            # Even a file name could contain the value. Report only the key's resource field and the count.
            problems.append(f'the {name} key appears in {len(copies)} other file(s)')
    if problems:
        raise MetadataKeyFailure('; '.join(problems))
