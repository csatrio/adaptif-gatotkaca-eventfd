#!/usr/bin/env bash
# shellcheck shell=bash disable=SC2034 # a library: its settings and patterns are for the runner
# relay.sh: the building blocks of an unattended relay of `claude -p` sessions. A runner sources this file, declares
# its nodes with `node`, defines its check functions, and ends with `relay_main "$@"` (see template/run.sh).
#
# A node is one unattended session, tried until it passes. Its agent ends by writing the status file whose path its
# prompt gives; the first line is one of:
#   DONE                      the node's work is finished (the runner's --check confirms it)
#   BACK[ <node>]: <why>      a judge sends the work back: to its --back default, or to another node its --back lists
#   JUMP <node>: <why>        skip forward to a node its --jump lists; the nodes between are marked SKIPPED
#   BLOCKED: <why>            the relay stops (exit 2) and keeps everything for a restart
# Anything else, or no file, is a failed try. A try runs on the next rung of the node's model:effort ladder. An API
# error or a session without a result line is not a try: it waits on the RELAY_BACKOFF list and repeats the same rung.
#
# Where a node works: --dir is the folder its session runs in (cwd) and --branch the git branch that must be checked out
# there; both default to RELAY_DIR and RELAY_BRANCH, and the folder to the runner's own. A relative path is resolved
# against RELAY_HOME (the runner's folder when this file is sourced), so every path a prompt carries is absolute.
#
# State, in $RELAY_STATE: <node>.status, <node>.<n>.prompt and <node>.<n>.jsonl for its session n (n counts across
# restarts, so no log is overwritten), events.jsonl (one line per event, tailable), the counters, the lock.
# Exit codes: 0 every node passed, 1 a node gave up or a check of the runner failed, 2 BLOCKED, 64 wrong use.

