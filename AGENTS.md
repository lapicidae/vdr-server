# AGENTS.md

Repository guidelines, invariants, and pitfalls for `lapicidae/vdr-server`.

## Core Rules

- **KISS & DRY:** Keep changes minimal, idiomatic, and free of duplication. Edit existing files directly; do not introduce extra helper scripts, composite GitHub Actions, or `env.ACT` workflow hacks.
- **Stay in scope:** Only read and modify files inside this repository, and restrict edits strictly to what was requested. Do not refactor, reformat, clean up, delete, or revert unrelated files, untracked files, or untouched lines unless explicitly asked.
- **Decision making:** Prioritize consistency with the existing architecture. If a change deviates significantly or requires adjustments beyond the original scope, ask for clarification and approval first.
- **Workflow:** For non-trivial or multi-file changes, present a short plan for review and wait for approval before modifying files.
- **Language & commits:** Write code, comments, `README.md`, and single-line commit messages (Conventional Commits, imperative mood, <= 72 chars, no trailing period) in English; put issue-closing footers (e.g. `Closes #64`) on their own line after a blank line.
- **Verify changes:** Always run the relevant checks from _Validation & Local Testing_ after modifying shell scripts or workflows.

## Repository Layout & Sync

- **Layout:** `Dockerfile` + `build/install.sh` (image build), `build/tmp/` (build patches), `build/pkgbuilds/` (drop-in custom PKGBUILDs), `build/base/defaults/` (default configs), `build/base/etc/s6-overlay/` (s6 services and scripts), `build/base/usr/local/bin/` (runtime helper scripts), `build/base/srv/http/` (web UI), `.updatecli/` (s6-overlay updates).
- **Upstream component sync:** When adding, renaming, or removing an upstream plugin or tool, keep `build/install.sh`, `Dockerfile`, `build.sh`, `.github/workflows/docker.yml`, `.github/workflows/watch-updates.yml`, and `README.md` in sync.

## Multi-Stage Image Build & Caching

Files: `Dockerfile`, `.dockerignore`, `build/install.sh`, `.github/workflows/docker.yml`

- **Layer caching:** Keep `cache-from: type=registry` + `cache-to: type=inline` (gated `no_cache` dispatch input, never default `no-cache: true`), keep metadata-only `ARG`s (`dateTime`, `authors`, `baseDigest`, `vdrRevision`, `vdrVersion`, etc.) directly above `LABEL`, and preserve deterministic timestamps (`touch -h -d '@0'`) in `s6`, `web-assets`, and `logos` phases so unchanged runtime layers keep identical SHA256 digests across CI runs.
- **`updatecli` compatibility:** Keep `ARG S6VER=...` on its own line in the `s6` stage (matched by `.updatecli/updatecli.d/s6-overlay.yml`), and keep `ARG UIKIT_VER=...`, `ARG HLS_VER=...`, `ARG MPEGTS_VER=...` on their own lines in `web-assets` (matched by `.updatecli/updatecli.d/web-assets.yml`).
- **Builder vs. runtime toolchain:** Build AUR/VDR packages into `/out-pkgs/{deps,vdr}` in `builder` using `paru-bin` (fallback `paru`) without leaving `rust`, `llvm`, `llvm-libs`, `compiler-rt`, or `/var/cache/paru/.user` Cargo caches in the runtime image. Keep `base-devel`, `paru` (plus `git`, `sudo`, `builduser`), and `ffmpeg-headless` in the cached `runtime-base`/`runtime-deps` layers so runtime AUR builds (`PLUGINS`, `/etc/PKGBUILD.d`, `w_scan_cpp`, interactive `paru`) work out of the box without affecting update pull sizes.
- **Pitfall (`--mount=type=bind` cleanup):** Never run `rm -rf /tmp/*` in `build/install.sh` when `/tmp/install.sh`, `/tmp/patches`, `/tmp/pkgbuilds`, or `/tmp/pkgs` are bind-mounted (`Device or resource busy`); exclude them via `find /tmp -mindepth 1 -maxdepth 1 ! -name 'install.sh' ! -name 'patches' ! -name 'pkgbuilds' ! -name 'pkgs' -exec rm -rf {} +`.
- **Pitfall (`vdr-examples` split package):** Building `vdr` produces both `vdr-*.pkg.tar.zst` and `vdr-examples-*.pkg.tar.zst`; remove `vdr-examples-*` in `phase_build_vdr` before `runtime-vdr` installs `/tmp/pkgs/*.pkg.tar.zst`.
- **Build context (`.dockerignore`):** Uses a deny-all `*` allowlist (`!build/`, `!build/**`) so `.git`, docs, workflows, and repo-root files stay out of the build context. Update `.dockerignore` if `Dockerfile` ever references files outside `build/`.

## OCI Labels & Index Annotations

Files: `Dockerfile`, `build.sh`, `.github/workflows/docker.yml`

### Image Config `LABEL`s (`Dockerfile`)

- Treat `Dockerfile` as the single source of truth for image `LABEL`s. **Never** pass `steps.meta_*.outputs.labels` to `docker/build-push-action`.
- Keep standard `org.opencontainers.image.*` labels compliant: quote `${...}` values, use full `docker.io/library/archlinux:latest` for `base.name`, omit trailing `/` on `source`/`url`, and use RFC 3339 UTC timestamps (`date -u +'%Y-%m-%dT%H:%M:%SZ'`).
- Use this repository's reverse-domain namespace (`io.github.lapicidae.*`) for bundled component labels, not upstream namespaces (`io.github.lapicidae.vdr4arch.revision`, `io.github.lapicidae.plugin.ciplus.revision`, `io.github.lapicidae.channellogos.revision`).

