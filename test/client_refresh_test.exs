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

defmodule Hoarddb.ClientRefreshTest do
  use ExUnit.Case, async: false

  import Hoarddb.Test.ClientCase

  alias Hoarddb.Client
  alias Hoarddb.Client.Error
  alias Hoarddb.Test.FakeRing

  @admin 221
  @topology 222
  @keyed 220
  @schema_not_current 32

  # Refuses the first `times` keyed frames with `code`, running `before` once each.
  defp refusing(code, times, before \\ fn _ring -> :ok end) do
    counter = :counters.new(1, [])

    fn _member, frame, ring ->
      if frame.opcode == @keyed and :counters.get(counter, 1) < times do
        :counters.add(counter, 1, 1)
        before.(ring)
        {:refuse, code, "refused for the test", "not_applied"}
      else
        :default
      end
    end
  end

  test "SCHEMA_NOT_CURRENT reads the header again and sends the same request once more" do
    handler = refusing(@schema_not_current, 1, &FakeRing.put(&1, :decl_version, 2))
    ring = FakeRing.start(["a", "b"], handler: handler)
    {client, _clock} = start_client(ring)
    me = self()

    builder = fn context ->
      send(me, {:built, context.header.decl_version})
      {:ok, %{write: true, payload: "body"}}
    end

    assert {:ok, _} = Client.request(client, {"app", "User"}, key_owned_by(ring, 0), builder, [])

    assert_received {:built, 1}
    assert_received {:built, 2}
    assert length(FakeRing.log(ring, @admin)) == 2
    assert [id, id] = keyed_ids(ring)
  end

  test "a second SCHEMA_NOT_CURRENT in a row stops with the command that shows the declaration" do
    ring = FakeRing.start(["a", "b"], handler: refusing(@schema_not_current, 99))
    {client, _clock} = start_client(ring)

    assert {:error, %Error{kind: :schema_not_current, message: message, request_id: id}} =
             write(client, key_owned_by(ring, 0))

    assert message =~ "describe bucket User in app"
    assert message =~ "app.User was refused twice with SCHEMA_NOT_CURRENT"
    assert length(keyed_ids(ring)) == 2
    assert id == Base.encode16(hd(keyed_ids(ring)), case: :lower)
  end

  test "a builder that names an undeclared field gets one fresh header, then the refusal" do
    ring = FakeRing.start(["a"])
    {client, _clock} = start_client(ring)
    me = self()

    builder = fn _context ->
      send(me, :built)
      {:undeclared, "Field Nope is not declared in app.User"}
    end

    assert {:error, %Error{kind: :refused, code_name: "FIELD_TYPE", message: message}} =
             Client.request(client, {"app", "User"}, key_owned_by(ring, 0), builder, [])

    assert message =~ "Nope"
    assert_received :built
    assert_received :built
    refute_received :built
    assert length(FakeRing.log(ring, @admin)) == 2
    assert keyed_ids(ring) == []
  end

  for {name, code} <- [NOT_OWNER: 19, STALE_EPOCH: 20, OWNER_DOWN: 21] do
    test "#{name} fetches the topology again and sends the same request to the new owner" do
      move = fn ring ->
        FakeRing.put(ring, :rotation, 1)
        FakeRing.put(ring, :epoch, 2)
      end

      ring = FakeRing.start(["a", "b", "c"], handler: refusing(unquote(code), 1, move))
      {client, _clock} = start_client(ring)
      id = key_owned_by(ring, 0)

      assert {:ok, reply} = write(client, id)

      assert [first, second] = keyed_members(ring)
      assert first == "a"
      assert second != first
      assert reply == "served:" <> second
      assert [same, same] = keyed_ids(ring)
      assert length(FakeRing.log(ring, @topology)) == 2
    end
  end

  test "a refusal that does not clear after three refreshes is returned with its code" do
    ring = FakeRing.start(["a", "b"], handler: refusing(19, 99))
    {client, _clock} = start_client(ring)

    assert {:error, %Error{kind: :refused, code_name: "NOT_OWNER", write_outcome: "not_applied"}} =
             write(client, key_owned_by(ring, 0))

    assert length(keyed_ids(ring)) == 4
    assert length(FakeRing.log(ring, @topology)) == 4
  end

  test "a member the topology marks down is skipped for the next copy" do
    ring = FakeRing.start(["a", "b", "c"])
    FakeRing.put(ring, :down, ["a"])
    {client, _clock} = start_client(ring)

    assert {:ok, "served:b"} = read(client, key_owned_by(ring, 0))
  end

  test "an owner that cannot be dialled is skipped for the next copy, and left alone meanwhile" do
    ring = FakeRing.start(["a", "b", "c"])
    {client, _clock} = start_client(ring)
    assert {:ok, "served:a"} = read(client, key_owned_by(ring, 0))

    FakeRing.kill(ring, "b")

    assert {:ok, "served:c"} = read(client, key_owned_by(ring, 1))
    assert {:ok, "served:c"} = read(client, key_owned_by(ring, 1))
  end

  test "when no member can be reached the error names the fix" do
    ring = FakeRing.start(["a"])
    {client, _clock} = start_client(ring)
    assert {:ok, _} = read(client, key_owned_by(ring, 0))
    FakeRing.kill(ring, "a")
    FakeRing.drop_connections(ring, "a")
    Process.sleep(100)

    assert {:error, %Error{kind: kind, message: message}} = read(client, key_owned_by(ring, 0))
    assert kind in [:no_node, :connection_failed, :connection_ended]
    assert message =~ "Fix:"
  end
end
