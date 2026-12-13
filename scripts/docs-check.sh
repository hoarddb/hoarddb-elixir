#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Boeger IT Sh.p.k
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and

# Builds the API docs with ex_doc and fails on any warning, then runs the Hex
# package check so ex_doc is proven not to change what ships.
#
#   scripts/docs-check.sh      (needs mix, hex and network for mix deps.get)
#
# Exit 0 when `mix docs` is warning-free and the package file list is unchanged.
set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$here" || exit 2
out=$(mktemp -d) || exit 2
trap 'rm -rf "$out"' EXIT

MIX_ENV=dev mix deps.get >"$out/deps.log" 2>&1 || {
  cat "$out/deps.log" >&2
  echo "docs-check: mix deps.get failed" >&2
  exit 1
}
MIX_ENV=dev mix docs >"$out/docs.log" 2>&1 || {
  cat "$out/docs.log" >&2
  echo "docs-check: mix docs failed; add ex_doc to deps and docs/0 to mix.exs" >&2
  exit 1
}
if grep -qi "warning" "$out/docs.log"; then
  cat "$out/docs.log" >&2
  echo "docs-check: mix docs printed warnings; fix them" >&2
  exit 1
fi
"$here/scripts/hex-package-check.sh" || exit 1
echo "docs-check: ok"
