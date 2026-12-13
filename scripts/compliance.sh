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
# limitations under the License.

# The gates that are about what this tree is made of, not what it does:
#
#   project     mix.exs exists, declares app :hoarddb and elixir "~> 1.18", and
#               the formatter, the entry module and the test helper are present
#   header      every .ex, .exs and .sh file starts with the Apache-2.0 header
#               (SPDX line plus the notice the other clients carry); never BSL
#   names       no other database product, and no compatibility claim, is named in
#               any file except the two scripts that must hold the pattern
#   examples    README.md and every runnable example (examples/*.exs and the shared
#               helper) exist, so a clone can be tried in five minutes
#   dependency  every dependency mix.exs declares, and every package mix.lock
#               pins, is a row of the table below, at the version the table names
#
#   scripts/compliance.sh [directory]
#
# Exit 0 when every gate passes, 1 on the first set of failures (each printed with
# the file at fault and the fix), 2 for a usage error. No Elixir is needed, so this
# runs on any host that can run the container-less parts of CI.
set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
root=${1:-$here}
[ -d "$root" ] || { echo "compliance.sh: $root is not a directory" >&2; exit 2; }
cd "$root" || exit 2

failed=0
fail() { printf 'FAIL: %s\n' "$1" >&2; failed=1; }

# Every file in the tree that belongs to it, downloaded dependencies and build
# output aside.
tree_files() {
    find . -type f \
        -not -path './.git/*' \
        -not -path './_build/*' -not -path '*/_build/*' \
        -not -path './deps/*' -not -path '*/deps/*' |
        LC_ALL=C sort
}

source_files() {
    find . -type f \( -name '*.ex' -o -name '*.exs' -o -name '*.sh' \) \
        -not -path './_build/*' -not -path '*/_build/*' \
        -not -path './deps/*' -not -path '*/deps/*' |
        LC_ALL=C sort
}

# --- project ----------------------------------------------------------------
check_project() {
    if [ ! -f mix.exs ]; then
        fail "project: no mix.exs in $root. Fix: create the Mix project there (app :hoarddb, elixir \"~> 1.18\")."
        return
    fi
    grep -q 'app: :hoarddb' mix.exs ||
        fail "project: mix.exs does not declare app: :hoarddb. Fix: set app: :hoarddb in Hoarddb.MixProject.project/0."
    grep -q 'elixir: "~> 1.18"' mix.exs ||
        fail 'project: mix.exs does not pin elixir "~> 1.18". Fix: set elixir: "~> 1.18" in Hoarddb.MixProject.project/0, which is the version the container image runs.'
    [ -f lib/hoarddb.ex ] ||
        fail "project: lib/hoarddb.ex is missing. Fix: create it with the defmodule Hoarddb documentation module."
    [ -f lib/hoarddb.ex ] && ! grep -q 'defmodule Hoarddb do' lib/hoarddb.ex &&
        fail "project: lib/hoarddb.ex does not define defmodule Hoarddb. Fix: the entry module is named Hoarddb; clients call Hoarddb, not a renamed module."
    [ -f test/test_helper.exs ] ||
        fail "project: test/test_helper.exs is missing. Fix: create it with ExUnit.start(); mix test does not run without it."
    [ -f .formatter.exs ] ||
        fail "project: .formatter.exs is missing. Fix: create it with the inputs this tree formats, so 'mix format' and CI cover the same files."
    echo "project: mix.exs, lib/hoarddb.ex, test/test_helper.exs and .formatter.exs"
}

# --- licence header ---------------------------------------------------------
# Matched on the first 20 lines: enough for the 14-line notice, short enough that a
# file which pastes it below a defmodule is caught.
has_header() {
    head -n 20 -- "$1" 2>/dev/null | grep -q 'SPDX-License-Identifier: Apache-2\.0' &&
        head -n 20 -- "$1" 2>/dev/null | grep -q 'Apache License, Version 2\.0'
}

check_headers() {
    count=0
    while IFS= read -r file; do
        count=$((count + 1))
        if ! has_header "$file"; then
            fail "header: $file has no Apache-2.0 header. Fix: start it with the SPDX-License-Identifier: Apache-2.0 line and the full licence notice, as lib/hoarddb.ex does."
        fi
        if grep -q 'Business Source License' "$file" && ! is_allowed "$file"; then
            fail "header: $file carries a BSL notice. Fix: clients/ is Apache-2.0; replace the notice with the Apache-2.0 header."
        fi
    done <<EOF
$(source_files)
EOF
    echo "header: $count source files checked"
}

# --- banned names -----------------------------------------------------------
# driver-spec section 12.3: the vendors' product names and short forms, and the
# compatibility claims. The two files below are the only places the pattern may
# appear: this one holds it, and the self-test plants it in a temporary tree.
banned='mongo|mysql|drop-in|wire-compat'
allowed='scripts/compliance.sh scripts/compliance-selftest.sh'

# The two scripts hold the banned pattern and the BSL marker as data, so the gates
# below cannot read them as violations of their own rules.
is_allowed() { # $1 path as find prints it
    for allow in $allowed; do
        [ "$1" = "./$allow" ] && return 0
    done
    return 1
}

