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

Code.require_file("live_ring.exs", __DIR__)

defmodule Hoarddb.LiveRingTest do
  @moduledoc """
  The live plan against a real three-node ring: every public verb once, a write
  through a member that does not own the document, a killed owner, a connection the
  server closed, and the trust and login refusals. A failure here may be a real
  driver bug: the message names the expected value and the actual one.

  Excluded from `mix test`; `scripts/live-ring.sh` runs it with `--only live`.
  """

  use ExUnit.Case, async: false

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bucket
  alias Hoarddb.Client.Error
  alias Hoarddb.LiveRing
  alias Hoarddb.Store

  @moduletag :live
  @moduletag timeout: 900_000

  if reason = LiveRing.skip_reason(), do: @moduletag(skip: reason)

  defp doc(name, age \\ 30), do: [Name: Value.string(name), Age: Value.int32(age)]
  defp item(text), do: [Text: Value.string(text)]

  defp field(%Document{} = document, name) do
    {:ok, %Value{payload: payload}} = Document.fetch(document, name)
    payload
  end

  defp texts(elements), do: Enum.map(elements, &field(&1, "Text"))

  setup do
    client = LiveRing.connect()

    on_exit(fn ->
      # The client is linked to the test process and may already be going down with it.
      try do
        Hoarddb.close(client)
      catch
        :exit, _already_gone -> :ok
      end
    end)

    {:ok, client: client, users: LiveRing.bucket(client)}
  end

  test "every document verb runs once", %{users: users} do
    id = LiveRing.unique("doc")

    assert_applied(LiveRing.ok!(Bucket.insert(users, id, doc("Ada")), "insert"))
    got = LiveRing.ok!(Bucket.get(users, id), "get")
    assert got != nil, "get of #{id} found nothing, expected the document"
    assert field(got, "Name") == "Ada"

    fields = LiveRing.ok!(Bucket.get_fields(users, id, ["Name"]), "get_fields")
    assert field(fields, "Name") == "Ada"

    applied!(Bucket.update(users, id, set: [Age: Value.int32(31)]), "update")

    assert field(LiveRing.ok!(Bucket.get(users, id), "get after update"), "Age") == 31

    other = LiveRing.unique("doc")
    LiveRing.ok!(Bucket.upsert(users, other, doc("Grace", 40)), "upsert")
    assert field(LiveRing.ok!(Bucket.get(users, other), "get upserted"), "Name") == "Grace"

    # A list is node-local: a member answers only for the documents in slots it owns,
    # while count fans out to every owner. So the document must appear exactly once
    # across one client per member.
    grace_rows =
      for node <- 0..2, reduce: 0 do
        rows ->
          via = LiveRing.connect(node)
          bucket = LiveRing.bucket(via)
          page = LiveRing.ok!(Bucket.list(bucket, filter: [Name: Value.string("Grace")]), "list")
          Hoarddb.close(via)
          rows + Enum.count(page.entries, &(&1.id == other))
      end

    assert grace_rows == 1,
           "list of Name=Grace through three members found #{grace_rows} rows of #{other}, expected 1"

    assert LiveRing.ok!(Bucket.count(users), "count") >= 2

    assert LiveRing.ok!(
             Bucket.count(users, filter: [Name: Value.string("Grace")]),
             "count filtered"
           ) == 1

    assert_applied(LiveRing.ok!(Bucket.delete(users, id), "delete"))
    assert LiveRing.ok!(Bucket.get(users, id), "get after delete") == nil
    LiveRing.ok!(Bucket.delete(users, other), "delete other")
  end

  test "every store verb runs once", %{users: users} do
    id = LiveRing.unique("stores")
    LiveRing.ok!(Bucket.insert(users, id, doc("Stores")), "insert")

    # fifoStore: pop takes the oldest.
    LiveRing.ok!(Bucket.push(users, id, "Purchases", item("one")), "push")

    LiveRing.ok!(
      Bucket.push_many(users, id, "Purchases", [item("two"), item("three")]),
      "push_many"
    )

    peeked = LiveRing.ok!(Bucket.peek(users, id, "Purchases", 3), "peek")
    assert texts(peeked.elements) == ["one", "two", "three"]
    assert texts([LiveRing.ok!(Bucket.pop(users, id, "Purchases"), "pop")]) == ["one"]

    assert texts(LiveRing.ok!(Bucket.pop_n(users, id, "Purchases", 2), "pop_n")) == [
             "two",
             "three"
           ]

    assert LiveRing.ok!(Bucket.pop(users, id, "Purchases"), "pop empty") == nil

    # lifoStore through the Store handle: pop takes the newest.
    photos = Bucket.store(users, id, "Photos")
    LiveRing.ok!(Store.push(photos, item("old")), "store push old")
    LiveRing.ok!(Store.push(photos, item("new")), "store push new")
    assert texts([LiveRing.ok!(Store.pop(photos), "store pop")]) == ["new"]

    # hashStore: keyed.
    LiveRing.ok!(Bucket.put(users, id, "Friends", "grace", item("Grace")), "put")

    LiveRing.ok!(
      Bucket.put_many(users, id, "Friends", [{"alan", item("Alan")}, {"edsger", item("Edsger")}]),
      "put_many"
    )

    assert texts([LiveRing.ok!(Bucket.store_get(users, id, "Friends", "grace"), "store_get")]) ==
             ["Grace"]

    assert LiveRing.ok!(Bucket.store_count(users, id, "Friends"), "store_count") == 3

    assert length(LiveRing.ok!(Bucket.store_list(users, id, "Friends"), "store_list").elements) ==
             3

    assert texts([LiveRing.ok!(Bucket.take(users, id, "Friends", "alan"), "take")]) == ["Alan"]
    assert LiveRing.ok!(Bucket.store_get(users, id, "Friends", "alan"), "store_get taken") == nil

    # btreeStore with counters: inc and inc_after.
    LiveRing.ok!(Bucket.put(users, id, "Recipes", "count", Cooked: Value.int32(1)), "put counter")

    applied!(
      Bucket.inc(users, id, "Recipes", "count", Cooked: Value.int32(2)),
      "inc"
    )

    after_inc =
      LiveRing.ok!(
        Bucket.inc_after(users, id, "Recipes", "count", Cooked: Value.int32(3)),
        "inc_after"
      )

    assert field(after_inc.element, "Cooked") == 6

    # heapStore: pop takes the highest priority first.
    LiveRing.ok!(Bucket.push_heap(users, id, "Books", "low", 9, item("later")), "push_heap")

    LiveRing.ok!(
      Bucket.push_heap_many(users, id, "Books", [
        {"soon", 1, item("soon")},
        {"mid", 5, item("mid")}
      ]),
      "push_heap_many"
    )

    heap = LiveRing.ok!(Bucket.peek(users, id, "Books", 3), "peek heap")
    assert heap.keys == ["low", "mid", "soon"]
    assert heap.priorities == [9, 5, 1]
    assert texts([LiveRing.ok!(Bucket.pop(users, id, "Books"), "pop heap")]) == ["later"]

    # blobStore: only its count.
    assert LiveRing.ok!(Bucket.store_count(users, id, "Data"), "blob store_count") == 0

    LiveRing.ok!(Bucket.delete(users, id), "delete")
  end

  test "a write through each member is visible through every other" do
    clients = for node <- 0..2, do: LiveRing.connect(node)

    ids =
      for {client, writer} <- Enum.with_index(clients), number <- 1..8 do
        id = LiveRing.unique("via#{writer}-#{number}")

        result =
          LiveRing.ok!(
            Bucket.insert(LiveRing.bucket(client), id, doc("writer #{writer}")),
            "insert via member #{writer + 1}"
          )

        assert_applied(result)
        id
      end

    for {reader, node} <- Enum.with_index(clients), id <- ids do
      found = LiveRing.ok!(Bucket.get(LiveRing.bucket(reader), id), "get via member #{node + 1}")

      assert found != nil,
             "get of #{id} via member #{node + 1} found nothing, expected the document"
    end

    # The sum of documents counted must be at least what was written (count fans out).
    for client <- clients do
      assert LiveRing.ok!(Bucket.count(LiveRing.bucket(client)), "count") >= length(ids)
      Hoarddb.close(client)
    end
  end

  describe "with the host's help" do
    if reason = LiveRing.host_skip_reason(), do: @describetag(skip: reason)

    test "a killed owner yields its copy and a restarted node is redialled", %{users: users} do
      ids = for number <- 0..29, do: LiveRing.unique("kill#{number}")
      for id <- ids, do: LiveRing.ok!(Bucket.insert(users, id, doc(id)), "insert #{id}")

      assert_all_read(users, ids, "before the kill")

      assert LiveRing.ask_host("kill 3") == "ok"
      assert_all_read(users, ids, "with node 3 killed: each read must fall back to a copy")

      assert LiveRing.ask_host("start 3") == "ok"

      assert_all_read(
        users,
        ids,
        "after node 3 was started again: the closed connection must be redialled"
      )

      for id <- ids do
        applied!(
          Bucket.update(users, id, set: [Age: Value.int32(41)]),
          "update #{id}"
        )
      end

      # A filtered list through the three members totals exactly one row per document;
      # count fans out, so every member reports the whole total.
      totals =
        for node <- 0..2, reduce: Map.new(ids, &{&1, 0}) do
          totals ->
            via = LiveRing.connect(node)
            bucket = LiveRing.bucket(via)

            totals =
              Enum.reduce(ids, totals, fn id, acc ->
                filter = [Name: Value.string(id)]

                page =
                  LiveRing.ok_eventually!(fn -> Bucket.list(bucket, filter: filter) end, "list")

                counted =
                  LiveRing.ok_eventually!(fn -> Bucket.count(bucket, filter: filter) end, "count")

                assert counted == 1,
                       "member #{node + 1}: count of Name=#{id} was #{counted}, expected 1"

                Map.update!(acc, id, &(&1 + length(page.entries)))
              end)

            Hoarddb.close(via)
            totals
        end

      bad = for {id, rows} <- totals, rows != 1, do: "#{id}=#{rows}"

      assert bad == [],
             "each document must be listed by exactly one member after node 3 restarted: #{Enum.join(bad, ", ")}"
    end

    test "a changed password ends the login of a client that still uses the old one" do
      user = "livechange"
      before = "live-change-first-8f2a"
      overrides = [user: user, password: before]

      first = LiveRing.connect(0, overrides)

      assert {:ok, _} = Bucket.get(LiveRing.bucket(first), "no-such-document"),
             "login with the first password must work"

      Hoarddb.close(first)

      answer = LiveRing.ask_host("alter-password")
      assert answer == "ok", "the host could not change the password of #{user}: #{answer}"

      for node <- [0, 1] do
        client = LiveRing.connect(node, overrides)
        result = Bucket.get(LiveRing.bucket(client), "no-such-document")
        Hoarddb.close(client)

        assert {:error, %Error{kind: kind, message: message}} = result
        IO.puts("member #{node + 1}: old password after the change gave #{kind}: #{message}")
        assert kind == :rejected
        assert message =~ user
      end
    end
  end

  describe "after the server closed an idle connection" do
    if reason = LiveRing.idle_skip_reason(), do: @describetag(skip: reason)

    test "a call is redialled", %{users: users} do
      seconds = String.to_integer(LiveRing.raw("HOARDDB_TEST_IDLE_SECONDS"))
      id = LiveRing.unique("idle")
      LiveRing.ok!(Bucket.insert(users, id, doc("Idle")), "insert")
      Process.sleep(seconds * 1000)
      assert field(LiveRing.ok!(Bucket.get(users, id), "get after idle"), "Name") == "Idle"

      applied!(
        Bucket.update(users, id, set: [Age: Value.int32(2)]),
        "update after idle"
      )
    end
  end

  test "a wrong fingerprint is refused before the password is sent" do
    # The password is wrong too: were it sent first, the refusal would be a rejected
    # login, not a trust failure.
    client =
      LiveRing.connect(0,
        password: "not-the-password-at-all",
        fingerprints: ["SHA256:" <> String.duplicate("0", 64)]
      )

    assert {:error, %Error{kind: :pin_mismatch, message: message}} =
             Bucket.get(LiveRing.bucket(client), "x")

    assert message =~ "SHA256:"

    assert Enum.any?(LiveRing.fingerprints(), &String.contains?(message, &1)),
           "the message must name the key the server presented: #{message}"
  end

  test "a wrong password gives the rejected error" do
    client = LiveRing.connect(0, password: "not-the-password-at-all")

    assert {:error, %Error{kind: :rejected, message: message}} =
             Bucket.get(LiveRing.bucket(client), "x")

    Hoarddb.close(client)
    assert message =~ LiveRing.admin()
  end

  # A write is applied with every copy or, while a copy of the slot is still catching
  # up on a ring that has just formed, applied_degraded with fewer; both are applied.
  defp applied!(answer, what) do
    answer |> LiveRing.ok!(what) |> assert_applied()
  end

  defp assert_applied(%Hoarddb.WriteResult{} = result) do
    assert result.outcome in ["applied", "applied_degraded"],
           "expected the write applied, got #{result.outcome} (copies #{result.copies})"
  end

  defp assert_all_read(users, ids, when_text) do
    for id <- ids do
      case Bucket.get(users, id) do
        {:ok, nil} ->
          flunk("#{when_text}: get of #{id} found nothing, expected the document")

        {:ok, found} ->
          assert field(found, "Name") == id

        {:error, error} ->
          flunk("#{when_text}: get of #{id} gave #{error.kind}: #{error.message}")
      end
    end
  end
end
