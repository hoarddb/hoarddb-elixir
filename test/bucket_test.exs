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

defmodule Hoarddb.BucketTest do
  use ExUnit.Case, async: false

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Client.Error
  alias Hoarddb.Bucket
  alias Hoarddb.Test.ClientCase
  alias Hoarddb.Test.FakeRing
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Keyed
  alias Hoarddb.Wire.Keyed.FieldWrite
  alias Hoarddb.Wire.Keyed.GuardTerm
  alias Hoarddb.Wire.Keyed.Write
  alias Hoarddb.Wire.KeyedRead
  alias Hoarddb.Wire.KeyedRead.Read

  @keyed 220
  @list 218
  @count 219
  @id_ada <<0x50, "ada", 0, 0>>
  @set 1

  # What a fake member answers: the keyed reply members in RingReplyDoc's order.
  defp reply(members), do: Canonical.write("RingReplyDoc", members)

  defp doc(pairs), do: Document.new(pairs)
  defp element(pairs), do: pairs |> doc() |> Writer.write()

  defp string_value(text), do: <<2, byte_size(text) + 1::little-32, text::binary, 0>>
  defp int32_value(number), do: <<0x10, number::little-signed-32>>

  # A bucket over a one-member ring whose keyed, list and count frames get `answer`.
  defp open(answer) do
    handler = fn _member, frame, _ring ->
      if frame.opcode in [@keyed, @list, @count], do: answer.(frame), else: :default
    end

    ring = FakeRing.start(["a"], handler: handler)
    {client, _clock} = ClientCase.start_client(ring)
    {ring, Hoarddb.bucket(client, "app", "User")}
  end

  defp open_replying(payload), do: open(fn _frame -> {:reply, payload} end)
  defp open_refusing(code, text), do: open(fn _frame -> {:refuse, code, text, nil} end)

  # The body of the last keyed frame: the payload without its 20-byte prologue.
  defp sent(ring) do
    {_member, _opcode, _id, payload} = ring |> FakeRing.log(@keyed) |> List.last()
    binary_part(payload, 20, byte_size(payload) - 20)
  end

  defp sent_frame(ring, opcode), do: ring |> FakeRing.log(opcode) |> List.last()

  defp write(class, fields, extra \\ []) do
    struct!(
      %Write{
        class: class,
        bucket_id: 0xAB,
        decl_version: 1,
        schema_seen: 1,
        enc_id: @id_ada,
        fields: fields
      },
      extra
    )
  end

  defp read(class, extra) do
    struct!(
      %Read{class: class, bucket_id: 0xAB, decl_version: 1, schema_seen: 1, enc_id: @id_ada},
      extra
    )
  end

  defp applied, do: reply(%{"write_outcome" => "applied", "copies_confirmed" => 2})

  describe "connect and bucket" do
    test "bucket names the database and the bucket and dials nothing" do
      ring = FakeRing.start(["a"])
      {client, _clock} = ClientCase.start_client(ring)

      assert %Bucket{database: "app", name: "User"} = Hoarddb.bucket(client, "app", "User")
      assert FakeRing.accepts(ring, "a") == 0
    end

    test "connect without a seed names the option and the fix" do
      assert {:error, %Error{kind: :bad_option, message: message}} =
               Hoarddb.connect(user: "ada", password: "x", insecure: true)

      assert message =~ "seeds:"
    end
  end

  describe "document verbs" do
    test "insert sends the scalar fields by id and returns the write result" do
      {ring, users} = open_replying(applied())

      assert {:ok, result} =
               Bucket.insert(users, "ada", doc([{"Name", Value.string("Ada")}]))

      assert result.outcome == "applied"
      assert result.copies == 2
      assert result.not_applied == false

      expected =
        write(
          1,
          [%FieldWrite{id: 1, value: string_value("Ada")}],
          id_value: string_value("ada")
        )

      assert sent(ring) == Keyed.body(expected)
    end

    test "insert takes a keyword list of values as the document" do
      {ring, users} = open_replying(applied())
      assert {:ok, _} = Bucket.insert(users, "ada", Name: Value.string("Ada"))
      assert sent(ring) =~ "Ada"
    end

    test "upsert is write class 3" do
      {ring, users} = open_replying(applied())
      assert {:ok, _} = Bucket.upsert(users, "ada", doc([{"Age", Value.int32(36)}]))

      expected =
        write(3, [%FieldWrite{id: 8, value: int32_value(36)}], id_value: string_value("ada"))

      assert sent(ring) == Keyed.body(expected)
    end

    test "update sends one operator per field, ordered by field id" do
      {ring, users} = open_replying(applied())

      change = [
        set: doc([{"Name", Value.string("Ada L")}]),
        inc: doc([{"Age", Value.int32(1)}])
      ]

      assert {:ok, _} = Bucket.update(users, "ada", change)

      expected =
        write(2, [
          %FieldWrite{id: 1, op: @set, value: string_value("Ada L")},
          %FieldWrite{id: 8, op: 3, value: int32_value(1)}
        ])

      assert sent(ring) == Keyed.body(expected)
    end

    test "update unset and rename carry no value and the target id" do
      {ring, users} = open_replying(applied())
      assert {:ok, _} = Bucket.update(users, "ada", unset: ["Age"])
      assert sent(ring) == Keyed.body(write(2, [%FieldWrite{id: 8, op: 2}]))

      assert {:ok, _} = Bucket.update(users, "ada", rename: doc([{"Name", Value.string("Age")}]))
      assert sent(ring) == Keyed.body(write(2, [%FieldWrite{id: 1, op: 9, value: <<0, 8>>}]))
    end

    test "update with a guard and return: :after sends the guard sorted and the mode" do
      {ring, users} = open_replying(applied())

      assert {:ok, _} =
               Bucket.update(users, "ada", [set: doc([{"Name", Value.string("B")}])],
                 guard: doc([{"Age", Value.int32(36)}]),
                 return: :after
               )

      expected =
        write(2, [%FieldWrite{id: 1, op: @set, value: string_value("B")}],
          guard: [%GuardTerm{id: 8, value: int32_value(36)}],
          return: 1
        )

      assert sent(ring) == Keyed.body(expected)
    end

    test "delete is write class 4 and return: :before is carried" do
      {ring, users} = open_replying(applied())
      assert {:ok, _} = Bucket.delete(users, "ada")
      assert sent(ring) == Keyed.body(write(4, []))

      assert {:ok, _} = Bucket.delete(users, "ada", return: :before)
      assert sent(ring) == Keyed.body(write(4, [], return: 2))
    end

    test "a write that was not applied says so in the result" do
      payload =
        reply(%{
          "write_outcome" => "not_applied",
          "reason" => "guard_failed",
          "guard_field" => "Age"
        })

      {_ring, users} = open_replying(payload)

      assert {:ok, result} =
               Bucket.update(users, "ada", [set: doc([{"Name", Value.string("B")}])],
                 guard: doc([{"Age", Value.int32(1)}])
               )

      assert result.not_applied
      assert result.reason == "guard_failed"
      assert result.guard_field == "Age"
    end

    test "get returns the stored document and sends read class 0x81" do
      stored = element([{"Name", Value.string("Ada")}])
      {ring, users} = open_replying(reply(%{"found" => true, "elements" => [stored]}))

      assert {:ok, %Document{} = found} = Bucket.get(users, "ada")
      assert {:ok, %Value{payload: "Ada"}} = Document.fetch(found, "Name")
      assert sent(ring) == KeyedRead.body(read(129, []))
    end

    test "get on a miss is {:ok, nil}, not an error" do
      {_ring, users} = open_replying(reply(%{"found" => false}))
      assert {:ok, nil} = Bucket.get(users, "nobody")
    end

    test "get! returns the document, nil on a miss, and raises on a refusal" do
      stored = element([{"Name", Value.string("Ada")}])
      {_ring, users} = open_replying(reply(%{"found" => true, "elements" => [stored]}))
      assert %Document{} = Bucket.get!(users, "ada")

      {_ring, users} = open_replying(reply(%{"found" => false}))
      assert Bucket.get!(users, "nobody") == nil

      {_ring, users} = open_refusing(3, "no access")
      assert_raise Error, fn -> Bucket.get!(users, "ada") end
    end

    test "get_fields names the fields and sends read class 0x89" do
      stored = element([{"Name", Value.string("Ada")}])
      {ring, users} = open_replying(reply(%{"found" => true, "elements" => [stored]}))

      assert {:ok, %Document{}} = Bucket.get_fields(users, "ada", ["Name"])
      assert sent(ring) == KeyedRead.body(read(137, fields: ["Name"]))
    end

    test "list returns one page of entries and the cursor; it answers for the dialled member" do
      body = element([{"Name", Value.string("Ada")}])
      record = <<0, 1, byte_size(@id_ada)>> <> @id_ada <> <<byte_size(body)>> <> body

      {ring, users} =
        open_replying(reply(%{"entries" => record, "more" => true, "cursor" => "next"}))

      assert {:ok, page} = Bucket.list(users, limit: 10)
      assert [%Hoarddb.Entry{id: "ada", body: %Document{}}] = page.entries
      assert page.more
      assert page.cursor == "next"

      {member, @list, _id, payload} = sent_frame(ring, @list)
      assert member == "a"
      assert payload =~ "limit"
    end

    test "list with a filter and fields sends both" do
      {ring, users} = open_replying(reply(%{"count" => 0}))

      assert {:ok, %{entries: []}} =
               Bucket.list(users, filter: doc([{"Age", Value.int32(36)}]), fields: ["Name"])

      {_member, _op, _id, payload} = sent_frame(ring, @list)
      assert payload =~ "filter"
      assert payload =~ "Name"
    end

    test "count is the exact count and sends the count opcode" do
      {ring, users} = open_replying(reply(%{"count" => 41}))
      assert {:ok, 41} = Bucket.count(users)
      assert {_member, @count, _id, _payload} = sent_frame(ring, @count)
    end

    test "an undeclared field is refused with the declared ones and the fix" do
      {ring, users} = open_replying(applied())

      assert {:error, %Error{kind: :refused, message: message}} =
               Bucket.insert(users, "ada", doc([{"Nick", Value.string("A")}]))

      assert message =~ ~s(declares no field "Nick")
      assert message =~ "Name string"
      assert message =~ "alter bucket User in app"
      assert FakeRing.log(ring, @keyed) == []
    end

    test "a store field cannot be written as a scalar" do
      {_ring, users} = open_replying(applied())

      assert {:error, %Error{code_name: "FIELD_TYPE", message: message}} =
               Bucket.insert(users, "ada", doc([{"Purchases", Value.string("x")}]))

      assert message =~ "fifoStore"
      assert message =~ "push"
    end

    test "insert and upsert refuse a guard or a return mode before anything is sent" do
      {ring, users} = open_replying(applied())

      assert {:error, %Error{code_name: "INVALID_ARGUMENT", message: message}} =
               Bucket.insert(users, "ada", doc([]), return: :after)

      assert message =~ "Fix:"

      assert {:error, %Error{code_name: "INVALID_ARGUMENT"}} =
               Bucket.upsert(users, "ada", doc([]), guard: doc([{"Age", Value.int32(1)}]))

      assert FakeRing.log(ring, @keyed) == []
    end

    test "a delete cannot return the document after" do
      {_ring, users} = open_replying(applied())

      assert {:error, %Error{code_name: "INVALID_ARGUMENT", message: message}} =
               Bucket.delete(users, "ada", return: :after)

      assert message =~ ":before"
    end

    test "an id over the encoded cap is refused naming the fix" do
      {_ring, users} = open_replying(applied())
      long = String.duplicate("a", 1100)

      assert {:error, %Error{kind: :bad_option, message: message}} =
               Bucket.insert(users, long, doc([]))

      assert message =~ "Fix:"
    end

    test "a refusal of the server is the error, with its code name" do
      {_ring, users} = open_refusing(1, "Bucket \"User\" not found. Fix: create it.")

      assert {:error, %Error{kind: :refused, code_name: "NOT_FOUND", message: message}} =
               Bucket.delete(users, "ada")

      assert message =~ "Fix:"
    end

    test "the request id the caller passes is the one sent" do
      {ring, users} = open_replying(applied())
      mine = :binary.copy(<<9>>, 16)
      assert {:ok, _} = Bucket.delete(users, "ada", request_id: mine)
      assert {_, @keyed, ^mine, _} = sent_frame(ring, @keyed)
    end
  end

  describe "fifo and lifo stores" do
    test "push sends verb 1 with the element argument" do
      {ring, users} = open_replying(applied())
      sku = doc([{"sku", Value.string("x1")}])
      assert {:ok, %{outcome: "applied"}} = Bucket.push(users, "ada", "Purchases", sku)

      argument = Canonical.write("ElementArgDoc", %{"v" => Writer.write(sku)})
      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 2, verb: 1, argument: argument}]))
    end

    test "push_many sends verb 6, all or none" do
      {ring, users} = open_replying(applied())
      one = doc([{"n", Value.int32(1)}])
      two = doc([{"n", Value.int32(2)}])
      assert {:ok, _} = Bucket.push_many(users, "ada", "Photos", [one, two])

      argument =
        Canonical.write("ElementsArgDoc", %{"vs" => [Writer.write(one), Writer.write(two)]})

      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 3, verb: 6, argument: argument}]))
    end

    test "push_many refuses an empty list and more than 1000 elements" do
      {ring, users} = open_replying(applied())
      assert {:error, %Error{message: message}} = Bucket.push_many(users, "ada", "Photos", [])
      assert message =~ "1 to 1000"

      many = List.duplicate(doc([]), 1001)
      assert {:error, %Error{}} = Bucket.push_many(users, "ada", "Photos", many)
      assert FakeRing.log(ring, @keyed) == []
    end

    test "pop sends verb 2 without an argument and returns the element" do
      element = element([{"sku", Value.string("x1")}])
      {ring, users} = open_replying(reply(%{"found" => true, "elements" => [element]}))

      assert {:ok, %Document{}} = Bucket.pop(users, "ada", "Purchases")
      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 2, verb: 2}]))
    end

    test "pop on an empty store is {:ok, nil}" do
      {_ring, users} = open_replying(reply(%{"write_outcome" => "applied", "found" => false}))
      assert {:ok, nil} = Bucket.pop(users, "ada", "Purchases")
    end

    test "pop_n sends the count and returns the elements in order" do
      one = element([{"n", Value.int32(1)}])
      two = element([{"n", Value.int32(2)}])
      {ring, users} = open_replying(reply(%{"found" => true, "elements" => [one, two]}))

      assert {:ok, [%Document{}, %Document{}]} = Bucket.pop_n(users, "ada", "Purchases", 2)
      argument = Canonical.write("PopArgDoc", %{"n" => 2})
      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 2, verb: 2, argument: argument}]))
    end

    test "pop_n refuses a count outside 1 to 100" do
      {_ring, users} = open_replying(applied())
      assert {:error, %Error{message: message}} = Bucket.pop_n(users, "ada", "Purchases", 0)
      assert message =~ "1 to 100"
      assert {:error, %Error{}} = Bucket.pop_n(users, "ada", "Purchases", 101)
    end

    test "peek sends read class 0x82 with the count and returns a page" do
      one = element([{"n", Value.int32(1)}])
      {ring, users} = open_replying(reply(%{"found" => true, "elements" => [one]}))

      assert {:ok, page} = Bucket.peek(users, "ada", "Purchases", 5)
      assert [%Document{}] = page.elements
      assert sent(ring) == KeyedRead.body(read(130, field_id: 2, limit: 5))
    end

    test "count of a store sends read class 0x84" do
      {ring, users} = open_replying(reply(%{"count" => 7}))
      assert {:ok, 7} = Bucket.store_count(users, "ada", "Purchases")
      assert sent(ring) == KeyedRead.body(read(132, field_id: 2))
    end

    test "store_list pages with a limit and a cursor" do
      one = element([{"n", Value.int32(1)}])

      {ring, users} =
        open_replying(
          reply(%{"found" => true, "elements" => [one], "more" => true, "cursor" => "c2"})
        )

      assert {:ok, page} = Bucket.store_list(users, "ada", "Purchases", limit: 10)
      assert page.more
      assert page.cursor == "c2"
      assert sent(ring) == KeyedRead.body(read(131, field_id: 2, limit: 10))
    end

    test "push on a heap store is refused before anything is sent, naming push_heap" do
      {ring, users} = open_replying(applied())

      assert {:error, %Error{code_name: "FIELD_TYPE", message: message}} =
               Bucket.push(users, "ada", "Books", doc([]))

      assert message =~ "push_heap"
      assert FakeRing.log(ring, @keyed) == []
    end

    test "a store verb on an undeclared field names the declared stores" do
      {_ring, users} = open_replying(applied())

      assert {:error, %Error{message: message}} = Bucket.push(users, "ada", "Nope", doc([]))
      assert message =~ ~s(declares no field "Nope")
      assert message =~ "Purchases fifoStore"
    end

    test "a store verb on a scalar field is refused naming the stores" do
      {_ring, users} = open_replying(applied())

      assert {:error, %Error{code_name: "FIELD_TYPE", message: message}} =
               Bucket.push(users, "ada", "Name", doc([]))

      assert message =~ "not a store"
    end
  end

  describe "hash and btree stores" do
    test "put sends verb 4 with the key and the element" do
      {ring, users} = open_replying(applied())
      value = doc([{"since", Value.int32(2020)}])
      assert {:ok, _} = Bucket.put(users, "ada", "Friends", "bob", value)

      argument = Canonical.write("PutArgDoc", %{"k" => "bob", "v" => Writer.write(value)})
      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 4, verb: 4, argument: argument}]))
    end

    test "put_many sends verb 7 and refuses a wrong store type" do
      {ring, users} = open_replying(applied())
      value = doc([])
      assert {:ok, _} = Bucket.put_many(users, "ada", "Recipes", [{"a", value}, {"b", value}])

      argument =
        Canonical.write("KeyedElementsArgDoc", %{
          "kvs" => [
            %{"k" => "a", "v" => Writer.write(value)},
            %{"k" => "b", "v" => Writer.write(value)}
          ]
        })

      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 5, verb: 7, argument: argument}]))

      assert {:error, %Error{code_name: "FIELD_TYPE", message: message}} =
               Bucket.put_many(users, "ada", "Purchases", [{"a", value}])

      assert message =~ "hashStore or a btreeStore"
    end

    test "store_get sends read class 0x88 with the key; a miss is {:ok, nil}" do
      element = element([{"since", Value.int32(2020)}])
      {ring, users} = open_replying(reply(%{"found" => true, "elements" => [element]}))
      assert {:ok, %Document{}} = Bucket.store_get(users, "ada", "Friends", "bob")
      assert sent(ring) == KeyedRead.body(read(136, field_id: 4, key: "bob"))

      {_ring, users} = open_replying(reply(%{"found" => false}))
      assert {:ok, nil} = Bucket.store_get(users, "ada", "Friends", "bob")
    end

    test "take sends verb 3 and returns the removed element" do
      element = element([{"since", Value.int32(2020)}])

      {ring, users} =
        open_replying(
          reply(%{"write_outcome" => "applied", "found" => true, "elements" => [element]})
        )

      assert {:ok, %Document{}} = Bucket.take(users, "ada", "Friends", "bob")
      argument = Canonical.write("TakeKeyArgDoc", %{"k" => "bob"})
      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 4, verb: 3, argument: argument}]))
    end

    test "an empty key is refused with the fix" do
      {ring, users} = open_replying(applied())
      assert {:error, %Error{message: message}} = Bucket.take(users, "ada", "Friends", "")
      assert message =~ "1 to 1024"
      assert FakeRing.log(ring, @keyed) == []
    end

    test "inc sends verb 5 with the increments sorted by path" do
      {ring, users} = open_replying(applied())

      increments = doc([{"b", Value.int32(2)}, {"a", Value.int64(1)}])
      assert {:ok, %{outcome: "applied"}} = Bucket.inc(users, "ada", "Recipes", "k", increments)

      sorted = Writer.write(doc([{"a", Value.int64(1)}, {"b", Value.int32(2)}]))
      argument = Canonical.write("IncArgDoc", %{"k" => "k", "v" => sorted})
      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 5, verb: 5, argument: argument}]))
    end

    test "inc_after asks for the element after the add and returns it" do
      element = element([{"n", Value.int32(3)}])

      {ring, users} =
        open_replying(
          reply(%{"write_outcome" => "applied", "found" => true, "elements" => [element]})
        )

      increments = doc([{"n", Value.int32(1)}])
      assert {:ok, result} = Bucket.inc_after(users, "ada", "Recipes", "k", increments)
      assert %Document{} = result.element
      assert result.write.outcome == "applied"

      argument =
        Canonical.write("IncArgDoc", %{
          "k" => "k",
          "v" => Writer.write(increments),
          "r" => true
        })

      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 5, verb: 5, argument: argument}]))
    end

    test "inc refuses an amount that is not a number" do
      {_ring, users} = open_replying(applied())

      assert {:error, %Error{message: message}} =
               Bucket.inc(users, "ada", "Recipes", "k", doc([{"n", Value.string("1")}]))

      assert message =~ "integer minor units"
    end
  end

  describe "heap and blob stores" do
    test "push_heap sends verb 1 with priority, entry id and element" do
      {ring, users} = open_replying(applied())
      value = doc([{"job", Value.string("a")}])
      assert {:ok, _} = Bucket.push_heap(users, "ada", "Books", "job-1", 5, value)

      argument =
        Canonical.write("HeapPushArgDoc", %{"p" => 5, "e" => "job-1", "v" => Writer.write(value)})

      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 6, verb: 1, argument: argument}]))
    end

    test "push_heap refuses the smallest priority and a store of another type" do
      {_ring, users} = open_replying(applied())

      assert {:error, %Error{message: message}} =
               Bucket.push_heap(users, "ada", "Books", "j", -9_223_372_036_854_775_808, doc([]))

      assert message =~ "Fix:"

      assert {:error, %Error{code_name: "FIELD_TYPE", message: message}} =
               Bucket.push_heap(users, "ada", "Purchases", "j", 1, doc([]))

      assert message =~ "heapStore"
    end

    test "push_heap_many sends verb 6 with the entries" do
      {ring, users} = open_replying(applied())
      value = doc([])
      entries = [{"a", 1, value}, {"b", 2, value}]
      assert {:ok, _} = Bucket.push_heap_many(users, "ada", "Books", entries)

      argument =
        Canonical.write("HeapElementsArgDoc", %{
          "es" => [
            %{"p" => 1, "e" => "a", "v" => Writer.write(value)},
            %{"p" => 2, "e" => "b", "v" => Writer.write(value)}
          ]
        })

      assert sent(ring) == Keyed.body(write(5, [%FieldWrite{id: 6, verb: 6, argument: argument}]))
    end

    test "pop and peek of a heap return the entry ids and priorities" do
      one = element([{"job", Value.string("a")}])

      {_ring, users} =
        open_replying(
          reply(%{
            "found" => true,
            "elements" => [one],
            "keys" => ["job-1"],
            "priorities" => [5]
          })
        )

      assert {:ok, page} = Bucket.peek(users, "ada", "Books", 1)
      assert page.keys == ["job-1"]
      assert page.priorities == [5]
    end

    test "a blob store answers its count" do
      {ring, users} = open_replying(reply(%{"count" => 3}))
      assert {:ok, 3} = Bucket.store_count(users, "ada", "Data")
      assert sent(ring) == KeyedRead.body(read(132, field_id: 7))
    end
  end

  describe "the Store handle" do
    test "sends the same frames as the flat calls" do
      {ring, users} = open_replying(applied())
      sku = doc([{"sku", Value.string("x1")}])

      purchases = Bucket.store(users, "ada", "Purchases")
      assert {:ok, _} = Hoarddb.Store.push(purchases, sku)
      handle = sent(ring)

      assert {:ok, _} = Bucket.push(users, "ada", "Purchases", sku)
      assert sent(ring) == handle
    end

    test "reads through the handle" do
      {ring, users} = open_replying(reply(%{"count" => 4}))
      assert {:ok, 4} = users |> Bucket.store("ada", "Purchases") |> Hoarddb.Store.count()
      assert sent(ring) == KeyedRead.body(read(132, field_id: 2))
    end
  end
end
