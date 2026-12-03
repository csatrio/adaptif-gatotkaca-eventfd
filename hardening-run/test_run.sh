#!/usr/bin/env bash
# Tests of run.sh against a fake `claude`, in throw-away clones of this repository: no real session is started and
# the real gate is replaced by RELAY_GATE. Each node's scenario file holds one action per session (ok, back, nocommit,
# dirty, clean, nobaton); a node without a file always plays "ok".
#   ./test_run.sh          (KEEP=1 keeps the work folder)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(git -C "$here" rev-parse --show-toplevel)
work=$(cd "$(mktemp -d)" && pwd -P)
trap '[[ -n ${KEEP:-} ]] || rm -rf "$work"' EXIT
failures=0

cat >"$work/fake-claude" <<'EOF'
#!/usr/bin/env bash
name="" model=""
while (($#)); do
    case $1 in
        --name) name=$2; shift ;;
        --model) model=$2; shift ;;
    esac
    shift
done
node=${name#hardening-}
prompt=$(cat)
status=$(grep -o "[^ ]*/$node\.status" <<<"$prompt" | head -n 1)
state=$(dirname "$status")
action=$(head -n 1 "$FAKE/$node" 2>/dev/null)
sed -i 1d "$FAKE/$node" 2>/dev/null
echo "$node $model" >>"$FAKE/calls"
printf '%s\n' "$prompt" >"$FAKE/$node.last-prompt"
commit() {
    echo "$node $(date +%s%N)" >>fake-work.txt
    git add fake-work.txt
    git commit -q -m "$node: fake work"
}
case ${action:-ok} in
    ok)
        echo "# $node" >>"$state/$node.md"
        case $node in
            *_build) commit ;;
            closeout)
                echo report >hardening-run/REPORT.md
                git add hardening-run/REPORT.md
                git commit -q -m "closeout: fake report"
                ;;
        esac
        echo DONE >"$status"
        ;;
    back)
        echo "# brief" >>"$state/$node.md"
        echo "BACK: redo it" >"$status"
        ;;
    nocommit)
        echo "# $node" >>"$state/$node.md"
        echo DONE >"$status"
        ;;
    dirty)
        echo "# $node" >>"$state/$node.md"
        commit
        echo junk >junk.txt
        echo DONE >"$status"
        ;;
    clean)
        rm -f junk.txt
        echo DONE >"$status"
        ;;
    nobaton)
        commit
        echo DONE >"$status"
        ;;
esac
echo '{"type":"result","subtype":"success","is_error":false,"num_turns":2,"total_cost_usd":0.1,"usage":{"input_tokens":10,"output_tokens":4},"result":"fine"}'
EOF
chmod +x "$work/fake-claude"

# case_setup <name>: a clone on branch hardening with this folder as it is now, committed.
case_setup() {
    dir=$work/$1
    git clone -q --no-hardlinks "$root" "$dir/repo"
    git -C "$dir/repo" checkout -q -B hardening
    git -C "$dir/repo" config user.email relay@test
    git -C "$dir/repo" config user.name relay-test
    rm -rf "$dir/repo/hardening-run"
    cp -r "$here" "$dir/repo/hardening-run"
    git -C "$dir/repo" add -A hardening-run
    git -C "$dir/repo" commit -q -m "the run folder under test" --allow-empty
    mkdir -p "$dir/fake"
    state=$dir/repo/target/relay-hardening
}

scenario() { printf '%s\n' "${@:2}" >"$dir/fake/$1"; }

run() { # [VAR=value]... <verb>...
    local -a envs=()
    while [[ ${1:-} == *=* ]]; do
        envs+=("$1")
        shift
    done
    (cd "$work" && env FAKE="$dir/fake" RELAY_CLAUDE="$work/fake-claude" RELAY_PAUSE=0 RELAY_BACKOFF=0 RELAY_GATE=true \
        "${envs[@]}" "$dir/repo/hardening-run/run.sh" "$@" >"$dir/out" 2>&1)
}

expect() { # <description> <expected> <actual>
    if [[ $2 == "$3" ]]; then
        echo "ok: $1"
    else
        echo "FAIL: $1: expected [$2], got [$3]"
        tail -n 15 "$dir/out" 2>/dev/null
        failures=$((failures + 1))
    fi
}

calls() { cut -d' ' -f1 "$dir/fake/calls" 2>/dev/null | paste -sd' '; }
events() { grep -c -E "$1" "$state/events.jsonl"; }

all="p1_build p1_judge p2_build p2_judge p3_build p3_judge p4_build p4_judge p5_build p5_judge p6_build p6_judge"
all+=" p7_build p7_judge closeout"