### OCI Index/Manifest Annotations (`docker.yml`)

- **Why required:** `docker/build-push-action` attaches BuildKit provenance attestations by default, producing an OCI Image Index even for single-arch builds. GHCR reads package metadata (including description) from **index-level annotations**, not `config.Labels`.
- **Do not use `metadata-action` for annotations:** `metadata-action` derives wrong metadata for bundled upstream software; combine `jobs.docker.env.commonANNOTATIONS` (using `|-` strip chomping) with dynamic `index,manifest:` annotations (`base.digest`, `base.name`, `created`, `description`, `revision`, `version`) directly in the build step.

### Remote Metadata Inspection (No Pull Needed)

```bash
# Image config LABELs (read by watch-updates.yml)
docker buildx imagetools inspect ghcr.io/lapicidae/vdr-server:latest --format '{{json .Image}}' \
  | jq '(.["linux/amd64"].config.Labels // .config.Labels // .Config.Labels)'

# OCI Index annotations (displayed by GHCR)
docker buildx imagetools inspect ghcr.io/lapicidae/vdr-server:latest --raw | jq .annotations

# Base image manifest digest
docker buildx imagetools inspect --format '{{.Manifest.Digest}}' archlinux:latest
```

## Upstream Update Watcher

File: `.github/workflows/watch-updates.yml`

- Keep all project-specific configuration in top-level `env:` (`WATCH_CONFIG` JSON and target workflow inputs). Default `workflow_dispatch` `dry_run` to `true` and `include_optional` to `false`.
- Default runs check `archlinux:latest` (`docker`) and `VDR4Arch` (`git-head`); optional sources (`vdr-ciplus` via `git-head`, `svg-channellogos` via `git-tag-rev` because its release tag `latest` moves) are only checked when `include_optional` is `true`.
- **Workflow & Bash pitfalls:**
  - Never reference `secrets.*` in step `if:` conditions (invalid schema); pass via step `env:` and test `[ -n "$VAR" ]` inside `run:`.
  - Use `IFS='|'` (not `IFS=$'\t'`) when parsing `jq`-joined lines so empty fields do not collapse; use `IFS=$'\t' read` without `head -n 1` pipes on `git ls-remote` output to avoid SIGPIPE under `set -eo pipefail`.
  - Under `set -e`, avoid `cmd && ...` when `cmd` may return non-zero; use explicit `if ...; then ...; fi`.

## s6-overlay / Execline

Directory: `build/base/etc/s6-overlay/` & `build/tmp/syslogd-log_run.patch`

- Use `#!/command/execlineb -P` for service scripts and `s6-portable-utils` (`s6-echo`, `s6-cut`, etc.) where practical.
- **Pitfall (`printcontenv` + `backtick -E`):** `printcontenv` appends a newline (`s6-cat < ... && echo`) on top of the trailing `\n` inside `/run/s6/container_environment/*` files, leaving a trailing `\n` when captured via `backtick -E`. Use `backtick` + `importas -usC` (or `with-contenv`) so trailing newlines are stripped cleanly before `eltest`.
- **Pitfall (`syslogd-log` & `/vdr/log`):** Keep the `init-permissions` dependency in `build/base/etc/s6-overlay/s6-rc.d/syslogd-log/dependencies.d/init-permissions` so `sysllog` owns `/vdr/log` before `s6-log` starts.
- **Pitfall (`s6-expr`):** Does not support POSIX `:` regex matching (`fatal: invalid expression`). Use `eltest`/`s6-grep` for matching, or coreutils `expr` when `:` is required.

## Bash Script Style

Reference template: `build/base/etc/s6-overlay/scripts/init-permissions_up`

- Follow the **Google Shell Style Guide** **without `main()`**, with all comments and docblocks in English.
- Structure scripts with 77-dash section banners (`# -----------------------------------------------------------------------------`): `Global Constants`, `Functions` (omit if none), and `Execution`.
- Declare constants as `readonly` in `UPPER_SNAKE_CASE` at the top (`declare -rA` for readonly associative arrays).
- Name functions in `lower_snake_case()` with `#######################################` docblocks (`Globals:`, `Arguments:` using `$1 - ...` / `$@ - ...`, `Outputs:`, `Returns:`), `local` variables, and proper exit codes (do not echo `'0'`/`'1'`).
- Use `[[ ... ]]`, `"${var}"` quoting, and Bash arrays for command arguments instead of `eval` or unquoted strings.
- Prefer explicit `if ...; then ...; fi` over `&&`/`||` control-flow chaining.
- Indent with tabs and end files with the standard modelines:
  ```bash
  # vim: ts=4 sw=4 noet:
  # kate: space-indent off; indent-width 4; mixed-indent off;
  ```

## Validation & Local Testing

Run applicable checks before finishing:

```bash
# Modified shell scripts (e.g. build.sh, build/install.sh, build/base/usr/local/bin/*)
bash -n build.sh build/install.sh build/base/etc/s6-overlay/scripts/local-packages_up
shellcheck -S warning build.sh build/install.sh build/base/etc/s6-overlay/scripts/local-packages_up

# GitHub Workflows (syntax + label consistency)
python3 -c "import glob, yaml; [yaml.safe_load(open(f)) for f in glob.glob('.github/workflows/*.yml')]"

# Fast verification of s6 stage (patches + user-bundles.d migration)
docker build --target s6 .
```
