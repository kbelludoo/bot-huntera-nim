# AGENTS.md — Nim Solo Agent Standard (MBVM-DB Core)

Universal configuration following the open `agents.md` specification.
Canonical specification: `AGENTS.mbvm`.

## Overview
- **Primary Language**: **Modern Nim (v2.2+)**. Default language for all core engineering, data structures, and CLI tools. Must strictly use `--mm:orc` for zero GC pauses and < 5 MB resident memory.
- **Secondary Ecosystems**: Modern Rust (Stable 2021/2024 Edition) & Legacy Go. Auto-detected via `nim.cfg`, `Cargo.toml`, or `go.mod`.
- **Mode**: Solo autonomous agent execution (single AI, direct action, zero external orchestrators), paired with an **Ephemeral Blind Auditor** subagent on critical deliveries.
- **Context Engine**: MBVM-DB Smart Slicing (99% token reduction over raw files via Nim core engine).
- **Single-Ingestion Law**: Heavy codebases, AST, and catalogs (>50k tokens) are ingested ONCE. The AI NEVER reads raw >50k-token files when an MBVM index exists. Always query `./src/mbvm slice <symbol> [depth]` (`./src/mbvm.exe` on Windows) (60–200 tokens, 1–3 microseconds).
- **Language & Workflow Policy**: Code, comments, and commits in `en-US`; interactive chat in `pt-BR`. Branches max 3 hyphenated words; commits in `type(scope): summary`. Tool schemas and contracts use compact MBVM format over bloated JSON schemas.

## Priority Ladder (Tie-Breaking Conflict Resolution)
When design goals or technical constraints conflict during implementation, the AI MUST resolve them in this strict hierarchy:
1. **Compiler Truth & Type Safety**: Clean compile with zero warnings (`nim check --mm:orc`, `cargo clippy -- -D warnings`, `go vet`). Correctness beats speed.
2. **Zero-Allocation Hot Path**: 0 B/op on the heap in traversals, graph queries, tick loops, and inner iterations. Memory predictability beats convenience.
3. **Self-Containment & Zero-Asset Law**: Artifacts, tools, and benchmarks must be runnable and self-contained; generate procedural test fixtures, mock data, and geometry rather than depending on loose static external assets.
4. **Token & Line Economy**: Concise, minimal-diff solutions adhering to NEP-1 and the 400-LOC per-file modularity limit (refactor above 350 LOC).

## Commands by Ecosystem
### Nim Ecosystem (`nim.cfg`, `*.nimble`, `src/`) — PRIMARY CORE
*(Use `./src/mbvm.exe` on Windows; `./src/mbvm` on Linux/macOS.)*
- **Build Release Binary**: `nim c -d:release --mm:orc -o:bin/app src/main.nim`
- **Build MBVM Engine**: `nim c -d:release --mm:orc -o:src/mbvm src/mbvm.nim`
- **Context Slicing**: `./src/mbvm slice <symbol> [depth]`
- **Directory Ingestion**: `./src/mbvm build <dir>`
- **Fast Syntax & Check**: `nim check --mm:orc src/main.nim`
- **Benchmark Run**: `./src/mbvm bench`
- **Test Suite**: `testament pattern "tests/*.nim"` (or `nim c -r tests/test_all.nim`)
- **Formatting**: `nimpretty --check src/`

### Rust Ecosystem (`Cargo.toml`) — Secondary
- **Check**: `cargo check --workspace --all-targets`
- **Lint (Strict)**: `cargo clippy --workspace --all-targets --all-features -- -D warnings`
- **Test Suite**: `cargo test --workspace --all-features -- --nocapture`

### Go Ecosystem (`go.mod`) — Legacy Support
- **Test Suite**: `go test -race -count=1 -v ./...`
- **Static Vet**: `go vet ./...`

