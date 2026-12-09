#!/usr/bin/env python
"""Smoke test: make sure cgpaw and mpi4py never end up with two independent
physical copies of the MPI runtime loaded into the same process.

Background: There is an OpenMPI installation in both the container /appl and host /appl.
Tykky wrappers bind-mount host /appl so we expect to always load MPI from host.
But this may not happen if the Spack view contains a copy of libmpi (or pmix/hwloc/ucx/libevent)
for whatever reason, eg. a hardlink, in which case loading via LD_LIBRARY_PATH may resolve to the containerized MPI instead.
Meanwhile other libs may resolve libmpi via RPATH pointing to the bind-mounted /appl,
so we end up with two separate shared-object instances (two MPI worlds).

Happened with GPAW when using GPAW_MPI_BACKEND=cgpaw: mpi4py was using host MPI
while cgpaw was using container MPI that it loaded via a hardlink.

This script loads MPI both via cgpaw and via mpi4py and compares (dev, ino) of the loaded libs.
"""
import os
import re
import sys

import gpaw.mpi  # noqa: F401  (forces cgpaw's MPI_Init under GPAW_MPI_BACKEND=cgpaw)
import mpi4py.MPI  # noqa: F401  (forces mpi4py's own libmpi resolution)

MPI_STACK_RE = re.compile(r'lib(mpi|open-pal|open-rte|pmix|hwloc|event)', re.IGNORECASE)


def loaded_mpi_stack_files():
    with open(f'/proc/{os.getpid()}/maps') as f:
        paths = {line.split()[-1] for line in f if line.strip()}
    return {p for p in paths if p.startswith('/') and MPI_STACK_RE.search(os.path.basename(p))}


def main():
    backend = getattr(gpaw.mpi.world, 'backend', '?')

    # basename -> {(dev, ino): [paths]}
    identities = {}
    for path in loaded_mpi_stack_files():
        st = os.stat(path)
        key = os.path.basename(path)
        identities.setdefault(key, {}).setdefault((st.st_dev, st.st_ino), []).append(path)

    duplicated = {name: by_inode for name, by_inode in identities.items() if len(by_inode) > 1}

    if duplicated:
        print(f"FAIL: with GPAW_MPI_BACKEND={backend!r}, more than one physical "
              f"file is loaded for the same MPI-stack library in one process:")
        for name, by_inode in duplicated.items():
            print(f"  {name}:")
            for (dev, ino), paths in by_inode.items():
                print(f"    dev={dev} ino={ino}: {paths}")
        print("This means cgpaw and mpi4py can independently call MPI_Init() "
              "and deadlock on the first real cross-rank communication. Check "
              "whether the Spack view has re-gained its own copy of "
              "openmpi/pmix/hwloc/ucx/libevent (see `view: exclude:` in spack.yaml).")
        sys.exit(1)

    print(f"OK: GPAW_MPI_BACKEND={backend!r}: single source for all "
          f"{len(identities)} loaded MPI-stack libraries.")


if __name__ == '__main__':
    main()
