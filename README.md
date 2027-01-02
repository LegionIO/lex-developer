# lex-developer

Fleet Pipeline stage 3: code generation and PR creation. Receives a planned work item, materializes the target repository, generates code via LLM, commits the changes, opens a draft PR, and handles the feedback loop when a validator rejects. Also ships finalized work — marking PRs ready, adding labels, posting summaries, and cleaning up.

The durable `lex.developer` topic exchange routes `lex.developer.runners.developer.implement`
to the Developer queue, `lex.developer.runners.developer.incorporate_feedback` to the
Feedback queue, and `lex.developer.runners.ship.#` to the Ship queue. The existing
`lex.developer.runners.feedback.#` route also continues to reach Feedback. Version 0.1.4
declares those bindings explicitly through the native extension transport and preserves
the generated `lex.developer.dlx` fanout exchange without replacing broker resources.

## Pipeline Position

```
assessor → planner → developer → validator → developer (feedback) → ship
                         ↑                         ↓
                         └─────── incorporate_feedback ────────────┘
```

## Installation

Add to your Gemfile or gemspec:

```ruby
gem 'lex-developer'
```

## Durable project records

Version 0.1.2 adds synchronous request, material and external-effect records. These
operations store ordinary project data; they do not generate code, execute a process,
publish work or schedule a successor. The existing work-item runners remain available.
Version 0.1.3 also recovers the identical stored effect winner after a lost conditional
update, preserving its original receipt and generation.

Version 0.1.7 follows the established extension Data namespace and inherited native
model discovery, without a singleton `models_class` override. Direct Ruby references
from published 0.1.4 and the prior 0.1.6 candidate must be updated:

| Before | From 0.1.7 |
|---|---|
| `Legion::Data::Model::Developer::DeveloperRequest` | `Legion::Extensions::Developer::Data::Model::DeveloperRequest` |
| `Legion::Data::Model::Developer::DeveloperMaterial` | `Legion::Extensions::Developer::Data::Model::DeveloperMaterial` |
| `Legion::Data::Model::Developer::DeveloperEffect` | `Legion::Extensions::Developer::Data::Model::DeveloperEffect` |

No compatibility aliases are installed. Model files now match their existing static
class names: `data/models/developer_request.rb`, `developer_material.rb` and
`developer_effect.rb`, replacing `request.rb`, `material.rb` and `effect.rb`. Update
individual model require paths if used; ordinary native discovery requires no change.
The standard consumer API remains
`Legion::Extensions::Developer::Helpers::ProjectRequest`, with unchanged method
signatures, result fields and native `reopen` arguments. The same static class names
continue to infer the existing `developer_*` tables. Schema001, IDs, associations,
store selection and persisted bytes are unchanged; no data migration accompanies
this Ruby namespace and file-path correction.

Native extension Data discovery applies migration 001 and loads the named
`Legion::Extensions::Developer::Data::Model::{DeveloperRequest,DeveloperMaterial,DeveloperEffect}` models. Keep its additive
tables when reversing a package upgrade. Custody and construction default to enabled;
explicit false settings remain effective:

```ruby
{ custody: { enabled: true, local_enabled: true, max_material_bytes: 1_048_576, max_manifest_entries: 1024 },
  build: { enabled: true, service_enabled: true } }
```

Configure this under `extensions.developer` through normal host settings. Enabling
custody requires native Data. Every operation requires an unambiguous existing
`tenant_id` in native task context. Business request data cannot replace it. Missing
scope returns `tenant_scope_unavailable`; missing or disabled storage returns
`custody_unavailable`. Storage exceptions use native exception handling. Version 0.1.6 keeps scoped selection and conditional writes
inside those existing named models; business
helpers receive verified ordinary records and never receive a database or dataset.
Migration001 and the published model APIs remain intact. Application transactions,
explicit row locks and contention management are absent. Each write commits independently:
if a later material conflicts or storage fails, earlier committed request/material
identities remain. A successful request lookup does not prove all declared materials
are present; each material read verifies its own exact identity and bytes. Errors do
not imply rollback of earlier writes.

