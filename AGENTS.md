# mini-md-editor agent guide

`mdv` is a minimal Zig Markdown viewer for macOS; `README.md` describes what it does.

## Traps

- The installed `/Applications/Nix Apps/mdv.app` comes from cornn-flaek's pin. A change reaches
  it only after bumping that pin and switching the Mac; don't assume a local build is installed.
- Window size, zoom, and Full Width persist in macOS user defaults under
  `dev.mini-md-view.MiniMdView`. Scripted tests inherit them: clear them first with
  `defaults delete dev.mini-md-view.MiniMdView` (or remove the keys) so the run is deterministic.
- Checks: `zig fmt --check build.zig src tools`, `zig build test --summary all`, and
  `nix build`, all inside `nix develop`.

## Workflow

Work in the flake devshell. `nix develop -c zig build` builds the app; `zig build speed-text`,
`speed-window`, and `pictures` measure it as `README.md` shows. Write tests in `src/` and run the
three checks above. Work on a branch in a worktree; use Conventional Commits.
