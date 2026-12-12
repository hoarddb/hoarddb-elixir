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

defmodule Hoarddb.ClientCredentialTest do
  use ExUnit.Case, async: false

  import Hoarddb.Test.ClientCase

  alias Hoarddb.Test.FakeClock
  alias Hoarddb.Test.FakeRing

  @salt_here <<7::128>>
  @salt_there <<9::128>>

  # A client that has logged in once at the only member, whose connection is then
  # closed, so the next call dials again and meets the salt the node holds by then.
  defp logged_in_then_disconnected(names) do
    ring = FakeRing.start(names, rf: %{"app" => 1})
    {client, clock} = start_client(ring)
    assert {:ok, "served:a"} = read(client, key_owned_by(ring, 0))
    disconnect(ring, client)
    {ring, client, clock}
  end

  defp disconnect(ring, client) do
    for name <- ring.names, do: FakeRing.drop_connections(ring, name)
    until(fn -> Hoarddb.Client.open_connections(client) == 0 end)
  end

  defp until(check, attempts \\ 100) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("the connections did not close")
      true -> Process.sleep(20) && until(check, attempts - 1)
    end
  end

  test "a node that challenges with another salt is a lagging node, not a rejected password" do
    {ring, client, _clock} = logged_in_then_disconnected(["a"])
    FakeRing.put(ring, {:salt, "a"}, @salt_there)

    assert {:error, %Hoarddb.Client.Error{kind: :lagging_node, message: message}} =
             read(client, key_owned_by(ring, 0))

    assert message =~ "Fix:"
    # No proof was sent: the node saw the AUTH and then the client hung up.
    assert FakeRing.get(ring, {:challenged_only, "a"}) == 1
  end

  test "the same foreign salt after 5 s ends the client, and later dials fail without a round trip" do
    {ring, client, clock} = logged_in_then_disconnected(["a"])
    FakeRing.put(ring, {:salt, "a"}, @salt_there)
    {:error, %Hoarddb.Client.Error{kind: :lagging_node}} = read(client, key_owned_by(ring, 0))

    FakeClock.advance(clock, 6_000)

    assert {:error, %Hoarddb.Client.Error{kind: :password_changed, message: message}} =
             read(client, key_owned_by(ring, 0))

    assert message =~ "changed"
    challenged = FakeRing.get(ring, {:challenged_only, "a"})

    assert {:error, %Hoarddb.Client.Error{kind: :password_changed}} =
             read(client, key_owned_by(ring, 0))

    assert FakeRing.get(ring, {:challenged_only, "a"}) == challenged
  end

  test "a node that catches up is used again after the hold" do
    {ring, client, clock} = logged_in_then_disconnected(["a"])
    FakeRing.put(ring, {:salt, "a"}, @salt_there)
    {:error, %Hoarddb.Client.Error{kind: :lagging_node}} = read(client, key_owned_by(ring, 0))

    FakeRing.put(ring, {:salt, "a"}, @salt_here)
    FakeClock.advance(clock, 1_500)

    assert {:ok, "served:a"} = read(client, key_owned_by(ring, 0))
  end

  test "the same foreign salt from a second node ends the client at once" do
    {ring, client, _clock} = logged_in_then_disconnected(["a", "b"])
    FakeRing.put(ring, {:salt, "a"}, @salt_there)
    FakeRing.put(ring, {:salt, "b"}, @salt_there)

    assert {:error, %Hoarddb.Client.Error{kind: :password_changed}} =
             read(client, key_owned_by(ring, 1))
  end
end
