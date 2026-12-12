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

defmodule Hoarddb.Test.FakeClock do
  @moduledoc """
  A clock a test owns: `sleep` moves virtual time forward and records the wait
  instead of sleeping, and the jitter is always the top of its range, so a test
  can read the backoff limits off the recorded waits.
  """

  @doc "Starts a clock at `origin` milliseconds (the system's monotonic clock may read below zero); returns the map `Hoarddb.Client` takes as its `:clock` option, and the agent."
  @spec start(integer()) :: {Hoarddb.Client.Clock.t(), pid()}
  def start(origin \\ 0) do
    {:ok, agent} = Agent.start_link(fn -> %{now: origin, waits: []} end)

    clock = %{
      now: fn -> Agent.get(agent, & &1.now) end,
      sleep: fn milliseconds ->
        Agent.update(agent, fn s ->
          %{s | now: s.now + milliseconds, waits: [milliseconds | s.waits]}
        end)
      end,
      jitter: fn limit -> limit - 1 end
    }

    {clock, agent}
  end

  @doc "Moves the clock forward by `milliseconds` without recording a wait."
  @spec advance(pid(), non_neg_integer()) :: :ok
  def advance(agent, milliseconds),
    do: Agent.update(agent, fn s -> %{s | now: s.now + milliseconds} end)

  @doc "The waits asked for so far, oldest first, in milliseconds."
  @spec waits(pid()) :: [non_neg_integer()]
  def waits(agent), do: agent |> Agent.get(& &1.waits) |> Enum.reverse()
end
