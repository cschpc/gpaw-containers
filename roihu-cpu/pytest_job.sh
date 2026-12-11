#!/bin/bash
# Run the GPAW pytest suite for a single MPI world size, splitting the whole
# suite file-by-file into concurrent job steps (sruns) inside one sbatch job.

set -eu

n="$1"          # MPI world size used for every test step
nchunks="$2"    # number of file chunks == number of concurrent sruns

export COLUMNS=190   # wider pytest output

echo "world size=$n  chunks=$nchunks  allocated tasks=${SLURM_NTASKS:-?}"

# --- launcher / MPI backend (depends only on n) -----------------------------
# n=1 runs serially: plain `python -m pytest` with --mpi=none so no PMIx is wired up
export GPAW_MPI_BACKEND=cgpaw
srun_opts=(-l --exact -n "$n" -c 1 --mem-per-cpu=4G)
launcher=(gpaw)
if [ "$n" -eq 1 ]; then
    export GPAW_MPI_BACKEND=serial
    srun_opts+=(--mpi=none)
    launcher=()
fi

# --- test debug mode --------------------------------------------------------
if [ -n "${PYTEST_TARGET:-}" ]; then
    echo "test debug mode: $PYTEST_TARGET"
    d="pytest-target-cpu-${n}-${SLURM_JOB_ID}"
    mkdir -p "$d"
    set -f  # disable globbing so the `[param]` brackets are passed through literally
    # shellcheck disable=SC2086  # deliberate word-splitting of $PYTEST_CMD/$PYTEST_TARGET
    srun "${srun_opts[@]}" --chdir="$PWD/$d" \
        "${launcher[@]}" $PYTEST_CMD -vs $PYTEST_TARGET \
            -o cache_dir="$PYTEST_CACHE_DIR" \
            --basetemp=tmp-pytest \
        2>&1 | tee "$d/pytest.log"
    exit 0
fi

# --- files to exclude -------------------------------------------------------
common_ignores=(
    # tests that are completely broken
)
mpi_ignores=(
    # tests that are broken only with mpi (world size > 1)
    $GPAW_HOME/test/etdm/test_etdm_er_localize.py
    $GPAW_HOME/test/parallel/test_mpi.py
)

ignores=("${common_ignores[@]}")
if [ "$n" -gt 1 ]; then
    ignores+=("${mpi_ignores[@]}")
fi

# --- build the list of test files -------------------------------------------
if [ ! -f "${TEST_FILE_LIST:-}" ]; then
    echo "ERROR: test file list '${TEST_FILE_LIST:-<unset>}' not found" >&2
    exit 1
fi
mapfile -t all_files < "$TEST_FILE_LIST"

echo "collected ${#all_files[@]} test files"
if [ "${#all_files[@]}" -eq 0 ]; then
    echo "ERROR: test file list '$TEST_FILE_LIST' is empty" >&2
    exit 1
fi

# --- distribute the full list round-robin into chunks -----------------------
# Distribute before dropping ignores, so chunk g holds the same tests for every
# rank.
declare -a chunk
for i in "${!all_files[@]}"; do
    g=$(( i % nchunks ))
    chunk[$g]="${chunk[$g]:-} ${all_files[$i]}"
done

# --- launch one srun job step per chunk, concurrently -----------------------
# --exact lets the steps share the allocation without oversubscribing;
# --mem-per-cpu on the step bounds each step's memory so they run in parallel.
nsteps=0
for g in $(seq 0 $(( nchunks - 1 ))); do
    # build this chunk's file list, dropping any of this rank's ignored files
    group=
    for f in ${chunk[$g]:-}; do
        skip=0
        for ig in "${ignores[@]:-}"; do
            [ -n "$ig" ] && [ "$f" = "$ig" ] && { skip=1; break; }
        done
        [ "$skip" -eq 0 ] && group+=" $f"
    done
    [ -n "$group" ] || continue

    # One directory per chunk, so each concurrent step gets its own tmp-pytest and log
    d="pytest-cpu-${n}-${SLURM_JOB_ID}-$(printf '%03d' "$g")"
    mkdir -p "$d"
    # shellcheck disable=SC2086  # deliberate word-splitting of $PYTEST_CMD/$group
    srun "${srun_opts[@]}" --chdir="$PWD/$d" \
        "${launcher[@]}" $PYTEST_CMD -vx $group \
            -o cache_dir="$PYTEST_CACHE_DIR" \
            --basetemp=tmp-pytest \
        > "$d/pytest.log" 2>&1 &
    nsteps=$(( nsteps + 1 ))
done

echo "launched $nsteps concurrent job steps; waiting..."

# Wait for all steps. Note: bare `wait` always returns 0
wait

echo "all chunks finished"
