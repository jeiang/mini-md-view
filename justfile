default:
  @just --list

check: fmt test nix-build

fmt:
  zig fmt --check build.zig src tools

test:
  zig build test --summary all

build:
  zig build

run *args:
  zig build run -- {{args}}

reset-defaults:
  defaults delete dev.mini-md-view.MiniMdView

nix-build:
  nix build
