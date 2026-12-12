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

defmodule Hoarddb.Conformance.RingInputsWriteTest do
  @moduledoc """
  The keyed write rows of `driver-vectors/ring-inputs.json`: write classes 1 to 5
  (insert, update, upsert, delete and the seven store verbs), their guard and
  return trailer, and the boundaries the rows carry (an insert of every declared
  width, every update operator, a guard of sixteen terms, a rename to a field id).

  Each row's input encodes to exactly its frozen `payload_hex`. Beside that byte
  comparison the trailer byte is read back out of the payload at the offset its
  class form ends at, so a trailer written in the wrong place, or one whose guard
  section does not end the payload, fails here by name instead of at a node. The
  refusals the owner would answer are raised here first, naming the member.

  The lease classes 6 to 9 are E9's rows and are not replayed here: a class this
  step does not write is refused rather than framed with a form it never had.

  Tagged `:ring_inputs` and `:ring_inputs_write`, which is the step's check
  (`mix test --only ring_inputs_write`). Every row this file replays is registered
  as run, so a row added to the corpus fails the count here instead of passing
  unnoticed.
  """

  use ExUnit.Case, async: true

  @moduletag :ring_inputs
  @moduletag :ring_inputs_write

  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Wire.Keyed
  alias Hoarddb.Wire.Keyed.FieldWrite
  alias Hoarddb.Wire.Keyed.GuardTerm
  alias Hoarddb.Wire.Keyed.Refusal
  alias Hoarddb.Wire.Keyed.Request
  alias Hoarddb.Wire.Keyed.Write
  alias Hoarddb.Wire.Prologue
  alias Hoarddb.Wire.TypedValue

  @corpus_file "driver-vectors/ring-inputs.json"
  @keyed_opcode 220
  @prologue_length 20
  @header_length 40
  @guard_bit 1
  @return_shift 1

  # The five classes this step writes and the corpus rows each carries. The counts
  # are pinned per class, so a row that silently stops being selected fails here.
  @class_counts %{1 => 17, 2 => 4, 3 => 1, 4 => 1, 5 => 12}
  @row_count 35

  test "every keyed write row encodes to its payload" do
    rows = rows()

    assert length(rows) == @row_count,
           "the corpus holds #{length(rows)} keyed write rows where this test was written " <>
             "for #{@row_count}. Fix: replay the new row here rather than changing the count."

    for {class, expected} <- Enum.sort(@class_counts) do
      actual = count_of(rows, class)

      assert actual == expected,
             "the corpus holds #{actual} rows of write class #{class} where this test was " <>
               "written for #{expected}. Fix: replay the new row here rather than changing " <>
               "the count."
    end

    for row <- rows do
      want = row["payload_hex"]
      got = row |> encode() |> Hex.from_bytes()

      assert got == want,
             "#{row["row"]} (write class #{class_of(row)}): the encoder wrote #{got}; the " <>
               "corpus froze #{want}."
    end
  end

  # An update and a delete always end their form with one trailer byte: bit 0 says a
  # guard section follows, bits 1 and 2 hold the return mode, and no other bit is
  # written. The trailer sits exactly after the last field entry, and a guard
  # section, when the bit is set, ends the payload.
  test "an update and a delete write their trailer after the last field entry" do
    for row <- rows(), class_of(row) in [2, 4] do
      write = row["input"]["write"]
      guard = write["guard"] || []
      at = trailer_offset(write)
      payload = encode(row)

      expected =
        Bitwise.bsl(write["return"] || 0, @return_shift) +
          if(guard == [], do: 0, else: @guard_bit)

      assert at < byte_size(payload),
             "#{row["row"]}: the form ends at byte #{at} and the payload is " <>
               "#{byte_size(payload)} bytes, so there is no trailer."

      assert :binary.at(payload, at) == expected,
             "#{row["row"]}: the trailer at byte #{at} is 0x" <>
               Base.encode16(<<:binary.at(payload, at)>>, case: :lower) <>
               "; the form writes 0x#{Integer.to_string(expected, 16)} (return mode " <>
               "#{Bitwise.bsr(expected, @return_shift)}, guard " <>
               "#{if guard == [], do: "absent", else: "present"})."

      assert trailer_end(at, guard) == byte_size(payload),
             "#{row["row"]}: the guard section ends at byte #{trailer_end(at, guard)} and " <>
               "the payload is #{byte_size(payload)} bytes."
    end
  end

  # The forms the owner refuses are refused here first, with the fix named, so a
  # caller learns at the call and not from a reply that already cost a round trip.
  test "a write the owner would refuse is refused here" do
    assert_refused(insert(), %{insert() | class: 4}, "id_value")
    assert_refused(insert(), %{insert() | class: 10}, "class 10")
    assert_refused(insert(), %{insert() | class: 6}, "class 6")
    assert_refused(insert(), %{insert() | enc_id: <<>>}, "enc_id")
    assert_refused(insert(), %{insert() | decl_version: -1}, "decl_version")
    assert_refused(insert(), %{insert() | id_value: nil}, "id_value")
    assert_refused(insert(), %{insert() | guard: [guard_term(3)]}, "guard")

    assert_refused(
      insert(),
      put_field(insert(), %{field(2) | op: 1, value: Hex.to_bytes("020400000041646100")}),
      "operator"
    )

    assert_refused(
      insert(),
      put_field(insert(), %{field(2) | verb: 1, value: Hex.to_bytes("020400000041646100")}),
      "verb"
    )

    assert_refused(insert(), put_field(insert(), %{field(2) | value: nil}), "value")

    assert_refused(
      insert(),
      put_field(insert(), %{field(2) | value: <<2>>}),
      "BSON"
    )

    assert_refused(
      insert(),
      put_field(insert(), %{field(2) | id: 0, value: Hex.to_bytes("020400000041646100")}),
      "id 0"
    )

    duplicate = Hex.to_bytes("020400000041646100")

    assert_refused(
      insert(),
      %{insert() | fields: [field(2, value: duplicate), field(2, value: duplicate)]},
      "twice"
    )

    assert_refused(insert(), %{insert() | count: 2}, "count")

    update = update()
    assert_refused(update, %{update | return: 3}, "return")
    assert_refused(update, %{update | guard: [guard_term(1)]}, "id 1")
    assert_refused(update, %{update | guard: [guard_term(9), guard_term(3)]}, "ascending")

    assert_refused(
      update,
      %{update | guard: Enum.map(2..18, &guard_term/1)},
      "16"
    )

    assert_refused(update, %{update | guard: [%GuardTerm{id: 2}]}, "value")

    assert_refused(
      update,
      %{update | fields: [%FieldWrite{id: 2, value: Hex.to_bytes("020400000041646100")}]},
      "operator"
    )

    assert_refused(update, %{update | fields: [%FieldWrite{id: 2, op: 1}]}, "value")

    assert_refused(
      update,
      %{update | fields: [%FieldWrite{id: 2, op: 1, value: <<2>>}]},
      "BSON"
    )

    assert_refused(
      update,
      %{update | fields: [%FieldWrite{id: 2, op: 2, value: <<2, 4, 0, 0, 0>>}]},
      "unset"
    )

    assert_refused(
      update,
      %{update | fields: [%FieldWrite{id: 2, op: 9, value: <<1, 2, 3, 4>>}]},
      "2 bytes"
    )

    delete = delete()
    assert_refused(delete, %{delete | return: 1}, "delete")
    assert_refused(delete, %{delete | fields: [field(2)]}, "fields")
    assert_refused(delete, %{delete | id_value: Hex.to_bytes("020400000061646100")}, "id_value")

    verb = store_verb()
    assert_refused(verb, %{verb | fields: []}, "one field")

    assert_refused(
      verb,
      %{
        verb
        | fields: [
            field(5, verb: 1, argument: push_argument()),
            field(6, verb: 1, argument: push_argument())
          ]
      },
      "one field"
    )

    assert_refused(verb, %{verb | fields: [%FieldWrite{id: 5, verb: 8}]}, "verb 8")

    assert_refused(
      verb,
      %{verb | fields: [%FieldWrite{id: 5, verb: 1, value: Hex.to_bytes("020400000061646100")}]},
      "value"
    )

    assert_refused(
      verb,
      %{verb | fields: [%FieldWrite{id: 5, verb: 2, argument: <<2, 4, 0, 0, 0, ?a, ?d, ?a>>}]},
      "BSON"
    )
  end

  # A value is one type byte and its own bytes: a truncated string or a value with a
  # byte after it is not a value the owner would read, so it is refused before the
  # frame is built.
  test "a field value is one type byte and its value" do
    value = TypedValue.from_bytes(Hex.to_bytes("020400000061646100"))

    assert value.type == 0x02
    assert value.bytes == Hex.to_bytes("020400000061646100")
    assert TypedValue.from_bytes(Hex.to_bytes("1002000000")).type == 0x10
    assert TypedValue.from_bytes(Hex.to_bytes("0A")).type == 0x0A

    for bytes <- [
          <<>>,
          <<2>>,
          Hex.to_bytes("0204000000616461"),
          Hex.to_bytes("02040000006164610000")
        ] do
      assert_raise(Refusal, fn -> TypedValue.from_bytes(bytes) end)
    end
  end

  # The prologue is the 20 bytes the node reads before the class byte: the client's
  # epoch and state sequence, then the write-concern deadline, big-endian.
  test "the prologue is the epoch, the state sequence and the deadline" do
    prologue = %Prologue{epoch: 4, state_seq: 9, deadline_ms: 5000}

    assert Hex.from_bytes(Prologue.encode(prologue)) == "0000000000000004000000000000000900001388"
    assert byte_size(Prologue.encode(%Prologue{})) == @prologue_length
  end

  test "every row this test replays is registered as run" do
    rows = rows()

    assert length(rows) == @row_count,
           "the corpus holds #{length(rows)} keyed write rows where this test was written for " <>
             "the #{@row_count} of write classes 1 to 5. Fix: replay the new row."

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
        Held.run(held, row_key(row), "every keyed write row encodes to its payload")
      end)

    assert Held.uncovered(registry, keys) == [],
           "these rows this test replays carry no run disposition: " <>
             inspect(Held.uncovered(registry, keys))

    unknown = "#{@corpus_file}:a row nobody decided about"

    assert Held.uncovered(registry, keys ++ [unknown]) == [unknown],
           "the run-or-held check did not report exactly the undecided row."
  end

  defp rows do
    Testdata.load(@corpus_file)["rows"]
    |> Enum.filter(&(&1["opcode"] == @keyed_opcode and class_of(&1) in Map.keys(@class_counts)))
  end

  defp class_of(row), do: row["input"]["write"]["class"]

  defp count_of(rows, class), do: Enum.count(rows, &(class_of(&1) == class))

  defp row_key(row), do: "#{@corpus_file}:#{row["row"]}"

  defp encode(row), do: row["input"] |> request_of() |> Keyed.encode()

  defp request_of(input) do
    %Request{prologue: prologue_of(input["prologue"]), write: write_of(input["write"])}
  end

  defp prologue_of(form) do
    %Prologue{
      epoch: form["epoch"] || 0,
      state_seq: form["state_seq"] || 0,
      deadline_ms: form["deadline_ms"] || 0
    }
  end

  # A member the row leaves out stays at the struct's zero, exactly as the codec
  # defaults it, so a row that omits `return` writes return mode 0.
  defp write_of(form) do
    class = form["class"]

    %Write{
      class: class,
      bucket_id: form["bucket_id"],
      decl_version: form["decl_version"] || 0,
      schema_seen: form["schema_seen"] || 0,
      enc_id: bytes_of(form["id_hex"]),
      id_value: bytes_of(form["id_value_hex"]),
      fields: fields_of(form["fields"], class),
      guard: guard_of(form["guard"]),
      return: form["return"] || 0
    }
  end

  # A store verb's field carries its argument document in value_hex; every other
  # class carries a typed value there, and an unset (operator 2) carries none.
  defp fields_of(nil, _class), do: []

  defp fields_of(fields, 5) do
    Enum.map(fields, fn form ->
      %FieldWrite{
        id: form["id"],
        verb: form["verb"] || 0,
        argument: bytes_of(form["value_hex"])
      }
    end)
  end

  defp fields_of(fields, _document_class) do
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

  # The trailer byte follows the class form: the prologue, the class byte, the
  # 40-byte header and the id encoding, then an update's field entries (an operator,
  # an id, a 4-byte length and the value, each) and nothing for a delete.
  defp trailer_offset(write) do
    fields =
      case write["class"] do
        2 ->
          2 +
            Enum.sum(
              Enum.map(write["fields"] || [], fn field ->
                1 + 2 + 4 + byte_size(bytes_of(field["value_hex"]) || <<>>)
              end)
            )

        _delete_or_other ->
          0
      end

    @prologue_length + 1 + @header_length + byte_size(bytes_of(write["id_hex"])) + fields
  end

  defp trailer_end(at, []), do: at + 1

  defp trailer_end(at, guard) do
    at + 1 + 1 +
      Enum.sum(Enum.map(guard, fn term -> 2 + 4 + byte_size(bytes_of(term["value_hex"])) end))
  end

  defp assert_refused(%Write{} = base, %Write{} = broken, fragment) do
    request = %Request{prologue: prologue(), write: broken}
    refusal = assert_raise(Refusal, fn -> Keyed.encode(request) end)

    assert refusal.message =~ fragment,
           "the refusal of write class #{base.class} reads #{inspect(refusal.message)}, " <>
             "which does not name #{inspect(fragment)}."
  end

  defp put_field(%Write{} = write, %FieldWrite{} = field), do: %{write | fields: [field]}

  defp field(id, options \\ []) do
    %FieldWrite{
      id: id,
      op: Keyword.get(options, :op, 0),
      verb: Keyword.get(options, :verb, 0),
      value: Keyword.get(options, :value),
      argument: Keyword.get(options, :argument)
    }
  end

  defp guard_term(id) do
    %GuardTerm{id: id, value: Hex.to_bytes("020b00000070726f63657373696e6700")}
  end

  defp push_argument do
    Hex.to_bytes(
      "2a0000000576001d000000001d000000024974656d0005000000626f6f6b001051747900010000000000"
    )
  end

  defp prologue, do: %Prologue{epoch: 4, state_seq: 9, deadline_ms: 5000}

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

  defp update do
    %Write{
      class: 2,
      bucket_id: 2_254_663_609_795_936_277,
      decl_version: 1,
      schema_seen: 1,
      enc_id: Hex.to_bytes("506164610000"),
      fields: [field(2, op: 1, value: Hex.to_bytes("02080000007368697070656400"))]
    }
  end

  defp delete do
    %Write{
      class: 4,
      bucket_id: 2_254_663_609_795_936_277,
      decl_version: 1,
      schema_seen: 1,
      enc_id: Hex.to_bytes("506164610000")
    }
  end

  defp store_verb do
    %Write{
      class: 5,
      bucket_id: 2_254_663_609_795_936_277,
      decl_version: 1,
      schema_seen: 1,
      enc_id: Hex.to_bytes("506164610000"),
      fields: [%FieldWrite{id: 5, verb: 1, argument: push_argument()}]
    }
  end
end
