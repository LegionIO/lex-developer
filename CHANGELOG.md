# Changelog

## [0.1.5] - 2026-12-31

### Fixed
- Preserve native add, commit, push and pull-request outcomes; hold uncertain publication instead of repeating authoring.
- Use the actual owned workspace and verified registered repository destination, with bounded native writes and readback.
- Derive optional candidate verification bindings from pinned project material and the resulting commit while retaining independent project checks.
- Extract pull-request identity from the native GitHub response envelope and reobserve reused PRs against the actual produced head.
- Hold source/provider-instance mismatches before generation instead of sending a request to the default public endpoint.

## [0.1.4] - 2026-12-31

### Fixed
- Preserve the native fanout dead-letter exchange while keeping the Developer exchange topic-based.
- Declare distinct implementation, feedback and shipping queue bindings through the native extension transport hook, preserving the existing feedback runner route.

## [0.1.3] - 2026-12-30

### Fixed
- Recover the identical scoped winner after a competing effect transition wins compare-and-swap; keep contradictory evidence conflicting.
- Read scoped winning rows under the native transaction lock when recovering competing request, material and effect writes.

## [0.1.2] - 2026-12-30

### Added
- Opt-in tenant-scoped immutable project requests and binary material through native Data models and migration discovery.
- Synchronous project material helpers, exact revision lookup and generation-checked external-effect evidence with immutable replay receipts.
- Canonical schema-1 receipt and successor-input commitments, with recovery across Data connection reopen.

### Fixed
- Preserve the planner's shared context cache keys with native helpers, retain context in implementation and feedback prompts, and extract typed LLM responses.
- Keep runner logging and malformed-context handling visible while splitting implementation work into focused private methods.
- Build the SQLite test extension from source on Ruby 4.1 previews to match the preview ABI.

## [0.1.1] - 2026-04-22

### Fixed
- Add missing `Runners::Feedback` module; resolves `NameError: uninitialized constant` during actor subscription prepare
- Add `include Legion::Extensions::Helpers::Lex` to all runner modules (`Developer`, `Ship`, `Feedback`)
