#!/usr/bin/python3
"""Normalize copied dylib IDs and references to the same real filename.

Hardened Runtime checks the requested leaf against LC_ID_DYLIB. An alias such
as librime.1.dylib must therefore resolve to the real file in load commands too.
Only the staged app is modified; upstream engine libraries remain untouched.
"""
from pathlib import Path
import subprocess
import sys


def dependencies(binary):
    result = subprocess.check_output(['/usr/bin/otool', '-arch', 'all', '-L', str(binary)], text=True)
    # otool repeats these tab-indented entries for each universal-binary slice.
    return sorted({line.strip().split(' (compatibility version ', 1)[0]
                   for line in result.splitlines() if line.startswith('\t')})


def normalize(app):
    app = app.resolve(strict=True)
    frameworks = (app / 'Contents/Frameworks').resolve(strict=True)
    assert frameworks.is_relative_to(app), 'Frameworks must remain inside the app'
    libraries = sorted(p for p in frameworks.glob('*.dylib') if not p.is_symlink())
    executable = app / 'Contents/MacOS/QuietType'
    assert libraries and executable.is_file()
    assert all(p.is_file() for p in libraries)
    binaries = libraries + [executable]
    for library in libraries:
        subprocess.run(['/usr/bin/install_name_tool', '-id', '@rpath/' + library.name, str(library)], check=True)
    for binary in binaries:
        for dependency in dependencies(binary):
            if dependency.startswith(('/System/', '/usr/lib/')):
                continue
            target = (frameworks / Path(dependency).name).resolve(strict=True)
            assert target.parent == frameworks and target in libraries, f'Unbundled dependency: {dependency}'
            canonical = '@rpath/' + target.name
            if canonical != dependency:
                subprocess.run(['/usr/bin/install_name_tool', '-change', dependency, canonical, str(binary)], check=True)
    for binary in binaries:
        for dependency in dependencies(binary):
            if dependency.startswith(('/System/', '/usr/lib/')):
                continue
            target = (frameworks / Path(dependency).name).resolve(strict=True)
            assert target in libraries and dependency == '@rpath/' + target.name, f'Noncanonical dependency: {dependency}'
    print('Bundled dynamic-library IDs and references use matching real filenames.')


if __name__ == '__main__':
    assert len(sys.argv) == 2, 'Usage: fix-bundled-library-paths.py PATH/TO/Ztype.app'
    normalize(Path(sys.argv[1]))
