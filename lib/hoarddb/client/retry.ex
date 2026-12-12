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

defmodule Hoarddb.Client.Retry do
  @moduledoc """
  Which refusals a keyed request is sent again after, and for how long to wait
  between sends.

  The refusals that pass by themselves (an election, a late lease round, a
  declaration that is not yet readable, a node that cannot answer here and now,
  a node that is stopping) are resent under the same request id with a random
  wait below a limit that starts at 100 ms and doubles to 5 s. Every other
  refusal is returned at once.
  """

  @unavailable 6
  @no_quorum 22
  @lease_lapsed 24
  @decl_unavailable 34
  @stopping 44
  @base 100
  @max 5_000

  @doc "Whether a request refused with ring code `code` is sent again under the same request id."
  @spec retries?(integer()) :: boolean()
  def retries?(code),
    do: code in [@unavailable, @no_quorum, @lease_lapsed, @decl_unavailable, @stopping]

  @doc "The upper limit of the wait after `failures` refusals in a row, in milliseconds."
  @spec limit(pos_integer()) :: pos_integer()
  def limit(failures) when failures >= 1,
    do: min(@base * Integer.pow(2, min(failures - 1, 6)), @max)

  @doc "The wait before the next send after `failures` refusals in a row."
  @spec delay(pos_integer(), Hoarddb.Client.Clock.t()) :: non_neg_integer()
  def delay(failures, %{jitter: jitter}), do: jitter.(limit(failures))
end