check_names() {
    count=0
    while IFS= read -r file; do
        skip=0
        is_allowed "$file" && skip=1
        [ "$skip" -eq 1 ] && continue
        count=$((count + 1))
        hit=$(grep -nIiE -- "$banned" "$file" | head -3 | tr '\n' ' ')
        if [ -n "$hit" ]; then
            fail "names: $file names another database product or a compatibility claim ($hit). Fix: say what the hoardDB feature is instead; only the test inputs in clients/testdata may name one, and they do not live here."
        fi
    done <<EOF
$(tree_files)
EOF
    echo "names: $count files scanned"
}

# --- dependencies -----------------------------------------------------------
# The table of allowed dependencies (name, exact version, licence), plus what the
# one runtime package pulls in at build time. Every row is (name, exact version,
# licence); the licences are the ones recorded in internal-docs/README.md, read
# from each package's hex metadata and licence file.
#
# argon2_elixir 5.0.0 dropped the comeonin dependency its 4.x releases had: its own
# mix.exs now asks for elixir_make only (runtime: false), so nothing else resolves
# and nothing else may be added here without the same reading.
#
# The last six rows are the dev-only documentation generator and what it pulls in
# (ex_doc, only: :dev, runtime: false): they build the API pages with `mix docs`,
# are not in the package's file list and not among its Hex requirements, so no
# user of the driver compiles or links them.
allowed_deps='argon2_elixir 5.0.0 Apache-2.0
elixir_make 0.10.1 Apache-2.0
ex_doc 0.40.5 Apache-2.0
earmark_parser 1.4.46 Apache-2.0
makeup 1.2.3 BSD-2-Clause
makeup_elixir 1.0.1 BSD-2-Clause
makeup_erlang 1.1.0 BSD-2-Clause
nimble_parsec 1.4.2 Apache-2.0'

in_table() { # $1 name, $2 version
    printf '%s\n' "$allowed_deps" |
        awk -v name="$1" -v version="$2" '$1 == name && $2 == version { found = 1 } END { exit !found }'
}

# mix.exs declares an exact pin as {:name, "== 5.0.0"}. A range such as "~> 5.0" is
# printed whole, so it matches no row and is refused: the plan pins exact versions.
mix_deps() {
    grep -oE '\{:[a-z0-9_]+,[[:space:]]*"[^"]+"' mix.exs |
        sed -E 's/^\{:([a-z0-9_]+),[[:space:]]*"([^"]+)"$/\1 \2/' |
        sed -E 's/^([a-z0-9_]+) ==[[:space:]]*/\1 /'
}

# mix.lock holds one `"name": {:hex, :name, "version", ...}` per line.
lock_deps() {
    sed -nE 's/.*\{:hex, :([a-z0-9_]+), "([^"]+)".*/\1 \2/p' mix.lock
}

check_dependency() {
    [ -f mix.exs ] || return 0
    total=0
    while read -r name version; do
        [ -n "$name" ] || continue
        total=$((total + 1))
        in_table "$name" "$version" ||
            fail "dependency: mix.exs declares $name \"$version\", which is not a row of the table in scripts/compliance.sh. Fix: pin a package the table names, or add the package with its exact version, its licence and its reason to the table first."
    done <<EOF
$(mix_deps)
EOF
    if [ "$total" -gt 0 ] && [ ! -f mix.lock ]; then
        fail "dependency: mix.exs declares dependencies and there is no mix.lock. Fix: run 'mix deps.get' in clients/elixir and commit mix.lock, so every machine builds the versions the table names."
        return
    fi
    locked=0
    if [ -f mix.lock ]; then
        while read -r name version; do
            [ -n "$name" ] || continue
            locked=$((locked + 1))
            in_table "$name" "$version" ||
                fail "dependency: mix.lock pins $name $version, which is not a row of the table in scripts/compliance.sh. Fix: remove the package, or add it with its exact version and its licence to the table first."
        done <<EOF
$(lock_deps)
EOF
    fi
    echo "dependency: $total declared and $locked locked, all from the table"
}

# --- README and examples ------------------------------------------------------
# One runnable script per store type and API area, plus the helper they share.
required_examples='examples/support/example.exs examples/documents.exs examples/queues.exs examples/hash_store.exs examples/btree_store.exs examples/heap_store.exs examples/blob_store.exs examples/errors.exs'

check_examples() {
    [ -f README.md ] ||
        fail "examples: README.md is missing. Fix: write it (what the driver is, install, a quickstart, options, errors, status)."
    [ -f README.md ] && grep -q 'phase 1a' README.md &&
        fail "examples: README.md still describes the driver as not usable. Fix: rewrite its status section for the finished client."
    count=0
    for example in $required_examples; do
        count=$((count + 1))
        [ -f "$example" ] ||
            fail "examples: $example is missing. Fix: add the runnable script (see the examples table in README.md) so every store type ships a working example."
    done
    echo "examples: README.md and $count example files"
}

check_project
check_headers
check_examples
check_names
check_dependency
exit "$failed"
