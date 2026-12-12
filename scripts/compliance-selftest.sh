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

# Proves scripts/compliance.sh can fail, and that each failure names the file at
# fault and the fix. A gate that has only ever run on a clean tree has not been
# tested: the node driver's lint and the .NET driver's compliance gate are proven
# the same way.
#
#   scripts/compliance-selftest.sh
#
# Exit 0 when every case behaves, 1 otherwise. The last case is this tree, so this
# script is red until the skeleton of step E1 is in place.
set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
compliance="$here/scripts/compliance.sh"
[ -f "$compliance" ] || { echo "compliance-selftest: no $compliance" >&2; exit 2; }

work=$(mktemp -d "${TMPDIR:-/tmp}/elixir-compliance.XXXXXX") || exit 2
trap 'rm -rf "$work"' EXIT INT TERM HUP

failures=0
ok() { echo "ok: $*"; }
bad() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# The Apache-2.0 header every .ex, .exs and .sh file starts with.
header() { # $1 file
    {
        printf '%s\n' '# SPDX-License-Identifier: Apache-2.0'
        printf '%s\n' '# Copyright 2026 Boeger IT Sh.p.k'
        printf '%s\n' '#'
        printf '%s\n' '# Licensed under the Apache License, Version 2.0 (the "License");'
        printf '%s\n' '# you may not use this file except in compliance with the License.'
        printf '%s\n' '# You may obtain a copy of the License at'
        printf '%s\n' '#'
        printf '%s\n' '#     http://www.apache.org/licenses/LICENSE-2.0'
        printf '%s\n' '#'
        printf '%s\n' '# Unless required by applicable law or agreed to in writing, software'
        printf '%s\n' '# distributed under the License is distributed on an "AS IS" BASIS,'
        printf '%s\n' '# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.'
        printf '%s\n' '# See the License for the specific language governing permissions and'
        printf '%s\n' '# limitations under the License.'
    } >>"$1"
}

write_mix_exs() { # $1 path, $2 extra dependency line (optional)
    header "$1"
    {
        echo 'defmodule Hoarddb.MixProject do'
        echo '  use Mix.Project'
        echo
        echo '  def project do'
        echo '    [app: :hoarddb, version: "0.1.0", elixir: "~> 1.18", deps: deps()]'
        echo '  end'
        echo
        echo '  defp deps do'
        if [ -n "${2:-}" ]; then
            printf '    [{:argon2_elixir, "== 5.0.0"}, %s]\n' "$2"
        else
            echo '    [{:argon2_elixir, "== 5.0.0"}]'
        fi
        echo '  end'
        echo 'end'
    } >>"$1"
}

write_mix_lock() { # $1 path, $2 extra lock entry (optional)
    header "$1"
    {
        echo '%{'
        echo '  "argon2_elixir": {:hex, :argon2_elixir, "5.0.0", "aa", [:make, :mix], [{:elixir_make, "~> 0.6", [hex: :elixir_make, repo: "hexpm", optional: false]}], "hexpm", "bb"},'
        echo '  "elixir_make": {:hex, :elixir_make, "0.10.1", "ee", [:mix], [], "hexpm", "ff"},'
        [ -n "${2:-}" ] && printf '  %s\n' "$2"
        echo '}'
    } >>"$1"
}

write_source() { # $1 path, $2 text after the header (optional)
    header "$1"
    if [ -n "${2:-}" ]; then
        printf '\n%s\n' "$2" >>"$1"
    else
        printf '\ndefmodule Hoarddb do\nend\n' >>"$1"
    fi
}

write_file() { # $1 path, $2 text after the header
    header "$1"
    printf '%s\n' "$2" >>"$1"
}

# A tree that passes every gate, so the cases below fail only for the fault planted.
make_tree() { # $1 directory
    mkdir -p "$1/lib" "$1/test" || return 1
    write_mix_exs "$1/mix.exs"
    write_mix_lock "$1/mix.lock"
    write_file "$1/.formatter.exs" '[]'
    write_source "$1/lib/hoarddb.ex"
    write_file "$1/README.md" 'README'
    mkdir -p "$1/examples/support"
    for example in support/example documents queues hash_store btree_store heap_store blob_store errors; do
        write_file "$1/examples/$example.exs" 'IO.puts("example")'
    done
    write_file "$1/test/test_helper.exs" 'ExUnit.start()'
}

run_case() { # $1 name, $2 tree, $3 expected exit, $4 substring naming the file, $5 substring naming the fix
    name=$1 tree=$2 want=$3 names=${4:-} fixes=${5:-}
    out=$(sh "$compliance" "$tree" 2>&1)
    rc=$?
    if [ "$rc" -ne "$want" ]; then
        bad "$name: exit $rc, expected $want"
        printf '%s\n' "$out" | sed 's/^/    /' >&2
        return
    fi
    if [ -n "$names" ] && ! printf '%s' "$out" | grep -qF -- "$names"; then
        bad "$name: the failure does not name \"$names\""
        printf '%s\n' "$out" | sed 's/^/    /' >&2
        return
    fi
    if [ -n "$fixes" ] && ! printf '%s' "$out" | grep -qF -- "$fixes"; then
        bad "$name: the failure does not offer \"$fixes\""
        printf '%s\n' "$out" | sed 's/^/    /' >&2
        return
    fi
    ok "$name"
}

# 1. No project at all: the project gate.
mkdir -p "$work/empty"
run_case "an empty tree fails on the missing mix.exs" "$work/empty" 1 "mix.exs" "Fix:"

# 2. The complete tree passes, or every case below passes for the wrong reason.
make_tree "$work/clean" || exit 2
run_case "a complete tree passes" "$work/clean" 0

# 3. One source file without the header.
make_tree "$work/header" || exit 2
printf 'defmodule Hoarddb.NoHeader do\nend\n' >"$work/header/lib/no_header.ex"
run_case "a file without the header fails" "$work/header" 1 "lib/no_header.ex" "Fix:"

# 4. A banned term, in a file that is otherwise correct.
make_tree "$work/names" || exit 2
write_file "$work/names/lib/named.ex" '# Talks to a Mongo server.'
run_case "a planted banned term fails" "$work/names" 1 "lib/named.ex" "Fix:"

# 5. A dependency mix.exs declares and the table does not name.
make_tree "$work/deps" || exit 2
rm -f "$work/deps/mix.exs"
write_mix_exs "$work/deps/mix.exs" '{:jason, "~> 1.4"}'
run_case "a dependency outside the table fails" "$work/deps" 1 "mix.exs" "jason"

# 6. A package mix.lock pins and the table does not name.
make_tree "$work/lock" || exit 2
rm -f "$work/lock/mix.lock"
write_mix_lock "$work/lock/mix.lock" '"jason": {:hex, :jason, "1.4.4", "11", [:mix], [], "hexpm", "22"},'
run_case "a locked package outside the table fails" "$work/lock" 1 "mix.lock" "jason"

# 7. A listed example that is missing, and a missing README.
make_tree "$work/example" || exit 2
rm -f "$work/example/examples/heap_store.exs"
run_case "a missing example fails" "$work/example" 1 "examples/heap_store.exs" "Fix:"

make_tree "$work/readme" || exit 2
rm -f "$work/readme/README.md"
run_case "a missing README fails" "$work/readme" 1 "README.md" "Fix:"

# 8. This tree: the gate of step E1, and the last to go green.
run_case "the real tree passes" "$here" 0

if [ "$failures" -ne 0 ]; then
    echo "compliance-selftest: $failures case(s) failed" >&2
    exit 1
fi
echo "compliance-selftest: every case behaved"
exit 0