`Legion::Extensions::Developer::Helpers::ProjectRequest` exposes these keyword APIs:

| Operation | Purpose |
|---|---|
| `record_request` | Commit immutable schema-1 request bytes and each initial material through named-model writes. |
| `resolve_request` | Read an exact bound revision; an unbound read with multiple revisions refuses as ambiguous. |
| `resolve_assignment` | Verify the declared action, immutable input, native function and predecessor evidence. |
| `read_material` | Read declared typed material and verify its exact length and digest. |
| `effect` | Read effect evidence; a successful missing-row read alone means `absent`. |
| `commit_effect` | Compare and commit an external-effect transition. |
| `commit_material` | Commit one declared output slot, replaying identical bytes. |

From version 0.1.8, `read_material` still requires the `digest:` keyword. An explicit
`nil` can recover only an already committed, unique declared output slot with its exact
role, original tenant/request/operation and native task/assignment binding, backed by
the same admitted or uncertain `material` effect intent. It cannot read input/source
material without its known digest, choose a newer request, create output or complete
an effect. Recovery returns the actual verified stored `digest` and `byte_length`
alongside the bytes and reference. Ordinary known-digest reads keep their existing
result fields and need no effect admission.

Pure assessment has no invented process/model effect. Its observable effect is a real
material-owner write: record admitted intent with nil identity, call `commit_material`,
then record submitted only after its genuine acknowledgement. Use the returned material
reference as identity and its exact `{ success, reference, digest, byte_length }` as
`observed_result`. Verify the eligible material bytes through `read_material` before
committing completed. If the acknowledgement is lost, recover that same output from
the original intent; never repeat a judgment or fabricate a receipt. All effect CAS
updates use the previous effect result's `generation` and `transition_digest`, not the
artifact digest. The completed effect receipt is the predecessor of a later canonical
`assignment` material; outgoing handoff fields remain outside that effect payload.
Actual floating-point assessment values can remain in opaque result material bytes;
canonical request/effect/assignment payloads still reject every Float, including 1.0.

A request contains `schema: 1`, `project_ref`, `request_ref`, positive
`request_revision`, `scope_ref`, `request_kind` (`construct`, `consume` or
`consequence`), a `materials` Array and an `operations` Hash keyed by operation ID.
Construct requests also require immutable `construction_policy` (`artifact_only`
or `independently_assessed`). Each operation declares `action`, registered
`destination: { function_id: ... }`, `input_ref`, `effect_receipt_ref`, optional
`materials` reference dependencies, and `outputs`. Each output declares `reference`,
typed `role`, positive `max_bytes` and `expected_absence: true`.

Material descriptors are `{ reference:, role:, byte_length:, sha256: }`.
Pass matching `{ reference:, role:, bytes: }` entries in `initial_materials:` to
`record_request(project_ref:, request_ref:, revision:, request:, expected_revision:,
task_context: nil, initial_materials: [], **)`. Initial revision 1 expects `nil`;
each successor revision expects its immediate predecessor. The result includes
the exact `request_revision`, `request_digest`, `scope_ref`, and native Request-row
`invocation_ref`/`invocation_digest`. Reopen that row with
`Legion::Extensions::Developer::Data::Model::DeveloperRequest.reopen(invocation_ref:, invocation_digest:,
task_context:)`. Native task admission is a separate later integration.

Optional source manifests declare schema, positive revision, ordered entries
`{ path:, role:, mode:, byte_length:, sha256:, material_ref: }`, dependency
`{ name:, revision: }` entries and a calling convention `{ entry_path:, function: }`.
Only normalized relative unique paths and regular-file modes `100644`/`100755`
are accepted. Source commitments must match initial material. `permitted_edits`
declares create/replace/remove/body/statement/unchanged edits with observed absence
for create or the exact prior digest for existing files. Optional `strategy`
declares finite nonnegative `max_model_requests`, `max_tool_calls`, `max_revisions`
and actual `prior_requests: [{ reference:, digest: }]`.

