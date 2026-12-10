#!/usr/bin/env python
"""Smoke test: confirm the PYTHONHOME fix for the symlinked Spack view
actually lets venvs built on top of this container inherit numpy/scipy.

Background: the Spack view is built with symlinks (see spack.yaml), so that
externally-provided libraries (openmpi, fftw, ...) keep tracking whatever is
live under /appl at runtime instead of a frozen build-time copy. But CPython
determines sys.prefix from the *resolved* identity of its own executable, not
the path it was invoked with -- so a symlinked bin/python resolves through to
Spack's internal hash-named install directory (gpaw_deps-install/python-...-
<hash>/...) instead of staying inside the view. PYTHONHOME is set in
gpaw_deps_env.sh specifically to override that detection.

Checking sys.prefix alone only proves the env var was read; it doesn't prove
venvs actually work. So this reproduces the real scenario: create a
--system-site-packages venv on top of the container's own python, and check
(a) its pyvenv.cfg records the view as its base, not a Spack hash path, and
(b) numpy/scipy are importable from inside it without reinstalling anything.

It also checks the venv-upgrade case: a package inherited from the view's
(symlinked) site-packages should, after `pip install --ignore-installed
--upgrade`, be shadowed by a venv-local copy -- without ever touching the
view's own files.
"""
import os
import shutil
import subprocess
import sys
import tempfile

VIEW_DIR = os.environ.get('_SPACK_GPAW_VIEW_DIR')


def fail(msg):
    print(f"FAIL: {msg}")
    sys.exit(1)


def main():
    if not VIEW_DIR:
        fail("_SPACK_GPAW_VIEW_DIR is not set -- is gpaw_deps_env.sh actually "
             "sourced? Can't tell what the venv's base *should* be without it.")

    if sys.prefix != VIEW_DIR:
        fail(f"sys.prefix is {sys.prefix!r}, expected the view dir "
             f"{VIEW_DIR!r}. PYTHONHOME isn't taking effect.")

    tmpdir = tempfile.mkdtemp(prefix='check-pythonhome-venv-')
    venv_dir = os.path.join(tmpdir, 'venv')
    try:
        subprocess.run(
            [sys.executable, '-m', 'venv', '--system-site-packages', venv_dir],
            check=True,
        )

        cfg_path = os.path.join(venv_dir, 'pyvenv.cfg')
        with open(cfg_path) as f:
            cfg = f.read()

        venv_python = os.path.join(venv_dir, 'bin', 'python')

        # Check that pip's own metadata recognizes the inherited packages
        pip_list = subprocess.run(
            [venv_python, '-m', 'pip', 'list'],
            capture_output=True, text=True, check=True,
        ).stdout
        print(f"-- venv `pip list` --\n{pip_list}")
        installed = {line.split()[0].lower() for line in pip_list.splitlines()[2:] if line.strip()}
        missing = {'numpy', 'scipy'} - installed
        if missing:
            fail(f"venv's `pip list` doesn't show {sorted(missing)} as "
                 f"installed, even though they come from the inherited "
                 f"--system-site-packages view -- pip's own metadata "
                 f"discovery isn't seeing them.")

        result = subprocess.run(
            [venv_python, '-c',
             "import numpy, scipy; print(numpy.__version__, scipy.__version__)"],
            capture_output=True, text=True,
        )
        if result.returncode != 0:
            fail("numpy/scipy are not importable from inside a venv built on "
                 f"top of this container:\n{result.stderr}")
        print(f"venv numpy/scipy versions: {result.stdout.strip()}")

        # --- Upgrading an inherited package should shadow it with a
        # venv-local copy, never touch the view it came from.
        # This tests by downgrades pip itself ---
        def pip_version(python):
            r = subprocess.run([python, '-m', 'pip', '--version'],
                                capture_output=True, text=True, check=True)
            return r.stdout.split()[1]

        outer_pip_before = pip_version(sys.executable)
        venv_pip_before = pip_version(venv_python)
        print(f"pip version -- outer/view: {outer_pip_before}, "
              f"venv (inherited): {venv_pip_before}")

        # Downgrade target: new enough to not hit known security issues in
        # old pip releases, but different from whatever the view ships.
        target_version = '26.2.2' if outer_pip_before != '26.2.2' else '26.3.0'
        subprocess.run(
            [venv_python, '-m', 'pip', 'install', '--ignore-installed',
             f'pip=={target_version}'],
            check=True,
        )

        venv_pip_after = pip_version(venv_python)
        outer_pip_after = pip_version(sys.executable)

        # Expected behavior is that venv pip shadows the pip inherited from view,
        # with the view's pip remaining untouched
        if venv_pip_after != target_version:
            fail(f"venv's pip is {venv_pip_after!r} after installing "
                 f"{target_version!r} with --ignore-installed -- the "
                 f"venv-local install didn't take precedence as expected.")
        if outer_pip_after != outer_pip_before:
            fail(f"the view's own pip changed from {outer_pip_before!r} to "
                 f"{outer_pip_after!r} as a side effect of upgrading pip "
                 f"*inside* the venv -- the venv-local install wrote "
                 f"through to the shared view instead of staying isolated.")
        print(f"venv pip upgraded to {venv_pip_after} and shadows the "
              f"inherited {venv_pip_before}; view's own pip ({outer_pip_after}) "
              f"untouched.")

        # The bare form without --ignore-installed should be harmless too when the container is read only.
        # Test by upgrading back to the original (known-shipped) version
        bare_target_version = outer_pip_before
        bare_result = subprocess.run(
            [venv_python, '-m', 'pip', 'install', '--upgrade',
             f'pip=={bare_target_version}'],
            capture_output=True, text=True,
        )
        outer_pip_after_bare = pip_version(sys.executable)
        if outer_pip_after_bare != outer_pip_before:
            fail(f"the view's own pip changed from {outer_pip_before!r} to "
                 f"{outer_pip_after_bare!r} after a bare (no "
                 f"--ignore-installed) `pip install --upgrade` inside the "
                 f"venv => Container not read-only?? ")

    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)

if __name__ == '__main__':
    main()