# What a relative RELAY_STATE, RELAY_DIR or --dir is relative to:
RELAY_HOME=${RELAY_HOME:-$PWD}
RELAY_SELF=$(realpath -e -- "${RELAY_SELF:-${BASH_SOURCE[-1]}}" 2>/dev/null || true) # the runner script, absolute
RELAY_CLAUDE=${RELAY_CLAUDE:-claude}
RELAY_DIR=${RELAY_DIR:-}       # the folder sessions work in; empty is RELAY_HOME
RELAY_BRANCH=${RELAY_BRANCH:-} # the branch that must be checked out there; empty checks nothing
RELAY_NAME=${RELAY_NAME:-relay}
RELAY_STATE=${RELAY_STATE:-.relay}
RELAY_PROMPTS=${RELAY_PROMPTS:-prompt.md}
RELAY_DECISIONS=${RELAY_DECISIONS:-decisions.md}
RELAY_MODEL=${RELAY_MODEL:-claude-sonnet-5-5}
RELAY_EFFORT=${RELAY_EFFORT:-high}
RELAY_TRIES=${RELAY_TRIES:-3}                          # tries of a node without a ladder; with one, the ladder's length
RELAY_ROUNDS=${RELAY_ROUNDS:-3}                        # how often one node may send the work back
RELAY_PAUSE=${RELAY_PAUSE:-60}                         # seconds before the next try after a failed one
RELAY_BACKOFF=${RELAY_BACKOFF:-"60 300 900 1800 3600"} # seconds before each repeat after an API error; last repeats
RELAY_INFRA_TRIES=${RELAY_INFRA_TRIES:-10}
RELAY_TIMEOUT=${RELAY_TIMEOUT:-0} # seconds a session may run; 0 is no limit
RELAY_PERM=${RELAY_PERM:-bypassPermissions}
RELAY_DENY=${RELAY_DENY:-Agent Task Workflow} # tools the sessions may not call: no subagents
RELAY_BASE_URL=${RELAY_BASE_URL:-}            # ANTHROPIC_BASE_URL for Claude models; empty keeps the CLI's own
RELAY_SUDO=${RELAY_SUDO:-sudo}
RELAY_SKILLS=${RELAY_SKILLS:-} # skill pages every node is equipped with, as --skills takes them
RELAY_ALIBABA_URL=${RELAY_ALIBABA_URL:-https://token-plan.ap-southeast-1.maas.aliyuncs.com/apps/anthropic}
RELAY_ALIBABA_SMALL=${RELAY_ALIBABA_SMALL:-deepseek-v4.1-flash} # what an Alibaba session uses for small tasks

# Regular expressions over events.jsonl (keys always in the order t, run, ev, node) and over a session's .jsonl.
RELAY_RE_END='"ev":"(finished|blocked|gave_up)"'
RELAY_RE_TROUBLE='"ev":"(retry|rejected|infra|blocked|gave_up)"'
RELAY_RE_VERDICT='"ev":"verdict"'
RELAY_RE_RESULT='"type":"result"'
RELAY_RE_API_ERROR='"api_error_status":[0-9]+'
RELAY_RE_TOOL='"type":"tool_use","id":"[^"]*","name":"[^"]*"'

RELAY_NODES=()
declare -A _N=() RELAY_VARS=()

relay_die() {
    echo "relay: $*" >&2
    exit 1
}

# The platform, for the quirks of macOS (Darwin): it has no setsid unless util-linux is installed. RELAY_OS lets the
# test take either path.
RELAY_OS=${RELAY_OS:-$(uname -s)}

# node <id> [--option value]...: declare the next node of the relay, in order.
node() {
    local id=$1
    shift
    [[ $id =~ ^[A-Za-z0-9_]+$ ]] || relay_die "node '$id': an id is letters, digits and _"
    [[ -z ${_N["$id.part"]+x} ]] || relay_die "node $id is declared twice"
    RELAY_NODES+=("$id")
    _N["$id.part"]=$id
    while (($#)); do
        case $1 in
            --sudo) _N["$id.sudo"]=1 ;;
            --dir | --branch | --model | --effort | --ladder | --tries | --back | --rounds | --jump | --perm | --name | --base-url | \
                --provider | --timeout | --pre | --check | --after | --deny | --args | --part | --skills)
                (($# > 1)) || relay_die "node $id: $1 needs a value"
                _N["$id.${1#--}"]=$2
                shift
                ;;
            *) relay_die "node $id: unknown option $1" ;;
        esac
        shift
    done
}

# relay_var <NAME> <value>: {{NAME}} in the prompts becomes the value.
relay_var() {
    [[ $1 =~ ^(NODE|SESSION|TRY|TRIES|MODEL|NOTE|STATUS|RESULT|STATE|RELAY|DIR|BRANCH|BACK|JUMP|VERDICTS|DECISIONS|SKILLS)$ ]] &&
        relay_die "relay_var $1: the relay fills {{$1}} itself"
    RELAY_VARS[$1]=$2
}

# nget <id> <option> [default]: RELAY_<OPTION>_<id> in the environment wins over the node's declaration.
nget() {
    local key=${2//-/_} from_env
    from_env=RELAY_${key^^}_$1
    if [[ -n ${!from_env:-} ]]; then
        echo "${!from_env}"
    else
        echo "${_N["$1.$2"]:-${3:-}}"
    fi
}

# absolute <path>: the path without . .. or symlinks in the part that exists; relative to RELAY_HOME, not to the cwd.
absolute() {
    if [[ $1 == /* ]]; then
        realpath -m -- "$1"
    else
        realpath -m -- "$RELAY_HOME/$1"
    fi
}

# dir_of <id>: the absolute folder the node's session runs in.
dir_of() { absolute "$(nget "$1" dir "${RELAY_DIR:-$RELAY_HOME}")"; }

# branch_of <id>: the branch the node must work on; empty when none is demanded.
branch_of() { nget "$1" branch "$RELAY_BRANCH"; }

# head_of <dir>: the branch checked out in <dir>; empty when detached or not a repository.
head_of() { git -C "$1" symbolic-ref --short -q HEAD 2>/dev/null || true; }

# place <id>: the node's folder exists and has its branch checked out. Prints why not; run after the node's --pre.
place() {
    local d b h
    d=$(dir_of "$1")
    b=$(branch_of "$1")
    [[ -d $d ]] || {
        echo "the folder $d does not exist"
        return 1
    }
    [[ -z $b ]] && return 0
    h=$(head_of "$d")
    [[ $h == "$b" ]] || echo "$d has ${h:-no branch (detached HEAD, or not a git repository)} checked out, the node needs $b"
    [[ $h == "$b" ]]
}

ladder() {
    local l
    l=$(nget "$1" ladder)
    echo "${l:-$(nget "$1" model "$RELAY_MODEL"):$(nget "$1" effort "$RELAY_EFFORT")}"
}

# rung <id> <try>: model:effort of that try; the last rung repeats.
rung() {
    local -a r
    read -ra r <<<"$(ladder "$1")"
    echo "${r[$(($2 > ${#r[@]} ? ${#r[@]} - 1 : $2 - 1))]}"
}

tries_of() {
    local -a r
    read -ra r <<<"$(ladder "$1")"
    nget "$1" tries "$(((${#r[@]} > 1) ? ${#r[@]} : RELAY_TRIES))"
}

provider_of() { # <id> <model>
    local p
    p=$(nget "$1" provider)
    if [[ -n $p ]]; then
        echo "$p"
    elif [[ $2 =~ ^(qwen|deepseek|glm)[-0-9] || $2 == auto ]]; then
        echo alibaba
    else
        echo claude
    fi
}

# relay_key <NAME>: from the environment, else ./.env, else ~/.env. Never printed anywhere else.
relay_key() {
    local file line
    if [[ -n ${!1:-} ]]; then
        echo "${!1}"
        return
    fi
    for file in .env "$HOME/.env"; do
        line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=" "$file" 2>/dev/null | head -n 1) || continue
        line=${line#*=}
        line=${line#"${line%%[![:space:]]*}"}
        line=${line%"${line##*[![:space:]]}"}
        line=${line#[\"\']}
        echo "${line%[\"\']}"
        return
    done
    return 1
}

index_of() {
    local i
    for i in "${!RELAY_NODES[@]}"; do
        [[ ${RELAY_NODES[i]} != "$1" ]] || {
            echo "$i"
            return
        }
    done
    return 1
}

# targets <at> <list>: the list with -N resolved to the node N places before <at>.
targets() {
    local t out=()
    for t in $2; do
        if [[ $t =~ ^-[0-9]+$ ]]; then
            (($1 + t >= 0)) || return 1
            out+=("${RELAY_NODES[$1 + t]}")
        else
            out+=("$t")
        fi
    done
    echo "${out[*]}"
}

sfile() { echo "$RELAY_STATE/$1.status"; }

first_line() {
    local l=""
    [[ -f $1 ]] && { IFS= read -r l <"$1" || true; }
    echo "$l"
}

# ev <event> <node> [key=value]...: one line into events.jsonl, and a readable one on stderr.
ev() {
    # shellcheck disable=SC2016 # a jq program
    local e=$1 id=$2 kv i=0 f='{t:$t,run:$run,ev:$ev,node:$node'
    shift 2
    local -a a=(--arg t "$(date -Is)" --arg run "$RELAY_RUN" --arg ev "$e" --arg node "$id")
    for kv; do
        i=$((i + 1))
        if [[ ${kv#*=} =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
            a+=(--argjson "v$i" "${kv#*=}")
        else
            a+=(--arg "v$i" "${kv#*=}")
        fi
        f+=",\"${kv%%=*}\":\$v$i"
    done
    jq -nc "${a[@]}" "$f}" >>"$RELAY_STATE/events.jsonl"
    echo "relay: $id $e${*:+ $*}" >&2
}

# part <name>: the text between <!-- relay:<name> --> and <!-- /relay:<name> -->, without code fences.
part() {
    awk -v name="$1" '
        index($0, "<!-- relay:" name " ") == 1 { on = 1; next }
        $0 == "<!-- /relay:" name " -->" { on = 0 }
        on && !/^```/ { print }
    ' "$RELAY_PROMPTS"
}

# skills <id>: the node's skill pages. A plain absolute path is listed, to be read when the task needs it; @path is
# inlined, which spends its tokens on every try but saves the read. {{SKILLS}} places them; without it they go last.
skills() {
    local s path list=""
    for s in $RELAY_SKILLS $(nget "$1" skills); do
        path=${s#@}
        if [[ $s == @* ]]; then
            list+=$'\n'"<skill path=\"$path\">"$'\n'"$(cat "$path")"$'\n'"</skill>"
        else
            list+=$'\n'"- $path"
        fi
    done
    [[ -z $list ]] || echo "Skill pages for this node. Read a listed page at the start of the task that uses it, and no other skill page:$list"
}

# verdicts <id>: the first lines this node may write, and only those.
verdicts() {
    local back jump
    back=$(targets "$(index_of "$1")" "$(nget "$1" back)")
    jump=$(nget "$1" jump)
    echo "- DONE"
    [[ -z $back ]] || echo "- BACK: <why>   (sends the work back to ${back%% *}), or BACK <node>: <why>, <node> one of: $back"
    [[ -z $jump ]] || echo "- JUMP <node>: <why>   (skips forward), <node> one of: $jump"
    echo "- BLOCKED: <why in one line>   (the relay stops; then the evidence and the command that shows it)"
}

# prompt <id> <session> <try> <note>
prompt() {
    local id=$1 text r k
    r=$(rung "$id" "$3")
    text="$(part common)"$'\n\n'"$(part "$(nget "$id" part "$id")")"
    text=${text//'{{NODE}}'/$id}
    text=${text//'{{SESSION}}'/$2}
    text=${text//'{{TRY}}'/$3}
    text=${text//'{{TRIES}}'/$(tries_of "$id")}
    text=${text//'{{MODEL}}'/${r%%:*}}
    text=${text//'{{NOTE}}'/$4}
    text=${text//'{{STATUS}}'/$(absolute "$(sfile "$id")")}
    text=${text//'{{RESULT}}'/$(absolute "$(sfile "$id")")}
    text=${text//'{{STATE}}'/$(absolute "$RELAY_STATE")}
    text=${text//'{{RELAY}}'/$RELAY_SELF}
    text=${text//'{{DIR}}'/$(dir_of "$id")}
    k=$(branch_of "$id")
    text=${text//'{{BRANCH}}'/${k:-$(head_of "$(dir_of "$id")")}}
    text=${text//'{{BACK}}'/$(targets "$(index_of "$id")" "$(nget "$id" back)")}
    text=${text//'{{JUMP}}'/$(nget "$id" jump)}
    text=${text//'{{VERDICTS}}'/$(verdicts "$id")}
    if [[ $text == *'{{DECISIONS}}'* ]]; then
        text=${text//'{{DECISIONS}}'/$(cat "$RELAY_DECISIONS")}
    fi
    if [[ $text == *'{{SKILLS}}'* ]]; then
        text=${text//'{{SKILLS}}'/$(skills "$id")}
    else
        k=$(skills "$id")
        [[ -z $k ]] || text+=$'\n\n'$k
    fi
    for k in "${!RELAY_VARS[@]}"; do
        text=${text//"{{$k}}"/${RELAY_VARS[$k]}}
    done
    [[ $text != *'{{'* ]] || relay_die "the prompt of $id has a placeholder nobody fills: $(grep -o '{{[^}]*}}' <<<"$text" | sort -u | paste -sd' ')"
    echo "$text"
}

# next_session <id>: the node's session counter, kept across restarts.
next_session() {
    local n
    n=$(($(cat "$RELAY_STATE/$1.n" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$RELAY_STATE/$1.n"
    echo "$n"
}

# session <id> <n> <try> <note>: one session. Sets S_CLASS (ran, timeout or infra) and S_WHY.
session() {
    local id=$1 n=$2 r model effort provider perm deny args limit log code=0 res key dir claude
    r=$(rung "$id" "$3")
    model=${r%%:*}
    effort=${r#"$model"}
    effort=${effort#:}
    provider=$(provider_of "$id" "$model")
    dir=$(dir_of "$id")
    claude=$RELAY_CLAUDE
    [[ $claude != */* ]] || claude=$(absolute "$claude") # the session starts in another folder
    log=$(absolute "$RELAY_STATE/$id.$n.jsonl")
    prompt "$id" "$n" "$3" "$4" >"$RELAY_STATE/$id.$n.prompt"
    local -a cmd=(--print --model "$model" --name "$(nget "$id" name "$RELAY_NAME-$id")"
        --output-format stream-json --verbose)
    [[ -z $effort || $provider == alibaba ]] || cmd+=(--effort "$effort")
    perm=$(nget "$id" perm "$RELAY_PERM")
    if [[ $perm == bypassPermissions ]]; then
        cmd+=(--dangerously-skip-permissions)
    else
        cmd+=(--permission-mode "$perm")
    fi
    deny=$(nget "$id" deny "$RELAY_DENY")
    # shellcheck disable=SC2206 # the tool list and the extra arguments are space-separated on purpose
    [[ -z $deny ]] || cmd+=(--disallowedTools $deny)
    args=$(nget "$id" args)
    # shellcheck disable=SC2206
    [[ -z $args ]] || cmd+=($args)
    limit=$(nget "$id" timeout "$RELAY_TIMEOUT")
    ev session_start "$id" session="$n" try="$3" model="$model" effort="${effort:-none}" provider="$provider" log="$log" dir="$dir" \
        branch="$(head_of "$dir")"
    (
        if [[ $provider == alibaba ]]; then
            key=$(relay_key ALIBABA_API_KEY) || exit 90
            unset ANTHROPIC_API_KEY ANTHROPIC_CUSTOM_HEADERS ANTHROPIC_SMALL_FAST_MODEL CLAUDE_CODE_OAUTH_TOKEN \
                CLAUDE_CODE_SUBAGENT_MODEL_FORCE CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
            ANTHROPIC_BASE_URL=$(nget "$id" base-url "$RELAY_ALIBABA_URL")
            export ANTHROPIC_BASE_URL
            export ANTHROPIC_AUTH_TOKEN=$key ANTHROPIC_MODEL=$model ANTHROPIC_DEFAULT_OPUS_MODEL=$model \
                ANTHROPIC_DEFAULT_FABLE_MODEL=$model ANTHROPIC_DEFAULT_SONNET_MODEL=$RELAY_ALIBABA_SMALL \
                ANTHROPIC_DEFAULT_HAIKU_MODEL=$RELAY_ALIBABA_SMALL CLAUDE_CODE_SUBAGENT_MODEL=$RELAY_ALIBABA_SMALL \
                API_TIMEOUT_MS=600000 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
        else
            url=$(nget "$id" base-url "$RELAY_BASE_URL")
            [[ -z $url ]] || export ANTHROPIC_BASE_URL=$url
        fi
        cd -- "$dir" || exit 91 # last: the key lookup above reads ./.env of the runner's folder
        if ((limit > 0)); then
            exec timeout --kill-after=60 "$limit" "$claude" "${cmd[@]}"
        fi
        exec "$claude" "${cmd[@]}"
    ) <"$RELAY_STATE/$id.$n.prompt" >"$log" 2>&1 || code=$?
    ((code != 91)) || relay_die "$id: cannot enter its folder $dir"
    ((code != 90)) || relay_die "$id: ALIBABA_API_KEY is not in the environment, ./.env or ~/.env"
    res=$(jq -r 'select(.type == "result") | [.subtype, (.is_error // false), (.api_error_status // "-"),
        (.num_turns // 0), (.total_cost_usd // 0), ((.usage.input_tokens // 0) + (.usage.cache_read_input_tokens // 0)
        + (.usage.cache_creation_input_tokens // 0)), (.usage.output_tokens // 0), (.duration_ms // 0)] | @tsv' \
        "$log" 2>/dev/null | tail -n 1 || true) # a log that is not JSON has no result: an infra failure
    local sub err status turns cost tin tout ms
    IFS=$'\t' read -r sub err status turns cost tin tout ms <<<"$res"
    if ((code == 124)); then
        S_CLASS=timeout S_WHY="the session reached its time limit of $limit s"
    elif [[ -z $res ]]; then
        S_CLASS=infra S_WHY="the session ended without a result line (exit $code): $(tail -c 300 "$log" | tr '\n' ' ')"
    elif [[ $status != - || ($err == true && $sub == success) ]]; then
        S_CLASS=infra
        S_WHY="API error ${status/-/?}: $(jq -r 'select(.type == "result") | .result // ""' "$log" 2>/dev/null | tail -n 1 | cut -c1-300 || true)"
    else
        S_CLASS=ran S_WHY=""
    fi
    ev session_end "$id" session="$n" class="$S_CLASS" exit="$code" turns="${turns:-0}" cost="${cost:-0}" \
        tokens_in="${tin:-0}" tokens_out="${tout:-0}" ms="${ms:-0}"
}

# run_check <hook> <id> <verdict>: 0 passes, 1 is a failed try (stdout says why), 2 blocks the relay.
run_check() {
    local fn
    fn=$(nget "$2" "$1")
    [[ -n $fn ]] || return 0
    "$fn" "$2" "$3"
}

blocked() { # <id> <why>
    ev blocked "$1" why="$2"
    echo "relay: $1 is blocked: $2" >&2
    exit 2
}

# run_node <id> <note>: tries until a verdict passes. Sets R_VERDICT (DONE, BACK or JUMP), R_TARGET and R_WHY.
run_node() {
    local id=$1 note=$2 at try=1 infra=0 tries n line v t why out rc delays
    at=$(index_of "$id")
    tries=$(tries_of "$id")
    read -ra delays <<<"$RELAY_BACKOFF"
    while ((try <= tries)); do
        out=$(run_check pre "$id" "") || blocked "$id" "the precondition failed: $out"
        if [[ -n ${_N["$id.sudo"]:-} ]] && ! "$RELAY_SUDO" -n true 2>/dev/null; then
            blocked "$id" "the node needs sudo, and sudo -n asks for a password"
        fi
        out=$(place "$id") || blocked "$id" "$out"
        n=$(next_session "$id")
        rm -f -- "$(sfile "$id")"
        session "$id" "$n" "$try" "$note"
        if [[ $S_CLASS == infra ]]; then
            infra=$((infra + 1))
            if ((infra > RELAY_INFRA_TRIES)); then
                ev gave_up "$id" why="$infra infrastructure failures, the last: $S_WHY"
                exit 1
            fi
            t=${delays[$((infra > ${#delays[@]} ? ${#delays[@]} - 1 : infra - 1))]}
            ev infra "$id" count="$infra" wait="$t" why="$S_WHY"
            sleep "$t"
            continue
        fi
        line=$(first_line "$(sfile "$id")")
        why=""
        if [[ $line =~ ^(DONE|BACK|JUMP|BLOCKED)([[:space:]]+([A-Za-z0-9_-]+))?[[:space:]]*(:[[:space:]]*(.*))?$ ]]; then
            v=${BASH_REMATCH[1]} t=${BASH_REMATCH[3]} R_WHY=${BASH_REMATCH[5]}
        else
            v=NONE
        fi
        case $v in
            BLOCKED) blocked "$id" "$R_WHY (see $(sfile "$id"))" ;;
            BACK)
                local allowed
                allowed=$(targets "$at" "$(nget "$id" back)")
                [[ -n $allowed ]] || why="this node cannot send work back: write DONE or BLOCKED"
                t=${t:-${allowed%% *}}
                [[ -n $why || " $allowed " == *" $t "* ]] || why="BACK $t: this node may send work back only to: $allowed"
                ;;
            JUMP)
                [[ -n $t && " $(nget "$id" jump) " == *" $t "* ]] || why="JUMP ${t:-?}: this node may jump only to: $(nget "$id" jump)"
                ;;
            NONE)
                why="it ended without a valid status file${line:+ (its first line: $line)}"
                [[ $S_CLASS != timeout ]] || why=$S_WHY
                ;;
        esac
        if [[ -z $why ]]; then
            out=$(run_check check "$id" "$v") && rc=0 || rc=$?
            ((rc != 2)) || blocked "$id" "the runner's check: $out"
            ((rc == 0)) || why="it wrote $v, but the runner's check failed: $out"
        fi
        if [[ -z $why ]]; then
            R_VERDICT=$v R_TARGET=$t
            ev verdict "$id" verdict="$v" target="$t" why="$R_WHY"
            return
        fi
        [[ ! -f $(sfile "$id") ]] || mv -- "$(sfile "$id")" "$(sfile "$id").rejected-$n"
        note="The session before this one (try $try of $tries) failed: $why. Its work, if any, is where it left it: find the cause, then continue."
        ev rejected "$id" try="$try" why="$why"
        try=$((try + 1))
        if ((try <= tries)); then
            ev retry "$id" try="$try" rung="$(rung "$id" "$try")" wait="$RELAY_PAUSE"
            sleep "$RELAY_PAUSE"
        fi
    done
    ev gave_up "$id" why="$tries tries without a passing verdict: $why"
    exit 1
}

# after <id>: the node's --after hook, once; a resumed relay runs a hook that had not succeeded.
after() {
    local out
    [[ ! -f $RELAY_STATE/$1.after ]] || return 0
    out=$(run_check after "$1" "") || {
        ev gave_up "$1" why="its --after hook failed: $out"
        exit 1
    }
    touch "$RELAY_STATE/$1.after"
}

relay_loop() {
    local at=$1 id line note to c rounds j
    while ((at < ${#RELAY_NODES[@]})); do
        id=${RELAY_NODES[at]}
        line=$(first_line "$(sfile "$id")")
        case $line in
            DONE* | JUMP* | SKIPPED*)
                ev skip "$id" why="passed earlier: $line"
                after "$id"
                at=$((at + 1))
                continue
                ;;
            BLOCKED*) note="An earlier session of this node ended with \"$line\". The relay was restarted: check whether the cause is gone, then continue." ;;
            *) note=$(cat "$RELAY_STATE/$id.note" 2>/dev/null || true) ;;
        esac
        rm -f -- "$RELAY_STATE/$id.note" "$RELAY_STATE/$id.after"
        run_node "$id" "$note"
        case $R_VERDICT in
            BACK)
                c=$(($(cat "$RELAY_STATE/$id.back" 2>/dev/null || echo 0) + 1))
                rounds=$(nget "$id" rounds "$RELAY_ROUNDS")
                if ((c > rounds)); then
                    ev gave_up "$id" why="it sent the work back $rounds times already"
                    exit 1
                fi
                echo "$c" >"$RELAY_STATE/$id.back"
                to=$(index_of "$R_TARGET")
                for ((j = at; j >= to; j--)); do
                    mv -f -- "$(sfile "${RELAY_NODES[j]}")" "$(sfile "${RELAY_NODES[j]}").round-$id-$c" 2>/dev/null || true
                done
                echo "Node $id sent the work back to you (round $c of $rounds): $R_WHY. Read what $id wrote, then do what it asks." \
                    >"$RELAY_STATE/$R_TARGET.note"
                ev back "$id" target="$R_TARGET" round="$c" why="$R_WHY"
                at=$to
                continue
                ;;
            JUMP)
                after "$id"
                to=$(index_of "$R_TARGET")
                for ((j = at + 1; j < to; j++)); do
                    echo "SKIPPED: by $id: $R_WHY" >"$(sfile "${RELAY_NODES[j]}")"
                done
                at=$to
                continue
                ;;
        esac
        after "$id"
        at=$((at + 1))
    done
    ev finished "-"
}

# relay_validate: every mistake a runner can make is found before a session is spent.
relay_validate() {
    local id at r t fn hook
    [[ -f $RELAY_PROMPTS ]] || relay_die "$RELAY_PROMPTS is missing"
    ((${#RELAY_NODES[@]})) || relay_die "no node is declared"
    [[ -n $(part common) ]] || relay_die "$RELAY_PROMPTS has no <!-- relay:common --> part"
    for at in "${!RELAY_NODES[@]}"; do
        id=${RELAY_NODES[at]}
        [[ -n $(part "$(nget "$id" part "$id")") ]] || relay_die "$RELAY_PROMPTS has no part for node $id"
        for r in $(ladder "$id"); do
            [[ $r == *:* || $(provider_of "$id" "$r") == alibaba ]] || relay_die "node $id: rung '$r' is not model:effort"
            [[ $(provider_of "$id" "${r%%:*}") != alibaba ]] || relay_key ALIBABA_API_KEY >/dev/null ||
                relay_die "node $id uses ${r%%:*}: ALIBABA_API_KEY is not in the environment, ./.env or ~/.env"
        done
        t=$(targets "$at" "$(nget "$id" back)") || relay_die "node $id: --back reaches before the first node"
        for r in $t; do
            fn=$(index_of "$r") || relay_die "node $id: --back $r is not a node"
            ((fn < at)) || relay_die "node $id: --back $r is not an earlier node"
        done
        for r in $(nget "$id" jump); do
            fn=$(index_of "$r") || relay_die "node $id: --jump $r is not a node"
            ((fn > at)) || relay_die "node $id: --jump $r is not a later node"
        done
        for r in $RELAY_SKILLS $(nget "$id" skills); do
            [[ ${r#@} == /* && -f ${r#@} ]] || relay_die "node $id: skill ${r#@} is not an absolute path to a file"
        done
        r=$(dir_of "$id")
        [[ ! -e $r || -d $r ]] || relay_die "node $id: --dir $r is not a folder"
        r=$(branch_of "$id")
        [[ -z $r ]] || git check-ref-format --branch "$r" >/dev/null 2>&1 || relay_die "node $id: --branch '$r' is not a branch name"
        for hook in pre check after; do
            fn=$(nget "$id" "$hook")
            [[ -z $fn ]] || declare -F "$fn" >/dev/null || relay_die "node $id: --$hook $fn is not a function"
        done
        prompt "$id" 1 1 "" >/dev/null
    done
}

# relay_preflight: what an unattended run needs, checked while someone can still answer.
relay_preflight() {
    local tool id
    [[ -n $RELAY_SELF ]] || relay_die "RELAY_SELF is not the path of an existing runner script: set it to the absolute path"
    for tool in "$RELAY_CLAUDE" jq flock timeout realpath; do
        command -v "$tool" >/dev/null || relay_die "$tool is not installed"
    done
    if ! command -v setsid >/dev/null; then
        [[ $RELAY_OS == Darwin ]] || relay_die "setsid is not installed"
        echo "relay: setsid is not installed (macOS): the runner is detached with nohup alone, so it stays in this" \
            "shell's process group; install util-linux for setsid" >&2
    fi
    if [[ -f $RELAY_DECISIONS ]] && grep -q 'TODO(ask)' "$RELAY_DECISIONS"; then
        relay_die "$RELAY_DECISIONS still has questions marked TODO(ask): ask them before the run"
    fi
    for id in "${RELAY_NODES[@]}"; do
        [[ -z $(branch_of "$id") ]] || command -v git >/dev/null || relay_die "node $id names a branch: git is not installed"
    done
    for id in "${RELAY_NODES[@]}"; do
        if [[ -n ${_N["$id.sudo"]:-} ]]; then
            "$RELAY_SUDO" -n true 2>/dev/null ||
                relay_die "node $id needs sudo without a password (sudo -n true failed): allow it, or remove --sudo"
            break
        fi
    done
}

relay_status() {
    local id
    for id in "${RELAY_NODES[@]}"; do
        printf '%-12s %-24s sessions %-3s back %-2s %s\n' "$id" "$(first_line "$(sfile "$id")" | cut -c1-24)" \
            "$(cat "$RELAY_STATE/$id.n" 2>/dev/null || echo 0)" "$(cat "$RELAY_STATE/$id.back" 2>/dev/null || echo 0)" \
            "$(ladder "$id")"
    done
    if [[ -f $RELAY_STATE/pid ]] && kill -0 "$(cat "$RELAY_STATE/pid")" 2>/dev/null; then
        echo "running: pid $(cat "$RELAY_STATE/pid")"
    else
        echo "not running"
    fi
}

# relay_wait <seconds>: block until the relay ends or the time is up. 0 finished, 2 blocked, 1 gave up,
# 3 still running, 4 the runner is gone without an end event.
relay_wait() {
    local end=$((SECONDS + ${1:-540})) last run
    while ((SECONDS < end)); do
        run=$(cat "$RELAY_STATE/run" 2>/dev/null || true) # written by the runner itself: no stale run is matched
        last=$(grep -E "$RELAY_RE_END" "$RELAY_STATE/events.jsonl" 2>/dev/null | tail -n 1 || true)
        if [[ -n $run && $last == *"\"run\":\"$run\""* ]]; then
            echo "$last"
            case $last in
                *'"ev":"finished"'*) return 0 ;;
                *'"ev":"blocked"'*) return 2 ;;
                *) return 1 ;;
            esac
        fi
        if ! kill -0 "$(cat "$RELAY_STATE/pid" 2>/dev/null || echo 0)" 2>/dev/null; then
            tail -n 5 "$RELAY_STATE/runner.log" 2>/dev/null
            return 4
        fi
        sleep 5
    done
    tail -n 1 "$RELAY_STATE/events.jsonl"
    return 3
}

relay_usage() {
    cat >&2 <<EOF
usage: $0 <command>
  run [--from <node>]   run in the foreground, resuming after the last node that passed
  start [--from <node>] the same, detached; prints the pid. Output: $RELAY_STATE/runner.log
  wait [<seconds>]      until the relay ends: 0 finished, 2 blocked, 1 gave up, 3 still running, 4 runner gone
  status                one line per node
  tail [<regex>]        follow $RELAY_STATE/events.jsonl, only the lines that match
  last <node>           the final message of the node's last session
  reset <node>...       forget a node's verdict and counters, so it runs again
  dry-run [--from <node>] every prompt as it would be sent; starts nothing
EOF
    exit 64
}

relay_main() {
    local verb=${1:-run} at=0 id n
    shift || true
    mkdir -p "$RELAY_STATE"
    if [[ ${1:-} == --from ]]; then
        at=$(index_of "${2:-}") || relay_die "no node '${2:-}': the nodes are ${RELAY_NODES[*]}"
    fi
    case $verb in
        run)
            relay_validate
            relay_preflight
            exec 9>"$RELAY_STATE/lock"
            flock -n 9 || relay_die "another runner holds $RELAY_STATE/lock"
            RELAY_RUN=$(date +%Y%m%dT%H%M%S)-$$
            echo "$RELAY_RUN" >"$RELAY_STATE/run"
            echo "$$" >"$RELAY_STATE/pid"
            ev start "-" from="${RELAY_NODES[at]}" nodes="${RELAY_NODES[*]}"
            relay_loop "$at"
            ;;
        start)
            relay_validate
            relay_preflight
            rm -f -- "$RELAY_STATE/run"
            if command -v setsid >/dev/null; then
                setsid nohup "$RELAY_SELF" run "$@" >"$RELAY_STATE/runner.log" 2>&1 &
            else # macOS without util-linux: relay_preflight allowed it and said so
                nohup "$RELAY_SELF" run "$@" >"$RELAY_STATE/runner.log" 2>&1 &
            fi
            echo "$!" >"$RELAY_STATE/pid"
            echo "started: pid $!, events: $RELAY_STATE/events.jsonl, output: $RELAY_STATE/runner.log"
            ;;
        wait) relay_wait "${1:-540}" ;;
        status) relay_status ;;
        tail) tail -n +1 -F "$RELAY_STATE/events.jsonl" 2>/dev/null | grep -E --line-buffered "${1:-.}" ;;
        last)
            n=$(cat "$RELAY_STATE/${1:?a node}.n" 2>/dev/null) || relay_die "node $1 has no session yet"
            jq -r 'select(.type == "result") | .result // empty' "$RELAY_STATE/$1.$n.jsonl"
            ;;
        reset)
            for id; do
                index_of "$id" >/dev/null || relay_die "no node '$id'"
                rm -f -- "$(sfile "$id")" "$RELAY_STATE/$id.back" "$RELAY_STATE/$id.note" "$RELAY_STATE/$id.after"
            done
            ;;
        dry-run)
            relay_validate
            for id in "${RELAY_NODES[@]:at}"; do
                echo "=== $id: $(ladder "$id"), $(tries_of "$id") tries, perm $(nget "$id" perm "$RELAY_PERM")" \
                    "${_N["$id.sudo"]:+, sudo}, dir $(dir_of "$id"), branch ${_N["$id.branch"]:-${RELAY_BRANCH:-any}}, back [$(targets "$(index_of "$id")" "$(nget "$id" back)")]," \
                    "jump [$(nget "$id" jump)], now: $(first_line "$(sfile "$id")") ==="
                prompt "$id" 1 1 ""
                echo
            done
            ;;
        *) relay_usage ;;
    esac
}