Effect evidence is separate from native task status. First persist `admitted`
intent with `expected_state: :absent`. Follow-up writes supply the prior
`expected_generation:` and `expected_receipt_digest:` from the returned
`generation` and `transition_digest`. Supported evidence states are `admitted`,
`submitted`, `uncertain`, `completed` and `refused`. Unknown external identity
remains `nil` in intent, with `receipt: nil`; time does not permit a new attempt.
Once actual identity exists, the receipt has exactly `{ reference:, digest:,
payload: }`. Completed evidence and terminal refusal are immutable. Exact replay
returns the original evidence; contradictory input or result returns
`effect_conflict`.

Schema-1 receipt payloads contain exactly `schema`, `action`, `destination`,
`request`, `input`, `effect` and `observed_result`. Canonical keys sort recursively
by UTF-8 bytes and use the native Legion JSON adapter. Integers, exact Strings,
Arrays, booleans and null are accepted; duplicate normalized keys, floating-point
values and runtime objects are rejected. Store arbitrary observed output as exact
material bytes and reference its digest in the bounded receipt. Receipt bytes
exclude their own reference/digest and outgoing handoff fields. Commit evidence
before a successor assignment; after interruption, reuse both commitments.

## Runners

### `Runners::Developer`

#### `implement(work_item:, **)`

Materializes the target repo into a worktree, generates code via LLM, applies file changes, commits, pushes, and opens a draft PR.

Version 0.1.5 requires native Exec 0.1.26 and GitHub 0.3.19. Version 0.1.6
requires Exec 0.1.27 for native task-ID containment before materialization, reuse
or shipping effects, and Data 1.6.6 for native readiness. Invalid workspace IDs
raise the native ArgumentError before model/provider access; legitimate integer,
UUID and single-component identifiers retain the existing API. Supply the independent
`repo_url` consistently with `repo.owner` and `repo.name`. An existing
`pipeline.branch_name` reuses its configured workspace. Native checkout observations
verify the branch and repository; a cached branch label is never a filesystem path.
Publication uses the actual matching registered push remote. Missing or ambiguous
repository identity holds the operation before generation.
This existing pipeline uses the native client's public GitHub endpoint. Its source
must match that instance and normal HTTPS or Git SSH port, without credentials in
the payload URL. Those two documented transports are equivalent only for the same
verified public repository; the actual registered remote must be unambiguous.
An unmatched Enterprise instance is explicitly unsupported before
generation or provider access. Existing owner-configured native Enterprise clients
retain their own API; this pipeline adds no client registry or endpoint selection.

```ruby
result = Legion::Extensions::Developer::Runners::Developer.implement(
  work_item: {
    work_item_id: 'uuid-001',
    repo_url:     'https://github.com/example/ruby.git',
    branch:       'fleet/fix-ruby-42',
    source_ref:   'example/ruby#42',
    title:        'Fix sandbox timeout on macOS',
    repo:         { owner: 'example', name: 'ruby', default_branch: 'main', language: 'ruby' },
    config: {
      estimated_difficulty: 0.5,
      implementation: { max_iterations: 5 },
      feedback:       { summarize_after: 2 }
    },
    pipeline: {
      stage: 'planned',
      attempt: 0,
      trace: [],
      feedback_history: [],
      plan: {
        approach:        'Increase default timeout to 120s',
        files_to_modify: [{ path: 'lib/sandbox.rb', action: 'modify', reason: 'Fix timeout' }],
        test_strategy:   'Add unit test for default timeout'
      }
    }
  }
)

result[:success]                              # => true
result[:work_item][:pipeline][:stage]         # => 'implemented'
result[:work_item][:pipeline][:branch_name]   # => 'fleet/fix-ruby-42'
result[:work_item][:pipeline][:pr_number]     # => 99
result[:work_item][:pipeline][:changes]       # => ['lib/sandbox.rb', 'spec/sandbox_spec.rb']
```

For source-bound verification, optionally include `work_item[:verification_binding]`
using the existing native Exec binding keys:

