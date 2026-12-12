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

defmodule Hoarddb.Conformance.ConstantsTest do
  @moduledoc """
  Holds every constant compiled into `Hoarddb.Wire.Constants` to the shared corpus:
  `ring-constants.json`, `server-limits.json` and `consume-constants.json`.

  The package ships without the vector files, so every number, word and document
  table of the wire lives in the driver as code; these tests are what fails when the
  wire changes and the driver has not been updated. Every row they replay is
  registered as run with `Hoarddb.Conformance.Held` against the rows
  `Hoarddb.Conformance.Corpus` enumerates, so a row the corpus gains is a row this
  file has not replayed and the run says so.

  Tagged `:constants`, which is the step's check (`mix test --only constants`).
  """

  use ExUnit.Case, async: true

  @moduletag :constants

  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Wire.Constants

  @ring_constants "driver-vectors/ring-constants.json"
  @server_limits "driver-vectors/server-limits.json"
  @consume_constants "driver-vectors/consume-constants.json"

  @ring_rows 224
  @server_limit_rows 13
  @consume_limit_rows 11

  # The sections of ring-constants.json, sorted: a section added to the file is a
  # section this test has not learned, and it fails here rather than passing unseen.
  @ring_keys [
    "aggregate_kinds",
    "codes",
    "documents",
    "format",
    "key_tags",
    "license",
    "limits",
    "metrics",
    "opcodes",
    "read_classes",
    "source",
    "trailer",
    "type_words",
    "update_operators",
    "value_rules",
    "verbs",
    "words",
    "write_classes"
  ]

  @ring_sections [
    "opcodes",
    "write_classes",
    "read_classes",
    "verbs",
    "update_operators",
    "key_tags",
    "aggregate_kinds",
    "metrics",
    "codes",
    "limits",
    "documents"
  ]

  test "ConstantsMatchRingConstants" do
    file = Testdata.load(@ring_constants)

    assert file |> Map.keys() |> Enum.sort() == @ring_keys,
           "ring-constants.json holds the sections #{inspect(Enum.sort(Map.keys(file)))}. " <>
             "Fix: learn the new section in ConstantsTest and Constants, or drop it from the wire."

    assert Constants.ring_format() == file["format"],
           "Constants.ring_format/0 is #{inspect(Constants.ring_format())} where the file " <>
             "writes #{inspect(file["format"])}."

    assert Constants.ring_license() == file["license"],
           "Constants.ring_license/0 is #{inspect(Constants.ring_license())} where the file " <>
             "writes #{inspect(file["license"])}."

    assert Constants.ring_source() == file["source"],
           "Constants.ring_source/0 is #{inspect(Constants.ring_source())} where the file " <>
             "writes #{inspect(file["source"])}."

    assert_family(Constants.opcodes(), file["opcodes"], "Constants.opcodes/0")
    assert_family(Constants.write_classes(), file["write_classes"], "Constants.write_classes/0")
    assert_family(Constants.read_classes(), file["read_classes"], "Constants.read_classes/0")
    assert_family(Constants.verbs(), file["verbs"], "Constants.verbs/0")

    assert_family(
      Constants.update_operators(),
      file["update_operators"],
      "Constants.update_operators/0"
    )

    assert_family(Constants.key_tags(), file["key_tags"], "Constants.key_tags/0")

    assert_family(
      Constants.aggregate_kinds(),
      file["aggregate_kinds"],
      "Constants.aggregate_kinds/0"
    )

    assert_family(Constants.metrics(), file["metrics"], "Constants.metrics/0")
    assert_family(Constants.limits(), file["limits"], "Constants.limits/0")

    assert_trailer(file["trailer"])
    assert_words(file["words"])

    assert Constants.type_words() == file["type_words"],
           "Constants.type_words/0 is #{inspect(Constants.type_words())} where the file " <>
             "writes #{inspect(file["type_words"])}."

    assert Constants.value_rules() == file["value_rules"],
           "Constants.value_rules/0 is #{inspect(Constants.value_rules())} where the file " <>
             "writes #{inspect(file["value_rules"])}."

    assert_codes(file["codes"])
    assert_documents(file["documents"])

    rows = ring_constant_rows(file)

    assert length(rows) == @ring_rows,
           "ring-constants.json has #{@ring_rows} rows and this test replays #{length(rows)}. " <>
             "Fix: replay every row of the file, or hold the ones that wait with a registered rule."

    register(rows, "ConstantsMatchRingConstants", @ring_constants)
  end

  test "ServerLimitsMatchServerLimitsFile" do
    file = Testdata.load(@server_limits)
    limits = Constants.server_limits()

    assert limits["format"] == file["format"],
           "Constants.server_limits/0 writes #{inspect(limits["format"])} for format where the " <>
             "file writes #{inspect(file["format"])}."

    assert limits["license"] == file["license"],
           "Constants.server_limits/0 writes #{inspect(limits["license"])} for license where the " <>
             "file writes #{inspect(file["license"])}."

    for {name, value} <- file, name not in ["format", "license"] do
      assert is_integer(value),
             "server-limits.json writes #{inspect(value)} for #{inspect(name)}, which is not a limit."

      assert Map.fetch(limits, name) == {:ok, value},
             "Constants.server_limits/0 has #{inspect(Map.get(limits, name))} for #{inspect(name)} " <>
               "where the file writes #{inspect(value)}."
    end

    assert map_size(limits) == map_size(file),
           "Constants.server_limits/0 holds #{map_size(limits)} rows where the file has " <>
             "#{map_size(file)}."

    rows = scalar_rows(file, @server_limits)

    assert length(rows) == @server_limit_rows,
           "server-limits.json has #{@server_limit_rows} rows and this test replays #{length(rows)}."

    register(rows, "ServerLimitsMatchServerLimitsFile", @server_limits)
  end

  test "ConsumeConstantsMatchConsumeConstantsFile" do
    file = Testdata.load(@consume_constants)
    limits = Constants.consume_limits()

    assert limits["format"] == file["format"],
           "Constants.consume_limits/0 writes #{inspect(limits["format"])} for format where the " <>
             "file writes #{inspect(file["format"])}."

    assert limits["license"] == file["license"],
           "Constants.consume_limits/0 writes #{inspect(limits["license"])} for license where the " <>
             "file writes #{inspect(file["license"])}."

    for {name, value} <- file, name not in ["format", "license"] do
      assert Map.fetch(limits, name) == {:ok, value},
             "Constants.consume_limits/0 has #{inspect(Map.get(limits, name))} for #{inspect(name)} " <>
               "where the file writes #{inspect(value)}."
    end

    assert is_binary(limits["consume_backoff"]),
           "Constants.consume_limits/0 writes the backoff as " <>
             "#{inspect(limits["consume_backoff"])}, which is not the file's word."

    assert is_float(limits["consume_margin_fraction"]),
           "Constants.consume_limits/0 writes the margin fraction as " <>
             "#{inspect(limits["consume_margin_fraction"])}, which is not the file's fraction."

    assert map_size(limits) == map_size(file),
           "Constants.consume_limits/0 holds #{map_size(limits)} rows where the file has " <>
             "#{map_size(file)}."

    rows = scalar_rows(file, @consume_constants)

    assert length(rows) == @consume_limit_rows,
           "consume-constants.json has #{@consume_limit_rows} rows and this test replays " <>
             "#{length(rows)}."

    register(rows, "ConsumeConstantsMatchConsumeConstantsFile", @consume_constants)
  end

  # Every named value of one family, by name and value, beside its count: a family
  # that gains, loses or renumbers a name fails here and says which one.
  defp assert_family(actual, rows, label) do
    expected = Map.new(rows, fn row -> {row["name"], row["value"]} end)

    assert map_size(actual) == length(rows),
           "#{label} holds #{map_size(actual)} names where the file has #{length(rows)}: " <>
             "#{inspect(Enum.sort(Map.keys(actual)))}."

    for {name, value} <- expected do
      assert Map.fetch(actual, name) == {:ok, value},
             "#{label} has #{inspect(Map.get(actual, name))} for #{inspect(name)} where the file " <>
               "writes #{inspect(value)}."
    end
  end

  defp assert_trailer(rows) do
    actual = Constants.trailer()

    assert actual |> Map.keys() |> Enum.sort() == rows |> Map.keys() |> Enum.sort(),
           "Constants.trailer/0 holds #{inspect(Enum.sort(Map.keys(actual)))} where the file " <>
             "holds #{inspect(Enum.sort(Map.keys(rows)))}."

    for {name, value} <- rows, name != "return_modes" do
      assert Map.fetch(actual, name) == {:ok, value},
             "Constants.trailer/0 has #{inspect(Map.get(actual, name))} for #{inspect(name)} " <>
               "where the file writes #{inspect(value)}."
    end

    assert_family(
      Map.fetch!(actual, "return_modes"),
      rows["return_modes"],
      "Constants.trailer/0[\"return_modes\"]"
    )
  end

  defp assert_words(rows) do
    actual = Constants.words()

    assert actual |> Map.keys() |> Enum.sort() == rows |> Map.keys() |> Enum.sort(),
           "Constants.words/0 holds the families #{inspect(Enum.sort(Map.keys(actual)))} where the " <>
             "file holds #{inspect(Enum.sort(Map.keys(rows)))}."

    for {family, word_rows} <- rows do
      assert is_map(actual[family]),
             "Constants.words/0 has no #{inspect(family)} family, so its words are not compiled in."

      assert_family(actual[family], word_rows, "Constants.words/0[#{inspect(family)}]")
    end
  end

  defp assert_codes(rows) do
    actual = Constants.codes()

    assert length(actual) == length(rows),
           "Constants.codes/0 holds #{length(actual)} codes where the file has #{length(rows)}."

    for {code, row} <- Enum.zip(actual, rows) do
      assert code == row,
             "Constants.codes/0 has #{inspect(code)} where the file has #{inspect(row)}."

      assert code |> Map.keys() |> Enum.sort() == ~w(exit name ring value),
             "the code #{inspect(row["name"])} carries the keys " <>
               "#{inspect(Enum.sort(Map.keys(code)))}; the file writes exactly exit, name, ring " <>
               "and value."
    end
  end

  defp assert_documents(rows) do
    actual = Constants.documents()

    assert length(actual) == length(rows),
           "Constants.documents/0 holds #{length(actual)} documents where the file has " <>
             "#{length(rows)}."

    for {document, row} <- Enum.zip(actual, rows) do
      assert document["name"] == row["name"],
             "Constants.documents/0 has #{inspect(document["name"])} where the file has " <>
               "#{inspect(row["name"])}; the documents are in the file's order."

      assert document |> Map.keys() |> Enum.sort() == ~w(members name),
             "#{inspect(row["name"])} carries the keys #{inspect(Enum.sort(Map.keys(document)))}; " <>
               "a document is its name and its members."

      members = document["members"]
      expected = row["members"]

      assert is_list(members) and length(members) == length(expected),
             "#{inspect(row["name"])} has #{inspect(members)} where the file has " <>
               "#{length(expected)} members."

      for {member, member_row} <- Enum.zip(members, expected) do
        assert member == member_row,
               "#{inspect(row["name"])} has the member #{inspect(member)} where the file has " <>
                 "#{inspect(member_row)}."
      end
    end
  end

  # The row keys of the ring constants file, spelled exactly as
  # Hoarddb.Conformance.Corpus enumerates them: a section and a name, a trailer
  # key or its mode, a word family, a value rule or a type word group.
  defp ring_constant_rows(file) do
    named =
      for section <- @ring_sections,
          row <- file[section] do
        "#{@ring_constants}:#{section}/#{row["name"]}"
      end

    trailer =
      Enum.flat_map(file["trailer"], fn
        {name, modes} when is_list(modes) ->
          Enum.map(modes, &"#{@ring_constants}:trailer/#{name}/#{&1["name"]}")

        {name, _value} ->
          ["#{@ring_constants}:trailer/#{name}"]
      end)

    words = for family <- Map.keys(file["words"]), do: "#{@ring_constants}:words/#{family}"

    value_rules =
      for name <- Map.keys(file["value_rules"]), do: "#{@ring_constants}:value_rules/#{name}"

    type_words =
      for group <- Map.keys(file["type_words"]), do: "#{@ring_constants}:type_words/#{group}"

    named ++ trailer ++ words ++ value_rules ++ type_words
  end

  # A scalar constants file is one row per top-level name, beside the two members
  # every vector file carries about itself.
  defp scalar_rows(file, relative_path) do
    for {name, _value} <- file, name not in ["format", "license"] do
      "#{relative_path}:#{name}"
    end
  end

  # Registers each row as run by the test that replays it, then holds the registry to
  # the catalogue: the two must name the same rows, and none may be left uncovered.
  defp register(rows, test_name, file) do
    registry = Enum.reduce(rows, Held.new(), &Held.run(&2, &1, test_name))

    catalogue =
      Corpus.rows()
      |> Enum.filter(&(&1.file == file))
      |> Enum.map(& &1.key)

    assert Enum.sort(catalogue) == Enum.sort(rows),
           "the catalogue lists #{length(catalogue)} rows of #{file} and this test replays " <>
             "#{length(rows)}; the two must be the same rows. Fix: enumerate the file's rows in " <>
             "Hoarddb.Conformance.Corpus, or replay them here."

    uncovered = Held.uncovered(registry, catalogue)

    assert uncovered == [],
           "these rows of #{file} are neither run nor held: #{inspect(uncovered)}."

    registry
  end
end
