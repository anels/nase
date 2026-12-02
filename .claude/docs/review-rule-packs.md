# Review Rule Packs

## Contents

- How packs are used
- csharp
- typescript
- python
- sql
- workflows

Language packs that `review-coverage.py plan` selects by file extension and pastes into the prompt of each reviewing agent. A spawned agent does not load this file, so the text travels inline. `plan` reads only the `## <pack>` sections below, so keep one section per pack and no other level-2 heading that matches a pack name.

## How packs are used

Each pack is a checklist of defect classes, not a style guide. Every bullet names a trigger and, where a common false positive exists, the exception that makes it a non-finding. A pack never raises severity. A finding still needs the diff-introduced test, a concrete trigger scenario, and the Step 4 gates in `discuss-pr-analysis.md`.

The first line of each pack sets the stance. Precision beats recall here, because the checklist exists to focus attention, not to widen the net.

The C# pack is adapted from the review rule documents in [alibaba/open-code-review](https://github.com/alibaba/open-code-review) (`internal/config/rules/rule_docs/csharp.md`, Apache-2.0). The category structure and several exception clauses come from there. The other packs follow the same shape and are written for this workspace.

## csharp

> Favor precision over recall. Report only defects likely to cause wrong behavior, a security hole, a resource leak, or a material performance problem. Skip anything `dotnet format`, an analyzer, or `.editorconfig` already enforces. Check the target framework, language version, and whether nullable reference types are enabled before raising a nullability or compatibility finding.

- Null: a value the surrounding code can reach as `null` is dereferenced (a field a constructor path leaves unset, an `out` value after a failed `Try` call, an unchecked lookup result). `!` applied where nullability is not established locally. A public API annotated non-nullable while one path returns `null`. Do not flag annotations in a project without nullable reference types enabled.
- Disposal: an `IDisposable` or `IAsyncDisposable` this code owns (stream, `DbConnection`, `SemaphoreSlim`, timer, `CancellationTokenRegistration`) with no `using`, `await using`, or `try/finally` covering exceptions and early returns. A dependency the container injected and disposes is not this code's to release. A new `HttpClient` per request where socket exhaustion is realistic.
- Async: `async void` outside an event handler. `.Result`, `.Wait()`, or `GetAwaiter().GetResult()` on a path that can need async progress. A `CancellationToken` accepted but not passed to a call that takes one. A `Task` started and never awaited, returned, or observed (a deliberately detached task with explicit error reporting is fine). Shared mutable state touched from concurrent continuations without synchronization.
- LINQ and collections: a deferred query enumerated twice when the source is a database call or has side effects. `First()`, `Single()`, or a dictionary indexer on non-constant input without proving the element exists. A deferred query capturing a loop variable or a disposed context. A query per element of an outer loop, or an in-memory filter after the provider already fetched the table.
- Equality and value types: `Equals` without `GetHashCode` (or the reverse), or either over mutable state used as a dictionary key. A mutable struct whose write lands on a copy and is lost. `DateTime` mixing `Utc`, `Local`, and `Unspecified` where an offset matters.
- Trust boundaries: untrusted input reaching SQL, shell, file path, URL, deserializer, or rendered HTML without parameterization, validation, or encoding. A secret or connection string in source, logs, or an exception message. A deserializer that resolves arbitrary types from untrusted input. A bound request model that exposes fields the endpoint should not accept. `throw ex` that discards the stack where the failure must propagate.
- Public contract: a changed public signature, DTO property, route, or enum value, or a default the old code produced and the new code no longer does. Use the contract-edge scan before judging impact.

## typescript

> Favor precision over recall. Skip anything ESLint, Prettier, or `tsc --strict` already catches in this repo. Read `tsconfig.json` and the lint config before raising a typing or strictness finding.