| Fields | Project-owned input |
|---|---|
| `project_ref`, `scope_ref`, `operation_id` | Existing project and verification identity. |
| `implementation_ref` | Full pinned baseline commit. |
| `manifest`, `source_set_digest` | Complete intended baseline material, including unchanged paths and project check sources, in native `SourceManifest` form. |
| `check_contract_ref`, `check_contract_digest`, `check_contract` | Independently supplied check commitment and exact JSON bytes. The native contract declares complete RSpec example IDs and RuboCop paths. |

Developer preserves the input, project references and check bytes. Its returned work
item carries a distinct derived binding with exact authored material and the observed
resulting commit, plus the immutable original `base_ref`. Validator receives that same
work item through the ordinary result path. Existing unbound authoring remains available
without creating a verification binding.

Native per-file receipts verify original-content expectations and final bytes. A failed
write/add/commit preserves existing partial material for reconciliation. An uncertain
push or PR observation returns a held work item; keep that result and reconcile the
actual effect before resubmission. Developer performs no automatic rollback over
uncertain or concurrently changed state. Workspace approval and exclusive custody
remain the caller's existing responsibility. PR observation records association with
the produced head; Validator owns the requested validation decision.

The controlled integration fixture exercises real temporary Git history, native writes,
source commitments and the actual Developer-to-Validator handoff. HTTP, model output,
outbound push and project-child execution are controlled test boundaries. It provides
no live project, provider, publication, deployment or exactly-once delivery evidence.
Native candidate verification also checks checkout cleanliness after project checks.
Projects with tracked mutable test outputs can remain unassessed; this release
preserves those files and performs no automatic cleanup over them.

The separate data-owner lifecycle fixture uses native shared-catalog migrations,
model discovery and `Developer.build_data` against one owned synthetic SQLite file.
After explicit schema bootstrap, a fresh ordinary-agent process reopens two tenants'
request revisions, binary material and synthetic effect receipts by the exact committed
identities. Both starts retain disabled custody; enabling occurs only inside scoped
test overlays. This adds local lifecycle coverage and performs no configured live-store
read, automatic activation or deployed persistence acceptance.

The thinking budget scales with attempt number: 16K tokens on attempt 0, doubling each round up to 64K.

#### `incorporate_feedback(work_item:, **)`

Called by the feedback actor when the validator rejects. Summarizes accumulated feedback (AALP pattern), increments the attempt counter, and re-enters `implement` on the existing worktree branch.

```ruby
result = Legion::Extensions::Developer::Runners::Developer.incorporate_feedback(
  work_item: {
    # ... same shape as implement ...
    pipeline: {
      stage:   'validated',
      attempt: 1,
      branch_name: 'fleet/fix-lex-exec-42',
      feedback_history: [
        { verdict: 'rejected', issues: ['Missing nil check on timeout value'], round: 0 }
      ],
      review_result: { verdict: 'rejected', issues: ['Missing nil check on timeout value'] }
    }
  }
)

result[:success]                           # => true
result[:work_item][:pipeline][:attempt]    # => 2
result[:work_item][:pipeline][:stage]      # => 'implemented'
```

When `attempt >= max_iterations - 1`, the method escalates instead:

```ruby
result[:escalate]                            # => true
result[:work_item][:pipeline][:stage]        # => 'escalated'
```

---

### `Runners::Ship`

#### `finalize(work_item:, **)`

Finalizes a validated work item: checks consent, marks the draft PR ready for review,
adds labels and posts a summary through the actual native GitHub client. It verifies
the native responses before cleanup. A selected synchronous Audit owner must return
its committed audit result; Audit remains optional when it is not loaded. Worktree
and shared fleet cache cleanup follow successful publication and selected audit.
Unknown publication, approval, audit or cleanup returns a held result; a
`shipping_uncertain` work item requires reconciliation before resubmission. The
existing public-GitHub source/client matching rule also applies here.

