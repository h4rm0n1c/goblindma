#!/usr/bin/env bash
# Sourced by scripts; all generated host output stays under this repository.
set -euo pipefail
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# Quartus Prime Standard 25.1 is needed only by build targets. Use
# QUARTUS_ROOTDIR (the .../quartus directory) or find quartus_sh on PATH.
if [[ -z ${QUARTUS_ROOTDIR:-} ]] && command -v quartus_sh >/dev/null 2>&1; then
    QUARTUS_ROOTDIR=$(cd "$(dirname "$(command -v quartus_sh)")/.." && pwd -P)
fi
if [[ -n ${QUARTUS_ROOTDIR:-} ]]; then
    export QUARTUS_ROOTDIR
    export PATH="$QUARTUS_ROOTDIR/bin:$QUARTUS_ROOTDIR/sopc_builder/bin:$PATH"
fi
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "Missing required tool: $1"; }
# Eight-lane MAC elaboration can exceed 20 GiB before C++ compilation starts.
# Share one lock across source-frozen build copies as well as this checkout.
# Keep the descriptor open (and inherited by workers) until the run exits.
lock_heavy_simulation() {
    # A parent job (catapult-status.py run --heavy, or an MCP job) already holds
    # this lock for the whole process tree; taking it again would self-deadlock.
    [[ ${CATAPULT_HEAVY_LOCK_HELD:-} == 1 ]] && return 0
    need flock
    local lock_dir="${XDG_CACHE_HOME:-$HOME/.cache}/catapult-fpga"
    mkdir -p "$lock_dir"
    exec {catapult_sim_lock_fd}>"$lock_dir/heavy-simulation.lock"
    if ! flock -n "$catapult_sim_lock_fd"; then
        printf 'Waiting for another memory-intensive Catapult simulation...\n' >&2
        flock "$catapult_sim_lock_fd"
    fi
}
# Each run gets a fresh build/<name>.XXXXXX directory. Prune older ones of the
# same name so repeated `make check` runs cannot fill the disk (they leaked
# ~75 GB before this). Kept: the newest CATAPULT_KEEP_BUILD_DIRS (default 2;
# "all" disables pruning), anything touched in the last hour, anything with a
# Quartus project or SOF, and any directory cited by path in docs/tests/scripts.
prune_build_dirs() {
    local keep=${CATAPULT_KEEP_BUILD_DIRS:-2} d n=0
    [[ $keep != all ]] || return 0
    while IFS= read -r d; do
        n=$((n + 1))
        ((n > keep)) || continue
        [[ -z $(find "$d" -maxdepth 0 -mmin -60) ]] || continue
        [[ -z $(find "$d" \( -name '*.sof' -o -name '*.qpf' -o -name '*.qsf' \) \
            -print -quit) ]] || continue
        ! grep -rqF "build/${d##*/}" "$REPO/docs" "$REPO/tests" "$REPO/scripts" \
            2>/dev/null || continue
        # A kept Quartus project may read IP generated here (catapult-diag's
        # DDR EMIF QIP/SDC); deleting it breaks re-analysis of that project.
        ! grep -qsF "build/${d##*/}/" "$REPO"/build/*/project/*.qsf || continue
        rm -rf -- "$d"
    done < <(ls -1dt -- "$REPO/build/$1".?????? 2>/dev/null)
}
build_dir() {
    [[ ! -L "$REPO/build" ]] || die 'build/ must not be a symlink'
    mkdir -p "$REPO/build"
    prune_build_dirs "$1"
    mktemp -d "$REPO/build/$1.XXXXXX"
}