# 1. The dry run renders every prompt and leaves no placeholder; a straight run passes every node once, from any cwd.
case_setup linear
run dry-run
expect "dry-run exits 0" 0 $?
expect "dry-run renders 15 prompts" 15 "$(grep -c '^=== ' "$dir/out")"
expect "no placeholder is left in a prompt" 0 "$(grep -c '{{' "$dir/out")"
run run
expect "a straight run exits 0" 0 $?
expect "every node ran once, in order" "$all" "$(calls)"
expect "the relay finished" 1 "$(events '"ev":"finished"')"
expect "the tree is clean at the end" "" "$(git -C "$dir/repo" status --porcelain)"
expect "p3_build is told where its specification is (in the common part and in its own)" 2 "$(grep -c "$dir/repo/hardening-run/specs/<phase>.md" "$dir/fake/p3_build.last-prompt")"
expect "p5_build gets the lock-free page by absolute path" 1 "$(grep -c '^- /.*/rust/concurrency/lock-free-reviewer.md$' "$dir/fake/p5_build.last-prompt")"
expect "p1_build does not get the lock-free page" 0 "$(grep -c 'lock-free-reviewer.md' "$dir/fake/p1_build.last-prompt")"
expect "the judge may send work back to its own build node only" 1 "$(grep -c 'one of: p4_build$' "$dir/fake/p4_judge.last-prompt")"
expect "the decisions reach the prompt" 1 "$(grep -c '^| D5 |' "$dir/fake/p1_build.last-prompt")"
expect "workers start on the cheaper model, core phases on the stronger" "claude-sonnet-5-5 claude-opus-5-5" \
    "$(grep -E '^(p1_build|p2_build) ' "$dir/fake/calls" | cut -d' ' -f2 | paste -sd' ')"
run run
expect "a finished relay starts no session again" "$all" "$(calls)"

# 2. A judge sends the work back: the build node runs again and must add a commit of its own.
case_setup back
scenario p1_judge back ok
scenario p1_build ok nocommit ok
run run --from p1_build
expect "back, then a round without a commit is rejected, then it passes" 0 $?
expect "the order of the sessions" "p1_build p1_judge p1_build p1_build p1_judge p2_build" "$(calls | cut -d' ' -f1-6)"
expect "the round without a commit was rejected by the check" 1 "$(events '"ev":"rejected".*no commit was made')"
expect "the retry climbed the ladder" "claude-sonnet-5-5 claude-sonnet-5-5 claude-opus-5-5" \
    "$(grep '^p1_build ' "$dir/fake/calls" | cut -d' ' -f2 | paste -sd' ')"

# 3. Work left uncommitted, and a missing baton, are failed tries.
case_setup dirty
scenario p1_build dirty clean
scenario p2_build nobaton ok
run run
expect "the run still passes after the repairs" 0 $?
expect "the dirty tree was rejected" 1 "$(events '"ev":"rejected".*uncommitted changes')"
expect "the missing baton was rejected" 1 "$(events '"ev":"rejected".*baton .* is missing')"

# 4. A failing gate rejects a judge's DONE; three tries, then the relay gives up.
case_setup gate
run RELAY_GATE="test -f gate-is-open" run
expect "a failing gate ends the relay with 1" 1 $?
expect "the build node's own check failed three times, and no judge ran" "p1_build p1_build p1_build" "$(calls)"
case_setup gate2
scenario p1_build ok
touch "$dir/open"
# The quick check passes, the judge's gate fails: only the judge is retried.
run RELAY_GATE="test -f $dir/open || exit 1; test ! -f $dir/repo/target/relay-hardening/p1_judge.md" run
expect "a judge whose gate fails is retried, then the relay gives up" 1 $?
expect "the judge was tried three times" "p1_build p1_judge p1_judge p1_judge" "$(calls)"
expect "the reason names the failed step" 3 "$(events '"ev":"rejected".*the runner.s check failed: failed: ')"

# 5. Another branch checked out blocks the relay before a session is spent.
case_setup branch
git -C "$dir/repo" checkout -q -b other
run run
expect "the wrong branch blocks" 2 $?
expect "no session was spent" "" "$(calls)"

# 6. The gate verb, for a person or a session.
case_setup verb
run gate p1_build
expect "run.sh gate passes with a passing gate" "0 1" "$? $(grep -c 'the gate passed' "$dir/out")"
run RELAY_GATE=false gate p1_build
expect "run.sh gate fails with a failing gate" "1 1" "$? $(grep -c '^failed: false' "$dir/out")"

# 7. Detached: start, then wait.
case_setup detached
(cd "$work" && FAKE=$dir/fake RELAY_CLAUDE=$work/fake-claude RELAY_PAUSE=0 RELAY_GATE=true \
    "$dir/repo/hardening-run/run.sh" start >"$dir/out" 2>&1)
(cd "$work" && "$dir/repo/hardening-run/run.sh" wait 120 >/dev/null)
expect "wait returns 0 when the detached relay finishes" 0 $?
expect "all 15 nodes ran detached" 15 "$(wc -l <"$dir/fake/calls")"

if ((failures)); then
    echo "run.sh: $failures failed"
    exit 1
fi
echo "run.sh: all tests passed"