```ruby
result = Legion::Extensions::Developer::Runners::Ship.finalize(
  work_item: {
    work_item_id: 'uuid-001',
    repo_url:     'https://github.com/LegionIO/lex-exec.git',
    repo:         { owner: 'LegionIO', name: 'lex-exec' },
    source_ref:   'LegionIO/lex-exec#42',
    config: {
      escalation: { consent_domain: 'fleet.shipping' }
    },
    pipeline: {
      stage:    'validated',
      pr_number: 99,
      branch_name: 'fleet/fix-lex-exec-42',
      changes:  ['lib/sandbox.rb', 'spec/sandbox_spec.rb'],
      review_result: { verdict: 'approved', score: 0.94 }
    }
  }
)

result[:success]                        # => true
result[:work_item][:pipeline][:stage]   # => 'shipped'
```

If the optional native Consent owner returns consult/human_only with no permission,
`finalize` submits only to the genuine pending approval owner. The returned pending
work item carries no resume marker; the supported resume payload stays with that
owner until approval. Explicit denial and malformed replies hold with no provider
or cleanup effects. `act_notify` remains `consent_notification_required`: the native
Consent SDK provides no synchronous notification acknowledgement for this Ship path,
so it is never treated as autonomy.

The configured consent domain String is passed unchanged (default `fleet.shipping`);
the optional native owner's unknown-domain default remains consult. If that optional
owner is absent, the historical autonomous local convention remains available.

Pending approval is reported as:

```ruby
result[:awaiting_approval]   # => true
```

When the approval is granted and the message is re-delivered with `pipeline[:resumed]: true`, the consent gate is skipped and finalization completes.

---

## Helpers

### `Helpers::ChangeParser`

Parses LLM output into structured file changes. Recognizes fenced code blocks with a `# file: path/to/file` comment as the first line.

```ruby
changes = Legion::Extensions::Developer::Helpers::ChangeParser.parse(content: llm_response)
# => [
#      { path: 'lib/sandbox.rb',      content: "# frozen_string_literal: true\n..." },
#      { path: 'spec/sandbox_spec.rb', content: "# frozen_string_literal: true\n..." }
#    ]

Legion::Extensions::Developer::Helpers::ChangeParser.file_paths_only(changes: changes)
# => ['lib/sandbox.rb', 'spec/sandbox_spec.rb']
```

### `Helpers::PromptBuilder`

Builds structured LLM prompts for implementation and feedback revision rounds.

```ruby
prompt = Legion::Extensions::Developer::Helpers::PromptBuilder.build_implementation_prompt(
  work_item: work_item,
  context:   { docs: 'README contents', file_tree: ['lib/', 'lib/sandbox.rb'] }
)

feedback_prompt = Legion::Extensions::Developer::Helpers::PromptBuilder.build_feedback_prompt(
  work_item: work_item_with_history
)

# Thinking budget scales with attempt number
Legion::Extensions::Developer::Helpers::PromptBuilder.thinking_budget(attempt: 0)  # => 16_000
Legion::Extensions::Developer::Helpers::PromptBuilder.thinking_budget(attempt: 1)  # => 32_000
Legion::Extensions::Developer::Helpers::PromptBuilder.thinking_budget(attempt: 2)  # => 64_000 (cap)
```

### `Helpers::RepoMaterializer`

Generates deterministic branch names. `materialize` retains the historical scalar
arguments and additionally requires the actual native `work_item:` with matching
repository and task identity, plus an optional existing `credential_provider:`.
It delegates to native Exec materialization and caches the returned branch only
after a successful workspace receipt. Missing context returns
`materialization_context_required`; no path-only success is fabricated. The ordinary
implementation runner already uses native Exec directly.

```ruby
Legion::Extensions::Developer::Helpers::RepoMaterializer.branch_name(
  repo_name:  'lex-exec',
  source_ref: 'LegionIO/lex-exec#42'
)
# => 'fleet/fix-lex-exec-42'

Legion::Extensions::Developer::Helpers::RepoMaterializer.repo_cache_path(
  owner: 'LegionIO',
  name:  'lex-exec'
)
# => '/Users/you/.legionio/fleet/repos/LegionIO/lex-exec'
```

### `Helpers::FeedbackSummarizer`

