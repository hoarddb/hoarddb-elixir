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

defmodule Hoarddb.Client.Clock do
  @moduledoc """
  The time source of the client, in milliseconds, so a test can run the retry
  loop without sleeping. A clock is a map of three functions.
  """

  @type t :: %{
          now: (-> integer()),
          sleep: (non_neg_integer() -> :ok),
          jitter: (pos_integer() -> non_neg_integer())
        }

  @doc "The system clock: a monotonic reading, a real sleep and a random wait below the limit."
  @spec real() :: t()
  def real do
    %{
      now: fn -> System.monotonic_time(:millisecond) end,
      sleep: fn milliseconds -> Process.sleep(milliseconds) end,
      jitter: fn limit -> :rand.uniform(max(limit, 1)) - 1 end
    }
  end
end
