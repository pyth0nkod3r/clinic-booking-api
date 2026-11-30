"""Environment shim for the U4 mutation phase (tooling only, never project code).

This proot container exports no /dev/shm and it cannot be created, but CPython's
multiprocessing heap (multiprocessing/heap.py, Arena._choose_dir) calls
os.statvfs('/dev/shm') unguarded, so mutmut's shared ctypes arrays crash with
FileNotFoundError before any mutant runs. Clearing the candidate list makes the
heap fall back to the ordinary temp directory - the same class of fix as the
LD_PRELOAD SysV shim documented in knowledge/local-postgres.md for PostgreSQL
(which also supplies the named semaphores this process needs).

It is picked up automatically because scripts/release-check.sh puts the scratch
directory on PYTHONPATH, so it applies to the mutmut process and to each pytest
worker it spawns.
"""

import multiprocessing.heap

multiprocessing.heap.Arena._dir_candidates = []