AALP (Adaptive Accumulating Loss Prevention) pattern — collapses growing feedback history into a single deduplicated summary entry to prevent O(n²) context growth across rejection rounds.

```ruby
history = [
  { verdict: 'rejected', issues: ['Missing nil check', 'No test'], round: 0 },
  { verdict: 'rejected', issues: ['No test', 'Timeout too short'],  round: 1 },
  { verdict: 'rejected', issues: ['Timeout too short'],             round: 2 }
]

Legion::Extensions::Developer::Helpers::FeedbackSummarizer.needs_summarization?(
  feedback_history: history, threshold: 2
)
# => true

Legion::Extensions::Developer::Helpers::FeedbackSummarizer.summarize(
  feedback_history: history
)
# => [{ verdict: 'rejected', issues: ['Missing nil check', 'No test', 'Timeout too short'],
#        round: 2, summarized: true, source_rounds: [0, 1, 2] }]
```

---

## Transport

| Queue | Routing Key | Purpose |
|---|---|---|
| `lex.developer.runners.developer` | `lex.developer.runners.developer.implement` | Incoming implement jobs |
| `lex.developer.runners.feedback` | `lex.developer.runners.developer.incorporate_feedback` | Feedback revision jobs |
| `lex.developer.runners.ship` | `lex.developer.runners.ship.#` | Finalization jobs |

Exchange: `lex.developer` (topic, durable)

---

## Settings

All settings read from `Legion::Settings.dig(:fleet, ...)`:

| Key | Default | Description |
|---|---|---|
| `:fleet, :github, :token` | — | Existing callable clone credential provider; API credentials remain native GitHub-owned |
| `:fleet, :implementation, :max_iterations` | `5` | Max LLM attempts before escalation |
| `:fleet, :feedback, :summarize_after` | `2` | Rounds before AALP summarization kicks in |
| `:fleet, :llm, :thinking_budget_base_tokens` | `16_000` | Base thinking budget |
| `:fleet, :llm, :thinking_budget_max_tokens` | `64_000` | Cap on thinking budget |
| `:fleet, :workspace, :worktree_base` | `~/.legionio/fleet/worktrees` | Worktree directory |

---

## Development

Implementation and shipping orchestration live in their non-runner helper owners.
The remotely discovered runner operations and existing transport bindings are
unchanged. Full-suite custody scenarios and the two-process reopen fixture use
native data-only startup in owned temporary stores, with explicit test overlays.
They preserve tenant, binary material, revision, terminal and lost-CAS evidence;
they do not establish the ordinary daemon's deployed store identity. Shipping
fixtures control HTTP and selected optional-owner boundaries without live effects.


```bash
bundle install
mkdir -p tmp
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
bundle exec rubocop -A
```

SQLite compiles from source for Ruby 4.1 preview development environments so its
native extension matches the preview ABI. Stable Ruby uses normal platform resolution.

## License

MIT. See [LICENSE](LICENSE).

## Reading project outcomes

`Requests.status(project_ref:, request_ref:, **)` and the pure helper
`Legion::Extensions::Developer::Helpers::RequestStatus.read(project_ref:, request_ref:, task_context: nil, **)`
read existing owner-scoped request, assignment, effect and material records. Neither
submits work. A committed terminal result returns its original operation/input/receipt
references and digests, raw `result` document and original `effect` receipt. An actual
independent Eval assessment additionally returns `assessment` with its custody
`reference`, `digest`, raw `artifact`, producer `effect` and operation/input identity.
An artifact-only Factory receipt remains a technical result with unassessed quality.
Missing terminal evidence stays pending; conflicting evidence returns unavailable.

Construction uses public `Legion::LLM.chat` with native model selection and eligible
tool discovery. Requests and Construction declare their complete continuation results
for native Host persistence before Tasker checks installed relationships.

Original imported material descriptors may declare
`source: { native_task_ref:, function_id:, scope_ref:, source_operation:, input_ref:, input_digest: }`.
The first Request insertion captures its actual native recording task/function and exact
material commitments in nullable `original_recording_context` metadata. Reads project
those source fields only when they match that server-recorded context and the original
input declaration. The catalog label stays separate from native operation identity.
Historical rows have no backfill and cannot gain verified provenance from a descriptor
alone. The additive fleet and LOCAL Request migrations preserve existing bytes and rows.
Storage records provenance; it does not award an independent assessment.

