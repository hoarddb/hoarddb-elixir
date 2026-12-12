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

defmodule Hoarddb.Test.ClientCase do
  @moduledoc """
  The helpers the client tests share: options for a client over a fake ring, a
  key whose slot a given member owns, and a keyed request that carries no
  payload the fake ring reads.
  """

  alias Hoarddb.Client
  alias Hoarddb.Ring.Slot
  alias Hoarddb.Test.FakeClock
  alias Hoarddb.Test.FakeRing

  @keyed 220

  @doc "The keyed opcode."
  def keyed, do: @keyed

  @doc "Starts a client over `ring` seeded with its first member, on a fake clock; returns `{client, clock_agent}`."
  def start_client(ring, extra \\ []) do
    {clock, agent} = FakeClock.start(Keyword.get(extra, :clock_origin, 0))
    extra = Keyword.delete(extra, :clock_origin)

    options =
      Keyword.merge(
        [
          seeds: [FakeRing.address(ring, hd(ring.names))],
          user: "ada",
          password: "correct horse battery",
          fingerprint: ring.fingerprint,
          clock: clock,
          request_timeout: 30_000
        ],
        extra
      )

    {:ok, client} = Client.start_link(options)
    {client, agent}
  end

  @doc "An encoded id whose slot the member at `index` owns under the ring's current rotation."
  def key_owned_by(ring, index, database \\ "app", bucket \\ "User") do
    Enum.find_value(1..2000, fn number ->
      id = <<0x50, "k#{number}", 0, 0>>
      if FakeRing.owner_index(ring, Slot.of(database, bucket, id)) == index, do: id
    end)
  end

  @doc "A builder that sends `\"body\"`, a read unless `write` is true."
  def body(write \\ false), do: fn _context -> {:ok, %{write: write, payload: "body"}} end

  @doc "Reads the request with `database.bucket` and `id`."
  def read(client, id, options \\ []),
    do: Client.request(client, {"app", "User"}, id, body(), options)

  @doc "Writes the request with `database.bucket` and `id`."
  def write(client, id, options \\ []),
    do: Client.request(client, {"app", "User"}, id, body(true), options)

  @doc "The members that saw a keyed frame, in order."
  def keyed_members(ring),
    do: ring |> FakeRing.log(@keyed) |> Enum.map(fn {member, _, _, _} -> member end)

  @doc "The request ids of the keyed frames, in order."
  def keyed_ids(ring), do: ring |> FakeRing.log(@keyed) |> Enum.map(fn {_, _, id, _} -> id end)
end
