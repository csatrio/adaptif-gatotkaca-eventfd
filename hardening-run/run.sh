#!/usr/bin/env bash
# The relay of the hardening run of adaptif-gatotkaca-eventfd: one unattended `claude -p` session per node, in order.
# Seven phases (specs/p1.md .. p7.md), each a build node and a judge node, then a closeout. Prompts: prompt.md here;
# the answers the run rests on: decisions.md here; state, logs and events: $RELAY_STATE.
#   ./run.sh start | wait [s] | status | tail [regex] | last <node> | reset <node>... | dry-run | run [--from <node>]
#   ./run.sh gate [<node>]     the gate the runner applies to a node's work, for a person or a session to run
# shellcheck disable=SC2034 # the RELAY_ settings are read by relay.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
RELAY_SELF=$here/$(basename "$0")
root=$(git -C "$here" rev-parse --show-toplevel)
cd "$root"

# Settings, before relay.sh reads them: each can be set in the environment, and per node as RELAY_<OPTION>_<node>.
RELAY_NAME=${RELAY_NAME:-hardening}                      # session names are <name>-<node>
RELAY_STATE=${RELAY_STATE:-$root/target/relay-hardening} # under target/, which .gitignore covers
RELAY_PROMPTS=$here/prompt.md
RELAY_DECISIONS=$here/decisions.md
RELAY_PERM=${RELAY_PERM:-auto} # decisions.md D1
RELAY_PAUSE=${RELAY_PAUSE:-60}
RELAY_TIMEOUT=${RELAY_TIMEOUT:-7200}
RELAY_DIR=$root
RELAY_BRANCH=${RELAY_BRANCH:-hardening} # decisions.md D3: a node is blocked when another branch is checked out

lib=${RELAY_LIB:-$here/relay.sh}
# shellcheck source=relay.sh
source "$lib"

relay_var ROOT "$root"
relay_var RUN "$here"
relay_var SPECS "$here/specs"

# --- The gate -------------------------------------------------------------------------------------------------------
# RELAY_GATE, when set, replaces the steps below with one command (used by the relay's own test).
RELAY_GATE=${RELAY_GATE:-}
RELAY_GATE_STEP_TIMEOUT=${RELAY_GATE_STEP_TIMEOUT:-2400}

# run_steps <log> <step>...: each step in the repository root, output to the log; stops at the first that fails and
# prints which one, with the lines that say why (they go into the next prompt).
run_steps() {
    local log=$1 step
    shift
    : >"$log"
    for step; do
        echo "== $step" >>"$log"
        if ! (cd "$root" && timeout "$RELAY_GATE_STEP_TIMEOUT" bash -c "$step") >>"$log" 2>&1; then
            echo "failed: $step (log: $log)"
            grep -E '^test .* FAILED$|^error(\[|:)|panicked at|^Diff in ' "$log" | head -n 12 || true
            return 1
        fi
    done
}

# quick <node>: formatting and lints, about 15 s.
quick() {
    if [[ -n $RELAY_GATE ]]; then
        run_steps "$RELAY_STATE/$1.quick.log" "$RELAY_GATE"
        return
    fi
    run_steps "$RELAY_STATE/$1.quick.log" \
        "cargo fmt --check" \
        "cargo clippy --all-targets --features mio,ffi -- -D warnings"
}

# gate_run <node>: the project's gate (AGENTS.md section 8). The phases that touch how the lanes are set up, and the
# closeout, add the miri run of the lane tests.
gate_run() {
    local node=$1
    if [[ -n $RELAY_GATE ]]; then
        run_steps "$RELAY_STATE/$node.gate.log" "$RELAY_GATE"
        return
    fi
    local -a steps=(
        "cargo fmt --check"
        "cargo clippy --all-targets --features mio,ffi -- -D warnings"
        "cargo test --features mio --no-fail-fast"
        "cargo test --features force-shim,mio --no-fail-fast"
        "cargo test --features ffi --lib"
    )
    case $node in
        p5_* | p6_* | p7_* | closeout) steps+=("cargo +nightly miri test --lib channel::lane") ;;
    esac
    run_steps "$RELAY_STATE/$node.gate.log" "${steps[@]}"
}

# --- Checks: the runner does not take a status file on trust. <node> <verdict> in; exit 0 passes, 1 is a failed
# try (what is printed goes into the next prompt), 2 blocks the relay. ----------------------------------------------
clean_tree() {
    local dirt
    dirt=$(git -C "$root" status --porcelain)
    [[ -z $dirt ]] || {
        echo "the working tree has uncommitted changes: $(head -n 5 <<<"$dirt" | tr '\n' ';')"
        return 1
    }
}

baton() {
    [[ -s $RELAY_STATE/$1.md ]] || {
        echo "the baton $RELAY_STATE/$1.md is missing or empty"
        return 1
    }
}

# phase_pre <node>: before every session of a phase. <phase>.start is the commit the phase began at (what a judge
# diffs against); <phase>.base is the commit the next build round must add to (a judge's BACK moves it).
phase_pre() {
    local phase=${1%%_*} head
    command -v cargo >/dev/null || {
        echo "cargo is not on the PATH of the runner"
        return 1
    }
    head=$(git -C "$root" rev-parse HEAD)
    [[ -f $RELAY_STATE/$phase.start ]] || echo "$head" >"$RELAY_STATE/$phase.start"
    [[ -f $RELAY_STATE/$phase.base ]] || echo "$head" >"$RELAY_STATE/$phase.base"
}

