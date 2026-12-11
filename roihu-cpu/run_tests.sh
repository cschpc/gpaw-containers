#!/bin/bash
# Runs GPAW test suite on Tykky-wrapped container. This assumes you have the wrappers bin directory in PATH.
# Usage: ./run_tests.sh [SLURM_ACCOUNT]
# The SLURM account can also be provided via the SLURM_ACCOUNT environment variable.

set -euo pipefail

# Companion job script, resolved next to this script
PYTEST_JOB_SCRIPT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/pytest_job.sh"

# --- SLURM account ----------------------------------------------------------
SLURM_ACCOUNT=${1:-${SLURM_ACCOUNT:-}}
if [[ -z "$SLURM_ACCOUNT" ]]; then
    echo "Warning: No SLURM account specified. Pass it as the first argument or set \$SLURM_ACCOUNT." >&2
else
    export SBATCH_ACCOUNT="$SLURM_ACCOUNT"
fi

# --- GPAW sources -----------------------------------------------------------
# GPAW installation doesn't ship packaged unit tests; clone the repo at the
# release tag and run tests from there.
GPAW_TAG=26.11.0
if [[ ! -d gpaw ]]; then
    git clone --depth 1 -b "$GPAW_TAG" https://gitlab.com/gpaw/gpaw.git
fi
export GPAW_HOME=$PWD/gpaw/gpaw   # so $GPAW_HOME/test is the test dir


# --- Run directory ----------------------------------------------------------
TEST_RUNS_DIR=testruns
mkdir -p "$TEST_RUNS_DIR"
cd "$TEST_RUNS_DIR"

gpaw info

# --- pytest configuration ---------------------------------------------------
export PYTEST_CACHE_DIR=$PWD/pytest_cache
export PYTEST_CMD="python -m pytest --import-mode=importlib"

# The list of test files
export TEST_FILE_LIST=$PWD/test_files.txt
if [ ! -f "$TEST_FILE_LIST" ]; then
    find "$GPAW_HOME/test" -name 'test_*.py' | sort > "$TEST_FILE_LIST"
    echo "Wrote test file list: $TEST_FILE_LIST ($(wc -l < "$TEST_FILE_LIST") files)"
else
    echo "Using existing test file list: $TEST_FILE_LIST ($(wc -l < "$TEST_FILE_LIST") files)"
fi

# --- Generate gpw files to cache --------------------------------------------
dependency=
if [ ! -d "$PYTEST_CACHE_DIR" ]; then
    jobid=$(
        sbatch --parsable \
            -p small \
            --nodes=1 \
            --ntasks-per-node=1 \
            --cpus-per-task=1 \
            --mem-per-cpu=4G \
            -t 01:00:00 \
            -J generate-gpwfiles \
            -o generate-gpwfiles-%j.out \
            --wrap="srun gpaw $PYTEST_CMD -v \
                $GPAW_HOME/test/test_generate_gpwfiles.py \
                -o cache_dir=$PYTEST_CACHE_DIR"
    )
    dependency="--dependency=afterok:$jobid"
    echo "Submitted job $jobid: gpw files"
else
    echo "Using existing GPW files in $PYTEST_CACHE_DIR"
fi

# --- Submit tests -----------------------------------------------------------
nchunks=${nchunks:-20}  # concurrent file-chunks (= sruns) per job
conf="-p small -t 00:15:00"
# conf="-p test -t 00:15:00"

for n in 1 2 4 8; do
# for n in 8; do
    # Targeted test debug mode to run only selected tests: Set PYTEST_TARGET
    # export PYTEST_TARGET="$GPAW_HOME/test/test_eigensolver.py::test_eigensolver[etdm-fdpw-Al-pw]"
    if [ -n "${PYTEST_TARGET:-}" ]; then
        nchunks=1
        jobname="pytest-target-cpu-$n"
    else
        jobname="pytest-cpu-$n"
    fi
    ntasks=$(( n * nchunks ))
    jobid=$(
        sbatch --parsable \
        $dependency $conf \
        --ntasks="$ntasks" \
        --cpus-per-task=1 \
        --mem-per-cpu=4G \
        -J "$jobname" \
        -o "%x-%j.out" \
        "$PYTEST_JOB_SCRIPT" "$n" "$nchunks"
    )
    rm -f "$jobname.out"
    ln -s "$jobname-$jobid.out" "$jobname.out"
    if [ -n "${PYTEST_TARGET:-}" ]; then
        echo "Submitted job $jobid: world size $n, only testing '$PYTEST_TARGET'"
    else
        echo "Submitted job $jobid: world size $n, $nchunks chunks, $ntasks tasks"
        echo "grep '^0: .*passed' $TEST_RUNS_DIR/$jobname-$jobid-???/pytest.log"
    fi
    echo "less $TEST_RUNS_DIR/$jobname-$jobid.out"
done
