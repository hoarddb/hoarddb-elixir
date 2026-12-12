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

defmodule Hoarddb.ClientRetryTest do
  use ExUnit.Case, async: false

  import Hoarddb.Test.ClientCase

  alias Hoarddb.Client
  alias Hoarddb.Client.Error
  alias Hoarddb.Client.Retry
  alias Hoarddb.Test.FakeClock
  alias Hoarddb.Test.FakeRing

  @keyed 220

  # Refuses the first `times` keyed frames with `code`.
  defp refusing(code, times, outcome \\ "not_applied") do
    counter = :counters.new(1, [])

    fn _member, frame, _ring ->
      if frame.opcode == @keyed and :counters.get(counter, 1) < times do
        :counters.add(counter, 1, 1)
        {:refuse, code, "the lease round ran late", outcome}
      else
        :default
      end
    end
  end

  # Does `action` to the first `times` keyed frames, runs `before` first.
  defp acting(action, times, before \\ fn _ring -> :ok end) do
    counter = :counters.new(1, [])

    fn _member, frame, ring ->
      if frame.opcode == @keyed and :counters.get(counter, 1) < times do
        :counters.add(counter, 1, 1)
        before.(ring)
        action
      else
        :default
      end
    end
  end

  defp wait_until(check, tries \\ 100) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the condition did not hold in time")
      true -> Process.sleep(20) && wait_until(check, tries - 1)
    end
  end

  describe "the retry policy" do
    test "names the five refusals that pass by themselves" do
      for code <- [6, 22, 24, 34, 44], do: assert(Retry.retries?(code), "code #{code}")
      for code <- [1, 4, 19, 20, 21, 32], do: refute(Retry.retries?(code), "code #{code}")
    end

    test "the wait limit starts at 100 ms, doubles, and stops at 5 s" do
      assert Enum.map(1..8, &Retry.limit/1) == [100, 200, 400, 800, 1600, 3200, 5000, 5000]
    end

    test "the wait is the clock's jitter below the limit" do
      {clock, _agent} = FakeClock.start()
      assert Retry.delay(3, clock) == 399
    end
  end

  for code <- [6, 22, 24, 34, 44] do
    test "a request refused with code #{code} is sent again under the same id after a growing wait" do
      ring = FakeRing.start(["a", "b"], handler: refusing(unquote(code), 2))
      {client, clock} = start_client(ring)

      assert {:ok, "served:a"} = write(client, key_owned_by(ring, 0))

      assert [id, id, id] = keyed_ids(ring)
      assert FakeClock.waits(clock) == [99, 199]
    end
  end

  test "a refusal that does not pass is returned at once" do
    ring = FakeRing.start(["a"], handler: refusing(4, 99))
    {client, clock} = start_client(ring)

    assert {:error, %Error{kind: :refused, code_name: "INVALID_ARGUMENT"}} =
             write(client, key_owned_by(ring, 0))

    assert length(keyed_ids(ring)) == 1
    assert FakeClock.waits(clock) == []
  end

  test "a refusal names the database and the bucket it was about, in that order" do
    ring = FakeRing.start(["a"], handler: refusing(4, 99))
    {client, _clock} = start_client(ring)

    assert {:error, %Error{database: "app", bucket: "User"} = error} =
             read(client, key_owned_by(ring, 0))

    assert Error.message(error) =~ "bucket app.User"
  end

  describe "the request timeout" do
    test "a read refused until the timeout ends in a timeout that names the code and the id" do
      ring = FakeRing.start(["a"], handler: refusing(22, 99))
      {client, clock} = start_client(ring, request_timeout: 1_000)

      assert {:error, %Error{kind: :timeout, message: message, request_id: id}} =
               read(client, key_owned_by(ring, 0))

      assert message =~ "app.User was still refused with NO_QUORUM"
      assert message =~ id
      assert message =~ "request_timeout"
      assert Enum.sum(FakeClock.waits(clock)) == 1_000
      assert Enum.uniq(keyed_ids(ring)) |> length() == 1
    end

    test "a write whose refusals never said not_applied ends as an unknown outcome" do
      ring = FakeRing.start(["a"], handler: refusing(22, 99, nil))
      {client, _clock} = start_client(ring, request_timeout: 500)

      assert {:error, %Error{kind: :unknown_outcome, message: message}} =
               write(client, key_owned_by(ring, 0))

      assert message =~ "same request id"
    end

    test "a write refused as not_applied every time is a plain timeout" do
      ring = FakeRing.start(["a"], handler: refusing(22, 99, "not_applied"))
      {client, _clock} = start_client(ring, request_timeout: 500)

      assert {:error, %Error{kind: :timeout, write_outcome: "not_applied"}} =
               write(client, key_owned_by(ring, 0))
    end
  end

  describe "a connection that ended" do
    test "the next call after an idle close dials again and succeeds" do
      ring = FakeRing.start(["a", "b"])
      {client, _clock} = start_client(ring)
      id = key_owned_by(ring, 0)
      assert {:ok, "served:a"} = read(client, id)

      FakeRing.drop_connections(ring, "a")
      wait_until(fn -> Client.open_connections(client) == 0 end)

      assert {:ok, "served:a"} = write(client, id)
      assert FakeRing.accepts(ring, "a") == 2
    end

    test "a write lost on the wire goes again to the same member under the same id" do
      ring = FakeRing.start(["a", "b"], handler: acting(:close, 1))
      {client, _clock} = start_client(ring)

      assert {:ok, "served:a"} = write(client, key_owned_by(ring, 0))
      assert keyed_members(ring) == ["a", "a"]
      assert [id, id] = keyed_ids(ring)
    end

    test "a write lost twice is an unknown outcome that names the id and never reaches another copy" do
      ring = FakeRing.start(["a", "b"], handler: acting(:close, 2))
      {client, _clock} = start_client(ring)

      assert {:error, %Error{kind: :unknown_outcome, message: message, request_id: id}} =
               write(client, key_owned_by(ring, 0))

      assert keyed_members(ring) == ["a", "a"]
      assert message =~ id
      assert message =~ "request_id"
    end

    test "a write lost when its owner then cannot be dialled is an unknown outcome, not a write to the next copy" do
      ring = FakeRing.start(["a", "b"], handler: acting(:close, 1, &FakeRing.kill(&1, "a")))
      {client, _clock} = start_client(ring)

      assert {:error, %Error{kind: :unknown_outcome}} = write(client, key_owned_by(ring, 0))
      assert keyed_members(ring) == ["a"]
    end

    test "a read lost on the wire goes to the next copy" do
      ring = FakeRing.start(["a", "b"], handler: acting(:close, 1))
      {client, _clock} = start_client(ring)

      assert {:ok, "served:b"} = read(client, key_owned_by(ring, 0))
      assert keyed_members(ring) == ["a", "b"]
    end

    test "a read lost on a one-member ring dials again and asks the same member" do
      ring = FakeRing.start(["a"], handler: acting(:close, 1))
      {client, _clock} = start_client(ring)

      assert {:ok, "served:a"} = read(client, key_owned_by(ring, 0))
      assert FakeRing.accepts(ring, "a") == 2
    end
  end

  describe "an answer that never comes" do
    # A timeout that does not apply must fail this test in seconds, by name, not at ExUnit's 60 s.
    @tag timeout: 8_000
    test "a read ends in a timeout and is not sent again" do
      ring = FakeRing.start(["a", "b"], handler: acting(:silent, 9))
      {client, _clock} = start_client(ring)

      assert {:error, %Error{kind: :timeout}} = read(client, key_owned_by(ring, 0), timeout: 200)
      assert length(keyed_ids(ring)) == 1
    end

    # A timeout that does not apply must fail this test in seconds, by name, not at ExUnit's 60 s.
    @tag timeout: 8_000
    test "a write is an unknown outcome and is not sent again" do
      ring = FakeRing.start(["a", "b"], handler: acting(:silent, 9))
      {client, _clock} = start_client(ring)

      assert {:error, %Error{kind: :unknown_outcome, request_id: id}} =
               write(client, key_owned_by(ring, 0), timeout: 200)

      assert length(keyed_ids(ring)) == 1
      assert id == Base.encode16(hd(keyed_ids(ring)), case: :lower)
    end
  end
end