Results can also record an actual Validator `project_measurement` without a construction
candidate. It retains the original measurement and verification commitments, recording
an observed, failed or unassessed technical outcome. Factory-selected Results additionally
verify the original Factory producer effect and exact receipt role. Missing selectors,
changed selectors and required-next failures hold without a successful routing result.

For recovery only, `RequestStatus.read` accepts the saved `invocation_ref` and
`invocation_digest` alongside the original public pair. It reopens that exact
owner/tenant-scoped row and returns `recovery_only: true`, the original native origin
pair and `original_request` as the raw immutable request Hash. The current task context
is retained. Known-digest `read_material` and `effect` accept the same optional origin
references to read original assignments, source, candidate and implementation material.
Missing, conflicting or ambiguous origin data never selects the latest revision.
This read makes no eligibility decision and creates no task, proposal or effect.

An explicit `outputs.implementation` slot can record a static Exec implementation.
Its `exec_manifest` template declares the intended final paths, roles and integer modes,
plus explicit `entry`, `receiver`, `method`, `calling_convention: 'keyword'` and dependency
name/version commitments. Construction fills only actual byte lengths/hashes/bytes from
the permitted edited source set, uses the server's configured runtime/isolation limits,
and commits the resulting `implementation` material. The candidate contains its exact
`implementation_ref`, `implementation_digest` and `implementation_source_set_digest`.
The existing candidate `source_set_digest` remains the original parent commitment;
`parent_source_manifest` and `original_request` keep that parent vector distinct.
No execution receipt is created by this static adaptation. Observation can consume
that exact implementation through its declared material reference and public input.
Independently assessed construction first verifies the actual sealed evaluator and
keeps its exact expected/control/verifier material references out of authoring inputs.

Selected suite verification requires Exec 0.1.29's existing synchronous
`ProjectVerification#produce` helper. The original immutable verify assignment carries
`project_root` (the explicitly approved canonical local workspace) and the existing
nine-key `verification_binding` with reviewed complete source/check bytes. Workspace
placement does not erase or manufacture a workload tenant. `Verification.record`
executes that helper in its actual current native job, preserves actual ordered child
execution references, and commits the report through the ordinary material owner.
Legacy `producer_result` remains accepted as input but cannot establish execution.
Missing eligible source is a clean refusal. The actual source marker is saved in the
existing effect transition before report publication; incomplete recovery never
relaunches checks, and historical receipts without that source remain unverified.
`RecordedMaterial.read` also exposes exact `material_bytes` alongside its decoded artifact.

The current native LLM audit proves exact captured Canonical fields and selected
callable return, while submission/conformance and remote consumption remain unknown.
Matching source ranges therefore remain an inspectable unknown observation, with no
fresh-use credit. Cache replay never establishes fresh context consumption. Ordinary
authoring remains available while stronger evidence is absent.

For an ordinary observed String used as context, predeclare `observe.outputs.context`
with role `context`, expected absence and a byte budget. The following operation declares
`context_projection: { schema: 1, label:, required:, max_bytes: }`. Observe stores the exact
UTF-8 `observation.output` bytes only after matching `raw_string_sha256`; its original
completed effect adds the genuine acknowledgement under `observed_result.context_output`.
The normal committed successor assignment receives a schema-1 `context` document pointing
to that raw material. Its lineage preserves actual producer/task, public input pair,
raw output pair, full observation material pair, and separate raw/serialized/source-set/
implementation/execution commitments where present. The enclosing observation JSON is
never used as the relevant-file text. Replay reopens the same output and assignment;
non-String, over-budget or unverifiable output does not route a successful empty input.
Initial materials cannot preseed declared output/effect references. Generic initial
input materials remain supported. Unknown/replayed context observations retain their
original receipt identity; they never gain fresh-use credit.
