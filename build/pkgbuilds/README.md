# Custom Build-Time PKGBUILDs

Drop-in directory for full, self-contained `PKGBUILD` folders built directly into the Docker image.

## Layout & Caching

- `deps/` — mounted only into the `build-deps-pkgs` stage (`/out-pkgs/deps`). Changing a VDR plugin in `vdr/` does not invalidate the `deps` BuildKit cache layer.
- `vdr/` — mounted only into the `build-vdr` stage (`/out-pkgs/vdr`).

## Naming & Ordering

- Name each subdirectory after the package (`<pkgname>/`), or add an optional numeric prefix (`NN-<pkgname>/`, e.g. `10-cxxtools/`, `20-tntnet/`) to control deterministic build order (`LC_ALL=C sort`).
- If a subdirectory's normalized name matches a standard package built by `build/install.sh`, the local directory overrides the AUR/VDR4Arch package (no double build).
- Additional subdirectories are built automatically at the end of the phase in sorted order.
- In `vdr/`, `vdr` itself is always built first so `vdr-api` headers are installed before plugins build.

## Rules & Optional Markers

- Every non-hidden subdirectory **must** contain a valid `PKGBUILD` (missing file, duplicate normalized name, or `bash -n` syntax error fails the build immediately).
- Place any local `.patch`, `.install`, or config files alongside `PKGBUILD` in the same subdirectory.
- `.skip-mini` — skip this extra package when building with `miniVers=true`. (Overrides of full-only standard packages are skipped automatically.)
- `.skipinteg` — pass `--skipinteg` to `makepkg` for this package only (prefer proper `sha256sums` whenever possible).

## Tip for VDR Plugins

Avoid hardcoding `vdr-api=X.Y.Z` in `depends`: derive it dynamically (e.g. via `pkg-config --variable=apiversion vdr` in `package()`) or use `vdr-api>=...` so custom plugin PKGBUILDs survive VDR4Arch `vdr` updates.
