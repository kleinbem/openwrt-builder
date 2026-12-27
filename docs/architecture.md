# Architecture

High-level firmware build pipeline for `openwrt-builder`.

## System Overview

```mermaid
flowchart LR
  Profiles["profiles/*.conf (Board, Builder URL, SHA256, Packages)"] --> Build["build.sh (Download, Verify, Overlay, make image)"]
  Files["files/common/ + files/{profile}/"] --> Build
  Build --> Images["dist/ (Flashing Images)"]
  Just["Justfile + Dockerfile"] --> Build
```

## Layout & Key Entry Points

| Path | Role | Key Entry Points |
|---|---|---|
| `build.sh` | Main ImageBuilder runner: fetches the release archive, verifies `BUILDER_SHA256`, overlays `files/`, and builds firmware images. | `build.sh` |
| `profiles/` | Per-board build definitions (`BOARD`, `BUILDER_URL`, `BUILDER_SHA256`, `PACKAGES`, optional `DISABLED_SERVICES` and `IMAGE_MAX_BYTES`). | `profiles/` |
| `files/` | Committed filesystem overlays (`files/common/` applied to every image, `files/<profile>/` per target). | `files/` |
| `Justfile`, `Dockerfile`, `shell.nix`, `scripts/`, `tests/` | Containerized build entrypoints, helper scripts, and hermetic CLI/security tests (`tests/test-build.sh`). | `Justfile`, `Dockerfile`, `shell.nix`, `tests/test-build.sh` |

## Invariants

1. **Verified builder downloads:** Every profile pins `BUILDER_SHA256` from the upstream OpenWrt release `sha256sums`.
2. **Stateless reproducible builds:** All packages and overlay files are committed in `profiles/` and `files/` so images rebuild identically in containers.
