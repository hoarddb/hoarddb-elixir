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

defmodule Hoarddb.ClientRoutingTest do
  use ExUnit.Case, async: false

  import Hoarddb.Test.ClientCase

  alias Hoarddb.Client
  alias Hoarddb.Client.Error
  alias Hoarddb.Test.FakeRing

  @topology 222
  @admin 221

  test "a key goes to the member that owns its slot" do
    ring = FakeRing.start(["a", "b", "c"], rf: %{"app" => 2})
    {client, _clock} = start_client(ring)

    for index <- 0..2 do
      assert {:ok, reply} = read(client, key_owned_by(ring, index))
      assert reply == "served:" <> Enum.at(ring.names, index)
    end

    assert keyed_members(ring) == ["a", "b", "c"]
  end

  test "members are dialled when a key first needs them, not at start" do
    ring = FakeRing.start(["a", "b", "c"])
    {client, _clock} = start_client(ring)

    assert FakeRing.accepts(ring, "a") == 0
    assert {:ok, _} = read(client, key_owned_by(ring, 1))

    assert FakeRing.accepts(ring, "a") == 1
    assert FakeRing.accepts(ring, "b") == 1
    assert FakeRing.accepts(ring, "c") == 0
    assert Client.open_connections(client) == 2
  end

  test "the topology is fetched from the seed once and the bucket described once" do
    ring = FakeRing.start(["a", "b"])
    {client, _clock} = start_client(ring)

    assert {:ok, _} = read(client, key_owned_by(ring, 0))
    assert {:ok, _} = read(client, key_owned_by(ring, 1))

    assert [{"a", @topology, _, _}] = FakeRing.log(ring, @topology)
    assert [{"a", @admin, _, _}] = FakeRing.log(ring, @admin)
  end

  test "one logical call sends one request id, and the next call a new one" do
    ring = FakeRing.start(["a", "b"])
    {client, _clock} = start_client(ring)
    id = key_owned_by(ring, 0)

    assert {:ok, _} = read(client, id)
    assert {:ok, _} = read(client, id)

    assert [first, second] = keyed_ids(ring)
    assert byte_size(first) == 16
    assert first != second
  end

  test "a request id the caller passes is the one sent" do
    ring = FakeRing.start(["a", "b"])
    {client, _clock} = start_client(ring)
    mine = :binary.copy(<<7>>, 16)

    assert {:ok, _} = read(client, key_owned_by(ring, 1), request_id: mine)
    assert keyed_ids(ring) == [mine]
  end

  test "without a topology every request goes to the seed" do
    handler = fn _member, frame, _ring ->
      if frame.opcode == @topology, do: {:refuse, 6, "no view yet", nil}, else: :default
    end

    ring = FakeRing.start(["a", "b"], handler: handler)
    {client, _clock} = start_client(ring)

    assert {:ok, "served:a"} = read(client, key_owned_by(ring, 1))
  end

  test "a database the topology does not list goes to the seed" do
    ring = FakeRing.start(["a", "b"], rf: %{"app" => 2})
    {client, _clock} = start_client(ring)

    assert {:ok, "served:a"} =
             Client.request(client, {"other", "User"}, key_owned_by(ring, 1, "other"), body(), [])
  end

  test "a list or a count goes to the member the client is connected to, not to another" do
    ring = FakeRing.start(["a", "b", "c"])
    {client, _clock} = start_client(ring)

    assert {:ok, "served:a"} = Client.ask(client, 218, "list")
    assert {:ok, "served:a"} = Client.ask(client, 219, "count")

    members =
      for {member, opcode, _id, _payload} <- FakeRing.log(ring), opcode in [218, 219], do: member

    assert members == ["a", "a"]
  end

  test "start_link names the option that is missing" do
    assert {:error, %Error{kind: :bad_option, message: message}} =
             Client.start_link(user: "ada", password: "x", insecure: true)

    assert message =~ "seeds:"

    assert {:error, %Error{kind: :no_trust}} =
             Client.start_link(seeds: ["localhost:7433"], user: "ada", password: "x")
  end

  test "close ends every connection" do
    ring = FakeRing.start(["a"])
    {client, _clock} = start_client(ring)
    assert {:ok, _} = read(client, key_owned_by(ring, 0))
    assert Client.open_connections(client) == 1

    :ok = Client.close(client)
    refute Process.alive?(client)
  end

  test "a topology reply that is not a view is refused with the part that is wrong" do
    assert {:error, message} = Hoarddb.Client.Topology.decode("not a document")
    assert is_binary(message)

    ring = FakeRing.start(["a", "b"])
    payload = FakeRing.topology_payload(ring)
    assert {:ok, topology} = Hoarddb.Client.Topology.decode(payload)
    assert topology.epoch == 1
    assert Enum.map(topology.members, & &1.id) == ["a", "b"]
    assert topology.replication == %{"app" => 2}

    cut = binary_part(payload, 0, byte_size(payload) - 40)
    assert {:error, _message} = Hoarddb.Client.Topology.decode(cut)
  end
end
