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

defmodule Hoarddb.MixProject do
  use Mix.Project

  @source_url "https://github.com/hoarddb/hoarddb-elixir"

  def project do
    [
      app: :hoarddb,
      version: "0.1.0",
      description: description(),
      package: package(),
      source_url: @source_url,
      homepage_url: @source_url,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # test/support carries the conformance harness (the vector loader, hex and the
  # run-or-held registry): the tests need it, the shipped library never does.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  # :ssl and :crypto are OTP applications the driver calls; listing them here keeps
  # a release built with :hoarddb from starting without them.
  def application do
    [extra_applications: [:crypto, :logger, :ssl]]
  end

  defp description do
    "Elixir client for the hoardDB ring: log in, then read and write documents " <>
      "and the stores (FIFO, LIFO, hash, btree, heap, blob) each document owns."
  end

  # Ships the library and its licence files only. Tests, test vectors, scripts and
  # examples stay in the repository: the README links the examples on GitHub.
  defp package do
    [
      name: "hoarddb",
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"
      },
      files: ~w(lib mix.exs README.md LICENSE NOTICE)
    ]
  end

  defp deps do
    [{:argon2_elixir, "== 5.0.0"}]
  end
end