# built: a build node's DONE. The work is committed, there is a commit since the round began, formatting and lints
# pass. The full gate is the judge's.
built() {
    local phase=${1%%_*} base
    clean_tree || return 1
    baton "$1" || return 1
    base=$(cat "$RELAY_STATE/$phase.base")
    (($(git -C "$root" rev-list --count "$base..HEAD") > 0)) || {
        echo "no commit was made since this round of the phase began (at ${base:0:12})"
        return 1
    }
    quick "$1"
}

# judged: a judge's verdict. BACK needs its brief; DONE needs the gate.
judged() {
    local phase=${1%%_*}
    clean_tree || return 1
    baton "$1" || return 1
    if [[ $2 == BACK ]]; then
        git -C "$root" rev-parse HEAD >"$RELAY_STATE/$phase.base"
        return 0
    fi
    gate_run "$1"
}

closed() {
    clean_tree || return 1
    baton "$1" || return 1
    git -C "$root" ls-files --error-unmatch hardening-run/REPORT.md >/dev/null 2>&1 || {
        echo "hardening-run/REPORT.md is not committed"
        return 1
    }
    gate_run "$1"
}

# --- Nodes, in order ------------------------------------------------------------------------------------------------
# Skill pages are listed by absolute path: a session reads a page when its task needs it.
S=${RELAY_SKILLS_HOME:-/home/csatrio/rust-dev/gatotkaca-skills}
WORKER=${RELAY_WORKER_LADDER:-"claude-sonnet-5-5:high claude-opus-5-5:high claude-opus-5-5:xhigh"}
CORE=${RELAY_CORE_LADDER:-"claude-opus-5-5:high claude-opus-5-5:xhigh claude-opus-5-5:xhigh"}
JUDGE=${RELAY_JUDGE_LADDER:-"claude-opus-5-5:xhigh"}

# What every worker and every judge is equipped with.
sk_build="$S/general/testing/test-design.md $S/rust/testing/test-design.md $S/general/silent-failure-hunter.md"
sk_build+=" $S/rust/silent-failure-hunter.md $S/general/code-simplifier.md $S/rust/code-simplifier.md"
sk_judge="$S/general/code-reviewer.md $S/rust/code-reviewer.md $S/general/pr-test-analyzer.md"
sk_judge+=" $S/rust/pr-test-analyzer.md $S/general/silent-failure-hunter.md $S/rust/silent-failure-hunter.md"
sk_judge+=" $S/general/review/comment-analyzer.md"

# What a phase adds for both of its nodes, by what the phase touches.
sk_platform="$S/general/platform/portability-reviewer.md $S/rust/platform/portability-reviewer.md"
sk_debug="$S/general/debugging/root-cause-debugger.md $S/rust/debugging/root-cause-debugger.md"
sk_atomics="$S/general/concurrency/shared-state-reviewer.md $S/rust/concurrency/lock-free-reviewer.md"
sk_unsafe="$S/rust/unsafe/unsafe-auditor.md $S/rust/unsafe/miri-tests.md"
sk_security="$S/general/security/secure-coding-patterns.md $S/general/security/security-auditor.md"
sk_layout="$S/rust/performance/memory-layout-reviewer.md"
sk_perf="$S/general/performance/hot-path-reviewer.md $S/rust/performance/hot-path-reviewer.md"
sk_perf+=" $S/general/performance/benchmark-designer.md $S/rust/performance/benchmark-designer.md"
sk_api="$S/general/api/public-api-reviewer.md $S/rust/api/public-api-reviewer.md"
sk_close="$S/general/phase-closeout.md $S/rust/phase-closeout.md $S/general/docs/documentation-hygiene.md"
sk_close+=" $S/general/review/pr-review.md"

# phase <id> <build ladder> <skills of the phase>: its build node and its judge.
phase() {
    node "$1_build" --part build --ladder "$2" --pre phase_pre --check built --skills "$sk_build $3"
    node "$1_judge" --part judge --ladder "$JUDGE" --back "$1_build" --rounds 2 --pre phase_pre --check judged \
        --skills "$sk_judge $3"
}

phase p1 "$WORKER" "$sk_platform $sk_api"                         # eventfd write count; makes the gate green
phase p2 "$CORE" "$sk_atomics $sk_debug"                          # close race in End::wait
phase p3 "$WORKER" "$sk_debug"                                    # recv_bulk_vec loses a transfer
phase p4 "$WORKER" "$sk_debug $sk_security $sk_platform"          # listener files, child that never connects
phase p5 "$CORE" "$sk_atomics $sk_layout $sk_platform $sk_unsafe" # liveness across PID namespaces
phase p6 "$CORE" "$sk_unsafe $sk_security $sk_atomics"            # validate a received header once
phase p7 "$CORE" "$sk_perf $sk_atomics"                           # wake fast path, measured
node closeout --ladder "$JUDGE" --check closed \
    --skills "$sk_close $sk_judge $sk_api $sk_unsafe $sk_platform"

if [[ ${1:-} == gate ]]; then
    mkdir -p "$RELAY_STATE"
    gate_run "${2:-manual}" && echo "the gate passed (log: $RELAY_STATE/${2:-manual}.gate.log)"
    exit
fi

relay_main "$@"
