# Changelog

User-visible changes before 1.0, newest first.

## Unreleased

### Added

- API documentation built with ex_doc (`mix docs`), published to hexdocs.pm for the existing 0.1.0
  release with `mix hex.publish docs`; `scripts/docs-check.sh` fails on any docs warning. ex_doc is
  a dev-only dependency and does not change what the package ships. Maintainers publish the docs with
  `MIX_ENV=dev mix hex.publish docs`.
- README: the Debian and Ubuntu packages (`build-essential`, `erlang-dev`) that supply the C compiler
  and `erl_nif.h` for the Argon2id build.
- Hex package metadata (description, Apache-2.0 licence, GitHub and changelog links, and a file
  list of `lib`, `mix.exs`, `README.md`, `LICENSE` and `NOTICE`), so the driver can be published
  to hex.pm as `hoarddb`.
