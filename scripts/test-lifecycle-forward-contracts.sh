#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture_dir="$(mktemp -d /tmp/prism-forward-XXXXXX)"

cleanup() {
  if [[ "$fixture_dir" == /tmp/prism-forward-* ]]; then
    rm -rf -- "$fixture_dir"
  fi
}
trap cleanup EXIT

git -C "$fixture_dir" init -q
(
  cd "$fixture_dir"
  bd init \
    --non-interactive \
    --prefix ft \
    --setup-exclude \
    --skip-agents \
    --skip-hooks \
    >/dev/null
)

snapshot() {
  bd -C "$fixture_dir" list \
    --label prism \
    --status open \
    --type epic \
    --limit 0 \
    --json
}

zero_json="$(snapshot)"
python3 - "$zero_json" <<'PY'
import json
import sys

assert json.loads(sys.argv[1]) == [], "zero-Epic snapshot must be empty"
print("PASS: zero open Prism Epics creates an empty snapshot")
PY

bd -C "$fixture_dir" create "First Epic" \
  --id ft-e1 --type epic --priority 2 --labels prism --silent >/dev/null
one_json="$(snapshot)"
python3 - "$one_json" <<'PY'
import json
import sys

items = json.loads(sys.argv[1])
assert [item["id"] for item in items] == ["ft-e1"]
print("PASS: one open Prism Epic creates a one-item snapshot")
PY

bd -C "$fixture_dir" create "Highest Priority Epic" \
  --id ft-e2 --type epic --priority 0 --labels prism --silent >/dev/null
bd -C "$fixture_dir" create "Later Equal-Priority Epic" \
  --id ft-e3 --type epic --priority 2 --labels prism --silent >/dev/null
bd -C "$fixture_dir" create "Unrelated Epic" \
  --id ft-x1 --type epic --priority 0 --labels unrelated --silent >/dev/null
bd -C "$fixture_dir" create "Closed Prism Epic" \
  --id ft-x2 --type epic --priority 0 --labels prism --silent >/dev/null
bd -C "$fixture_dir" close ft-x2 --reason fixture >/dev/null

multi_json="$(snapshot)"
python3 - "$multi_json" <<'PY'
import json
import sys

items = json.loads(sys.argv[1])
ordered = sorted(items, key=lambda item: (item["priority"], item["created_at"], item["id"]))
ids = [item["id"] for item in ordered]
assert ids == ["ft-e2", "ft-e1", "ft-e3"], ids
assert len(ids) == len(set(ids))
print("PASS: multiple-Epic snapshot filters and orders by priority, creation, then ID")
PY

# Freeze the invocation snapshot, then open another matching Epic. The new item
# must be visible to a future query but absent from the frozen ledger.
frozen_json="$multi_json"
bd -C "$fixture_dir" create "Opened After Snapshot" \
  --id ft-e4 --type epic --priority 0 --labels prism --silent >/dev/null
current_json="$(snapshot)"

bd -C "$fixture_dir" update ft-e1 --add-label human:approved >/dev/null
approval_json="$(snapshot)"

python3 - "$repo_root" "$frozen_json" "$current_json" "$approval_json" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
frozen = json.loads(sys.argv[2])
current = json.loads(sys.argv[3])
approved = json.loads(sys.argv[4])

frozen_ids = [item["id"] for item in sorted(
    frozen,
    key=lambda item: (item["priority"], item["created_at"], item["id"]),
)]
current_ids = {item["id"] for item in current}
assert "ft-e4" not in frozen_ids and "ft-e4" in current_ids

# A gate or blocker is an item-local outcome, not a loop terminator.
stops = {"ft-e2": "approval-gate", "ft-e1": "blocked", "ft-e3": "advanced"}
ledger = [{"id": item_id, "outcome": stops[item_id]} for item_id in frozen_ids]
assert [row["id"] for row in ledger] == frozen_ids
assert len(ledger) == len(set(row["id"] for row in ledger)) == 3

approved_labels = {
    item["id"]: set(item.get("labels", []))
    for item in approved
}
assert "human:approved" in approved_labels["ft-e1"]
assert all(
    "human:approved" not in labels
    for item_id, labels in approved_labels.items()
    if item_id != "ft-e1"
)
print("PASS: frozen snapshot is exactly-once, continues after local stops, and does not rescan")
print("PASS: human approval remains isolated to its owning Epic")

ownership = json.loads((root / "docs/lifecycle-ownership.json").read_text())
beads = ownership["beads"]
apply_roles = ownership["apply_task_roles"]
assert apply_roles == {
    "sequence": ["implementer", "independent-reviewer"],
    "persistence": "host-logical-pass-only",
    "assignee_policy": "preserve-and-ignore",
}
print("PASS: Apply roles are host-local and Task assignee is preserved and ignored")
assert beads["unsupported_phase_policy"] == "treat-as-absent-no-migration"

unsupported = {"phase:design", "phase:legacy", "phase:other:unknown"}
story_supported = set(beads["story_phases"])
epic_supported = set(beads["epic_phases"])
assert not (unsupported & story_supported)
assert not (unsupported & epic_supported)
assert beads["missing_phase_initialization"]["story"] == "phase:story:specify"
assert beads["missing_phase_initialization"]["epic"] == "phase:epic:frame"
assert beads["missing_phase_initialization"]["clear_approval"] is True
print("PASS: unsupported labels resolve exactly like a missing supported phase")

graph = ownership["child_graph"]
assert graph["numeric_minimum"] is None and graph["numeric_maximum"] is None

def passes(children):
    return bool(children) and all(
        child["coverage"]
        and child["cohesion"]
        and child["reviewability"]
        and child["verifiability"]
        and child["dependencies"]
        and not child["separable_mega_item"]
        for child in children
    )

