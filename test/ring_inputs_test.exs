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

defmodule Hoarddb.Conformance.RingInputsTest do
  @moduledoc """
  The RING_LIST (218), RING_COUNT (219) and RING_ADMIN (221) rows of
  `driver-vectors/ring-inputs.json`.

  Each row's input encodes to exactly its frozen `payload_hex`, and the tests
  beside that one read the frozen bytes back and hold them to the member order and
  the present-zero/absent rules of `ring-constants.json`'s document tables. A row
  that encodes to the right bytes by accident therefore still fails: the member
  order is asserted member by member, over every row, nested element documents
  included. RING_KEYED (220), the replies, the batch and the get-many frames are
  later steps.

  Tagged `:ring_inputs`, which is the step's check (`mix test --only ring_inputs`).
  Every row this file replays is registered as run, so a row added to the corpus
  fails the count here instead of passing unnoticed.
  """

  use ExUnit.Case, async: true

  @moduletag :ring_inputs

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Conformance.Corpus
  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Canonical.Refusal
  alias Hoarddb.Wire.Constants

  @corpus_file "driver-vectors/ring-inputs.json"
  @list_opcode 218
  @count_opcode 219
  @admin_opcode 221

  @documents Constants.documents() |> Map.new(&{&1["name"], &1})

  test "every RING_LIST row encodes to its payload" do
    rows = rows_of(@list_opcode)

    assert length(rows) == 7,
           "the corpus holds #{length(rows)} RING_LIST rows where this test was written for 7. " <>
             "Fix: replay the new row here rather than changing the count."

    for row <- rows do
      assert_payload(row, row["input"]["list"] |> list_request() |> Canonical.encode_list())
    end
  end

  test "every RING_COUNT row encodes to its payload" do
    rows = rows_of(@count_opcode)

    assert length(rows) == 2,
           "the corpus holds #{length(rows)} RING_COUNT rows where this test was written for 2. " <>
             "Fix: replay the new row here rather than changing the count."

    for row <- rows do
      assert_payload(row, row["input"]["count"] |> count_request() |> Canonical.encode_count())
    end
  end

  test "every RING_ADMIN row encodes to its payload" do
    rows = rows_of(@admin_opcode)

    assert length(rows) == 84,
           "the corpus holds #{length(rows)} RING_ADMIN rows where this test was written for 84. " <>
             "Fix: replay the new row here rather than changing the count."

    for row <- rows do
      assert_payload(row, row["input"]["admin"] |> admin_request() |> Canonical.encode_admin())
    end
  end

  # The member order is the document table's, not the order a caller happens to build.
  test "every row writes its members in its document table's order" do
    for row <- rows(), do: assert_member_order(row)
  end

  # "A missing member is the Go zero value": no accepted row writes an optional
  # member at its zero unless its table marks it present_zero_written.
  test "every row leaves its optional members out rather than writing them at zero" do
    for row <- rows(), do: assert_no_optional_zero(row)
  end

  # The writer refuses a caller's explicit zero on an optional member, naming the
  # member and the fix, because the wire's bytes for it are absence and not a
  # written default. Without this a caller passing 0 for an epoch would send bytes
  # the node refuses.
  test "an optional member given at its zero is refused by name" do
    list = Canonical.list_document_name()
    user = %{"database" => "app", "bucket" => "User"}

    assert_refused(list, Map.put(user, "epoch", 0), "epoch")
    assert_refused(list, Map.put(user, "local", false), "local")
    assert_refused(list, Map.put(user, "fields", []), "fields")
    assert_refused(list, Map.put(user, "cursor", <<>>), "cursor")

    # ringExpandDoc is the element document ringListDoc's expand names.
    assert_refused("ringExpandDoc", %{"field" => ""}, "field")
    assert_refused(list, %{"database" => "", "bucket" => "User"}, "database")
  end

  # A drop reads its target from one place: the bucket name, twice. The wire carries
  # the confirmation, so a caller that means one bucket and names another is refused
  # here rather than on a node.
  test "a drop_bucket whose confirm name is not the bucket is refused" do
    for confirm <- ["user", nil, ""] do
      refused =
        assert_raise(Refusal, fn ->
          Canonical.encode_admin(%Canonical.Admin{
            cmd: "drop_bucket",
            database: "app",
            bucket: "User",
            confirm: confirm
          })
        end)

      assert refused.message =~ "confirm",
             "the refusal of confirm #{inspect(confirm)} reads #{inspect(refused.message)}, " <>
               "which does not name the member."
    end
  end

  # A member whose table marks it present_zero_written is the exception: its zero is
  # the value the caller meant, and the node tells it apart from the absent member.
  test "a present zero is written where the table marks it" do
    list =
      write(Canonical.list_document_name(), %{
        "database" => "app",
        "bucket" => "User",
        "limit" => 0
      })
      |> Reader.read()

    assert keys(list) == ["database", "bucket", "limit"]
    assert int32(list, "limit") == 0

    seeding =
      Canonical.encode_admin(%Canonical.Admin{
        cmd: "seeding_status",
        database: "app",
        slot: 0,
        limit: 0
      })

    seeded = Reader.read(seeding)
    assert keys(seeded) == ["cmd", "database", "slot", "limit"]
    assert int32(seeded, "slot") == 0
    assert int32(seeded, "limit") == 0
  end

  # Each member is written as the BSON type its table names: an int64 member stays
  # int64 where an int32 would hold the same number, because the node reads the tag.
  test "a member is written as the type its table names" do
    list =
      write(Canonical.list_document_name(), %{
        "database" => "app",
        "bucket" => "User",
        "epoch" => 5,
        "limit" => 5
      })
      |> Reader.read()

    assert %Value{type: :int64, payload: 5} = fetch(list, "epoch")
    assert %Value{type: :int32, payload: 5} = fetch(list, "limit")
  end

  # A required array is written even when it is empty: a bucket created with no
  # field of its own still carries its fields member.
  test "a required array is written even when it is empty" do
    created =
      Canonical.encode_admin(%Canonical.Admin{
        cmd: "create_bucket",
        database: "app",
        name: "User",
        fields: []
      })

    document = Reader.read(created)

    assert keys(document) == ["cmd", "database", "name", "fields"]
    assert array(document, "fields") == []
  end

  # The seven user commands have no document table in ring-constants.json; their
  # member order is the wire's own, and it is stated here so a later reordering
  # fails a test rather than a node.
  test "the seven user commands write their members in the wire's order" do
    credential = %Canonical.Credential{
      algo: "scram-argon2id",
      salt: :binary.copy(<<1>>, 16),
      stored_key: :binary.copy(<<2>>, 32),
      server_key: :binary.copy(<<3>>, 32),
      memory: 65_536,
      iterations: 3,
      parallelism: 4
    }

    grant = %Canonical.Grant{role: "reader", db: "app"}

    cases = [
      {%Canonical.Admin{
         cmd: "create_user",
         user_name: "ada",
         expect_drop_seq: 3,
         roles: [grant],
         credential: credential
       }, ["cmd", "name", "expect_drop_seq", "roles", "credential"]},
      {%Canonical.Admin{
         cmd: "alter_user",
         user_name: "ada",
         expect_seq: 7,
         credential: credential,
         enabled: false,
         roles: []
       }, ["cmd", "name", "expect_seq", "credential", "enabled", "roles"]},
      {%Canonical.Admin{cmd: "drop_user", user_name: "ada", expect_seq: 7},
       ["cmd", "name", "expect_seq"]},
      {%Canonical.Admin{cmd: "grant_role", user_name: "ada", grant: grant},
       ["cmd", "name", "role", "db"]},
      {%Canonical.Admin{cmd: "revoke_role", user_name: "ada", grant: grant},
       ["cmd", "name", "role", "db"]},
      {%Canonical.Admin{cmd: "show_users"}, ["cmd"]},
      {%Canonical.Admin{cmd: "describe_user", user_name: "ada"}, ["cmd", "name"]}
    ]

    for {request, expected} <- cases do
      document = request |> Canonical.encode_admin() |> Reader.read()

      assert_order(document, expected, request.cmd)

      document
      |> fetch("credential")
      |> credential_order("#{request.cmd}.credential")

      document
      |> fetch("roles")
      |> grants_order("#{request.cmd}.roles")
    end
  end

  # Every admin command the corpus carries has one document table, or is a user
  # command whose layout has no table, and no command falls through to an empty name.
  test "every admin command the corpus carries names a document table" do
    for row <- rows_of(@admin_opcode) do
      command = row["input"]["admin"]["cmd"]

      unless Canonical.user_command?(command) do
        name = Canonical.admin_document_name(command)

        assert is_binary(name) and name != "",
               "#{row["row"]}: the admin command #{inspect(command)} names no document table."

        assert table_of(name, row["row"]),
               "#{row["row"]}: the table #{inspect(name)} is not one ring-constants.json carries."
      end
    end
  end

  # The same over the corpus's own word list, so a command added to
  # ring-constants.json fails here rather than at a node.
  test "every admin command word names a document table or is a user command" do
    for word <- Constants.words()["admin_command"] |> Map.values() do
      if Canonical.user_command?(word) do
        :ok
      else
        assert table_of(Canonical.admin_document_name(word), word),
               "#{word}: the admin command names no document table."
      end
    end
  end

  test "every row this test replays is registered as run" do
    rows = rows()

    assert length(rows) == 93,
           "the corpus holds #{length(rows)} rows where this test was written for the 93 of " <>
             "RING_LIST (7), RING_COUNT (2) and RING_ADMIN (84). Fix: replay the new row."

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
        Held.run(
          held,
          row_key(row),
          "every RING_LIST, RING_COUNT and RING_ADMIN row encodes to its payload"
        )
      end)

    assert Held.uncovered(registry, keys) == [],
           "these rows this test replays carry no run disposition: " <>
             inspect(Held.uncovered(registry, keys))

    unknown = "#{@corpus_file}:a row nobody decided about"

    assert Held.uncovered(registry, keys ++ [unknown]) == [unknown],
           "the run-or-held check did not report exactly the undecided row."
  end

  # The rows this file replays: RING_LIST, RING_COUNT and RING_ADMIN. RING_KEYED and
  # the batch and get-many frames are later steps and are not registered here.
  defp rows, do: rows_of(@list_opcode) ++ rows_of(@count_opcode) ++ rows_of(@admin_opcode)

  defp rows_of(opcode), do: Enum.filter(corpus_rows(), &(&1["opcode"] == opcode))

  defp corpus_rows, do: Testdata.load(@corpus_file)["rows"]

  defp row_key(row), do: "#{@corpus_file}:#{row["row"]}"

  defp assert_payload(row, encoded) do
    want = row["payload_hex"]
    got = Hex.from_bytes(encoded)

    assert got == want,
           "#{row["row"]} (opcode #{row["opcode"]}): the encoder wrote #{got}; the corpus " <>
             "froze #{want}."
  end

  defp assert_member_order(row) do
    document = payload_document(row)
    context = row["row"]

    case row["opcode"] do
      @admin_opcode ->
        command = row["input"]["admin"]["cmd"]

        if Canonical.user_command?(command) do
          assert_order(document, user_member_order(command), "#{context}: #{command}")
        else
          assert_table_order(document, Canonical.admin_document_name(command), context)
        end

      @list_opcode ->
        assert_table_order(document, Canonical.list_document_name(), context)

      @count_opcode ->
        assert_table_order(document, Canonical.count_document_name(), context)
    end
  end

  defp assert_no_optional_zero(row) do
    document = payload_document(row)
    context = row["row"]

    case row["opcode"] do
      @admin_opcode ->
        command = row["input"]["admin"]["cmd"]

        if Canonical.user_command?(command) do
          assert_no_written_default(document, context)
        else
          assert_table_no_optional_zero(
            document,
            Canonical.admin_document_name(command),
            context
          )
        end

      @list_opcode ->
        assert_table_no_optional_zero(document, Canonical.list_document_name(), context)

      @count_opcode ->
        assert_table_no_optional_zero(document, Canonical.count_document_name(), context)
    end
  end

  defp assert_order(document, expected_members, context) do
    actual = keys(document)
    expected = Enum.filter(expected_members, &(&1 in actual))

    assert actual == expected,
           "#{context}: the members are #{inspect(actual)}; the wire writes #{inspect(expected)}."
  end

  defp assert_table_order(document, document_name, context) do
    members = document_name |> table_of(context) |> Map.fetch!("members")

    assert_order(document, Enum.map(members, & &1["name"]), "#{context}: #{document_name}")

    for member <- members do
      name = member["name"]

      case Document.fetch(document, name) do
        {:ok, written} ->
          assert_nested_order(written, member, "#{context}: #{document_name}.#{name}")

        :error ->
          assert member["optional"] == true or member["written_when_empty"] == true,
                 "#{context}: the required member \"#{name}\" of #{document_name} is absent."
      end
    end
  end

  defp assert_nested_order(%Value{type: :document, payload: %Document{} = inner}, member, context) do
    case member["element_document"] do
      nil -> :ok
      element -> assert_table_order(inner, element, context)
    end
  end

  defp assert_nested_order(%Value{type: :array, payload: elements}, member, context) do
    case member["element_document"] do
      nil ->
        :ok

      element ->
        elements
        |> Enum.with_index()
        |> Enum.each(fn {written, index} ->
          assert %Value{type: :document, payload: %Document{} = inner} = written
          assert_table_order(inner, element, "#{context}[#{index}]")
        end)
    end
  end

  defp assert_nested_order(_value, _member, _context), do: :ok

  defp assert_table_no_optional_zero(document, document_name, context) do
    members = document_name |> table_of(context) |> Map.fetch!("members")

    for member <- members,
        {:ok, written} <- [Document.fetch(document, member["name"])] do
      name = member["name"]
      where = "#{context}: #{document_name}.#{name}"

      if member["optional"] == true and member["present_zero_written"] != true do
        assert not zero?(member["type"], written),
               "#{where} is written at its zero; the wire leaves an unset optional member out."
      end

      assert_nested_no_optional_zero(written, member, where)
    end
  end

  defp assert_nested_no_optional_zero(
         %Value{type: :document, payload: %Document{} = inner},
         member,
         context
       ) do
    case member["element_document"] do
      nil -> :ok
      element -> assert_table_no_optional_zero(inner, element, context)
    end
  end

  defp assert_nested_no_optional_zero(%Value{type: :array, payload: elements}, member, context) do
    case member["element_document"] do
      nil ->
        :ok

      element ->
        elements
        |> Enum.with_index()
        |> Enum.each(fn {written, index} ->
          assert %Value{type: :document, payload: %Document{} = inner} = written
          assert_table_no_optional_zero(inner, element, "#{context}[#{index}]")
        end)
    end
  end

  defp assert_nested_no_optional_zero(_value, _member, _context), do: :ok

  # A user document has no table. Of its optional members expect_seq is the one the
  # Go codec writes only when it is set, so a present zero is the written default
  # the wire refuses; roles is a required array written empty, and enabled's false
  # is the change the caller asked for.
  defp assert_no_written_default(document, context) do
    case Document.fetch(document, "expect_seq") do
      {:ok, %Value{type: :int64, payload: 0}} ->
        flunk("#{context}: expect_seq is written at 0; the wire leaves an unset member out.")

      _absent_or_set ->
        :ok
    end
  end

  defp zero?("string", %Value{payload: text}), do: text == ""
  defp zero?("int32", %Value{payload: number}), do: number === 0
  defp zero?("int64", %Value{payload: number}), do: number === 0

  defp zero?("double", %Value{payload: bits}),
    do: bits in [0x0000000000000000, 0x8000000000000000]

  defp zero?("bool", %Value{payload: flag}), do: flag === false
  defp zero?("binary", %Value{payload: bytes}), do: bytes == <<>>
  defp zero?("array", %Value{payload: items}), do: items == []
  defp zero?(_type, _value), do: false

  defp assert_refused(document_name, member_values, member) do
    refusal = assert_raise(Refusal, fn -> write(document_name, member_values) end)

    assert refusal.message =~ "\"#{member}\"",
           "the refusal of #{member} in #{document_name} reads #{inspect(refusal.message)}, " <>
             "which does not name the member."
  end

  defp payload_document(row), do: Reader.read(Hex.to_bytes(row["payload_hex"]))

  defp write(document_name, member_values), do: Canonical.write(document_name, member_values)

  defp keys(document), do: document |> Document.to_list() |> Enum.map(&elem(&1, 0))

  defp fetch(document, name) do
    case Document.fetch(document, name) do
      {:ok, written} -> written
      :error -> nil
    end
  end

  defp credential_order(%Value{payload: %Document{} = credential}, context) do
    assert_order(
      credential,
      ["algo", "salt", "stored_key", "server_key", "memory", "iterations", "parallelism"],
      context
    )
  end

  defp credential_order(nil, _context), do: :ok

  defp grants_order(%Value{payload: elements}, context) do
    elements
    |> Enum.with_index()
    |> Enum.each(fn {written, index} ->
      assert %Value{type: :document, payload: %Document{} = grant} = written
      assert_order(grant, ["role", "db"], "#{context}[#{index}]")
    end)
  end

  defp grants_order(nil, _context), do: :ok

  defp int32(document, name) do
    assert %Value{type: :int32, payload: number} = fetch(document, name)
    number
  end

  defp array(document, name) do
    assert %Value{type: :array, payload: elements} = fetch(document, name)
    elements
  end

  defp table_of(document_name, context) do
    case Map.fetch(@documents, document_name) do
      {:ok, table} ->
        table

      :error ->
        flunk(
          "#{context}: the ring constants have no document table named " <>
            "#{inspect(document_name)}."
        )
    end
  end

  defp user_member_order(command) do
    case command do
      "create_user" -> ["cmd", "name", "expect_drop_seq", "roles", "credential"]
      "alter_user" -> ["cmd", "name", "expect_seq", "credential", "enabled", "roles"]
      "drop_user" -> ["cmd", "name", "expect_seq"]
      "grant_role" -> ["cmd", "name", "expect_seq", "role", "db"]
      "revoke_role" -> ["cmd", "name", "expect_seq", "role", "db"]
      "show_users" -> ["cmd"]
      "describe_user" -> ["cmd", "name"]
    end
  end

  defp list_request(form) do
    %Canonical.List{
      database: form["database"],
      bucket: form["bucket"],
      filter: document_of(form["filter"]),
      fields: form["fields"],
      limit: form["limit"],
      cursor: bytes_of(form["cursor_hex"]),
      epoch: form["epoch"],
      local: form["local"],
      expand: expand_of(form["expand"])
    }
  end

  defp expand_of(nil), do: nil

  defp expand_of(expansions) do
    Enum.map(expansions, fn expansion ->
      %Canonical.Expand{
        field: expansion["field"],
        database: expansion["database"],
        bucket: expansion["bucket"],
        fields: expansion["fields"],
        where: document_of(expansion["where"])
      }
    end)
  end

  defp count_request(form) do
    %Canonical.Count{
      database: form["database"],
      bucket: form["bucket"],
      filter: document_of(form["filter"])
    }
  end

  defp admin_request(form) do
    user = form["user"] || %{}

    %Canonical.Admin{
      cmd: form["cmd"],
      database: form["database"],
      name: form["name"],
      bucket: form["bucket"],
      confirm: form["confirm"],
      rf: form["rf"],
      storage: form["storage"],
      durability: form["durability"],
      fields: fields_of(form["fields"]),
      aggregates: aggregates_of(form["aggregates"]),
      add: fields_of(form["add"]),
      drop: form["drop"],
      expire_field: form["expire_field"],
      expire_paths: expire_paths_of(form["expire_paths"]),
      drop_expire: form["drop_expire"],
      slot: form["slot"],
      anyway: form["anyway"],
      expect_bucket_id: expect_bucket_id_of(form["expect_bucket_id"]),
      node_id: form["node_id"],
      data_addr: form["data_addr"],
      witness: form["witness"],
      accept_loss: form["accept_loss"],
      key_id: form["key_id"],
      limit: form["limit"],
      cursor: bytes_of(form["cursor_hex"]),
      to: form["to"],
      user_name: user["name"],
      expect_seq: user["expect_seq"],
      expect_drop_seq: user["expect_drop_seq"],
      credential: credential_of(user["credential"]),
      enabled: user["enabled"],
      roles: grants_of(user["roles"]),
      grant: grant_of(user)
    }
  end

  defp fields_of(nil), do: nil

  defp fields_of(fields) do
    Enum.map(fields, fn field ->
      %Canonical.Field{name: field["name"], type: field["type"], of: field["of"]}
    end)
  end

  defp aggregates_of(nil), do: nil

  defp aggregates_of(aggregates) do
    Enum.map(aggregates, fn aggregate ->
      %Canonical.Aggregate{
        store: aggregate["store"],
        kind: aggregate["kind"],
        field: aggregate["field"],
        by: aggregate["by"]
      }
    end)
  end

  defp expire_paths_of(nil), do: nil

  defp expire_paths_of(paths) do
    Enum.map(paths, fn path -> {path["field"], path["path"]} end)
  end

  defp expect_bucket_id_of(nil), do: nil

  defp expect_bucket_id_of(text) when is_binary(text) do
    text |> String.to_integer(16)
  end

  defp grants_of(nil), do: nil

  defp grants_of(grants) do
    Enum.map(grants, fn grant -> %Canonical.Grant{role: grant["role"], db: grant["db"]} end)
  end

  defp grant_of(%{"role" => role, "db" => db}), do: %Canonical.Grant{role: role, db: db}
  defp grant_of(_user), do: nil

  defp credential_of(nil), do: nil

  defp credential_of(credential) do
    %Canonical.Credential{
      algo: credential["algo"],
      salt: Hex.to_bytes(credential["salt_hex"]),
      stored_key: Hex.to_bytes(credential["stored_key_hex"]),
      server_key: Hex.to_bytes(credential["server_key_hex"]),
      memory: credential["memory"],
      iterations: credential["iterations"],
      parallelism: credential["parallelism"]
    }
  end

  defp bytes_of(nil), do: nil
  defp bytes_of(hex), do: Hex.to_bytes(hex)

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
end
