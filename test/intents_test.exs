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

defmodule Hoarddb.Conformance.IntentsTest do
  @moduledoc """
  The nineteen intents of `ring-inputs.json` (step E11): requests a typed caller
  can build and the wire refuses, each with the node's own text.

  An intent is not a second reading of the bytes: it is the request of a `refuse`
  row of `driver-vectors/v1.json`, so the payload each intent carries is the row's
  own `payload_hex`. The test drives the encoder a caller reaches for the intent's
  opcode, so a refusal worded by the driver instead of the wire fails by name.

  Tagged `:intents`, which is the step's check (`mix test --only intents`).
  """

  use ExUnit.Case, async: true

  @moduletag :intents

  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Trust.KnownServers
  alias Hoarddb.Wire.Batch
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Canonical.Admin
  alias Hoarddb.Wire.Canonical.Expand
  alias Hoarddb.Wire.Canonical.List
  alias Hoarddb.Wire.ClusterProbeReply
  alias Hoarddb.Wire.ErrorFrame
  alias Hoarddb.Wire.Frame
  alias Hoarddb.Wire.GetMany
  alias Hoarddb.Wire.Keyed
  alias Hoarddb.Wire.KeyedRead
  alias Hoarddb.Wire.KeyedRead.Options
  alias Hoarddb.Wire.KeyedRead.Read
  alias Hoarddb.Wire.Prologue
  alias Hoarddb.Wire.Reply

  @inputs_file "driver-vectors/ring-inputs.json"
  @vectors_file "driver-vectors/v1.json"
  @intents 19
  @invalid_argument 4
  @invalid_argument_name "INVALID_ARGUMENT"
  @reply_opcode 223
  @error_opcode 162
  @probe_opcode 155

  # The rows of `v1.json` whose refusal is about a reply's meaning rather than its
  # layout. The phase-1a decoders read one envelope; these checks land with phase 2,
  # so the catalogue holds them and the replay below leaves them out.
  @held_reply_rows 16

  test "the corpus holds the nineteen intents this test was written for" do
    intents = intents()

    assert length(intents) == @intents,
           "the corpus holds #{length(intents)} intents where this test was written for " <>
             "#{@intents}. Fix: replay the new intent rather than changing the count."

    names = Enum.map(intents, & &1["row"])

    assert length(Enum.uniq(names)) == @intents,
           "the corpus names the same intent twice: #{inspect(names -- Enum.uniq(names))}."

    for intent <- intents do
      refused = intent["refused"]

      assert refused["code"] == @invalid_argument,
             "#{intent["row"]}: the intent is refused with code #{inspect(refused["code"])} " <>
               "where this wire refuses it with INVALID_ARGUMENT (4)."

      assert refused["name"] == @invalid_argument_name,
             "#{intent["row"]}: the intent is refused as #{inspect(refused["name"])} where " <>
               "this wire refuses it as #{@invalid_argument_name}."

      assert is_binary(refused["message"]) and String.trim(refused["message"]) != "",
             "#{intent["row"]}: the intent carries no refusal message to hold the encoder to."
    end
  end

  test "every intent is the request of its refused row" do
    intents = intents()

    refused_rows =
      @vectors_file
      |> Testdata.load()
      |> Map.fetch!("vectors")
      |> Enum.filter(&(&1["kind"] == "refuse"))
      |> Map.new(&{&1["name"], &1})

    found =
      Enum.count(intents, fn intent ->
        name = intent["row"]

        assert Map.has_key?(refused_rows, name),
               "the intent #{inspect(name)} has no refuse row of the same name in " <>
                 "#{@vectors_file}."

        row = Map.fetch!(refused_rows, name)

        assert row["refuse"]["direction"] == "request",
               "#{name}: the row is refused as a #{inspect(row["refuse"]["direction"])}, " <>
                 "not as a request."

        assert row["request"]["payload_hex"] == intent["payload_hex"],
               "#{name}: the intent's payload is #{intent["payload_hex"]} and the row's request " <>
                 "is #{row["request"]["payload_hex"]}. Fix: make the intent the row's request, " <>
                 "byte for byte."

        assert row["request"]["opcode"] == intent["opcode"],
               "#{name}: the intent names opcode #{intent["opcode"]} and the row's request " <>
                 "names #{row["request"]["opcode"]}."

        true
      end)

    assert found == @intents,
           "#{found} intents were paired with a refuse row where the corpus holds #{@intents}."
  end

  test "every intent is refused with its message" do
    for intent <- intents() do
      name = intent["row"]
      expected = intent["refused"]["message"]

      actual = refusal_of(intent["intent"])

      assert actual != nil,
             "#{name}: the encoder accepted the intent. The wire refuses it with: #{expected}"

      assert actual == expected,
             "#{name}: the encoder refused it with #{inspect(actual)} where the wire refuses it " <>
               "with #{inspect(expected)}."
    end
  end

  test "every refused reply and error is refused" do
    rows =
      vectors()
      |> Enum.filter(&(&1["kind"] == "refuse" and &1["refuse"]["direction"] != "request"))

    assert length(rows) == 28,
           "the corpus refuses #{length(rows)} replies and errors where this test was written " <>
             "for 28. Fix: replay the new row rather than changing the count."

    replayed = Enum.reject(rows, &held_reply_row?/1)

    assert length(replayed) == 28 - @held_reply_rows,
           "this replay leaves #{length(replayed)} refused replies and errors to the decoders " <>
             "where it was written for #{28 - @held_reply_rows}."

    accepted =
      Enum.filter(replayed, fn row ->
        decodes?(row["response"]["opcode"], Hex.to_bytes(row["response"]["payload_hex"]))
      end)

    assert accepted == [],
           "the corpus refuses these replies and the decoders read them: " <>
             inspect(Enum.map(accepted, & &1["name"]))
  end

  test "every decoded error frame is the error the row names" do
    rows =
      @vectors_file
      |> Testdata.load()
      |> Map.fetch!("vectors")
      |> Enum.filter(&(&1["group"] == "decode" and &1["expect"]["result"] == "error"))

    assert length(rows) == 9,
           "the corpus carries #{length(rows)} error decode rows where this test was written " <>
             "for 9."

    for row <- rows do
      name = row["name"]
      expect = row["expect"]
      frame = row["frame_hex"] |> Hex.to_bytes() |> Frame.decode()

      error = ErrorFrame.decode(frame.payload)
      wire_code = ErrorFrame.wire_code(error) || 0

      assert wire_code == expect["code"],
             "#{name}: the error's wire code is #{wire_code} where the row says " <>
               "#{expect["code"]}."

      assert ErrorFrame.code_name(error) == expect["name"],
             "#{name}: the error's code name is #{inspect(ErrorFrame.code_name(error))} where " <>
               "the row says #{inspect(expect["name"])}."

      zero_id = frame.request_id == <<0::128>>

      assert zero_id == expect["request_id_zero"],
             "#{name}: the request ID is #{if zero_id, do: "zero", else: "not zero"} where the " <>
               "row says it is #{if expect["request_id_zero"], do: "zero", else: "not zero"}."

      for text <- Map.get(expect, "message_contains", []) do
        assert String.contains?(ErrorFrame.message(error), text),
               "#{name}: the error text #{inspect(ErrorFrame.message(error))} does not contain " <>
                 "#{inspect(text)}."
      end
    end
  end

  test "every known_servers row of v1.json is parsed as the corpus says" do
    rows =
      @vectors_file
      |> Testdata.load()
      |> Map.fetch!("vectors")
      |> Enum.filter(&(&1["group"] == "trust" and Map.has_key?(&1, "known_servers")))

    assert length(rows) == 7,
           "the corpus carries #{length(rows)} known_servers rows where this test was written " <>
             "for 7."

    for row <- rows do
      name = row["name"]
      known_servers = row["known_servers"]
      text = known_servers["file_text"]

      case KnownServers.parse_text(text, name) do
        {:ok, parsed} ->
          assert known_servers["entries"] != nil,
                 "#{name}: the row names no entries and the parser accepted the text."

          assert parsed == known_servers["entries"],
                 "#{name}: the parser read #{inspect(parsed)} where the row names " <>
                   "#{inspect(known_servers["entries"])}."

        {:error, refusal} ->
          assert known_servers["error_contains"] != nil,
                 "#{name}: the parser refused the row with #{inspect(refusal)} and the row " <>
                   "names no refusal."

          assert String.contains?(refusal, known_servers["error_contains"]),
                 "#{name}: the refusal #{inspect(refusal)} does not contain " <>
                   "#{inspect(known_servers["error_contains"])}."
      end
    end
  end

  test "every row this test replays is registered as run" do
    keys = replayed_row_keys()

    assert length(keys) == 47,
           "this test replays #{length(keys)} rows where it was written for 47: nineteen " <>
             "intents, twelve refused replies and errors, nine decoded errors and seven " <>
             "known_servers rows."

    listed =
      Corpus.rows()
      |> Enum.map(& &1.name)
      |> MapSet.new()

    unlisted =
      Enum.reject(keys, fn key ->
        [file, name] = String.split(key, ":", parts: 2)
        MapSet.member?(listed, name) and file in [@inputs_file, @vectors_file]
      end)

    assert unlisted == [],
           "the catalogue lists no row named #{inspect(Enum.take(unlisted, 5))}, so a replay " <>
             "of it would not count. Fix: enumerate every row of the file in " <>
             "Hoarddb.Conformance.Corpus."

    registry =
      Enum.reduce(keys, Held.new(), fn key, held ->
        Held.run(held, key, "every intent is refused with its message")
      end)

    assert Held.uncovered(registry, keys) == [],
           "these rows this test replays carry no run disposition: " <>
             inspect(Held.uncovered(registry, keys))

    unknown = "#{@vectors_file}:a row nobody decided about"

    assert Held.uncovered(registry, keys ++ [unknown]) == [unknown],
           "the run-or-held check did not report exactly the undecided row."
  end

  defp intents, do: Testdata.load(@inputs_file) |> Map.fetch!("intents")

  defp vectors, do: Testdata.load(@vectors_file) |> Map.fetch!("vectors")

  defp held_reply_row?(row) do
    Corpus.topology_reply_rows() |> MapSet.new() |> MapSet.member?(row["name"]) or
      Corpus.reply_semantics_rows() |> MapSet.new() |> MapSet.member?(row["name"])
  end

  defp replayed_row_keys do
    intents = Enum.map(intents(), &"#{@inputs_file}:#{&1["row"]}")

    replayed =
      vectors()
      |> Enum.filter(&(&1["kind"] == "refuse" and &1["refuse"]["direction"] != "request"))
      |> Enum.reject(&held_reply_row?/1)
      |> Enum.map(&"#{@vectors_file}:#{&1["name"]}")

    decoded_errors =
      vectors()
      |> Enum.filter(&(&1["group"] == "decode" and &1["expect"]["result"] == "error"))
      |> Enum.map(&"#{@vectors_file}:#{&1["name"]}")

    trusted =
      vectors()
      |> Enum.filter(&(&1["group"] == "trust" and Map.has_key?(&1, "known_servers")))
      |> Enum.map(&"#{@vectors_file}:#{&1["name"]}")

    intents ++ replayed ++ decoded_errors ++ trusted
  end

  # The encoder the intent's opcode reaches, so the refusal is the one a caller
  # gets and not a second check written for the test.
  defp refusal_of(intent) do
    encode(intent)
    nil
  rescue
    error in [Canonical.Refusal, Keyed.Refusal] -> Exception.message(error)
  end

  defp encode(%{"opcode" => 218, "list" => list}) do
    list |> list_of() |> Canonical.encode_list()
  end

  defp encode(%{"opcode" => 221, "admin" => admin}) do
    admin |> admin_of() |> Canonical.encode_admin()
  end

  defp encode(%{"opcode" => 220, "prologue" => prologue, "read" => read}) do
    KeyedRead.encode(%KeyedRead.Request{prologue: prologue_of(prologue), read: read_of(read)})
  end

  defp encode(%{"opcode" => 224, "prologue" => prologue, "ops" => ops}) do
    Batch.encode(%Batch.Request{prologue: prologue_of(prologue), ops: Enum.map(ops, &write_of/1)})
  end

  defp encode(%{"opcode" => 225, "prologue" => prologue, "reads" => reads}) do
    GetMany.encode(%GetMany.Request{
      prologue: prologue_of(prologue),
      reads: Enum.map(reads, &read_of/1)
    })
  end

  defp encode(intent) do
    raise ArgumentError,
          "The intent #{inspect(intent["row"])} names opcode #{inspect(intent["opcode"])}, " <>
            "which this test does not encode. Fix: add the opcode here with its step, or hold " <>
            "the intent by a rule."
  end

  defp list_of(form) do
    %List{database: form["database"], bucket: form["bucket"], fields: form["fields"]}
  end

  defp admin_of(form) do
    %Admin{
      cmd: form["cmd"],
      database: form["database"],
      name: form["name"],
      bucket: form["bucket"],
      add: fields_of(form["add"]),
      drop: form["drop"],
      slot: form["slot"],
      node_id: form["node_id"],
      data_addr: form["data_addr"],
      witness: form["witness"]
    }
  end

  defp fields_of(nil), do: nil

  defp fields_of(fields) do
    Enum.map(fields, fn field ->
      %Canonical.Field{name: field["name"], type: field["type"]}
    end)
  end

  defp prologue_of(nil), do: %Prologue{}

  defp prologue_of(form) do
    %Prologue{
      epoch: form["epoch"] || 0,
      state_seq: form["state_seq"] || 0,
      deadline_ms: form["deadline_ms"] || 0
    }
  end

  defp read_of(form) do
    %Read{
      class: form["class"],
      bucket_id: form["bucket_id"],
      decl_version: form["decl_version"] || 0,
      schema_seen: form["schema_seen"] || 0,
      enc_id: bytes_of(form["id_hex"]),
      field_id: form["field_id"] || 0,
      limit: form["limit"] || 0,
      fields: form["fields"],
      options: options_of(form["options"])
    }
  end

  defp options_of(nil), do: %Options{}

  defp options_of(form) do
    %Options{local: form["local"] == true, expand: expand_of(form["expand"])}
  end

  defp expand_of(nil), do: nil

  defp expand_of(expansions) do
    Enum.map(expansions, fn expansion ->
      %Expand{
        field: expansion["field"],
        database: expansion["database"],
        bucket: expansion["bucket"],
        fields: expansion["fields"]
      }
    end)
  end

  defp write_of(form) do
    %Keyed.Write{
      class: form["class"],
      bucket_id: form["bucket_id"],
      decl_version: form["decl_version"] || 0,
      schema_seen: form["schema_seen"] || 0,
      enc_id: bytes_of(form["id_hex"])
    }
  end

  defp bytes_of(nil), do: nil
  defp bytes_of(hex), do: Hex.to_bytes(hex)

  defp decodes?(opcode, payload) do
    decode(opcode, payload)
    true
  rescue
    _error in [Reply.Refusal, ErrorFrame.Refusal] ->
      false
  end

  defp decode(@reply_opcode, payload), do: Reply.decode(payload)
  defp decode(@error_opcode, payload), do: ErrorFrame.decode(payload)
  defp decode(@probe_opcode, payload), do: ClusterProbeReply.decode(payload)

  defp decode(opcode, _payload) do
    raise ArgumentError,
          "A refused row answers opcode #{opcode}, which this test does not decode. Fix: add " <>
            "the decoder here with its step, or hold the row by a rule."
  end
end
