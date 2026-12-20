# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.9.0] - 2026-12-20

Uploads that survive failures.

### Added

- `Magpie.Storage.put_many/3` accepts `commit: :batch`: the bytes of every
  entry are sent concurrently into upload sessions and all files are committed
  by a single `upload_session/finish_batch_v2` request, instead of one commit
  per file competing for Dropbox's write lock. Results keep the same shape and
  order; entries Dropbox reports as not written (`too_many_write_operations`)
  are committed again by themselves
- resumable file uploads: `:on_checkpoint` hands a `Magpie.UploadCheckpoint` to
  the application as an upload session advances, and `:resume` continues from
  a saved one after a crash or a restart, on `Magpie.Storage.put/4` and
  `Magpie.Files.upload_file/4`. `Magpie.UploadCheckpoint.dump/1` and `load/1`
  convert it to and from a JSON-friendly map. A resumed upload is verified
  against the local file's content hash unless `verify: false` is given
- `Magpie.Error.too_many_write_operations?/1` and
  `Magpie.Error.correct_offset/1`

### Changed

- an upload session chunk whose request failed with a timeout, a lost
  connection, 429 or 5xx is sent again; when the first attempt had reached
  Dropbox, the `incorrect_offset` answer is recognised and the upload continues
  without storing the chunk twice. Until now any such failure lost the upload
- a commit Dropbox refused with a rate limit or `too_many_write_operations` is
  repeated, for single-request uploads, upload sessions and batches. A commit
  whose response was lost is still never repeated
- both follow the client's `:retry` setting (`retry: false` disables them) and
  emit `[:magpie, :request, :retry]`. See the upgrading guide

### Removed

- **Breaking:** `Files.create_folder_to_struct/2`,
  `delete_folder_to_struct/2` and the `Magpie.Folder` struct, deprecated since
  0.4.0. `create_folder/2` and `delete_folder/2` return typed metadata

### Documentation

- tracks the December 2026 Dropbox API spec update, the only one since 0.8.1
  to touch a wrapped route: `Magpie.Sharing.unshare_folder/3` documents the
  new `folder_is_inside_shared_folder` and `folder_contains_shared_folder`
  error tags. Both arrive in `%Magpie.Error{}` like any other tag; the new
  `folder_contains_shared_folder` permission-denied reason needs no change
- removed a leftover release note comment from the 0.8.0 entry
- `ROADMAP.md` is back in the repository: what is planned next, what is
  undecided and what stays out of scope

### Tests

- the suite now exercises every line of the library (100% line coverage, up
  from 94.5%), and CI fails when coverage drops below that (`coveralls.json`).
  Getting there removed option checks that could never fail, because the
  same values had already been validated when the options were read

## [0.8.1] - 2026-11-19

Tracks the August–November 2026 Dropbox API spec updates that touch routes
Magpie already wraps. No wrapped route was removed: the dropped
`sharing/remove_file_member` was already replaced by `remove_file_member_2`.

### Added

- `Magpie.Error.insufficient_space?/1` — matches every "out of room" tag
  Dropbox now sends: `insufficient_space`, plus the new
  `team_folder_insufficient_space`, `member_folder_insufficient_space`,
  `team_folder_insufficient_quota` and `member_folder_insufficient_quota`
  (and `insufficient_quota` on copy/move)
- `Magpie.Error.upload_traffic_limit?/1` for the new
  `upload_traffic_limit_reached` error (monthly upload allowance used up)
- `%Magpie.SharedLink{}` now keeps the `SharedLinkMetadata` fields `id`,
  `name`, `path_lower`, `expires`, `link_permissions` and the new
  `preview_type` and `created_timestamp`, instead of only `path` and `url`

### Changed

- `Magpie.Files.UploadSession.append_batch/3` raises `ArgumentError` for more
  than 500 entries — Dropbox lowered the limit from 1000
- `Magpie.Files.get_thumbnail_v2/3` docs cover the new
  `"preserve_transparency"` option (PNG/WebP only) and `"exclude_media_info"`
- `Magpie.Files.search/3` docs warn against `"file_status" => "deleted"`,
  which Dropbox deprecated as non-functional
