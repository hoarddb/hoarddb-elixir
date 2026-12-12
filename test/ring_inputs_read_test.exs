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

defmodule Hoarddb.Conformance.RingInputsReadTest do
  @moduledoc """
  The keyed read rows of `driver-vectors/ring-inputs.json` (read classes 129 to
  139), the four lease classes 6 to 9, and the RING_BATCH (224) and RING_GET_MANY
  (225) frames.

  Each row's input encodes to exactly its frozen `payload_hex`. Beside that byte
  comparison the end of the class form is computed a second way from the row's own
  members, so a form that grew or lost a member fails here by name rather than at a
  node; the options trailer is read back and held to the `local` and `expand` the
  row names. A lease form is held to the owner-stamped clock and nonce it writes as
  zeros, because a client that filled those in would be lying about a clock it does
  not own.

  The refusals the owner would answer are raised here first, naming the member, so
  a caller learns at the call and not from a reply that already cost a round trip.

  Tagged `:ring_inputs` and `:ring_inputs_read`, which is the step's check
  (`mix test --only ring_inputs`). Every row this file replays is registered as
  run, so a row added to the corpus fails the count here instead of passing
  unnoticed.
  """

  use ExUnit.Case, async: true

  @moduletag :ring_inputs
  @moduletag :ring_inputs_read

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Wire.Batch
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.GetMany
  alias Hoarddb.Wire.Keyed
  alias Hoarddb.Wire.Keyed.FieldWrite
  alias Hoarddb.Wire.Keyed.GuardTerm
  alias Hoarddb.Wire.Keyed.Refusal
  alias Hoarddb.Wire.Keyed.Request, as: KeyedRequest
  alias Hoarddb.Wire.Keyed.Write
  alias Hoarddb.Wire.KeyedRead
  alias Hoarddb.Wire.KeyedRead.Aggregate
  alias Hoarddb.Wire.KeyedRead.Nearest
  alias Hoarddb.Wire.KeyedRead.Options
  alias Hoarddb.Wire.KeyedRead.Read
  alias Hoarddb.Wire.KeyedRead.Request, as: ReadRequest
  alias Hoarddb.Wire.Prologue

  @corpus_file "driver-vectors/ring-inputs.json"
  @keyed_opcode 220
  @batch_opcode 224
  @get_many_opcode 225
  @prologue_length 20
  @header_length 40

  @limits Constants.limits()
  @max_after Map.fetch!(@limits, "MaxAfter")
  @max_encoded_id Map.fetch!(@limits, "MaxEncodedID")
  @max_peek Map.fetch!(@limits, "MaxPeek")
  @max_verb_key Map.fetch!(@limits, "MaxVerbKeyBytes")
  @max_fields Map.fetch!(@limits, "MaxFields")
  @max_expand Map.fetch!(@limits, "MaxExpandFields")
  @max_nearest_name Map.fetch!(@limits, "MaxNearestName")
  @max_nearest_vector Map.fetch!(@limits, "MaxNearestVector")
  @aggregate_max_limit Map.fetch!(@limits, "AggregateMaxLimit")
  @max_batch_ops Map.fetch!(@limits, "MaxBatchOps")
  @max_get_many_keys Map.fetch!(@limits, "MaxGetManyKeys")

  @store_page 1000

  # The read classes the corpus carries and the rows of each. The counts are pinned
  # per class, so a row that silently stops being selected fails here.
  @read_class_counts %{
    129 => 12,
    130 => 1,
    131 => 2,
    132 => 1,
    135 => 1,
    136 => 1,
    137 => 3,
    138 => 3,
    139 => 5
  }
  @read_row_count 29

  # The lease classes and the rows of each.
  @lease_class_counts %{6 => 3, 7 => 1, 8 => 1, 9 => 1}
  @lease_row_count 6

  @batch_row_count 7
  @get_many_row_count 6

  test "every keyed read row encodes to its payload" do
    rows = read_rows()

    assert length(rows) == @read_row_count,
           "the corpus holds #{length(rows)} keyed read rows where this test was written " <>
             "for #{@read_row_count}. Fix: replay the new row here rather than changing the count."

    for {class, expected} <- Enum.sort(@read_class_counts) do
      actual = count_of(rows, &read_class/1, class)

      assert actual == expected,
             "the corpus holds #{actual} rows of read class #{class} where this test was " <>
               "written for #{expected}. Fix: replay the new row here rather than changing " <>
               "the count."
    end

    for row <- rows do
      want = row["payload_hex"]
      got = row["input"] |> read_request() |> KeyedRead.encode() |> Hex.from_bytes()

      assert got == want,
             "#{row["row"]} (read class #{read_class(row)}): the encoder wrote #{got}; the " <>
               "corpus froze #{want}."
    end
  end

  # A read ends where its class form ends. The three classes that carry options
  # write a 2-byte length and one BSON document of local and expand; a class that
  # carries none must not write a trailer, so a stray empty one fails here by name.
  test "a read ends with its class form and only its options trailer" do
    for row <- read_rows() do
      read = row["input"]["read"]
      payload = row["input"] |> read_request() |> KeyedRead.encode()
      class = read["class"]
      form_at = @prologue_length + 1 + @header_length + byte_size(bytes_of(read["id_hex"]))
      form_end = form_at + form_length(read)
      carries = class in [129, 131, 137]

      if not carries or read["options"] == nil do
        assert form_end == byte_size(payload),
               "#{row["row"]}: the class form ends at byte #{form_end} and the payload is " <>
                 "#{byte_size(payload)} bytes."
      else
        assert form_end + 2 <= byte_size(payload),
               "#{row["row"]}: the class form ends at byte #{form_end} and the payload is " <>
                 "#{byte_size(payload)} bytes, so there is no trailer."

        <<length::unsigned-big-16>> = binary_part(payload, form_end, 2)

        assert form_end + 2 + length == byte_size(payload),
               "#{row["row"]}: the options trailer says #{length} bytes at byte #{form_end} " <>
                 "and #{byte_size(payload) - form_end - 2} follow its length."

        document = Reader.read(binary_part(payload, form_end + 2, length))
        options = read["options"]
        local = options["local"] == true
        expand = length(options["expand"] || [])

        assert written?(document, "local") == local,
               "#{row["row"]}: local is #{if local, do: "set", else: "unset"} and the " <>
                 "trailer's local member is " <>
                 "#{if written?(document, "local"), do: "written", else: "absent"}."

        assert written?(document, "expand") == expand > 0,
               "#{row["row"]}: #{expand} expansions are named and the trailer's expand " <>
                 "member is #{if written?(document, "expand"), do: "written", else: "absent"}."

        if expand > 0 do
          assert array_length(document, "expand") == expand,
                 "#{row["row"]}: #{expand} expansions are named and the trailer carries " <>
                   "#{array_length(document, "expand")}."
        end
      end
    end
  end

  # The forms the owner refuses are refused here first, with the member named, so a
  # caller learns at the call and not from a reply that already cost a round trip.
  test "a read the owner would refuse is refused here" do
    assert_read_refused(%{get() | class: 133}, "0x85")
    assert_read_refused(%{get() | class: 1}, "129")
    assert_read_refused(%{get() | enc_id: <<>>}, "enc_id")

    assert_read_refused(
      %{get() | enc_id: :binary.copy(<<1>>, @max_encoded_id + 1)},
      "enc_id"
    )

    assert_read_refused(%{get() | decl_version: -1}, "decl_version")
    assert_read_refused(%{get() | field_id: 4}, "field")
    assert_read_refused(%{get() | limit: 1}, "limit")
    assert_read_refused(%{get() | after: <<0>>}, "cursor")
    assert_read_refused(%{get() | key: "ada"}, "key")
    assert_read_refused(%{get() | lease: :binary.copy(<<1>>, 16)}, "lease")
    assert_read_refused(%{get() | fields: ["Name"]}, "fields")
    assert_read_refused(%{get() | nearest: nearest()}, "nearest")
    assert_read_refused(%{get() | aggregate: %Aggregate{kind: 1, field: "Amount"}}, "aggregate")

    assert_read_refused(
      %{get() | options: %Options{expand: nine_expansions()}},
      "expansion"
    )

    assert_read_refused(%{peek() | limit: 0}, "0x82")
    assert_read_refused(%{peek() | limit: @max_peek + 1}, "0x82")
    assert_read_refused(%{peek() | after: <<0>>}, "cursor")
    assert_read_refused(%{peek() | options: %Options{local: true}}, "options")

    assert_read_refused(%{store_list() | limit: @store_page + 1}, "store list")
    assert_read_refused(%{store_list() | after: :binary.copy(<<0>>, @max_after + 1)}, "cursor")
    assert_read_refused(%{store_count() | limit: 1}, "limit")

    assert_read_refused(%{store_get() | key: ""}, "key")
    assert_read_refused(%{store_get() | key: String.duplicate("k", @max_verb_key + 1)}, "key")

    assert_read_refused(%{lease_get() | lease: :binary.copy(<<0>>, 16)}, "lease")
    assert_read_refused(%{lease_get() | lease: nil}, "lease")

    assert_read_refused(%{get_fields() | fields: []}, "fields")
    assert_read_refused(%{get_fields() | field_id: 2}, "field")

    assert_read_refused(
      %{get_fields() | fields: Enum.map(0..@max_fields, &"f#{&1}")},
      "fields"
    )

    assert_read_refused(%{nearest_read() | nearest: %Nearest{nearest() | metric: 0}}, "metric")
    assert_read_refused(%{nearest_read() | nearest: %Nearest{nearest() | k: 0}}, "k")
    assert_read_refused(%{nearest_read() | nearest: %Nearest{nearest() | field: ""}}, "field")

    assert_read_refused(
      %{
        nearest_read()
        | nearest: %Nearest{nearest() | field: String.duplicate("v", @max_nearest_name + 1)}
      },
      "field"
    )

    assert_read_refused(
      %{nearest_read() | nearest: %Nearest{nearest() | vector: <<0, 0, 0>>}},
      "vector"
    )

    assert_read_refused(
      %{
        nearest_read()
        | nearest: %Nearest{nearest() | vector: :binary.copy(<<0>>, @max_nearest_vector + 4)}
      },
      "vector"
    )

    assert_read_refused(%{nearest_read() | nearest: nil}, "nearest")

    assert_read_refused(
      %{aggregate_read() | aggregate: %Aggregate{kind: 4}},
      "kind"
    )

    assert_read_refused(
      %{aggregate_read() | aggregate: %Aggregate{kind: 0, field: "Amount"}},
      "field"
    )

    assert_read_refused(
      %{aggregate_read() | aggregate: %Aggregate{kind: 1, field: ""}},
      "field"
    )

    assert_read_refused(
      %{aggregate_read() | limit: @aggregate_max_limit + 1},
      "limit"
    )

    assert_read_refused(
      %{get() | options: %Options{expand: [%Canonical.Expand{database: "app"}]}},
      "bucket"
    )

    assert_read_refused(
      %{get() | options: %Options{expand: [%Canonical.Expand{field: "Author", fields: []}]}},
      "fields"
    )

    assert_read_refused(
      %{
        get()
        | options: %Options{
            expand:
              Enum.map(0..(@max_expand - 1), fn index ->
                %Canonical.Expand{field: String.duplicate("f", 600) <> "#{index}"}
              end)
          }
      },
      "trailer"
    )
  end

  test "every lease row encodes to its payload" do
    rows = lease_rows()

    assert length(rows) == @lease_row_count,
           "the corpus holds #{length(rows)} lease rows where this test was written for " <>
             "#{@lease_row_count}. Fix: replay the new row here rather than changing the count."

    for {class, expected} <- Enum.sort(@lease_class_counts) do
      actual = count_of(rows, &write_class/1, class)

      assert actual == expected,
             "the corpus holds #{actual} rows of write class #{class} where this test was " <>
               "written for #{expected}. Fix: replay the new row here rather than changing " <>
               "the count."
    end

    for row <- rows do
      want = row["payload_hex"]
      got = row["input"] |> keyed_request() |> Keyed.encode() |> Hex.from_bytes()

      assert got == want,
             "#{row["row"]} (write class #{write_class(row)}): the encoder wrote #{got}; the " <>
               "corpus froze #{want}."
    end
  end

  # The lease form is the field id then, per class, the claim's count or the 16-byte
  # lease, then the owner's clock (and an extend's deadline). A client writes eight
  # zero bytes for the clock and sixteen for a claim's nonce: the ordering owner
  # stamps them, and a client that filled them in would be lying.
  test "a lease form ends with the lease and the owner stamped clock" do
    for row <- lease_rows() do
      write = row["input"]["write"]
      class = write["class"]
      payload = row["input"] |> keyed_request() |> Keyed.encode()
      field_at = @prologue_length + 1 + @header_length + byte_size(bytes_of(write["id_hex"]))

      form_length =
        case class do
          6 -> 2 + 2 + 8 + 16
          lease when lease in [7, 8] -> 2 + 16 + 8
          9 -> 2 + 16 + 8 + 8
        end

      assert field_at + form_length == byte_size(payload),
             "#{row["row"]}: the lease form ends at byte #{field_at + form_length} and the " <>
               "payload is #{byte_size(payload)} bytes."

      clock_at = if class == 6, do: field_at + 4, else: field_at + 18

      for index <- 0..7 do
        byte = :binary.at(payload, clock_at + index)

        assert byte == 0,
               "#{row["row"]}: byte #{clock_at + index} of the owner's clock is 0x" <>
                 Base.encode16(<<byte>>, case: :lower) <> "; a client writes eight zero bytes."
      end

      if class == 6 do
        for index <- 0..15 do
          assert :binary.at(payload, field_at + 12 + index) == 0,
                 "#{row["row"]}: byte #{index} of the claim's nonce is not zero; the " <>
                   "ordering owner stamps the nonce a claim returns."
        end
      end

      if class == 9 do
        <<until::unsigned-big-64>> = binary_part(payload, field_at + 26, 8)

        assert until == write["until"],
               "#{row["row"]}: the extend carries deadline #{until} and the row names " <>
                 "#{write["until"]}."
      end
    end
  end

  test "every batch row encodes to its payload" do
    rows = batch_rows()

    assert length(rows) == @batch_row_count,
           "the corpus holds #{length(rows)} RING_BATCH rows where this test was written for " <>
             "#{@batch_row_count}. Fix: replay the new row here rather than changing the count."

    for row <- rows do
      input = row["input"]
      ops = input["ops"]
      payload = row["payload_hex"] |> Hex.to_bytes()
      want = row["payload_hex"]
      got = input |> batch_request() |> Batch.encode() |> Hex.from_bytes()

      assert got == want,
             "#{row["row"]} (#{length(ops)} operations): the encoder wrote #{got}; the " <>
               "corpus froze #{want}."

      assert :binary.at(payload, @prologue_length) == length(ops),
             "#{row["row"]}: the count byte is #{:binary.at(payload, @prologue_length)} and " <>
               "the row carries #{length(ops)} operations."

      bodies =
        Enum.reduce(ops, 0, fn op, total ->
          total + 1 + @header_length + byte_size(bytes_of(op["id_hex"])) + write_form_length(op)
        end)

      assert @prologue_length + 1 + bodies == byte_size(payload),
             "#{row["row"]}: the operations take #{bodies} bytes and the payload carries " <>
               "#{byte_size(payload) - @prologue_length - 1} after its count."
    end
  end

  test "every get-many row encodes to its payload" do
    rows = get_many_rows()

    assert length(rows) == @get_many_row_count,
           "the corpus holds #{length(rows)} RING_GET_MANY rows where this test was written " <>
             "for #{@get_many_row_count}. Fix: replay the new row here rather than changing " <>
             "the count."

    for row <- rows do
      input = row["input"]
      reads = input["reads"]
      encoded = input |> get_many_request() |> GetMany.encode()
      payload = encoded
      want = row["payload_hex"]
      got = Hex.from_bytes(encoded)

      assert got == want,
             "#{row["row"]} (#{length(reads)} keys): the encoder wrote #{got}; the corpus " <>
               "froze #{want}."

      assert :binary.at(payload, @prologue_length) == length(reads),
             "#{row["row"]}: the count byte is #{:binary.at(payload, @prologue_length)} and " <>
               "the row carries #{length(reads)} keys."

      bodies =
        Enum.reduce(reads, 0, fn read, total ->
          total + 2 + 1 + @header_length + byte_size(bytes_of(read["id_hex"])) +
            form_length(read) + options_trailer_length(read)
        end)

      assert @prologue_length + 1 + bodies == byte_size(payload),
             "#{row["row"]}: the keys take #{bodies} bytes and the payload carries " <>
               "#{byte_size(payload) - @prologue_length - 1} after its count."

      for read <- reads do
        assert read["class"] in [129, 137],
               "#{row["row"]}: key class #{read["class"]} is not get (129) or get_fields (137)."
      end
    end
  end

  # A batch is one prologue, one count and keyed write bodies; a get-many is one
  # prologue, one count and length-delimited keyed read bodies. What the owner would
  # refuse is refused here first, and the refusal names the operation or key.
  test "a batch and a get-many the owner would refuse are refused here" do
    empty_batch = %Batch.Request{prologue: prologue(), ops: []}
    batch_refusal = assert_raise(Refusal, fn -> Batch.encode(empty_batch) end)
    assert batch_refusal.message =~ "at least one"

    too_many = %Batch.Request{
      prologue: prologue(),
      ops: List.duplicate(insert(), @max_batch_ops + 1)
    }

    batch_refusal = assert_raise(Refusal, fn -> Batch.encode(too_many) end)
    assert batch_refusal.message =~ "#{@max_batch_ops}"

    batch_refusal =
      assert_raise(Refusal, fn ->
        Batch.encode(%Batch.Request{prologue: prologue(), ops: [%{insert() | class: 129}]})
      end)

    assert batch_refusal.message =~ "write classes"

    batch_refusal =
      assert_raise(Refusal, fn ->
        Batch.encode(%Batch.Request{prologue: prologue(), ops: [%{insert() | enc_id: <<>>}]})
      end)

    assert batch_refusal.message =~ "Operation 0"

    empty_many = %GetMany.Request{prologue: prologue(), reads: []}
    many_refusal = assert_raise(Refusal, fn -> GetMany.encode(empty_many) end)
    assert many_refusal.message =~ "at least one"

    too_many =
      %GetMany.Request{
        prologue: prologue(),
        reads: List.duplicate(get(), @max_get_many_keys + 1)
      }

    many_refusal = assert_raise(Refusal, fn -> GetMany.encode(too_many) end)
    assert many_refusal.message =~ "#{@max_get_many_keys}"

    many_refusal =
      assert_raise(Refusal, fn ->
        GetMany.encode(%GetMany.Request{prologue: prologue(), reads: [store_list()]})
      end)

    assert many_refusal.message =~ "131"

    many_refusal =
      assert_raise(Refusal, fn ->
        GetMany.encode(%GetMany.Request{
          prologue: prologue(),
          reads: [%{get() | options: %Options{expand: [%Canonical.Expand{field: "Author"}]}}]
        })
      end)

    assert many_refusal.message =~ "expand"

    many_refusal =
      assert_raise(Refusal, fn ->
        GetMany.encode(%GetMany.Request{prologue: prologue(), reads: [%{get() | enc_id: <<>>}]})
      end)

    assert many_refusal.message =~ "key 0"

    assert_write_refused(%Write{lease_write() | lease: :binary.copy(<<1>>, 16)}, "lease")
    assert_write_refused(%Write{lease_write() | until: 5}, "until")

    ack = %Write{lease_write() | class: 7, count: 0, lease: :binary.copy(<<1>>, 16)}
    assert_write_refused(%Write{ack | count: 2}, "count")
    assert_write_refused(%{ack | class: 9, count: 2}, "count")
    assert_write_refused(%Write{ack | fields: [field(5), field(6)]}, "one field")
    assert_write_refused(%Write{ack | fields: [field(5, value: <<2>>)]}, "operator")
    assert_write_refused(%Write{ack | lease: :binary.copy(<<1>>, 15)}, "16")
    assert_write_refused(%{ack | class: 9, until: -1}, "until")
    assert_write_refused(%Write{lease_write() | count: 70_000}, "count")
  end

  test "every row this test replays is registered as run" do
    rows = read_rows() ++ lease_rows() ++ batch_rows() ++ get_many_rows()

    assert length(rows) ==
             @read_row_count + @lease_row_count + @batch_row_count + @get_many_row_count,
           "the corpus holds #{length(rows)} rows where this test was written for the " <>
             "#{@read_row_count + @lease_row_count + @batch_row_count + @get_many_row_count} of " <>
             "the keyed reads, the lease classes, RING_BATCH and RING_GET_MANY. Fix: replay " <>
             "the new row."

    listed =
      Corpus.rows()
      |> Enum.filter(&(&1.file == @corpus_file))
      |> Enum.map(& &1.name)
      |> MapSet.new()

    unlisted = Enum.reject(rows, &MapSet.member?(listed, &1["row"]))

    assert unlisted == [],
           "the catalogue lists no ring-inputs row named " <>
             "#{inspect(unlisted |> Enum.take(5) |> Enum.map(& &1["row"]))}, so a replay of it " <>
             "would not count. Fix: enumerate every row of #{@corpus_file} in " <>
             "Hoarddb.Conformance.Corpus."

    keys = Enum.map(rows, &row_key/1)

    registry =
      Enum.reduce(rows, Held.new(), fn row, held ->
        Held.run(held, row_key(row), "every keyed read, lease, batch and get-many row encodes")
      end)

    assert Held.uncovered(registry, keys) == [],
           "these rows this test replays carry no run disposition: " <>
             inspect(Held.uncovered(registry, keys))

    unknown = "#{@corpus_file}:a row nobody decided about"

    assert Held.uncovered(registry, keys ++ [unknown]) == [unknown],
           "the run-or-held check did not report exactly the undecided row."
  end

  # --- rows ----------------------------------------------------------------

  defp read_rows, do: Enum.filter(keyed_rows(), &Map.has_key?(&1["input"], "read"))
  defp lease_rows, do: Enum.filter(keyed_rows(), &(write_class(&1) in 6..9))
  defp batch_rows, do: rows_of(@batch_opcode)
  defp get_many_rows, do: rows_of(@get_many_opcode)
  defp keyed_rows, do: rows_of(@keyed_opcode)
  defp rows_of(opcode), do: Enum.filter(corpus_rows(), &(&1["opcode"] == opcode))
  defp corpus_rows, do: Testdata.load(@corpus_file)["rows"]

  defp read_class(row), do: row["input"]["read"]["class"]

  defp write_class(row) do
    case row["input"] do
      %{"write" => %{"class" => class}} -> class
      _read -> 0
    end
  end

  defp count_of(rows, class_of, class), do: Enum.count(rows, &(class_of.(&1) == class))

  defp row_key(row), do: "#{@corpus_file}:#{row["row"]}"

  # --- request construction ------------------------------------------------

  defp read_request(input) do
    %ReadRequest{prologue: prologue_of(input["prologue"]), read: read_of(input["read"])}
  end

  defp keyed_request(input) do
    %KeyedRequest{prologue: prologue_of(input["prologue"]), write: write_of(input["write"])}
  end

  defp batch_request(input) do
    %Batch.Request{
      prologue: prologue_of(input["prologue"]),
      ops: Enum.map(input["ops"], &write_of/1)
    }
  end

  defp get_many_request(input) do
    %GetMany.Request{
      prologue: prologue_of(input["prologue"]),
      reads: Enum.map(input["reads"], &read_of/1)
    }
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
      after: bytes_of(form["cursor_hex"]),
      lease: bytes_of(form["lease_hex"]),
      key: form["key"],
      fields: form["fields"],
      nearest: nearest_of(form["nearest"]),
      aggregate: aggregate_of(form["aggregate"]),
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
      %Canonical.Expand{
        field: presence(expansion["field"]),
        database: presence(expansion["database"]),
        bucket: presence(expansion["bucket"]),
        fields: expansion["fields"],
        where: document_of(expansion["where"])
      }
    end)
  end

  defp nearest_of(nil), do: nil

  defp nearest_of(form) do
    %Nearest{
      metric: form["metric"],
      k: form["k"],
      field: form["field"],
      vector: bytes_of(form["vector_hex"])
    }
  end

  defp aggregate_of(nil), do: nil

  defp aggregate_of(form) do
    %Aggregate{kind: form["kind"], field: form["field"] || "", by: form["by"] || ""}
  end

  defp write_of(form) do
    %Write{
      class: form["class"],
      bucket_id: form["bucket_id"],
      decl_version: form["decl_version"] || 0,
      schema_seen: form["schema_seen"] || 0,
      enc_id: bytes_of(form["id_hex"]),
      id_value: bytes_of(form["id_value_hex"]),
      fields: fields_of(form["fields"], form["class"]),
      guard: guard_of(form["guard"]),
      return: form["return"] || 0,
      count: form["count"] || 0,
      lease: bytes_of(form["lease_hex"]),
      until: form["until"] || 0
    }
  end

  defp fields_of(nil, _class), do: []

  # A store verb's field carries its argument document in value_hex, and a lease
  # class names the field id alone.
  defp fields_of(fields, 5) do
    Enum.map(fields, fn form ->
      %FieldWrite{
        id: form["id"],
        verb: form["verb"] || 0,
        argument: bytes_of(form["value_hex"])
      }
    end)
  end

  defp fields_of(fields, class) when class in 6..9 do
    Enum.map(fields, fn form -> %FieldWrite{id: form["id"]} end)
  end

  defp fields_of(fields, _class) do
    Enum.map(fields, fn form ->
      %FieldWrite{id: form["id"], op: form["op"] || 0, value: bytes_of(form["value_hex"])}
    end)
  end

  defp guard_of(nil), do: []

  defp guard_of(terms) do
    Enum.map(terms, fn term -> %GuardTerm{id: term["id"], value: bytes_of(term["value_hex"])} end)
  end

  defp bytes_of(nil), do: nil
  defp bytes_of(hex), do: Hex.to_bytes(hex)

  defp presence(""), do: nil
  defp presence(value), do: value

  defp document_of(nil), do: nil

  defp document_of(json),
    do: Document.new(for {key, written} <- json, do: {key, bson_value(written)})

  defp bson_value(json) when is_map(json), do: Value.document(document_of(json))
  defp bson_value(json) when is_list(json), do: Value.array(Enum.map(json, &bson_value/1))
  defp bson_value(json) when is_binary(json), do: Value.string(json)
  defp bson_value(true), do: Value.boolean(true)
  defp bson_value(false), do: Value.boolean(false)
  defp bson_value(nil), do: Value.null()
  defp bson_value(number) when is_float(number), do: Value.double(number)

  defp bson_value(number)
       when is_integer(number) and number >= -2_147_483_648 and number <= 2_147_483_647,
       do: Value.int32(number)

  defp bson_value(number) when is_integer(number), do: Value.int64(number)

  # --- form lengths, computed from the row a second way ---------------------

  # The bytes the class form takes, read off the row's own members: the table in the
  # comment on KeyedRead written a second way, so a form that grew a member fails.
  defp form_length(read) do
    cursor = byte_size(bytes_of(read["cursor_hex"]) || <<>>)

    case read["class"] do
      129 ->
        0

      130 ->
        2 + 2

      131 ->
        2 + 2 + 2 + cursor

      132 ->
        2

      135 ->
        2 + 16

      136 ->
        2 + 2 + text_length(read["key"])

      137 ->
        1 + names_length(read["fields"])

      138 ->
        nearest = read["nearest"]

        2 +
          1 +
          1 +
          1 +
          text_length(nearest["field"]) +
          2 +
          byte_size(bytes_of(nearest["vector_hex"]))

      139 ->
        aggregate = read["aggregate"]

        2 +
          1 +
          1 +
          text_length(aggregate["field"] || "") +
          1 +
          text_length(aggregate["by"] || "") +
          2 +
          2 +
          cursor
    end
  end

  defp options_trailer_length(read) do
    if read["class"] in [129, 131, 137] and read["options"] != nil do
      document = Canonical.write("ringOptionsDoc", options_members(read["options"]))
      2 + byte_size(document)
    else
      0
    end
  end

  defp options_members(form) do
    members = if form["local"] == true, do: %{"local" => true}, else: %{}

    case form["expand"] do
      nil ->
        members

      [] ->
        members

      expansions ->
        Map.put(
          members,
          "expand",
          Enum.map(expansions, fn expansion ->
            %{
              "field" => presence(expansion["field"]),
              "database" => presence(expansion["database"]),
              "bucket" => presence(expansion["bucket"]),
              "fields" => expansion["fields"],
              "where" => document_of(expansion["where"])
            }
          end)
        )
    end
  end

  defp names_length(nil), do: 0
  defp names_length(names), do: Enum.reduce(names, 0, &(1 + text_length(&1) + &2))

  defp text_length(nil), do: 0
  defp text_length(text), do: byte_size(text)

  # The bytes a write body takes after its class byte and header: the class form,
  # read off the row's own members.
  defp write_form_length(write) do
    case write["class"] do
      1 ->
        4 + byte_size(bytes_of(write["id_value_hex"])) + 2 +
          Enum.reduce(
            write["fields"] || [],
            0,
            &(2 + 4 + byte_size(bytes_of(&1["value_hex"])) + &2)
          )

      3 ->
        4 + byte_size(bytes_of(write["id_value_hex"])) + 2 +
          Enum.reduce(
            write["fields"] || [],
            0,
            &(2 + 4 + byte_size(bytes_of(&1["value_hex"])) + &2)
          )

      2 ->
        2 +
          Enum.reduce(
            write["fields"] || [],
            0,
            &(1 + 2 + 4 + byte_size(bytes_of(&1["value_hex"])) + &2)
          ) +
          trailer_length(write)

      4 ->
        trailer_length(write)

      5 ->
        [field] = write["fields"]
        2 + 1 + 4 + byte_size(bytes_of(field["value_hex"]) || <<>>)

      6 ->
        2 + 2 + 8 + 16

      7 ->
        2 + 16 + 8

      8 ->
        2 + 16 + 8

      9 ->
        2 + 16 + 8 + 8
    end
  end

  defp trailer_length(write) do
    case write["guard"] || [] do
      [] ->
        1

      guard ->
        1 + 1 + Enum.reduce(guard, 0, &(2 + 4 + byte_size(bytes_of(&1["value_hex"])) + &2))
    end
  end

  # --- refusals ------------------------------------------------------------

  defp assert_read_refused(%Read{} = read, fragment) do
    request = %ReadRequest{prologue: prologue(), read: read}
    refusal = assert_raise(Refusal, fn -> KeyedRead.encode(request) end)

    assert refusal.message =~ fragment,
           "the refusal of read class #{read.class} reads #{inspect(refusal.message)}, " <>
             "which does not name #{inspect(fragment)}."
  end

  defp assert_write_refused(%Write{} = write, fragment) do
    request = %KeyedRequest{prologue: prologue(), write: write}
    refusal = assert_raise(Refusal, fn -> Keyed.encode(request) end)

    assert refusal.message =~ fragment,
           "the refusal of write class #{write.class} reads #{inspect(refusal.message)}, " <>
             "which does not name #{inspect(fragment)}."
  end

  # --- sample requests -----------------------------------------------------

  defp get do
    %Read{
      class: 129,
      bucket_id: 2_254_663_609_795_936_277,
      decl_version: 1,
      schema_seen: 1,
      enc_id: Hex.to_bytes("506164610000")
    }
  end

  defp peek, do: with_field(130, 4, limit: 2)
  defp store_list, do: with_field(131, 4, limit: 2)
  defp store_count, do: with_field(132, 5)
  defp store_get, do: with_field(136, 4, key: "grace")
  defp lease_get, do: with_field(135, 5, lease: :binary.copy(<<0>>, 16))
  defp get_fields, do: with_field(137, 0, fields: ["Name"])
  defp nearest_read, do: with_field(138, 4, nearest: nearest())

  defp aggregate_read,
    do: with_field(139, 3, aggregate: %Aggregate{kind: 1, field: "Amount", by: ""})

  defp with_field(class, field_id, options \\ []) do
    %Read{
      class: class,
      bucket_id: 2_254_663_609_795_936_277,
      decl_version: 1,
      schema_seen: 1,
      enc_id: Hex.to_bytes("506164610000"),
      field_id: field_id,
      limit: Keyword.get(options, :limit, 0),
      key: Keyword.get(options, :key),
      lease: Keyword.get(options, :lease),
      fields: Keyword.get(options, :fields),
      nearest: Keyword.get(options, :nearest),
      aggregate: Keyword.get(options, :aggregate)
    }
  end

  defp nearest do
    %Nearest{
      metric: 1,
      k: 2,
      field: "Vector",
      vector: Hex.to_bytes("0000803f0000000000000000")
    }
  end

  defp nine_expansions do
    Enum.map(0..@max_expand, &%Canonical.Expand{field: "f#{&1}"})
  end

  defp lease_write do
    %Write{
      class: 6,
      bucket_id: 2_254_663_609_795_936_277,
      decl_version: 1,
      schema_seen: 1,
      enc_id: Hex.to_bytes("506164610000"),
      fields: [field(5)],
      count: 1
    }
  end

  defp insert do
    %Write{
      class: 1,
      bucket_id: 2_254_663_609_795_936_277,
      decl_version: 1,
      schema_seen: 1,
      enc_id: Hex.to_bytes("506164610000"),
      id_value: Hex.to_bytes("020400000061646100"),
      fields: [field(2, value: Hex.to_bytes("020400000041646100"))]
    }
  end

  defp field(id, options \\ []) do
    %FieldWrite{
      id: id,
      op: Keyword.get(options, :op, 0),
      verb: Keyword.get(options, :verb, 0),
      value: Keyword.get(options, :value),
      argument: Keyword.get(options, :argument)
    }
  end

  defp prologue, do: %Prologue{epoch: 4, state_seq: 9, deadline_ms: 5000}

  # --- payload document helpers --------------------------------------------

  defp written?(document, name), do: match?({:ok, _}, Document.fetch(document, name))

  defp array_length(document, name) do
    {:ok, %Value{type: :array, payload: elements}} = Document.fetch(document, name)
    length(elements)
  end
end
