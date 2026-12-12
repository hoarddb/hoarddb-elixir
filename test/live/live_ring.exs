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

defmodule Hoarddb.LiveRing do
  @moduledoc false
  # The ring the live tests run against, read from the environment that
  # scripts/live-ring.sh sets: HOARDDB_TEST_RING (driver addresses, comma separated),
  # HOARDDB_TEST_FINGERPRINTS (their keys, same order), HOARDDB_ROOT_PASSWORD,
  # HOARDDB_TEST_DATABASE (a database this run made, holding bucket User) and, for the
  # tests that need the host, HOARDDB_TEST_CONTROL.

  alias Hoarddb.Client.Error

  @admin "admin"
  @bucket "User"

  @no_ring "HOARDDB_TEST_RING is not set, so there is no ring to call. Run " <>
             "'clients/elixir/scripts/live-ring.sh', which claims a three-node ring on the " <>
             "container host, runs these tests against it and removes it."

  @doc "The skip text for a test that needs a ring, or nil when the ring is named."
  def skip_reason do
    cond do
      raw("HOARDDB_TEST_RING") == "" -> @no_ring
      length(addresses()) < 3 -> "HOARDDB_TEST_RING names fewer than 3 nodes. " <> run_hint()
      true -> nil
    end
  end

  @doc "The skip text for a test that needs the host control channel."
  def host_skip_reason do
    cond do
      skip_reason() -> skip_reason()
      raw("HOARDDB_TEST_CONTROL") == "" -> "HOARDDB_TEST_CONTROL is not set. " <> run_hint()
      true -> nil
    end
  end

  @doc "The skip text for the test that waits out the server's idle timeout."
  def idle_skip_reason do
    cond do
      skip_reason() ->
        skip_reason()

      raw("HOARDDB_TEST_IDLE_SECONDS") == "" ->
        "HOARDDB_TEST_IDLE_SECONDS is not set: the nodes close an idle connection after 300 s, " <>
          "which ctr-ring.sh cannot shorten, so this test runs only when " <>
          "'clients/elixir/scripts/live-ring.sh --idle 310' asks for it."

      true ->
        nil
    end
  end

  @doc "The skip text for the password-change test."
  def password_change_skip_reason do
    reason = raw("HOARDDB_TEST_PASSWORD_CHANGE")

    cond do
      host_skip_reason() ->
        host_skip_reason()

      reason not in ["", "ok"] ->
        "this build's server did not accept 'alter user <name> password' when scripts/live-ring.sh probed it: " <>
          reason

      true ->
        nil
    end
  end

  defp run_hint, do: "Run clients/elixir/scripts/live-ring.sh."

  def raw(name), do: String.trim(System.get_env(name) || "")

  def addresses, do: split("HOARDDB_TEST_RING")
  def fingerprints, do: split("HOARDDB_TEST_FINGERPRINTS")
  def password, do: raw("HOARDDB_ROOT_PASSWORD")
  def database, do: raw("HOARDDB_TEST_DATABASE")
  def admin, do: @admin
  def bucket_name, do: @bucket

  defp split(name) do
    name |> raw() |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
  end

  @doc "Options that dial member `node` (0 based) and trust every member's key."
  def options(node \\ 0, overrides \\ []) do
    Keyword.merge(
      [
        seeds: [Enum.at(addresses(), node)],
        user: @admin,
        password: password(),
        fingerprints: fingerprints(),
        dial_timeout: 20_000,
        request_timeout: 60_000
      ],
      overrides
    )
  end

  @doc "Starts a client on member `node`; the caller closes it."
  def connect(node \\ 0, overrides \\ []) do
    {:ok, client} = Hoarddb.connect(options(node, overrides))
    client
  end

  @doc "A handle on the run's bucket through `client`."
  def bucket(client), do: Hoarddb.bucket(client, database(), @bucket)

  @doc "A name no other run and no other test shares."
  def unique(stem), do: stem <> "-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  @doc "Unwraps a verb's answer, failing the test with the driver's own message."
  def ok!({:ok, value}, _what), do: value

  def ok!({:error, %Error{} = error}, what),
    do: raise("#{what}: expected {:ok, _}, got #{error.kind}: #{error.message}")

  @doc """
  Like `ok!/2`, but a fan-out read the ring refuses while a restarted member is still
  taking its slots back is asked again for up to 60 s; the refusal says "did not
  answer" and the rows are never partial.
  """
  def ok_eventually!(fun, what, deadline \\ System.monotonic_time(:second) + 60) do
    case fun.() do
      {:error, %Error{kind: :refused}} ->
        if System.monotonic_time(:second) < deadline do
          Process.sleep(1_000)
          ok_eventually!(fun, what, deadline)
        else
          ok!(fun.(), what)
        end

      answer ->
        ok!(answer, what)
    end
  end

  @doc """
  Asks scripts/live-ring.sh on the host to run `command` (`kill 3`, `start 3` or
  `alter-password`) and waits for its answer, `"ok"` when it worked.
  """
  def ask_host(command) do
    dir = raw("HOARDDB_TEST_CONTROL")
    id = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    request = Path.join(dir, "req-" <> id)
    File.write!(request <> ".tmp", command)
    File.rename!(request <> ".tmp", request)
    wait_for_answer(Path.join(dir, "done-" <> id), System.monotonic_time(:second) + 180)
  end

  defp wait_for_answer(done, until) do
    cond do
      File.exists?(done) ->
        done |> File.read!() |> String.trim()

      System.monotonic_time(:second) > until ->
        "no answer from scripts/live-ring.sh within 180 s"

      true ->
        Process.sleep(500)
        wait_for_answer(done, until)
    end
  end
end