- `Magpie.Account`, `Magpie.OpenId.userinfo/1` and the examples guide say to
  key users on `account_id` / `sub`, never on email, per Dropbox's new
  guidance

- Raised dependency minimums to the latest stable releases: `req` ~> 0.7.5
  (fixes SigV4 signing on retries and 303 redirect method), `jason` ~> 1.4.5,
  `telemetry` ~> 1.4, and for dev/test `plug` ~> 1.20, `excoveralls` ~> 0.18.5,
  `ex_doc` ~> 0.40.

## [0.8.0] - 2026-10-01

### Added

- `Storage.list_page/3` and `Storage.continue_list/3` with typed `Magpie.ListPage`
  results for bounded listings, external checkpoints and later change polling
- `Files.ListFolder.get_latest_cursor/3` accepts listing options, including
  recursive cursors for future changes without fetching an initial listing;
  the existing two-argument call remains unchanged
- `Magpie.CursorError` preserves Dropbox reset diagnostics and explicitly requires
  state reconstruction without silently replacing a saved cursor; malformed-cursor
  HTTP 400 responses remain `Magpie.Error` because there is no stable reset tag
- framework-independent `Magpie.Webhook` challenge responses, HMAC-SHA256
  verification of original body bytes with constant-time digest comparison,
  and account notification decoding; unsupported signed JSON objects are
  acknowledged as `:ignored` without enqueueing
- optional `Magpie.Webhook.Plug` endpoint before body parsers, with bounded raw
  body reading and application-owned enqueue callbacks; empty account lists skip
  enqueueing and invalid resolved secrets/callback returns raise explicit errors
- incremental scanner, recovery, Phoenix/Plug, optional Oban and consumer testing
  recipes, with executable scanner examples and offline regression coverage

### Changed

- additive release: existing list, stream and low-level endpoint contracts remain
  unchanged; no new runtime dependency or minimum version change
- cursors, account serialization, persistence and idempotent processing remain
  the consumer's responsibility; no synchronization engine or event history

## [0.7.2] - 2026-09-21

### Fixed

- `Magpie.Files.ListFolder.longpoll/3` reached a route that does not exist on
  the RPC host: Dropbox serves the longpoll from `notify.dropboxapi.com` and
  rejects it when the request carries an `Authorization` header
- the longpoll now waits for the requested timeout plus the jitter Dropbox
  adds, instead of giving up at the configured `receive_timeout`

### Added

- `is_restorable` on `Magpie.FileMetadata`, filled in by calls that ask for
  `"include_restorable_info" => true`
- a timeout argument on `longpoll/3` (30 to 480 seconds, default 30)
- `:notify_url` client option, also settable with `config :magpie, notify_url:`

## [0.7.1] - 2026-09-20

### Added

- runnable order inbox example with CSV validation, duplicate prevention,
  persisted receipts, and recovery after interrupted report/archive work
- verified backup example with revision manifests, restore drills, integrity
  checks, and a retention plan that leaves deletion to the operator
- document search example with SQLite full-text indexing, ranked excerpts,
  saved Dropbox cursors, deletion handling, and transactional rebuilds
- offline demos, tests, English guides, and CI checks for all three examples

### Documentation

- link the standalone example projects from the README

## [0.7.0] - 2026-09-19

Client-specific settings and stricter option validation.

### Added

- `Client.new/2` and `Client.with_options/2` for isolated HTTP options, endpoint
  URLs, retry policy and cooperative execution budgets; `request: [...]`
  overrides on all Storage operations
- execution budgets shared across Storage listing pages and upload sessions,
  with `%Magpie.TimeoutError{}` when the budget runs out
- per-token-server OAuth `req_options`, also available as `oauth_req_options`
  when a client creates its own token server
- API error `endpoint`, `attempts`, and `retry_after` (milliseconds),
  `Error.diagnostics/1`, `Error.required_scope/1`, and local
  `Client.missing_scopes/2` checks that distinguish unknown grants
- account labels, attempt counts and retry delays in request Telemetry
- configuration and testing guides, real HTTP loopback tests, and an opt-in
  Dropbox contract test for a dedicated account
