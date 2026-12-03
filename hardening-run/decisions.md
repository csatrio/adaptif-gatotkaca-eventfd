Not asked: the planning session of 2026-12-04 ran unattended, so nobody could be asked. Each answer below was
decided by the planner as the option that changes least, with its reason, and is the user's to overrule before the
relay starts: edit the Answer cell (and `run.sh` where the row names a setting). Every node receives this file
whole. The runner refuses to start while an answer is marked as an open question.

| # | Question | Answer |
|---|---|---|
| D1 | Permission mode of the sessions (bypassPermissions, acceptEdits, auto) | `auto`. Reason: the least privilege with which an unattended session can still run cargo. `bypassPermissions` lets a session do anything and was not asked for. To change: `RELAY_PERM=bypassPermissions ./run.sh start`. |
| D2 | May a node use sudo? | No. Nothing in the plan needs it. |
| D3 | Commit, merge, push: which of them may the relay do? | Commit on the local branch `hardening` only. No push, no merge into `master`, no tag, no version bump, no `cargo publish`. Commit messages carry no `Co-Authored-By` line (AGENTS.md section 8). |
| D4 | When the work hits a choice the plan does not settle: | The option that changes least and keeps every answer here and every decision in the phase's specification; recorded in the node's baton as "decided unattended" with its reason. |
| D5 | Eventfd writes with a buffer longer than 8 bytes (Linux 6.9+ rejects them, earlier kernels and the shims take the first 8 bytes): which behaviour does the crate keep? | The documented one: at least 8 bytes, the first 8 are used, on every platform and kernel (`specs/p1.md`). The differential test's kernel reference writes 8 bytes of a longer buffer. Reason: it is what the Rust docs, the C header and AGENTS.md promise today. |
| D6 | `recv_bulk_vec` in non-blocking mode, when a transfer has started and its rest is not there yet: | It waits for the rest (`WouldBlock` only before the first chunk), as `send_bulk` already does on the sending side (`specs/p3.md`). Reason: the alternative that exists today loses the transfer. |
| D7 | May a node install anything? | Only `rustup target add <triple>` for the five targets of `specs/closeout.md`, to type-check them, as AGENTS.md section 8 prescribes. Nothing else: no package manager, no `cargo install`. A target that cannot be added is recorded as not checked. |
| D8 | Models and cost | Claude models only (no `ALIBABA_API_KEY` on this machine). Workers: `claude-sonnet-5-5:high`, then `claude-opus-5-5:high`, then `claude-opus-5-5:xhigh` on a failed try; the phases that touch atomics or shared layout (p2, p5, p6, p7) start at `claude-opus-5-5:high`. Judges and the closeout: `claude-opus-5-5:xhigh`. The relay has no cost ceiling: the bound is 3 tries per node and 2 rounds of sending work back per phase. Each session's cost is in `events.jsonl`. To change a node: `RELAY_LADDER_<node>="model:effort ..."`. |
| D9 | Windows | No Windows behaviour is changed on purpose. Where a shared signature changes, the Windows code is edited to match and only type-checked, if the target can be added (D7). |
| D10 | Scope | The seven phases of `PLAN.md` and the closeout. The "Not scheduled" table of `FINDINGS.md` (N1 to N10) is left alone, however tempting: it is the user's list. |
| D11 | Subagents | None: the sessions cannot call the Agent, Task or Workflow tools. |
| D12 | A specification turns out to be wrong about the code | The worker reports the point and goes on with what does not depend on it. The judge decides (D4), writes the corrected instruction into its baton, and sends the work back. `hardening-run/specs/` is not edited by workers. |

Deciding unattended: take the option that changes least and keeps every answer above; record it as "decided
unattended" with its reason. What could only be done by reversing an answer is left undone and listed "for the user".
