# Roadmap

What is planned for Magpie after 0.9.0, in the order it is likely to happen.
Nothing here has a date, and the order can change. Released work is in the
[changelog](CHANGELOG.md).

## How work is chosen

Magpie already wraps every user-scoped route of the Dropbox API v2. New work
has to pass three tests:

- **It helps someone ship an application.** The starting point is a problem
  developers report, not an endpoint that could be wrapped more prettily.
- **Other Dropbox libraries do not solve it.** The official SDKs expose the
  endpoints and leave the orchestration to each application. That
  orchestration is where Magpie adds something.
- **It does not rebuild Dropbox.** Magpie drives the API. It does not copy
  Dropbox's behaviour into the client, mirror an account locally or become a
  sync engine.

## Next

### 1. Confirm the 0.9.0 uploads against a real account

Batch commits and resumable uploads are tested offline against the published
API contract. Two things are still unproven:

- the opt-in tests in `test/dropbox_integration_test.exs` for a batch commit
  and for an interrupted upload resumed from a checkpoint have not run against
  Dropbox yet;
- whether Dropbox reports `too_many_write_operations` as a 429 or as a tagged
  409. Magpie handles both; one of the two branches may turn out to be unused.

Anything these runs turn up ships as a 0.9.x patch.

### 2. Team spaces: `Dropbox-API-Path-Root`

Accounts that belong to a team with a team space cannot reach content outside
their own member folder unless requests carry a `Dropbox-API-Path-Root`
header. Magpie has no way to set it today. Every official SDK has this, so it
is a gap to close, not a new idea.

Planned shape: a client option that selects the root (home, a namespace, or
the team root), with Dropbox's path-root errors arriving as ordinary
`%Magpie.Error{}` values. Team administration (`/team/*`) stays out of scope.

### 3. Serving private files through Phoenix

Magpie covers uploads from LiveView, but nothing helps deliver a private
Dropbox file to a browser. Applications end up buffering whole files or
handing out temporary links they cannot revoke.

Planned shape: a helper that streams a file through a `Plug.Conn` and honours
`Range` (video seeking, resumable downloads) and answers `304` when the
browser already has the current revision.

### 4. A stateful Dropbox fake for tests

There is no Dropbox equivalent of MinIO or LocalStack. Applications stub each
request by hand, and the three example apps in this repository carry copies of
the same hand-written fixture.

Planned shape: an in-memory fake, used only in tests, that keeps state across
calls: revisions, write conflicts, cursors, upload sessions and injected
failures.

This is the largest item and the one closest to rebuilding Dropbox, so its
scope is fixed in advance: it answers the requests Magpie itself makes, well
enough to test an application's logic. It is not a server, and it does not
aim to reproduce Dropbox's behaviour beyond that.

## Undecided

### `Magpie.Watcher`

A supervised process that follows a folder over longpoll and webhooks was on
an earlier roadmap. Since then 0.8.0 shipped the building blocks instead
(incremental listings, cursors, webhook validation) and left cursor storage
and scheduling to the application, with recipes in the
[incremental guide](guides/incremental.md).

A watcher that owns the cursor quickly becomes a sync engine, which is out of
scope. It will be built only if a version that stays a thin supervisor over
the existing primitives proves worth having. Otherwise this entry is removed.

## Before 1.0

- The public API has been stable since 0.7. 1.0 freezes it.
- `Magpie.Paper.*` is deprecated but kept, because the routes are still in
  Dropbox's API spec. The modules go when Dropbox removes the routes.

## Ongoing

- **Spec sync.** Each update Dropbox publishes to its API spec is checked
  against the wrapped routes. The last one covered is December 2026.
- **Tests.** Line coverage is 100% and CI fails below that, on Elixir 1.15,
  1.18 and 1.20.

## Out of scope

- Dropbox Business team administration (`/team/*` routes).
- A sync engine or a local mirror of an account.
- Client-side copies of things Dropbox already does, such as conflict
  resolution, search or thumbnail generation.