- CI test matrix for Elixir/OTP 1.15.8/26.2, 1.18.4/27.3 and 1.20/29

### Changed

- Storage and high-level Files uploads reject invalid and unsupported options
  before I/O; invalid common batch options fail before starting workers, while
  per-item failures remain isolated. See the upgrading guide.
- retry and HTTP configuration precedence is operation, client, then application;
  retry policies replace rather than merge, HTTP options merge by key
- file streaming selects the appropriate API for Elixir 1.15 and newer versions

Write defaults remain `mode: "add", autorename: true`. Mutations and downloads
streamed to disk do not gain automatic transient retries.

## [0.6.3] - 2026-09-13

### Fixed

- redact token server state and sensitive messages from OTP status diagnostics
- preserve upload failures without attempting subsequent local hash reads
- preserve exception tuples from generic pagination callbacks
- add regression coverage for continuation-page API/transport failures and
  download destination preservation and temporary-file cleanup

- conditional Storage uploads always enforce `if_rev`, even with
  `skip_unchanged: true`; validate revisions before metadata lookups

- hide credentials in client and OAuth token inspection, including custom
  token provider arguments
- avoid echoing credential options in validation errors and callback exception
  messages in token refresh logs; retain the exception type for diagnosis

## [0.6.2] - 2026-09-08

### Documentation

- require 0.6.1 or newer in installation examples and document the 0.6.0
  `Storage.list/3` regression
- correct batch and bang-variant examples, including non-exception batch errors
- document retry scope, transfer telemetry and upload/download progress options
- align public types with integrity and transport errors

## [0.6.1] - 2026-09-08

### Fixed

- `Magpie.Storage.list/3` returns Dropbox API errors raised while paginating
  as `{:error, %Magpie.Error{}}` again, as 0.5.1 did, instead of letting
  them escape to the caller

## [0.6.0] - 2026-09-08

Production-ready object storage workflows.

### Added

- `Magpie.Storage.copy/4`, `move/4` and `mkdir/3`, with bang variants
- concurrent `put_many/3` and `delete_many/3` with stable result order,
  per-item isolation, timeouts and progress callbacks
- upload integrity checks with `verify: true`, unchanged-object detection with
  `skip_unchanged: true`, and `%Magpie.IntegrityError{}`
- optimistic concurrency through `if_rev: rev`
- upload/download progress callbacks
- request `start`, `stop`, `exception` and `retry`, plus transfer progress,
  Telemetry events
- Dropbox's `X-Dropbox-Request-Id` on `%Magpie.Error{request_id: ...}`

### Changed

- normal `Magpie.Storage` calls return expected Req transport failures as
  error tuples; bang variants and lazy streams retain raising semantics
- known read-only Dropbox POST routes retry transient transport errors, 429s
  and selected 5xx responses, respecting `Retry-After` and otherwise using
  exponential backoff with jitter; mutation routes are never retried blindly

## [0.5.1] - 2026-09-06

Storage reliability and documentation improvements.

### Fixed

- `Magpie.Storage.list/3` now returns Req transport failures as
  `{:error, exception}` instead of crashing the caller

### Documentation

- Added a complete `Magpie.Storage` workflow to the examples guide

## [0.5.0] - 2026-09-06

Storage ergonomics. Applications can now use Dropbox through a compact,
object-storage-style API while the complete Dropbox-specific surface remains
available under `Magpie.Files` and the other namespace modules.

### Added

- `Magpie.Storage` with `put`, `get`, streaming `download`, `delete`,
  `exists?`, `stat`, eager `list`, lazy `stream`, temporary download URLs and
  one-use upload URLs
- Explicit upload sources: `{:file, path}`, `{:binary, iodata}` and
  `{:stream, enumerable}`; streams use upload sessions and are rechunked
  without accumulating the whole input in memory
- Bang variants for storage operations, convenient for scripts
- `Magpie.Files.upload_data/4`, `upload_stream/4` and `download_file/3`
- `Magpie.Error.not_found?/1`, `conflict?/1`, `rate_limited?/1`, `auth?/1`
  and `retryable?/1`

### Changed

- Large file uploads now send their final partial chunk with the upload
  session commit request
- The public roadmap and its README link were removed

