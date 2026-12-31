# Changelog

## 1.0.9

- Update the pinned multi-architecture Rustatio image from `2.20.1` to `2.21.0`
  (digest-pinned for `linux/amd64` and `linux/arm64`). Upstream changes include
  stopping torrents rejected by trackers (which stay stopped on selective
  restart), an activity-log view, and updated instance/settings UIs.
- Mitigate tracker passkey exposure in container `INFO` logs by setting
  `rustatio_core::logger::native=warn` in `RUST_LOG`, suppressing raw announce
  and scrape URLs at `INFO` while retaining `WARN`/`ERROR` tracker diagnostics
  and `rustatio_server`/`rustatio_watch` `INFO` logs.
- Support Home Assistant 2026.12's standard `X-Forwarded-Prefix` Ingress header
  with automatic fallback to `X-Ingress-Path` (HA 2026.01–2026.11), strict
  prefix validation, backend header stripping, WebSocket upgrade mapping, and
  extended `fetch(URL | Request)` / `EventSource(URL)` Ingress rewriting.
- Harden the wrapper lifecycle: `export -n SUPERVISOR_API_TOKEN` at startup,
  prefer Supervisor `.data.hostname` for discovery with `$(hostname)` fallback,
  `interruptible_sleep` for responsive `SIGTERM`/`SIGINT`, bounded graceful
  Nginx shutdown (`SIGQUIT` + `wait`), progressive Nginx crash-recovery backoff
  (reset after 30 s uptime), `chmod 600` on resume snapshots, and optional
  `AUTH_TOKEN` bearer forwarding via stdin for internal wrapper API calls while
  keeping `AUTH_TOKEN` out of Nginx's environment.
- Add a GHCR tag immutability guard in CI to prevent accidentally overwriting
  already-published versioned images while keeping `latest` movable and partial
  publications recoverable.
- Add automated Ingress proxy + JS shim tests (`tests/ingress-proxy.sh`), a
  real-container CI smoke test (`tests/container-smoke.sh`), version metadata
  consistency checks, default `Dockerfile` `BUILD_ARCH`/`BUILD_VERSION` args,
  and `.github/dependabot.yml`.

## 1.0.8

- Capture `SUPERVISOR_TOKEN` / `HASSIO_TOKEN` in an unexported shell variable
  and unset both exported variables at wrapper startup before spawning child
  processes (including `nginx -t`), then clear the temporary copy after
  Supervisor discovery.
- Quarantine corrupted or schema-invalid `/data/rustatio-resume.json` files to
  `/data/rustatio-resume.json.invalid` (using a unique suffix on collision so
  earlier quarantines are preserved), keep read/access failures distinct from
  corruption, abort replacement if quarantine fails, and validate instance IDs
  before writing a new resume file.
- Validate the Nginx Ingress configuration with `nginx -t` before registering
  Supervisor discovery, and send `watch_folder` path-segment errors to `stderr`.
- Add GitHub Actions concurrency controls that cancel obsolete pull request
  runs without interrupting `main` image publications.
- Quote `version` in `config.yaml`, add explicit `curl` timeouts to the Docker
  `HEALTHCHECK`, harmonize image labels, and add a minimal `.dockerignore`.
- Expand wrapper regression tests and align repository documentation.

## 1.0.7

- Update the pinned multi-architecture Rustatio image from 2.19.3 to 2.20.1.
  Upstream changes include total seed time and optional source-file deletion
  from the grid. Source-file deletion is unavailable on the read-only share.
- Recover Ingress by restarting Nginx after an unexpected exit while Rustatio
  keeps running.
- Keep Rustatio on internal port 8080. Home Assistant can still map a
  different host port for LAN access.
- Extend Bash syntax checks and ShellCheck to the wrapper test scripts.

## 1.0.6

- Update the pinned multi-architecture Rustatio image from 2.19.1 to 2.19.3.
- Include upstream accessibility and interface improvements, workflow handling
  fixes for grid imports, and dependency updates.

## 1.0.5

- Update the pinned upstream Rustatio image from `2.15.0` to `2.19.1`,
  retaining the multi-architecture image digest pin.
- Include upstream asynchronous watch-folder scanning, automatic torrent
  client catalog updates, workflow support and related fixes.
- Fix Home Assistant Ingress asset loading by removing the obsolete
  `/assets/` rewrite, preserving upstream relative asset URLs.
- Preserve the existing Home Assistant wrapper, read-only watch-folder
  configuration and selective restart behavior.
- Validate isolated Home Assistant installation, startup, graceful shutdown,
  Ingress navigation, themes, page reload, multiple browser tabs and SSE.
- Confirm synthetic torrent import, persistent state and selective resume
  of previously active instances after an App restart.
- Validate automatic Supervisor discovery and compatibility with the
  existing companion Rustatio Home Assistant integration.
- Validate migration from Rustatio `2.15.0` to `2.19.1` using synthetic
  persisted data, with identical summary and watch-status API responses.
- Validate amd64 and aarch64 image builds and basic runtime checks.
- Validation limits: aarch64 runtime was tested under emulation, migration
  used synthetic data, and API authentication was not tested.

## 1.0.4

- Update Rustatio from `2.14.1` to `2.15.0`, including upstream torrent client
  and dependency updates.
- Decode App metadata as data in CI, pin direct action references to commit
  SHAs, use Git to detect changed files and remove inherited secrets from the
  reusable build call.
- Validate that the selected watch folder resolves below the read-only share.
- Bound Supervisor discovery requests and keep its token out of the service
  process environments and curl arguments.
- Stop waiting when Rustatio exits during startup, save resume state once per
  normal shutdown and keep it when Rustatio rejects the restart request.
- Request a graceful Nginx stop and include its process in the health check.

## 1.0.3

- Update the pinned upstream Rustatio image from `2.13.0` to `2.14.1`.
- Include upstream theme additions, the shared per-tab SSE stream and updated
  torrent client versions.
- Include the upstream fallback to `announce-list` for blank announce URLs.
- Keep the existing Home Assistant wrapper and Ingress configuration.
- Validate an isolated local build on Home Assistant on October 26, 2026:
  installation, startup, clean stop and subsequent startup; direct summary API
  and initial SSE snapshot before and after restart.
- Confirm authenticated Ingress access, version 2.14.1, themes, page reload
  and a usable interface in two browser tabs.
- Pass mocked wrapper-function checks for selective resume and error handling.
- Validation limits: real torrent persistence/resume, live instance/log events
  through Ingress, production discovery, actual write denial on the share and
  both supported architectures were not validated by this isolated test.

## 1.0.2

- Update the pinned upstream Rustatio image from `2.9.1` to `2.13.0`.
- Bound Rustatio API requests used for startup readiness, shutdown state
  capture and selective restart (`--connect-timeout 2 --max-time 5`).
- Preserve the existing behavior of resuming only previously running/starting
  instances rather than starting intentionally stopped torrents.
- Validate local Home Assistant installation, startup and Ingress with
  Rustatio `2.13.0`; selective restart was also checked separately in Docker.
- Refresh documentation and highlight the companion
  [Rustatio Home Assistant integration](https://github.com/r-jean-pierre/home-assistant-rustatio).

## 1.0.0

- Initial public Home Assistant App release.
- Home Assistant Ingress and sidebar support.
- Configurable read-only torrent watch folder.
- Automatic discovery for the companion Rustatio Home Assistant integration.
- Optional direct LAN port, disabled by default.
- Multi-architecture pre-built images for amd64 and aarch64.
- Custom AppArmor confinement and persistent Rustatio state.
