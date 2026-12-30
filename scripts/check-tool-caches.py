"""Name each config file of a Python tool that leaves the tool's cache at the top of the clone."""

import configparser
import pathlib
import sys
import tomllib

TOML = {
    "pyproject.toml": {
        ("tool", "ruff"): "cache-dir",
        ("tool", "pytest", "ini_options"): "cache_dir",
        ("tool", "coverage", "run"): "data_file",
        ("tool", "mypy"): "cache_dir",
    },
    "ruff.toml": {(): "cache-dir"},
    ".ruff.toml": {(): "cache-dir"},
}
INI = {
    "pytest.ini": {"pytest": "cache_dir"},
    "tox.ini": {"pytest": "cache_dir"},
    "setup.cfg": {
        "tool:pytest": "cache_dir",
        "coverage:run": "data_file",
        "mypy": "cache_dir",
    },
    ".coveragerc": {"run": "data_file"},
    "mypy.ini": {"mypy": "cache_dir"},
}


def configured(path):
    """Each table the file configures a tool in, with the setting that places its cache."""
    if path.name in TOML:
        read = tomllib.loads(path.read_text())
        for keys, setting in TOML[path.name].items():
            table = read
            for key in keys:
                table = table.get(key, {})
            if table:
                yield ".".join(keys), setting, table.get(setting)
    else:
        read = configparser.RawConfigParser()
        read.read_string(path.read_text())
        for section, setting in INI[path.name].items():
            if read.has_section(section):
                yield section, setting, read.get(section, setting, fallback=None)


found = [
    f"{path}: {f'[{table}] ' if table else ''}does not set {setting} to a place under .devshell/, so a run outside the dev shell leaves its cache in the clone"
    for path in sorted(pathlib.Path().rglob("*"))
    if path.name in TOML | INI and path.is_file()
    for table, setting, value in configured(path)
    if ".devshell" not in pathlib.PurePath(value or "").parts
]
if found:
    sys.exit("\n".join(found))