- Async: a promise created and neither awaited, returned, nor given a `.catch`. `await` inside a loop where the calls are independent and the volume is material. `forEach` with an `async` callback whose result is expected to be awaited. A `catch` that logs and continues while the caller still reports success.
- Types: `as` or `!` that hides a reachable `undefined` or `null`. `any` that crosses a module boundary and reaches a consumer. A runtime check missing for data parsed from `JSON.parse`, a request body, or `localStorage` that the type system assumes is valid.
- State and effects (React and similar): a stale closure in an effect or callback because of a missing dependency. Missing cleanup for a timer, listener, or subscription. State derived from props and stored separately so the two drift. A list `key` that is an index where items reorder.
- Equality and coercion: `==` against a value whose coercion changes the result. Truthiness checks that treat `0`, `""`, or `NaN` as absent. `Date` arithmetic across time zones.
- Trust boundaries: `innerHTML` or `dangerouslySetInnerHTML` with unsanitized data. A value interpolated into a URL, a shell command, or a SQL string. A token or secret in client-bundled code, logs, or error text. A redirect target taken from the request.
- Module contract: an exported function, type, or package entry changed or removed. A new default that alters behavior for existing callers. Use the contract-edge scan before judging impact.

## python

> Favor precision over recall. Skip anything `ruff` or the repo's formatter already enforces. Check the supported Python version before raising a syntax or stdlib finding.

- Mutable default arguments, or a module-level mutable shared across requests or threads.
- Resources: a file, socket, subprocess, or connection opened without a context manager or `finally`. A subprocess call without a timeout where a hang is realistic. `subprocess` with `shell=True` and interpolated input.
- Exceptions: a bare `except:` or `except Exception:` that swallows the error and continues. `raise` replaced by `raise X` that drops the cause where it matters (use `from`). An error returned as a value that callers never check.
- Async: a blocking call inside `async def`. A coroutine created and never awaited. `asyncio.create_task` whose reference is dropped so the task can be collected early.
- Data handling: `open()` without an explicit encoding where files are cross-platform. `json` or `yaml.load` on untrusted data (`yaml.load` without a safe loader). `pickle` of untrusted input. Path joins that accept `..` from input.
- Public contract: a changed function signature, CLI flag, exit code, or output shape that another script or repo parses.

## sql

> Favor precision over recall. Say which engine the file targets before raising an engine-specific finding.

- Join and null semantics: a `LEFT JOIN` whose right-side filter in `WHERE` turns it into an inner join. `NOT IN` over a nullable column. `COUNT(col)` read as a row count. A join key that is not unique, so rows multiply.
- Aggregation and windows: a `GROUP BY` that drops a needed dimension. A window frame or `ORDER BY` that is nondeterministic on ties. A date bucket that mixes time zones or half-open and closed ranges.
- Schema change: `DROP` or `RENAME` of a column or table that another repo, view, report, or job reads. A `NOT NULL` or a default added to a populated table without a backfill. Run the contract-edge scan on every changed object name.
- Performance: a full scan on a large table, a function on an indexed column in `WHERE`, or a correlated subquery per row, where the volume makes it material.
- Safety: a migration with no rollback path, or a destructive statement without a guard. Dynamic SQL built from input.

## workflows

> Favor precision over recall. A workflow change is small but runs with repository privileges, so verify behavior at the exact revision of each action it uses.

- Pinning: a third-party action referenced by a movable tag or branch instead of a commit SHA. A `uses:` for an action whose behavior the change depends on, read at its default branch instead of the consumed revision.
- Permissions and secrets: a broader `permissions:` than the job needs. A secret passed to a step triggered by `pull_request_target` or by untrusted fork code. A secret echoed or written to logs or an artifact.
- Injection: `${{ github.event.* }}` or another user-controlled value interpolated directly into a `run:` script.
- Triggers and conditions: a changed `on:` filter or `if:` that silently stops a required check from running. A `continue-on-error` that hides a failing gate.
- Transitive guarantees: an external action's await semantics, an SDK exit-code contract, or a file fetched at runtime that the job's correctness rests on. Trace it before accepting the author's justification.
