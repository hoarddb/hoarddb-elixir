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
defmodule Hoarddb.Link.Credential do
  @moduledoc """
  What one client knows about its account across connections: the keys the one
  Argon2id derivation made, the sighting of a node that challenged with another
  salt, and whether the login has ended.

  A node that has not yet applied a password change shows the old salt, so the first
  such sighting fails one dial with `:lagging_node` and is remembered. The same
  foreign salt seen again after 5 seconds, or from a second node, means the
  password changed: the login ends with `:password_changed` and every later dial
  fails with that error at once. A login on the kept keys discards the sighting.
  The struct holds no password.
  """

  alias Hoarddb.Link.Error
  alias Hoarddb.Link.Login

  @lag_grace_ms 5_000

  defstruct [:user, :derived, :sighting, :ended]

  @type t :: %__MODULE__{
          user: String.t(),
          derived: Login.derived() | nil,
          sighting: {term(), String.t(), integer()} | nil,
          ended: Error.t() | nil
        }

  @doc "A credential for `user` that has derived nothing yet."
  @spec new(String.t()) :: t()
  def new(user), do: %__MODULE__{user: user}

  @doc "Keeps the keys a first successful login derived."
  @spec keep(t(), Login.derived()) :: t()
  def keep(%__MODULE__{} = credential, derived), do: %{credential | derived: derived}

  @doc "The kept keys, or `nil` before the first login."
  @spec derived(t()) :: Login.derived() | nil
  def derived(%__MODULE__{derived: derived}), do: derived

  @doc "The error that ended the login, or `nil` while it is live."
  @spec ended(t()) :: Error.t() | nil
  def ended(%__MODULE__{ended: ended}), do: ended

  @doc "Whether keys derived at a salt and work factors answer a challenge that offers `offer`."
  @spec fits?(Login.derived(), {binary(), Hoarddb.Auth.Scram.Parameters.t()}) :: boolean()
  def fits?(%{salt: salt, parameters: parameters}, {offered_salt, offered_parameters}),
    do: salt == offered_salt and parameters == offered_parameters

  @doc "A login on the kept keys succeeded: the sighting was a lagging node's, so it is dropped."
  @spec accepted(t()) :: t()
  def accepted(%__MODULE__{} = credential), do: %{credential | sighting: nil}

  @doc """
  Records that the node at `address` challenged with `offer` at `now` (milliseconds),
  and returns the error that dial fails with and the credential to keep.
  """
  @spec foreign(t(), {binary(), Hoarddb.Auth.Scram.Parameters.t()}, String.t(), integer()) ::
          {Error.t(), t()}
  def foreign(%__MODULE__{user: user, sighting: sighting} = credential, offer, address, now) do
    case sighting do
      {^offer, seen_at_address, seen_at}
      when now - seen_at >= @lag_grace_ms or seen_at_address != address ->
        error =
          Error.new(
            :password_changed,
            "The password for user \"#{user}\" changed since this client logged in. Fix: " <>
              "make a new client with the new password; this one cannot log in again."
          )

        {error, %{credential | ended: error, sighting: nil}}

      {^offer, _address, _seen_at} ->
        {lagging(user, address), credential}

      _none_or_other ->
        {lagging(user, address), %{credential | sighting: {offer, address, now}}}
    end
  end

  defp lagging(user, address) do
    Error.new(
      :lagging_node,
      "The server at #{address} challenged the login of user \"#{user}\" with a salt other " <>
        "than the one this client derived its keys at; the node may not have applied the " <>
        "account's latest change yet, so no proof was sent. Fix: retry in a moment or use " <>
        "another node."
    )
  end
end
