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
  @version "0.1.0"

  def project do
    [
      app: :hoarddb,
      version: @version,
      description: description(),
      package: package(),
      source_url: @source_url,
      homepage_url: @source_url,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      docs: docs()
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

  # ex_doc is dev-only: it builds the API pages and is not part of what ships
  # (package/0 lists the files) or of a user's dependency tree.
  defp deps do
    [
      {:argon2_elixir, "== 5.0.0"},
      {:ex_doc, "== 0.40.5", only: :dev, runtime: false}
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md"],
      source_url: @source_url,
      source_ref: "v#{@version}",
      groups_for_modules: [
        "Client API": [Hoarddb, Hoarddb.Bucket, Hoarddb.Store],
        Results: [
          Hoarddb.Entry,
          Hoarddb.EntryPage,
          Hoarddb.ElementPage,
          Hoarddb.IncResult,
          Hoarddb.WriteResult
        ],
        Errors: [Hoarddb.Client.Error, Hoarddb.Link.Error, Hoarddb.Bson.ProtocolError],
        "Connection and login": [
          Hoarddb.Link.Credential,
          Hoarddb.Link.Login,
          Hoarddb.Auth.Argon2id,
          Hoarddb.Auth.Scram
        ],
        "Trust and topology": [
          ~r/^Hoarddb\.Trust\./,
          ~r/^Hoarddb\.Ring\./,
          Hoarddb.Client.BucketHeader,
          Hoarddb.Client.Clock,
          Hoarddb.Client.Retry,
          Hoarddb.Client.Topology
        ],
        BSON: ~r/^Hoarddb\.Bson\./,
        "Wire format": ~r/^Hoarddb\.Wire\./
      ]
    ]
  end
end
