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

defmodule Hoarddb.Wire.Codes do
  @moduledoc """
  The wire's error codes, by number and name, and the one error class each
  belongs to.

  The 33 ring codes come from `ring-constants.json` (through
  `Hoarddb.Wire.Constants.codes/0`); the transport codes 0 to 16 carry the names
  driver-spec section 1.4 gives them. A number outside both is not an error:
  `name_of/1` answers nil, `describe/1` says `UNKNOWN(n)` and `class_of/1` is
  `:unknown`, so a newer server's code keeps its number and its message instead
  of raising.

  The class of a code is what a caller does next, so it is fixed per code and
  never guessed from the message: `NOT_OWNER` is `:moved` whether it came from a
  read or a write, and `UNAVAILABLE` is `:unavailable` whatever the detail says.
  """

  alias Hoarddb.Wire.Constants

  # The transport's INTERNAL code, which an absent or zero code becomes
  # (driver-spec section 1.4): an ERROR frame is never success.
  @internal 5

  # The transport codes of driver-spec section 1.4, which ring-constants.json does
  # not list. The registry names a code wherever it lists one; these fill in the
  # rest, which is why the registry is put on top of them below.
  @transport_names %{
    0 => "OK",
    1 => "NOT_FOUND",
    2 => "ALREADY_EXISTS",
    3 => "PERMISSION_DENIED",
    4 => "INVALID_ARGUMENT",
    5 => "INTERNAL",
    6 => "UNAVAILABLE",
    7 => "TIMEOUT",
    8 => "CONFLICT",
    9 => "QUOTA_EXCEEDED",
    10 => "UNSUPPORTED_VERSION",
    11 => "EARLY_DATA_REJECTED",
    12 => "NOT_AUTHENTICATED",
    13 => "OVERLOADED",
    14 => "RESULT_TOO_LARGE",
    15 => "DUPLICATE_KEY",
    16 => "FIELD_TYPE"
  }

  @names Constants.codes()
         |> Enum.reduce(@transport_names, fn spec, names ->
           Map.put(names, spec["value"], spec["name"])
         end)

  @registered_values Constants.codes() |> Enum.map(& &1["value"]) |> MapSet.new()

  @classes %{
    0 => :internal,
    1 => :not_found,
    2 => :exists,
    3 => :permission,
    4 => :invalid,
    5 => :internal,
    6 => :unavailable,
    7 => :timeout,
    8 => :conflict,
    9 => :quota_exceeded,
    10 => :unsupported_version,
    11 => :early_data_rejected,
    12 => :not_authenticated,
    13 => :overloaded,
    14 => :too_large,
    15 => :exists,
    16 => :invalid,
    18 => :exists,
    19 => :moved,
    20 => :moved,
    21 => :unavailable,
    22 => :unavailable,
    23 => :invalid,
    24 => :unavailable,
    25 => :cluster,
    26 => :cluster,
    27 => :cluster,
    28 => :conflict,
    29 => :conflict,
    30 => :cluster,
    31 => :cluster,
    32 => :schema,
    33 => :unavailable,
    34 => :unavailable,
    35 => :exists,
    36 => :invalid,
    37 => :conflict,
    38 => :conflict,
    39 => :conflict,
    40 => :unavailable,
    41 => :corrupt,
    42 => :conflict,
    43 => :exists,
    44 => :unavailable
  }

  @doc "The transport's INTERNAL code, which an absent or zero code becomes."
  @spec internal() :: non_neg_integer()
  def internal, do: @internal

  @doc """
  The registered name of `code`, or nil for a number this driver does not list.
  """
  @spec name_of(integer()) :: String.t() | nil
  def name_of(code) when is_integer(code), do: Map.get(@names, code)

  @doc """
  The name to print for `code`: its registered name, or `UNKNOWN(n)` for a number
  this driver does not list.
  """
  @spec describe(integer()) :: String.t()
  def describe(code) when is_integer(code), do: name_of(code) || "UNKNOWN(#{code})"

  @doc """
  The class of `code`, which is what a caller does next; `:unknown` for a number
  this driver does not list.
  """
  @spec class_of(integer()) :: atom()
  def class_of(code) when is_integer(code), do: Map.get(@classes, code, :unknown)

  @doc "Whether `ring-constants.json` registers `code`."
  @spec registered?(integer()) :: boolean()
  def registered?(code) when is_integer(code), do: MapSet.member?(@registered_values, code)

  @doc "The codes `ring-constants.json` registers, in the file's order."
  @spec registered() :: [map()]
  def registered, do: Constants.codes()
end