## [0.4.0] - 2026-09-04

Typed metadata. The `files` endpoints now describe files and folders with
structs instead of raw JSON maps with `".tag"` keys. This changes the shape
of several results — the [Upgrading to 0.4](guides/upgrading.md) guide lists
every affected call with the 0.3 and 0.4 versions side by side.

### Added

- `Magpie.FileMetadata`, `Magpie.FolderMetadata` and `Magpie.DeletedMetadata`
  — typed structs for the three kinds of entry Dropbox returns, with
  `DateTime` timestamps (`client_modified`, `server_modified`), a first-class
  `content_hash`, `is_downloadable` defaulting to `true`, and the nested
  objects (`sharing_info`, `media_info`, `file_lock_info`, ...) kept as raw
  maps
- `Magpie.Metadata` — the decoder behind it: `decode/2` (by `".tag"`, or by
  an explicit `:file`/`:folder` kind for the endpoints Dropbox answers
  untagged), `unwrap/2` for `%{"metadata" => ...}` results, `decode_page/2`
  for listings and `decode_matches/1` for search pages, so endpoints called
  by hand through `Magpie.post/3` can be decoded the same way
- `Magpie.Metadata.content_hash/1` — computes Dropbox's block-wise SHA-256
  content hash of a binary or a stream of chunks, to verify uploads and
  downloads against `Magpie.FileMetadata.content_hash`
- Upgrading guide on HexDocs

### Changed

- **Breaking:** `Magpie.Files.get_metadata/5`, `upload/6`, `upload_file/4`,
  `restore/3`, `Magpie.Files.UploadSession.finish/8` and `finish_data/5`
  return metadata structs instead of maps; `Magpie.LiveView.UploadWriter`'s
  `meta/1` carries the struct under `:metadata`
- **Breaking:** `Magpie.Files.create_folder/2`, `delete_folder/2`, `copy/3`
  and `move/3` return the struct directly — the `%{"metadata" => ...}`
  envelope is gone
- **Breaking:** `Magpie.Files.ListFolder.list_folder/3`,
  `list_folder_continue/2`, `stream/3` and `list_revisions/4` decode every
  entry; the page itself (`"cursor"`, `"has_more"`, `"is_deleted"`) keeps
  its string keys
- **Breaking:** `Magpie.Files.search/3`, `search_continue/2` and
  `search_stream/3` decode each match's `"metadata"` into a struct,
  flattening Dropbox's one-variant `%{".tag" => "metadata", "metadata" => ...}`
  union
- Req requirement bumped to `~> 0.7.4`, and `jason` — which Magpie always
  used to build the `Dropbox-API-Arg` header — is now a declared dependency
  instead of one inherited from Req

### Deprecated

- `Files.create_folder_to_struct/2`, `delete_folder_to_struct/2` and
  the `Magpie.Folder` struct they build — `create_folder/2` and
  `delete_folder/2` return the richer typed metadata themselves now

## [0.3.2] - 2026-08-18

### Added

- Phoenix & LiveView uploads guide on HexDocs — controllers,
  `Magpie.LiveView.UploadWriter`, direct browser → Dropbox uploads with
  `presign_upload/4`, and how to test both offline
- `ROADMAP.md` — planned work moved out of the README

## [0.3.1] - 2026-08-14

Tracks the June–July 2026 Dropbox API spec updates that touch routes
Magpie already wraps.

### Added

- `Magpie.Files.ListFolder.list_folder/3` and `stream/3` now take an
  optional `opts` map merged into the request body, so callers can use
  the remaining `/files/list_folder` arguments — including the new
  `include_restorable_info` flag (each returned deleted entry then says
  whether it can be restored via `is_restorable`)
- `Magpie.Files.ListFolder.list_revisions/4` gained the same optional
  `opts` map (`"mode"`, `"before_rev"`, `"include_restorable_info"`)

### Changed

- `Magpie.Files.get_thumbnail_v2/3` docs no longer list `"quality"` as an
  option — Dropbox pulled the field from the public API surface in the
  July 2026 spec update

## [0.3.0] - 2026-08-10

