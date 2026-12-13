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

# Builds the Hex package and checks what `mix hex.publish` would upload: the
# description, the licence, the two links and the exact file list.
#
#   scripts/hex-package-check.sh      (needs mix, hex and network for mix deps.get)
#
# Exit 0 when the package is publishable, 1 with the failing check named otherwise.
set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 2
cd "$here" || exit 2
out=$(mktemp -d) || exit 2
trap 'rm -rf "$out"' EXIT

mix hex.build --unpack -o "$out/pkg" >"$out/build.log" 2>&1 || {
  cat "$out/build.log" >&2
  echo "hex-package-check: mix hex.build failed; add the package metadata to mix.exs" >&2
  exit 1
}

elixir -e '
  {:ok, meta} = :file.consult(~c"'"$out"'/pkg/hex_metadata.config")
  meta = Map.new(meta, fn {k, v} -> {to_string(k), v} end)
  want_files = ~w(LICENSE NOTICE README.md lib mix.exs)
  have_files = for f <- meta["files"], do: to_string(f)
  top = have_files |> Enum.map(&(&1 |> Path.split() |> hd())) |> Enum.uniq() |> Enum.sort()
  links = for {k, v} <- meta["links"] || [], into: %{}, do: {to_string(k), to_string(v)}
  checks = [
    {"description is set", to_string(meta["description"] || "") != ""},
    {"licenses is Apache-2.0", Enum.map(meta["licenses"] || [], &to_string/1) == ["Apache-2.0"]},
    {"links has the GitHub repo", links["GitHub"] == "https://github.com/hoarddb/hoarddb-elixir"},
    {"links has the Changelog", links["Changelog"] == "https://github.com/hoarddb/hoarddb-elixir/blob/main/CHANGELOG.md"},
    {"files ship exactly " <> Enum.join(want_files, ", ") <> " (got " <> Enum.join(top, ", ") <> ")", top == want_files}
  ]
  failed = for {name, false} <- checks, do: name
  Enum.each(checks, fn {name, ok} -> IO.puts((if ok, do: "ok   ", else: "FAIL ") <> name) end)
  if failed != [], do: System.halt(1)
' || { echo "hex-package-check: metadata wrong; fix package/0 in mix.exs" >&2; exit 1; }