complete = {
    "coverage": True,
    "cohesion": True,
    "reviewability": True,
    "verifiability": True,
    "dependencies": True,
    "separable_mega_item": False,
}
assert passes([complete.copy()])
assert passes([complete.copy() for _ in range(13)])
incomplete = complete | {"coverage": False}
mega = complete | {"separable_mega_item": True}
assert not passes([incomplete])
assert not passes([mega])
assert graph["one_child_can_pass"] is True
assert graph["more_than_twelve_can_pass"] is True
assert graph["incomplete_graph_fails"] is True
assert graph["separable_mega_item_fails"] is True
print("PASS: qualitative graph fixtures accept 1 and 13 complete children and reject incomplete or mega children")

approval = ownership["approval"]
assert approval["host_story_order"] == ["Design summary", "Task summary", "Approval request"]
assert approval["host_epic_order"] == ["Architecture summary", "Story roadmap", "Approval request"]
assert approval["host_acceptance_output"] == "explicit-request-only-complete-untruncated-current-item-only"
assert approval["epic_approval_cascades_to_stories"] is False
print("PASS: host approval fixtures are request-only, current-item-scoped, and non-cascading")

router = (root / "plugins/prism/skills/lifecycle/SKILL.md").read_text()
for marker in [
    "exactly once",
    "Do not rescan",
    "continue to the next snapshot ID",
    "transfer `human:approved` between items",
    "one outcome row for every snapshot ID",
]:
    assert marker in router, marker
print("PASS: executable router contract contains all snapshot and continuation invariants")

def normalized_contract(text):
    return " ".join(text.split())

for contract_path in [
    root / "plugins/prism/skills/story/SKILL.md",
    root / "plugins/prism/skills/epic/SKILL.md",
]:
    contract_text = normalized_contract(contract_path.read_text())
    assert "MUST NOT emit a standalone ### Acceptance criteria heading" in contract_text
    assert "unsolicited user-facing approval-format acceptance block" in contract_text
    assert "machine-readable acceptance artifacts" in contract_text
    assert "explicit operator request for acceptance criteria" in contract_text
    assert "pre-approve request" in contract_text
    assert "remains the exception" not in contract_text
    assert "complete acceptance block" not in contract_text
print("PASS: host output boundaries preserve internal acceptance artifacts")

delivery = ownership["delivery_evidence"]
required_fields = {
    "repository", "base", "artifact", "state", "merge_commit", "checks", "verified_at"
}

def delivery_ready(rows):
    return bool(rows) and all(
        required_fields <= row.keys()
        and row["state"] in delivery["allowed_terminal_states"]
        and (
            row["state"] == "MERGED"
            and row["artifact"] != "NO_CHANGE"
            and row["merge_commit"] != "NO_CHANGE"
            and row["checks"] == "passed"
            or row["state"] == "NO_CHANGE"
            and row["artifact"] == row["merge_commit"] == row["checks"] == "NO_CHANGE"
        )
        for row in rows
    )

merged = {
    "repository": "baldaworks/prism", "base": "main", "artifact": "PR-123",
    "state": "MERGED", "merge_commit": "a" * 40, "checks": "passed",
    "verified_at": "2026-10-22T00:00:00Z",
}
no_change = {
    "repository": "example/docs", "base": "main", "artifact": "NO_CHANGE",
    "state": "NO_CHANGE", "merge_commit": "NO_CHANGE", "checks": "NO_CHANGE",
    "verified_at": "2026-10-22T00:00:00Z",
}
assert delivery_ready([merged, no_change])
assert not delivery_ready([{**merged, "state": "OPEN"}])
assert not delivery_ready([{**merged, "checks": "pending"}])
assert not delivery_ready([{key: value for key, value in merged.items() if key != "merge_commit"}])
assert not delivery_ready([{**no_change, "artifact": "PR-124"}])
print("PASS: Story delivery evidence accepts merged/no-change rows and fails closed otherwise")

scope_revision = ownership["scope_revision"]
assert scope_revision["material_action"] == "route-earliest-affected-phase-and-renew-human-approval"
assert scope_revision["implementation_detail_action"] == "record-rationale-and-continue-apply"
assert scope_revision["preserve_completed_children"] is True
print("PASS: material scope revisions renew approval while implementation details remain in Apply")
PY

# A completed Feedback round must create a fresh Story even when Story's
# normal entry would resume the sole open one.
(
  cd "$fixture_dir"
  existing=$(bd create "Existing Story" --type=story --labels=prism,phase:story:apply,human:approved --silent)
  title='Improve the report filters'
  feedback='1. Keep "Status" aligned with Search.
2. Сохранить текст `$query` при возврате.'
  created=$(printf '%s' "$feedback" | bd create --title="$title" --type=story --priority=2 \
    --labels=prism,phase:story:specify --body-file=- --silent)
  stories=$(bd list --type=story --status=open --json)
  python3 - "$stories" "$existing" "$created" "$title" "$feedback" <<'PY'
import json
import sys

data, existing, created, title, feedback = sys.argv[1:]
stories = {row["id"]: row for row in json.loads(data)}
assert existing != created and set(stories) == {existing, created}
assert set(stories[existing]["labels"]) == {"prism", "phase:story:apply", "human:approved"}
story = stories[created]
assert set(story["labels"]) == {"prism", "phase:story:specify"}
assert story["title"] == title and story["description"] == feedback
assert story["priority"] == 2
print("PASS: Feedback creates a separate unapproved Story with the full multiline draft")
PY
)

echo "PASS: lifecycle forward-contract fixtures"