Phoenix uploads. LiveView already owns the upload experience, so Magpie
does not ship a component — it fills the two gaps a Dropbox backend
creates: getting the bytes there without spooling them to disk, and
skipping the server altogether.

### Added

- `Magpie.LiveView.UploadWriter` — a `Phoenix.LiveView.UploadWriter` that
  streams a LiveView upload straight into a Dropbox upload session, so the
  bytes never land on the server's disk. Chunks are buffered to
  `:chunk_size` (default 8 MiB, Dropbox wants multiples of 4 MiB) and the
  tail rides along with the finish call. Magpie does not depend on
  `:phoenix_live_view` — the behaviour is a plain set of callbacks
- `Magpie.LiveView.presign_upload/4` — a LiveView `:external` uploader that
  mints a one-time link with `Magpie.Files.get_temporary_upload_link/3` so the
  browser posts the file straight to Dropbox, bypassing the server. Entries
  above Dropbox's 150 MB single-request limit are rejected at presign time
  instead of being handed a link that cannot work. The client-side half ships
  as `priv/static/magpie_uploader.js`

## [0.2.1] - 2026-08-05

### Added

- `Magpie.Auth.TokenServer` no longer requires a refresh token at startup.
  A server started without one sits in an *unconfigured* state — calls
  return a pattern-matchable
  `{:error, %Magpie.Error{summary: "no_refresh_token"}}` without touching
  the network — and the new `set_refresh_token/3` configures it (or
  replaces the token, for re-authorization) at any time, discarding any
  cached access token unless a valid `access_token`/`expires_at` pair is
  seeded. Fresh installs whose token arrives through the OAuth callback now
  work from a plain static supervision tree
- `Magpie.Auth.authorize_url/2` accepts `extra_params:` (keyword list or
  map) for additional Dropbox authorization params such as
  `force_reapprove`, `locale`, `require_role` and `disable_signup`.
  Params the function already sets cannot be overridden — collisions raise
  `ArgumentError`

## [0.2.0] - 2026-08-05

OAuth 2 support. Dropbox access tokens expire after ~4 hours, so a static
token is not enough for anything that runs unattended — Magpie now handles
the whole flow and keeps tokens fresh on its own.

### Added

- `Magpie.Auth` — OAuth 2 flow helpers: `authorize_url/2` (offline access
  by default), `pkce_pair/0` and `pkce_challenge/1` for public apps,
  `exchange_code/3` and `refresh/3`
- `Magpie.Auth.Token` — token struct with an absolute `expires_at` computed
  from Dropbox's `expires_in`
- `Magpie.Auth.TokenProvider` — behaviour that decouples the client from
  where tokens live, with two implementations: `Magpie.Auth.StaticToken`
  and `Magpie.Auth.TokenServer`
- `Magpie.Auth.TokenServer` — supervised token holder that refreshes
  proactively (configurable `:refresh_margin`, default 300s), serializes
  concurrent refreshes into a single request, survives failed refreshes and
  can persist tokens through an `:on_refresh` callback
- `Magpie.Client.new/1` accepts a refresh token
  (`refresh_token:`/`app_key:` + `app_secret:` or `pkce: true`, starting a
  linked `TokenServer`) or an explicit `token_provider: {module, arg}`
- Transparent recovery from expired tokens: requests rejected with HTTP 401
  `expired_access_token` are refreshed and replayed once. Streamed upload
  bodies cannot be replayed and are not retried — the proactive refresh
  covers them
- OAuth guide on HexDocs: getting a refresh token from the App Console, the
  web redirect flow, PKCE, supervision, persistence and custom providers

### Changed

- `Magpie.Client` gained a `token_provider` field; `access_token` is kept
  and `Magpie.Client.new("ACCESS_TOKEN")` behaves exactly as before
- `Magpie.Error.new/2` uses the OAuth `error` field (e.g. `"invalid_grant"`)
  as the error `summary` when there is no `error_summary`

## [0.1.0] - 2026-08-01

First release of Magpie 🐦 — a modern, actively maintained Elixir client for
the Dropbox API v2, born as a rewrite of the unmaintained
[elixir_dropbox](https://hex.pm/packages/elixir_dropbox) package (see the
Origin section of the README).

