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

defmodule Hoarddb.Conformance.ExchangeTest do
  @moduledoc """
  The `ring` exchange rows of `driver-vectors/v1.json` (step E10): every reply
  decodes and re-encodes to its `payload_hex` and reads as its `payload_json`, and
  every code of `ring-constants.json` maps to exactly one error class.

  The class table is written here, not read from the driver, so changing a mapping
  has to change this file too. The row counts are the ones this test was written
  for: a row that disappears from the corpus turns the suite red instead of passing
  quietly.

  Tagged `:exchange`, which is the step's check (`mix test --only exchange`).
  Every row this file replays is registered as run, so a row added to the corpus
  fails the count here instead of passing unnoticed.
  """

  use ExUnit.Case, async: true

  @moduletag :exchange

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Wire.ClusterProbeReply
  alias Hoarddb.Wire.Codes
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.ErrorFrame
  alias Hoarddb.Wire.Reply

  @corpus_file "driver-vectors/v1.json"
  @constants_file "driver-vectors/ring-constants.json"
  @exchange_rows 191
  @reply_opcode 223
  @error_opcode 162
  @probe_opcode 155
  @reply_rows 114
  @reply_rows_with_json 110
  @error_rows 76
  @code_rows 33
  @lease_length 16

  # The class of every code the wire registers, by the code's name. It is written
  # here so a mapping cannot drift without this table changing with it.
  @classes_by_code_name %{
    "NOT_FOUND" => :not_found,
    "PERMISSION_DENIED" => :permission,
    "INVALID_ARGUMENT" => :invalid,
    "UNAVAILABLE" => :unavailable,
    "RESULT_TOO_LARGE" => :too_large,
    "FIELD_TYPE" => :invalid,
    "DOCUMENT_EXISTS" => :exists,
    "NOT_OWNER" => :moved,
    "STALE_EPOCH" => :moved,
    "OWNER_DOWN" => :unavailable,
    "NO_QUORUM" => :unavailable,
    "RF_UNSUPPORTED" => :invalid,
    "LEASE_LAPSED" => :unavailable,
    "EPOCH_FENCED" => :cluster,
    "SEQ_GAP" => :cluster,
    "LOG_BELOW_HORIZON" => :cluster,
    "STATE_MOVED" => :conflict,
    "CONFLICT" => :conflict,
    "CLUSTER_MISMATCH" => :cluster,
    "NOT_A_DATA_NODE" => :cluster,
    "SCHEMA_NOT_CURRENT" => :schema,
    "BUCKET_DROPPING" => :unavailable,
    "DECL_UNAVAILABLE" => :unavailable,
    "BUCKET_EXISTS" => :exists,
    "RESERVED_NAME" => :invalid,
    "BUCKET_ID_COLLISION" => :conflict,
    "SEED_NOT_HELD" => :conflict,
    "REPLACE_TARGET_HAS_DATA" => :conflict,
    "MINT_FAILED" => :unavailable,
    "CORRUPT_KEY" => :corrupt,
    "SEED_HELD" => :conflict,
    "USER_EXISTS" => :exists,
    "STOPPING" => :unavailable
  }

  # The transport codes of driver-spec section 1.4, which ring-constants.json does
  # not list: the registry is the ring's, not the whole wire.
  @transport_codes 0..16

  test "the ring exchange rows are the ones this test was written for" do
    rows = exchange_rows()

    assert length(rows) == @exchange_rows,
           "the corpus holds #{length(rows)} ring exchange rows where this test was written " <>
             "for #{@exchange_rows}. Fix: replay the new row here rather than changing the count."

    assert count_of(rows, @reply_opcode) == @reply_rows,
           "the corpus holds #{count_of(rows, @reply_opcode)} RING_REPLY rows where this test " <>
             "was written for #{@reply_rows}."

    assert count_of(rows, @reply_opcode) - count_of_with_json(rows, @reply_opcode) ==
             @reply_rows - @reply_rows_with_json,
           "the corpus holds #{@reply_rows - count_of_with_json(rows, @reply_opcode)} RING_REPLY " <>
             "rows without a payload_json where this test was written for " <>
             "#{@reply_rows - @reply_rows_with_json}."

    assert count_of(rows, @error_opcode) == @error_rows,
           "the corpus holds #{count_of(rows, @error_opcode)} ERROR rows where this test " <>
             "was written for #{@error_rows}."

    assert count_of(rows, @probe_opcode) == 1,
           "the corpus holds #{count_of(rows, @probe_opcode)} CLUSTER_PROBE_REPLY rows where " <>
             "this test was written for 1."

    # None of the ring rows varies from run to run, and none carries an additive or
    # an absent field. A row that starts to needs its own handling, so it fails
    # here rather than passing.
    for row <- rows do
      response = row["response"]

      assert response["vary"] == [],
             "#{row["name"]}: the response varies from run to run, and this replay compares " <>
               "values. Fix: handle the varying fields before replaying this row."

      assert response["additive_fields"] == [],
             "#{row["name"]}: the response carries additive fields, which this replay does " <>
               "not accept. Fix: handle them before replaying this row."

      assert response["absent_fields"] == [],
             "#{row["name"]}: the response carries absent fields, which this replay does " <>
               "not handle. Fix: handle them before replaying this row."
    end
  end

  # Every RING_REPLY with a payload_json: the decode keeps the wire order, the
  # re-encode is the row's own bytes, and every member reads back as the row says.
  test "every ring reply decodes and writes back its payload" do
    rows =
      exchange_rows()
      |> Enum.filter(&(&1["response"]["opcode"] == @reply_opcode))
      |> Enum.filter(&(&1["response"]["payload_json"] != nil))

    assert length(rows) == @reply_rows_with_json

    for row <- rows do
      name = row["name"]
      response = row["response"]
      payload = Hex.to_bytes(response["payload_hex"])
      reply = Reply.decode(payload)

      assert Hex.from_bytes(Reply.encode(reply)) == response["payload_hex"],
             "#{name}: the reply did not write back its own bytes."

      assert member_names(Reply.payload(reply)) |> Enum.sort() ==
               Map.keys(response["payload_json"]) |> Enum.sort(),
             "#{name}: the reply's members are not the row's."

      assert declared_member_order?(member_names(Reply.payload(reply))),
             "#{name}: the reply's declared members are not in RingReplyDoc's order."

      assert_members(response["payload_json"], reply, name)
    end
  end

  # The batch of 255 answers and the three topology replies are too large for the
  # row's JSON; their bytes above are the whole check.
  test "every ring reply without a payload_json writes back its bytes" do
    rows =
      exchange_rows()
      |> Enum.filter(&(&1["response"]["opcode"] == @reply_opcode))
      |> Enum.filter(&(&1["response"]["payload_json"] == nil))

    assert length(rows) == @reply_rows - @reply_rows_with_json

    for row <- rows do
      response = row["response"]
      payload = Hex.to_bytes(response["payload_hex"])
      reply = Reply.decode(payload)

      assert Hex.from_bytes(Reply.encode(reply)) == response["payload_hex"],
             "#{row["name"]}: the reply did not write back its own bytes."
    end
  end

  # Every ERROR reply: the code, its name, its class, the message, the detail and
  # the write outcome decode, and the frame writes back to the same bytes in the
  # canonical member order.
  test "every error reply decodes and writes back its payload" do
    rows = Enum.filter(exchange_rows(), &(&1["response"]["opcode"] == @error_opcode))

    assert length(rows) == @error_rows

    for row <- rows do
      name = row["name"]
      response = row["response"]
      json = response["payload_json"]
      payload = Hex.to_bytes(response["payload_hex"])
      frame = ErrorFrame.decode(payload)
      code = integer(json["code"])

      assert Hex.from_bytes(ErrorFrame.encode(frame)) == response["payload_hex"],
             "#{name}: the error frame did not write back its own bytes."

      assert ErrorFrame.wire_code(frame) == code, "#{name}: the wire code is not the row's."
      assert ErrorFrame.code(frame) == code, "#{name}: the effective code is not the row's."
      assert ErrorFrame.code_name(frame) == code_name(code), "#{name}: the code name is wrong."

      assert ErrorFrame.class(frame) == @classes_by_code_name[code_name(code)],
             "#{name}: #{code_name(code)} did not read as its one class."

      assert ErrorFrame.message(frame) == json["message"],
             "#{name}: the server's message is not the row's, verbatim."

      case json["detail"] do
        nil ->
          assert ErrorFrame.detail(frame) == nil,
                 "#{name}: a detail arrived where the row has none."

        detail ->
          assert %Document{} = ErrorFrame.detail(frame), "#{name}: the detail did not decode."
          same_json(detail, Value.document(ErrorFrame.detail(frame)), "#{name}: the detail")
      end

      expected_outcome = Map.get(json, "write_outcome")

      assert ErrorFrame.write_outcome(frame) == expected_outcome,
             "#{name}: the write outcome is not the row's."
    end
  end

  # The one cluster probe reply: the 30-byte envelope, then the echoed nonce, the
  # member state byte and the applied state sequence.
  test "the cluster probe reply is the envelope and its body" do
    row = Enum.find(exchange_rows(), &(&1["response"]["opcode"] == @probe_opcode))
    payload = Hex.to_bytes(row["response"]["payload_hex"])
    reply = ClusterProbeReply.decode(payload)

    assert byte_size(payload) ==
             ClusterProbeReply.envelope_size() + ClusterProbeReply.body_length()

    assert reply.version == ClusterProbeReply.envelope_version()
    assert reply.kind == ClusterProbeReply.probe_reply_kind()
    assert reply.epoch == 4
    assert reply.state_seq == 9
    assert reply.flags == 0
    assert reply.slot == 0
    assert reply.database_id == 0
    assert reply.nonce == 0x0102030405060708
    assert reply.state == 2
    assert reply.applied_state_seq == 9
    assert Hex.from_bytes(ClusterProbeReply.encode(reply)) == row["response"]["payload_hex"]
  end

  # Every code of ring-constants.json maps to exactly one class, a code added to
  # the wire without a line in this table fails here, and every class still has
  # codes to name.
  test "every registered code maps to exactly one class" do
    codes = Testdata.load(@constants_file)["codes"]

    assert length(codes) == @code_rows
    assert length(Constants.codes()) == @code_rows
    assert map_size(@classes_by_code_name) == @code_rows

    for code <- codes do
      number = code["value"]
      name = code["name"]
      spec = Enum.find(Constants.codes(), &(&1["value"] == number))

      assert spec["name"] == name

      assert Map.has_key?(@classes_by_code_name, name),
             "#{name} has no class in this test's table."

      assert Codes.name_of(number) == name
      assert Codes.describe(number) == name
      assert Codes.class_of(number) == @classes_by_code_name[name]
      assert Codes.class_of(number) != :unknown
      assert Codes.registered?(number)
    end

    every_code = Enum.to_list(@transport_codes) ++ Enum.map(codes, & &1["value"])

    for class <- @classes_by_code_name |> Map.values() |> Enum.uniq() do
      assert Enum.any?(every_code, &(Codes.class_of(&1) == class)),
             "no code of the wire reads as #{inspect(class)}, so a class lost its codes."
    end

    refute Enum.any?(codes, &(Codes.class_of(&1["value"]) == :unknown)),
           "a registered code fell into the unknown fallback."
  end

  # The codes outside the registry keep the name driver-spec section 1.4 gives
  # them, and a number this driver does not list at all is the documented
  # fallback: no raise, a name that says the number, and the unknown class.
  test "a code outside the registry has a defined name and class" do
    cases = [
      {0, "OK", :internal},
      {2, "ALREADY_EXISTS", :exists},
      {5, "INTERNAL", :internal},
      {7, "TIMEOUT", :timeout},
      {10, "UNSUPPORTED_VERSION", :unsupported_version},
      {13, "OVERLOADED", :overloaded},
      {15, "DUPLICATE_KEY", :exists},
      {17, "UNKNOWN(17)", :unknown},
      {45, "UNKNOWN(45)", :unknown},
      {1000, "UNKNOWN(1000)", :unknown}
    ]

    for {code, name, class} <- cases do
      assert Codes.describe(code) == name
      assert Codes.class_of(code) == class
      refute Codes.registered?(code)

      if String.starts_with?(name, "UNKNOWN(") do
        assert Codes.name_of(code) == nil
      else
        assert Codes.name_of(code) == name
      end
    end
  end

  # A code 0 or an absent code is INTERNAL, never success (driver-spec 1.4).
  test "an error with no code is internal" do
    absent = Document.new([{"message", Value.string("the request could not be decoded")}])
    frame = absent |> Writer.write() |> ErrorFrame.decode()

    assert ErrorFrame.wire_code(frame) == nil
    assert ErrorFrame.code(frame) == Codes.internal()
    assert ErrorFrame.code_name(frame) == "INTERNAL"
    assert ErrorFrame.class(frame) == :internal

    zero =
      Document.new([
        {"code", Value.int32(0)},
        {"message", Value.string("the request could not be decoded")}
      ])
      |> Writer.write()
      |> ErrorFrame.decode()

    assert ErrorFrame.wire_code(zero) == 0
    assert ErrorFrame.code(zero) == Codes.internal()
  end

  # A code this driver does not list decodes and keeps the server's text and
  # number: the fallback is a value, never a raise.
  test "an unknown code keeps its number and message" do
    payload =
      Document.new([
        {"code", Value.int32(45)},
        {"message", Value.string("the node is doing something this driver has not learned about")}
      ])
      |> Writer.write()

    frame = ErrorFrame.decode(payload)

    assert ErrorFrame.wire_code(frame) == 45
    assert ErrorFrame.code(frame) == 45
    assert ErrorFrame.code_name(frame) == "UNKNOWN(45)"
    assert ErrorFrame.class(frame) == :unknown

    assert ErrorFrame.message(frame) ==
             "the node is doing something this driver has not learned about"

    assert Hex.from_bytes(ErrorFrame.encode(frame)) == Hex.from_bytes(payload)
  end

  # A member written twice is refused rather than silently collapsed to the last
  # value: the reader keeps one of them, and the byte-exact check sees the rest.
  test "a repeated member is refused" do
    payload =
      bson_document([
        int32_element("code", 1),
        string_element("message", "a"),
        string_element("message", "b")
      ])

    assert_raise ErrorFrame.Refusal, fn -> ErrorFrame.decode(payload) end
  end

  # The envelope is read leniently on purpose, but the answer inside it is not: a
  # member outside ringAnswer's table is refused rather than dropped.
  test "an answer with a member outside its table is refused" do
    error =
      Document.new([{"code", Value.int32(1)}, {"message", Value.string("no such document")}])
      |> Writer.write()

    answer =
      Document.new([
        {"error", Value.binary(0, error)},
        {"colour", Value.string("red")}
      ])

    payload =
      Document.new([
        {"outcome", Value.string("partial")},
        {"answers", Value.array([Value.document(answer)])}
      ])
      |> Writer.write()

    refusal = assert_raise Reply.Refusal, fn -> Reply.decode(payload) end
    assert refusal.message =~ "colour"
  end

  # An error's detail is a document with a table of its own, so a member outside it is
  # refused rather than dropped: a typo in a detail would otherwise vanish silently.
  test "an error detail with a member outside its table is refused" do
    payload =
      Document.new([
        {"code", Value.int32(21)},
        {"message", Value.string("the owner is down")},
        {"detail",
         Value.document(
           Document.new([
             {"owner", Value.string("node-b")},
             {"missing_slots", Value.int32(3)},
             {"colour", Value.string("red")}
           ])
         )}
      ])
      |> Writer.write()

    refusal = assert_raise ErrorFrame.Refusal, fn -> ErrorFrame.decode(payload) end
    assert refusal.message =~ "colour"
  end

  # A batch does not nest: a reply inside an answer that itself carries answers is
  # refused instead of being followed down.
  test "a batch inside a batch is refused" do
    leaf = Document.new([{"epoch", Value.int64(1)}]) |> Writer.write()

    inner_answer =
      Document.new([{"reply", Value.binary(0, leaf)}])
      |> Value.document()

    inner =
      Document.new([
        {"outcome", Value.string("ok")},
        {"answers", Value.array([inner_answer])}
      ])
      |> Writer.write()

    answer = Document.new([{"reply", Value.binary(0, inner)}])

    payload =
      Document.new([
        {"outcome", Value.string("ok")},
        {"answers", Value.array([Value.document(answer)])}
      ])
      |> Writer.write()

    refusal = assert_raise Reply.Refusal, fn -> Reply.decode(payload) end
    assert refusal.message =~ "nest"
  end

  # The canonical layout is a rule, not a coincidence of the corpus: a reply whose
  # members are out of order, an error whose write outcome is not last, a detail on
  # a code that defines none, and a write outcome outside the three words are all
  # refused with the fix in the message.
  test "a reply or an error outside its canonical layout is refused" do
    row =
      exchange_rows()
      |> Enum.filter(&(&1["response"]["opcode"] == @reply_opcode))
      |> Enum.find(fn row ->
        json = row["response"]["payload_json"]
        json != nil and Map.has_key?(json, "epoch") and Map.has_key?(json, "state_seq")
      end)

    document = row["response"]["payload_hex"] |> Hex.to_bytes() |> Reader.read()
    entries = Document.to_list(document)

    reordered = [
      List.keyfind(entries, "epoch", 0)
      | Enum.reject(entries, fn {name, _} -> name == "epoch" end)
    ]

    reordered_payload = reordered |> Document.new() |> Writer.write()

    out_of_order = assert_raise Reply.Refusal, fn -> Reply.decode(reordered_payload) end
    assert out_of_order.message =~ "canonical"

    misplaced_outcome =
      Document.new([
        {"code", Value.int32(6)},
        {"message", Value.string("the owner is down")},
        {"write_outcome", Value.string("not_applied")},
        {"detail",
         Value.document(
           Document.new([{"owner", Value.string("node-b")}, {"missing_slots", Value.int32(3)}])
         )}
      ])
      |> Writer.write()

    misplaced = assert_raise ErrorFrame.Refusal, fn -> ErrorFrame.decode(misplaced_outcome) end
    assert misplaced.message =~ "out of order"
    assert misplaced.message =~ "detail"

    no_shape =
      Document.new([
        {"code", Value.int32(44)},
        {"message", Value.string("the node is stopping")},
        {"detail", Value.document(Document.new([{"why", Value.string("shutdown")}]))}
      ])
      |> Writer.write()

    assert_raise ErrorFrame.Refusal, fn -> ErrorFrame.decode(no_shape) end

    unknown_word =
      Document.new([
        {"code", Value.int32(6)},
        {"message", Value.string("the owner is down")},
        {"write_outcome", Value.string("possibly")}
      ])
      |> Writer.write()

    assert_raise ErrorFrame.Refusal, fn -> ErrorFrame.decode(unknown_word) end

    fractional_code =
      Document.new([
        {"code", Value.double(1.5)},
        {"message", Value.string("the document was not found")}
      ])
      |> Writer.write()

    assert_raise ErrorFrame.Refusal, fn -> ErrorFrame.decode(fractional_code) end
  end

  # The reply's absent members read as absent: a typed accessor is nil where the
  # row has no member, and the boolean members read false.
  test "an absent member reads as absent" do
    row =
      Enum.find(exchange_rows(), fn row ->
        row["response"]["opcode"] == @reply_opcode and
          row["response"]["payload_json"] != nil and
          not Map.has_key?(row["response"]["payload_json"], "epoch")
      end)

    reply = row["response"]["payload_hex"] |> Hex.to_bytes() |> Reply.decode()

    assert Reply.epoch(reply) == nil
    assert Reply.count(reply) == nil
    assert Reply.served_by(reply) == nil
    assert Reply.entries(reply) == nil
    assert Reply.elements(reply) == []
    assert Reply.expanded(reply) == []
    assert Reply.more(reply) == false
    assert Reply.deduped(reply) == false
    assert Reply.document_truncated(reply) == false
    assert Reply.member(reply, "epoch") == nil
    assert %Document{} = Reply.payload(reply)
  end

  test "every ring exchange row this test replays is registered as run" do
    rows = exchange_rows()
    keys = Enum.map(rows, &row_key/1)

    listed =
      Corpus.rows()
      |> Enum.filter(&(&1.file == @corpus_file))
      |> Enum.map(& &1.name)
      |> MapSet.new()

    unlisted = Enum.reject(rows, &MapSet.member?(listed, &1["name"]))

    assert unlisted == [],
           "the catalogue lists no v1 row named " <>
             "#{inspect(unlisted |> Enum.take(5) |> Enum.map(& &1["name"]))}, so a replay of it " <>
             "would not count. Fix: enumerate every row of #{@corpus_file} in " <>
             "Hoarddb.Conformance.Corpus."

    registry =
      Enum.reduce(rows, Held.new(), fn row, held ->
        Held.run(held, row_key(row), "every ring exchange row decodes and maps its code")
      end)

    assert Held.uncovered(registry, keys) == [],
           "these rows this test replays carry no run disposition: " <>
             inspect(Held.uncovered(registry, keys))

    unknown = "#{@corpus_file}:a row nobody decided about"

    assert Held.uncovered(registry, keys ++ [unknown]) == [unknown],
           "the run-or-held check did not report exactly the undecided row."
  end

  defp exchange_rows do
    Testdata.load(@corpus_file)["vectors"]
    |> Enum.filter(&(&1["group"] == "ring" and &1["kind"] == "exchange"))
  end

  defp count_of(rows, opcode), do: Enum.count(rows, &(&1["response"]["opcode"] == opcode))

  defp count_of_with_json(rows, opcode) do
    Enum.count(
      rows,
      &(&1["response"]["opcode"] == opcode and &1["response"]["payload_json"] != nil)
    )
  end

  defp row_key(row), do: "#{@corpus_file}:#{row["name"]}"

  defp member_names(%Document{} = document),
    do: Enum.map(Document.to_list(document), fn {name, _} -> name end)

  # The declared members sit in RingReplyDoc's order; a member outside the table
  # (an admin reply's own field) may sit anywhere among them.
  defp declared_member_order?(names) do
    table = Enum.find(Constants.documents(), &(&1["name"] == "RingReplyDoc"))["members"]

    indexes =
      for name <- names,
          index = Enum.find_index(table, &(&1["name"] == name)),
          index != nil,
          do: index

    indexes == Enum.sort(indexes)
  end

  defp code_name(0), do: "OK"

  defp code_name(code) do
    spec = Enum.find(Constants.codes(), &(&1["value"] == code))
    spec && spec["name"]
  end

  # The typed members are the accessors later steps call; each is held to the
  # member the row wrote, and a member the row lacks reads as absent.
  defp assert_members(json, reply, name) do
    for {member, expected} <- json do
      path = "#{name}: the reply's \"#{member}\""

      case member do
        "write_outcome" ->
          assert Reply.write_outcome(reply) == expected, path

        "copies_confirmed" ->
          assert Reply.copies_confirmed(reply) == integer(expected), path

        "served_by" ->
          assert Reply.served_by(reply) == expected, path

        "position" ->
          assert to_string(Reply.position(reply)) == expected, path

        "id" ->
          assert %Value{} = Reply.id(reply), path
          same_json(expected, Reply.id(reply), path)

        "found" ->
          assert Reply.found(reply) == expected, path

        "elements" ->
          assert Reply.elements(reply) == Enum.map(expected, &bytes/1), path

        "keys" ->
          assert Reply.keys(reply) == expected, path

        "priorities" ->
          assert Reply.priorities(reply) == Enum.map(expected, &integer/1), path

        "scores" ->
          assert Reply.scores(reply) == Enum.map(expected, &double/1), path

        "scanned" ->
          assert Reply.scanned(reply) == integer(expected), path

        "skipped" ->
          assert Reply.skipped(reply) == integer(expected), path

        "entries" ->
          assert Reply.entries(reply) == bytes(expected), path

        "lease" ->
          assert Reply.lease(reply) == bytes(expected), path
          assert byte_size(Reply.lease(reply)) == @lease_length, path

        "count" ->
          assert Reply.count(reply) == integer(expected), path

        "more" ->
          assert Reply.more(reply) == expected, path

        "cursor" ->
          assert Reply.cursor(reply) == bytes(expected), path

        "deduped" ->
          assert Reply.deduped(reply) == expected, path

        "reason" ->
          assert Reply.reason(reply) == expected, path

        "guard_field" ->
          assert Reply.guard_field(reply) == expected, path

        "document" ->
          assert Reply.document(reply) == bytes(expected), path

        "document_truncated" ->
          assert Reply.document_truncated(reply) == expected, path

        "epoch" ->
          assert Reply.epoch(reply) == integer(expected), path

        "state_seq" ->
          assert Reply.state_seq(reply) == integer(expected), path

        "outcome" ->
          assert Reply.outcome(reply) == expected, path

        "answers" ->
          assert_answers(expected, Reply.answers(reply), path)

        "expanded" ->
          assert Reply.expanded(reply) == Enum.map(expected, &bytes/1), path

        "expand_filtered" ->
          assert Reply.expand_filtered(reply) == integer(expected), path

        "served_from" ->
          assert Reply.served_from(reply) == expected, path

        "aggregate" ->
          assert Reply.aggregate(reply) == bytes(expected), path

        _other ->
          # An admin reply member: this step decodes it and writes it back
          # unchanged; the typed accessors arrive with the admin verbs.
          assert %Value{} = actual = Reply.member(reply, member), path
          same_json(expected, actual, path)
      end
    end

    json = Map.new(json)
    assert Reply.served_by(reply) != nil == Map.has_key?(json, "served_by")
    assert Reply.count(reply) != nil == Map.has_key?(json, "count")
    assert Reply.epoch(reply) != nil == Map.has_key?(json, "epoch")
    assert Reply.more(reply) == Map.get(json, "more", false)
  end

  defp assert_answers(expected, answers, path) do
    assert length(answers) == length(expected), path

    expected
    |> Enum.zip(answers)
    |> Enum.with_index()
    |> Enum.each(fn {pair, index} ->
      {answer_json, answer} = pair
      at = "#{path}[#{index}]"

      cond do
        Map.has_key?(answer_json, "reply") ->
          assert answer.reply != nil, at
          assert answer.error == nil, at

          assert Hex.from_bytes(Reply.encode(answer.reply)) ==
                   Hex.from_bytes(bytes(answer_json["reply"])),
                 at

        true ->
          assert answer.error != nil, at
          assert answer.reply == nil, at

          assert Hex.from_bytes(ErrorFrame.encode(answer.error)) ==
                   Hex.from_bytes(bytes(answer_json["error"])),
                 at
      end
    end)
  end

  # A JSON extended value against the BSON value the reply decoded: the type and
  # the value, a document field by field, an array element by element.
  defp same_json(%{"$numberInt" => text} = tagged, %Value{type: :int32, payload: number}, path)
       when map_size(tagged) == 1 do
    assert number == String.to_integer(text), path
  end

  defp same_json(%{"$numberLong" => text} = tagged, %Value{type: :int64, payload: number}, path)
       when map_size(tagged) == 1 do
    assert number == String.to_integer(text), path
  end

  defp same_json(%{"$numberDouble" => text} = tagged, %Value{type: :double, payload: bits}, path)
       when map_size(tagged) == 1 do
    assert bits == double_bits(text), path
  end

  defp same_json(
         %{"$binary" => %{"base64" => base64, "subType" => sub_type}} = tagged,
         %Value{type: :binary, payload: {decoded_sub_type, decoded}},
         path
       )
       when map_size(tagged) == 1 do
    assert decoded_sub_type == String.to_integer(sub_type, 16), path
    assert decoded == Base.decode64!(base64), path
  end

  defp same_json(expected, %Value{type: :string, payload: text}, path) when is_binary(expected) do
    assert text == expected, path
  end

  defp same_json(expected, %Value{type: :boolean, payload: flag}, path)
       when is_boolean(expected) do
    assert flag == expected, path
  end

  defp same_json(expected, %Value{type: :array, payload: values}, path) when is_list(expected) do
    assert length(values) == length(expected), path

    expected
    |> Enum.zip(values)
    |> Enum.with_index()
    |> Enum.each(fn {pair, index} ->
      {element, value} = pair
      same_json(element, value, "#{path}[#{index}]")
    end)
  end

  defp same_json(expected, %Value{type: :document, payload: document}, path)
       when is_map(expected) do
    assert Document.count(document) == map_size(expected),
           "#{path}: a document member count differs."

    for {name, value} <- expected do
      assert {:ok, member} = Document.fetch(document, name), "#{path} has no \"#{name}\"."
      same_json(value, member, "#{path}.#{name}")
    end
  end

  defp same_json(expected, actual, path) do
    flunk(
      "#{path}: the row's value #{inspect(expected)} has no form this replay reads " <>
        "(the decoded value is #{inspect(actual)}). Fix: add it here, with the BSON type it stands for."
    )
  end

  defp integer(%{"$numberInt" => text}), do: String.to_integer(text)
  defp integer(%{"$numberLong" => text}), do: String.to_integer(text)

  defp bytes(%{"$binary" => %{"base64" => base64}}), do: Base.decode64!(base64)

  defp double(%{"$numberDouble" => text}) do
    number =
      if String.contains?(text, [".", "e", "E"]),
        do: String.to_float(text),
        else: String.to_float(text <> ".0")

    number
  end

  defp double_bits(text) do
    <<bits::unsigned-64>> = <<double(%{"$numberDouble" => text})::float-64>>
    bits
  end

  # A document built byte by byte, for the shapes the corpus never carries: a
  # repeated member has no Document form, because the reader keeps one of them.
  defp bson_document(elements) do
    body = IO.iodata_to_binary(elements)
    length = 4 + byte_size(body) + 1
    <<length::little-signed-32, body::binary, 0>>
  end

  defp int32_element(name, number), do: [0x10, name, 0, <<number::little-signed-32>>]

  defp string_element(name, text) do
    length = byte_size(text) + 1
    [0x02, name, 0, <<length::little-signed-32>>, text, 0]
  end
end