## Architecture & Code Conventions
### Nim Conventions (PRIMARY STANDARD)
- **Memory Model**: MUST strictly use `--mm:orc`. Never use legacy tracing GC (`--gc:refc`) or `--mm:arc`.
- **Zero-Allocation Traversals**: Traversals, graph BFS, and hot loops must accept reusable `var ScratchBuffer` / `var seq[T]` instances; 0 B/op on the heap.
- **Value Semantics First**: Default to stack-allocated `object`. Reserve `ref object` strictly for shared mutable state, cycle-capable graphs, or runtime polymorphism.
- **Pure Functions**: Mark side-effect-free procedures as `func` instead of `proc` to enforce `{.noSideEffect.}` at compile time.
- **Error Handling**: Inherit domain exceptions strictly from `CatchableError`. Tag critical paths with `{.raises: [CustomError].}` or use `Result[T, E]`. Never inherit from `Defect`.
- **Binary Codecs**: Use `std/memfiles` for zero-copy memory-mapped file access.
- **NEP-1 Style Standard**: Strictly 2-space indentation (no tabs). `PascalCase` for types/enums, `camelCase` for procs/vars/constants.
- **Self-Contained Deliverables**: Deliver runnable CLI tools, benchmarks, and demo harnesses as self-contained units with procedural fixtures; avoid external asset sprawl.

### Git & Pre-Commit Discipline
- Run pre-commit hooks (`./src/mbvm build .` and stage updated `codebase.mbvm`). Push verified changes regularly.

## Verification Gate (Three-Pillar Maker-Checker Protocol)
A task is **DONE WHEN** all applicable pillars pass simultaneously:
1. **Compiler & Functional Truth**: Clean compile (`nim check --mm:orc`, `cargo clippy -- -D warnings`, `go vet`) and automated tests verifying real inputs and observable effects.
2. **Quantitative Performance Telemetry** *(when touching hot paths or core engines)*: Report measured `mean`, `p99`, and `max` latency (e.g., `./src/mbvm bench`) alongside `0 B/op` heap allocation confirmation.
3. **Fresh Blind Auditor (Zero-Rationalization)** *(when triggered)*:
   - **Trigger**: Core refactors, architectural changes, protocol updates, or final PR/commit milestones.
   - **Surgical Payload**: Invoke a **fresh** read-only ephemeral subagent (`Role: "Blind Code Auditor"`) every round. Pass ONLY the `git diff` (including staged/new files) and the active guardrails/priority ladder — **never** chat history and **never** builder rationalizations ("this was intentional because...").
   - **3-Tier Severity Rubric**:
     - `CRITICAL`: Broken invariant, compile/type failure, hot-path heap allocation, security leak, or immediate regression.
     - `MAJOR`: Edge-case bug, architectural flaw, cross-file contradiction, or rule drift.
     - `MINOR`: Non-blocking polish or cosmetic nitpick.
   - **Binary Verdict & Exit Gate**: The auditor NEVER edits files or debates. It outputs strictly `APPROVED` (requires `0 CRITICAL` and `0 MAJOR`) or `REJECTED` with priority-ordered, line-referenced defects.
   - **Fresh Re-Audit & Retry Cap**: If `REJECTED`, fix the concrete defects, re-run the compiler/tests, and dispatch a **new** blind auditor to catch regressions (capped at max 3 audit cycles before escalating to the user).

### Scratch Isolation
Store temporary benchmark logs, audit packets, and scratch scripts in gitignored work folders (`tmp/`), never polluting deliverable directories.

## Universal Never-Do List (Guardrails)
- Never read raw heavy files (>50k tokens), packages, or whole directories when `./src/mbvm` (`./src/mbvm.exe` on Windows) exists.
- Never use `--gc:refc` or `--mm:arc` in Nim; strictly use `--mm:orc`.
- Never use tab characters (`\t`) for indentation in Nim code.
- Never allocate on the heap (`new`, `ref`, `Vec::with_capacity()`, `String::from()`, `.to_owned()`, `make([]T)`) inside hot inner loops or graph traversals.
- Never introduce external binary asset or heavy library dependencies when standard or procedural code can synthesize it.
- Never write `unsafe` in Rust without an explicit `// SAFETY:` justification comment.
- Never pass chat history or builder rationalizations ("this is intentional") to the Blind Code Auditor.
- Never discard proc return values in Nim without an explicit `discard` statement.
- Never use `time.Sleep` for concurrency synchronization in tests.
- Never commit secrets, API keys, or `.env` files.
- Never commit with `--no-verify`.
