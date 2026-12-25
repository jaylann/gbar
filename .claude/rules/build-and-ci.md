# Build & CI

- `just` is the entry point for everything: `just gen`, `just build`, `just test`,
  `just check`, `just dmg`. It's a **macOS** app — build/test target `platform=macOS`
  (no simulator).
- Formatting runs via `just` (and on commit), never per-edit. Don't add a per-Edit format hook.
- Signing is ad-hoc (`CODE_SIGN_IDENTITY = -`) so a fresh clone builds without a team.
- SwiftFormat, SwiftLint, typos and Tuist are pinned in `.mise.toml`, and CI installs those
  versions. Run the first two through `just`, never bare: PATH may hold another version.
- CI (`ci.yml`): `lint` (+ typos), `build` (Debug + launch smoke test), `test` (`just test`)
  and `release-build` (`just dmg` on the release's image + smoke test) — parallel jobs on
  every PR/push to `stage`/`main`. The branch ruleset requires the first three by name.
- Release (`release.yml`): promote `stage` → `main` → tag + draft release → build, notarize,
  smoke-test and upload the DMG → publish → Homebrew cask. A run by hand with a `tag` rebuilds
  that tag's DMG and finishes a draft. Bump `marketingVersion` in `Project.swift` to cut a
  release.
- Branches: work on `stage`; `main` is release/tag-only.
