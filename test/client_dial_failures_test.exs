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

defmodule Hoarddb.ClientDialFailuresTest do
  use ExUnit.Case, async: false

  import Hoarddb.Test.ClientCase

  alias Hoarddb.Test.FakeRing

  # System.monotonic_time/1 may read below zero (the first live run, against a real
  # ring, saw it): a hold or retry time of 0 must never lie in the future.
  test "a client whose clock reads below zero still dials and routes" do
    ring = FakeRing.start(["a", "b"])
    {client, _clock} = start_client(ring, clock_origin: -5_000_000)

    assert {:ok, "served:a"} = read(client, key_owned_by(ring, 0))
  end

  test "a key the node does not present is named, not reported as no node" do
    ring = FakeRing.start(["a", "b"])

    {client, _clock} =
      start_client(ring, fingerprint: "SHA256:" <> String.duplicate("0", 64))

    assert {:error, %Hoarddb.Client.Error{kind: :pin_mismatch}} =
             read(client, key_owned_by(ring, 0))
  end

  # A node that accepts the TCP connection and never speaks TLS: a dial to it ends
  # only when its dial timeout does.
  defp hang_on(port) do
    {:ok, listener} = :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true])
    {:ok, {_, bound}} = :inet.sockname(listener)
    holder = spawn_link(fn -> hold(listener, []) end)
    :ok = :gen_tcp.controlling_process(listener, holder)
    "localhost:#{bound}"
  end

  defp hold(listener, sockets) do
    case :gen_tcp.accept(listener, 200) do
      {:ok, socket} -> hold(listener, [socket | sockets])
      {:error, _timeout} -> hold(listener, sockets)
    end
  end

  # Runs `call` in its own process and gives it 20 s: a caller that exits, or a
  # call that never returns, fails here by name and does not hang the suite.
  defp bounded(call) do
    task =
      Task.async(fn ->
        try do
          call.()
        catch
          :exit, reason -> {:caller_exited, reason}
        end
      end)

    Task.yield(task, 20_000) || Task.shutdown(task, :brutal_kill) || :still_waiting_after_20_s
  end

  test "a seed that hangs in the dial for longer than 5 s ends in an error, not in a caller exit" do
    pin = "SHA256:" <> String.duplicate("0", 64)

    {client, _clock} =
      start_client(
        %FakeRing{names: ["x"], fingerprint: pin, addresses: %{"x" => hang_on(0)}},
        dial_timeout: 6_000
      )

    assert {:ok, {:error, %Hoarddb.Client.Error{kind: kind}}} =
             bounded(fn -> read(client, <<0x50, "k", 0, 0>>) end)

    assert kind in [:connection_failed, :timeout]
  end

  test "a member that hangs in the dial is passed over without ending the caller" do
    ring = FakeRing.start(["a", "b"])
    {client, _clock} = start_client(ring)
    assert {:ok, "served:a"} = read(client, key_owned_by(ring, 0))

    port =
      ring |> FakeRing.address("b") |> String.replace("localhost:", "") |> String.to_integer()

    FakeRing.kill(ring, "b")
    hang_on(port)

    assert {:ok, {:ok, "served:a"}} =
             bounded(fn -> read(client, key_owned_by(ring, 1)) end)
  end
end