### Added

- Coverage of **all 132 current user-scoped routes** of the Dropbox API v2
  (`files`, `sharing`, `file_properties`, `file_requests`, `users`,
  `account`, `auth`, `check`, `contacts`, `openid`), verified against the
  official [dropbox-api-spec](https://github.com/dropbox/dropbox-api-spec)
- `Magpie.Files.upload_file/4` — smart upload: single request for small
  files, chunked upload session for large ones, streamed from disk
- `Magpie.Pager` — lazy `Stream`-based pagination, with ready-made wrappers
  (`Magpie.Files.ListFolder.stream/2`, `Magpie.Files.search_stream/3`,
  `Magpie.Sharing.list_folders_stream/2`, `Magpie.FileRequests.stream/2`)
- `Magpie.Async.await/4` — waits for asynchronous batch jobs by polling the
  check endpoint with exponential backoff
- `Magpie.Error` — normalized error struct (and exception) carrying the HTTP
  `status`, Dropbox's `error_summary` and the full error `body`
- Offline test suite built on `Req.Test` (~94% line coverage) and a
  `config :magpie, req_options: [...]` hook so consumer apps can stub
  Dropbox in their own tests
- Examples guide on HexDocs

### Changed

- HTTP client migrated from HTTPoison/Poison to [Req](https://hexdocs.pm/req)/Jason
- Every call now returns `{:ok, result}` or `{:error, %Magpie.Error{}}`
- Deprecated Dropbox endpoints migrated to their current versions:
  `move_v2`, `search_v2` (+ `search/continue_v2`), `copy_batch_v2`
  (+ `check_v2`), `upload_session/finish_batch_v2` and
  `create_shared_link_with_settings`
- Default endpoint URLs are built in — consumer configuration is optional

### Fixed

- `Magpie.Files.upload/6` sent the file as JSON instead of raw bytes,
  breaking every upload since the Req migration
- `Magpie.Users.get_account_to_struct/2` always returned an error even on
  successful responses
- Paper `docs/users/list/continue` pointed to a nonexistent URL

### Deprecated

- The legacy `/paper/docs/*` wrappers (`Magpie.Paper.*`) remain for
  compatibility, but the whole Paper API is deprecated by Dropbox — prefer
  `Magpie.Files.Paper`

[Unreleased]: https://github.com/alexcassol/magpie/compare/v0.9.0...HEAD
[0.9.0]: https://github.com/alexcassol/magpie/releases/tag/v0.9.0
[0.8.1]: https://github.com/alexcassol/magpie/releases/tag/v0.8.1
[0.8.0]: https://github.com/alexcassol/magpie/releases/tag/v0.8.0
[0.7.2]: https://github.com/alexcassol/magpie/releases/tag/v0.7.2
[0.7.1]: https://github.com/alexcassol/magpie/releases/tag/v0.7.1
[0.7.0]: https://github.com/alexcassol/magpie/releases/tag/v0.7.0
[0.6.3]: https://github.com/alexcassol/magpie/releases/tag/v0.6.3
[0.6.2]: https://github.com/alexcassol/magpie/releases/tag/v0.6.2
[0.6.1]: https://github.com/alexcassol/magpie/releases/tag/v0.6.1
[0.6.0]: https://github.com/alexcassol/magpie/releases/tag/v0.6.0
[0.5.1]: https://github.com/alexcassol/magpie/releases/tag/v0.5.1
[0.5.0]: https://github.com/alexcassol/magpie/releases/tag/v0.5.0
[0.4.0]: https://github.com/alexcassol/magpie/releases/tag/v0.4.0
[0.3.2]: https://github.com/alexcassol/magpie/releases/tag/v0.3.2
[0.3.1]: https://github.com/alexcassol/magpie/releases/tag/v0.3.1
[0.3.0]: https://github.com/alexcassol/magpie/releases/tag/v0.3.0
[0.2.1]: https://github.com/alexcassol/magpie/releases/tag/v0.2.1
[0.2.0]: https://github.com/alexcassol/magpie/releases/tag/v0.2.0
[0.1.0]: https://github.com/alexcassol/magpie/releases/tag/v0.1.0
