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

defmodule Hoarddb.Bson.Value do
  @moduledoc """
  One BSON value: a wire type tag and the payload that tag carries.

  Values are built through the functions below, so a document is a tree a caller can
  hand to `Hoarddb.Bson.Writer.write/1` more than once. The int32 and int64 types are
  kept apart on purpose: a number written as int64 stays int64 even when it would fit
  int32, because the server reads the wire tag, not the digits.

  A double is carried as the 64 bits of its IEEE 754 encoding, not as an Elixir
  float: Elixir has no NaN or infinity terms, and BSON writes three values a float
  cannot hold (`NaN`, `Infinity`, `-Infinity`) plus a negative zero that compares
  equal to zero but has different bytes. `double/1` converts an ordinary float;
  `double_bits/1` builds the four values a float cannot carry.
  """

  import Bitwise

  alias Hoarddb.Bson.Document

  @enforce_keys [:type, :payload]
  defstruct [:type, :payload]

  @type type ::
          :double
          | :string
          | :document
          | :array
          | :binary
          | :undefined
          | :object_id
          | :boolean
          | :datetime
          | :null
          | :regex
          | :db_pointer
          | :javascript
          | :symbol
          | :javascript_with_scope
          | :int32
          | :timestamp
          | :int64
          | :decimal128
          | :min_key
          | :max_key

  @type t :: %__MODULE__{type: type(), payload: term()}

  @int32_min -2_147_483_648
  @int32_max 2_147_483_647
  @int64_min -9_223_372_036_854_775_808
  @int64_max 9_223_372_036_854_775_807
  @uint32_max 4_294_967_295
  @uint64_max 18_446_744_073_709_551_615

  # decimal128 as BSON writes it: the sign, a 14-bit exponent biased by 6176, and a
  # coefficient of at most 34 digits spread over the low 113 bits of the 128. Those
  # are IEEE 754-2008's limits, not this driver's.
  @decimal128_bias 6176
  @decimal128_min_exponent -6176
  @decimal128_max_exponent 6111
  @decimal128_max_digits 34
  @decimal128_sign 0x8000_0000_0000_0000
  @decimal128_nan 0x7C00_0000_0000_0000
  @decimal128_infinity 0x7800_0000_0000_0000

  # An ISO 8601 instant with a zone. The fraction is kept as decimal text, so the
  # milliseconds are floored exactly rather than through a float.
  @iso8601 ~r/\A(?<base>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(?<fraction>\d+))?(?<zone>Z|[+-]\d{2}:\d{2})\z/

  @doc "BSON null."
  @spec null() :: t()
  def null, do: %__MODULE__{type: :null, payload: nil}

  @doc "The deprecated BSON undefined value."
  @spec undefined() :: t()
  def undefined, do: %__MODULE__{type: :undefined, payload: nil}

  @doc "The minimum key, which sorts before every value."
  @spec min_key() :: t()
  def min_key, do: %__MODULE__{type: :min_key, payload: nil}

  @doc "The maximum key, which sorts after every value."
  @spec max_key() :: t()
  def max_key, do: %__MODULE__{type: :max_key, payload: nil}

  @doc "A 32-bit signed integer."
  @spec int32(integer()) :: t()
  def int32(number) when is_integer(number) and number >= @int32_min and number <= @int32_max,
    do: %__MODULE__{type: :int32, payload: number}

  def int32(number) when is_integer(number) do
    raise ArgumentError,
          "A BSON int32 holds #{number}, which is outside #{@int32_min} to #{@int32_max}. " <>
            "Fix: use Value.int64/1 when the number must keep its value, or Value.double/1 " <>
            "for a floating point one."
  end

  def int32(other) do
    raise ArgumentError,
          "A BSON int32 needs an integer, found #{inspect(other)}. Fix: pass a whole number, " <>
            "or Value.string/1 to store its digits as text."
  end

  @doc "A 64-bit signed integer."
  @spec int64(integer()) :: t()
  def int64(number) when is_integer(number) and number >= @int64_min and number <= @int64_max,
    do: %__MODULE__{type: :int64, payload: number}

  def int64(number) when is_integer(number) do
    raise ArgumentError,
          "A BSON int64 holds #{number}, which is outside #{@int64_min} to #{@int64_max}. " <>
            "Fix: a 64-bit integer cannot keep this number; store its digits as a " <>
            "Value.string/1, or split it into smaller numbers."
  end

  def int64(other) do
    raise ArgumentError,
          "A BSON int64 needs an integer, found #{inspect(other)}. Fix: pass a whole number, " <>
            "or Value.string/1 to store its digits as text."
  end

  @doc "A double, from an Elixir float."
  @spec double(float()) :: t()
  def double(number) when is_float(number) do
    <<bits::unsigned-64>> = <<number::float-64>>
    double_bits(bits)
  end

  def double(other) do
    raise ArgumentError,
          "A BSON double needs a float, found #{inspect(other)}. Fix: Value.double(1.5) writes " <>
            "a float; Value.double_bits/1 writes the values a float cannot carry, such as NaN."
  end

  @doc """
  A double from the 64 bits of its IEEE 754 encoding, which is how a reader builds one.

  The bits are the value: `0x7FF8000000000000` is the corpus's `NaN`,
  `0x8000000000000000` is negative zero, and `0x7FF0000000000000` is infinity.
  """
  @spec double_bits(non_neg_integer()) :: t()
  def double_bits(bits) when is_integer(bits) and bits >= 0 and bits <= @uint64_max,
    do: %__MODULE__{type: :double, payload: bits}

  def double_bits(other) do
    raise ArgumentError,
          "A BSON double is 64 bits, and this one is #{inspect(other)}. Fix: pass an integer " <>
            "from 0 to #{@uint64_max}, such as 0x7FF8000000000000 for NaN."
  end

  @doc "UTF-8 text."
  @spec string(String.t()) :: t()
  def string(text) when is_binary(text), do: %__MODULE__{type: :string, payload: text}

  def string(other) do
    raise ArgumentError,
          "A BSON string needs text, found #{inspect(other)}. Fix: pass a binary, such as " <>
            "\"Ada\"."
  end

  @doc "A boolean."
  @spec boolean(boolean()) :: t()
  def boolean(flag) when is_boolean(flag), do: %__MODULE__{type: :boolean, payload: flag}

  def boolean(other) do
    raise ArgumentError,
          "A BSON boolean needs true or false, found #{inspect(other)}. Fix: pass Value.boolean(true) " <>
            "or Value.boolean(false)."
  end

  @doc """
  A UTC instant, given either as milliseconds since the Unix epoch or as ISO 8601
  text with a zone, such as `"2026-10-13T12:34:56.7895Z"`.

  Text is floored toward negative infinity, never toward the epoch: BSON keeps a
  whole number of milliseconds, and an instant half a millisecond before 1970 is
  -1, not 0. A zone offset is converted to UTC first, and digits finer than a
  millisecond are dropped after the floor.
  """
  @spec datetime(integer() | String.t()) :: t()
  def datetime(milliseconds)
      when is_integer(milliseconds) and milliseconds >= @int64_min and milliseconds <= @int64_max,
      do: %__MODULE__{type: :datetime, payload: milliseconds}

  def datetime(text) when is_binary(text) do
    case Regex.named_captures(@iso8601, text) do
      nil ->
        raise ArgumentError,
              "A BSON datetime written as text needs an ISO 8601 instant with a zone, and " <>
                "#{inspect(text)} is not one. Fix: write the zone, such as " <>
                "\"2026-10-13T12:34:56.789Z\" or \"1970-01-01T01:00:00+01:00\", or pass the " <>
                "milliseconds as an integer."

      %{"base" => base, "fraction" => fraction, "zone" => zone} ->
        case DateTime.from_iso8601(base <> zone) do
          {:ok, instant, _offset} ->
            datetime(DateTime.to_unix(instant) * 1000 + fraction_millis(fraction))

          {:error, reason} ->
            raise ArgumentError,
                  "#{inspect(text)} is not a real instant: #{reason}. Fix: check the date " <>
                    "and the time, and pass a zone such as Z or +01:00."
        end
    end
  end

  def datetime(other) do
    raise ArgumentError,
          "A BSON datetime is whole milliseconds since 1970-01-01T00:00:00Z, and this one is " <>
            "#{inspect(other)}. Fix: pass an integer of milliseconds, or ISO 8601 text with " <>
            "a zone, flooring a finer instant toward negative infinity."
  end

  @doc "Binary data and its subtype byte, which tells the reader what the bytes mean."
  @spec binary(byte(), binary()) :: t()
  def binary(sub_type, bytes)
      when is_integer(sub_type) and sub_type >= 0 and sub_type <= 255 and is_binary(bytes),
      do: %__MODULE__{type: :binary, payload: {sub_type, bytes}}

  def binary(sub_type, bytes) do
    raise ArgumentError,
          "A BSON binary needs a subtype byte from 0 to 255 and its bytes, found " <>
            "#{inspect(sub_type)} and #{inspect(bytes)}. Fix: pass the subtype from the wire, " <>
            "such as 0x04 for a UUID, and the bytes themselves."
  end

  @doc "A 12-byte ObjectId."
  @spec object_id(binary()) :: t()
  def object_id(<<_::binary-size(12)>> = bytes), do: %__MODULE__{type: :object_id, payload: bytes}

  def object_id(other) do
    raise ArgumentError,
          "A BSON ObjectId is 12 bytes and this one is #{inspect(other)}. Fix: pass the 12 " <>
            "bytes of the identifier, such as the 24 hex digits of " <>
            "\"507f1f77bcf86cd799439011\" decoded."
  end

  @doc "A timestamp: the seconds of an instant and the increment that orders writes inside it."
  @spec timestamp(non_neg_integer(), non_neg_integer()) :: t()
  def timestamp(seconds, increment)
      when is_integer(seconds) and seconds >= 0 and seconds <= @uint32_max and
             is_integer(increment) and increment >= 0 and increment <= @uint32_max,
      do: %__MODULE__{type: :timestamp, payload: {seconds, increment}}

  def timestamp(seconds, increment) do
    raise ArgumentError,
          "A BSON timestamp holds two unsigned 32-bit numbers, and this one is " <>
            "#{inspect(seconds)} and #{inspect(increment)}. Fix: pass the seconds and the " <>
            "increment from 0 to #{@uint32_max}."
  end

  @doc "A regular expression and its options, such as \"im\"."
  @spec regex(String.t(), String.t()) :: t()
  def regex(pattern, options) when is_binary(pattern) and is_binary(options),
    do: %__MODULE__{type: :regex, payload: {pattern, options}}

  def regex(pattern, options) do
    raise ArgumentError,
          "A BSON regular expression needs a pattern and its options as text, found " <>
            "#{inspect(pattern)} and #{inspect(options)}. Fix: pass binaries, such as " <>
            "Value.regex(\"^a\", \"i\")."
  end

  @doc "JavaScript code."
  @spec javascript(String.t()) :: t()
  def javascript(code) when is_binary(code), do: %__MODULE__{type: :javascript, payload: code}

  def javascript(other) do
    raise ArgumentError,
          "BSON JavaScript needs its code as text, found #{inspect(other)}. Fix: pass a binary, " <>
            "such as Value.javascript(\"1 + 1\")."
  end

  @doc "JavaScript code and the document its free variables are read from."
  @spec javascript_with_scope(String.t(), Document.t()) :: t()
  def javascript_with_scope(code, %Document{} = scope) when is_binary(code),
    do: %__MODULE__{type: :javascript_with_scope, payload: {code, scope}}

  def javascript_with_scope(code, scope) do
    raise ArgumentError,
          "BSON scoped JavaScript needs its code as text and a document scope, found " <>
            "#{inspect(code)} and #{inspect(scope)}. Fix: pass a binary and a " <>
            "Hoarddb.Bson.Document, such as " <>
            "Value.javascript_with_scope(\"x + 1\", Document.new([{\"x\", Value.int32(1)}]))."
  end

  @doc "The deprecated BSON symbol."
  @spec symbol(String.t()) :: t()
  def symbol(text) when is_binary(text), do: %__MODULE__{type: :symbol, payload: text}

  def symbol(other) do
    raise ArgumentError,
          "A BSON symbol needs its text, found #{inspect(other)}. Fix: pass a binary; a string " <>
            "is the type to use instead of a symbol when the bytes are yours to choose."
  end

  @doc "The deprecated DBPointer: a namespace and a 12-byte ObjectId."
  @spec db_pointer(String.t(), binary()) :: t()
  def db_pointer(namespace, <<_::binary-size(12)>> = object_id) when is_binary(namespace),
    do: %__MODULE__{type: :db_pointer, payload: {namespace, object_id}}

  def db_pointer(namespace, object_id) do
    raise ArgumentError,
          "A BSON DBPointer needs a namespace and a 12-byte ObjectId, found " <>
            "#{inspect(namespace)} and #{inspect(object_id)}. Fix: pass a binary namespace and " <>
            "the 12 bytes of the identifier."
  end

  @doc """
  A decimal128 value from its canonical decimal string, such as `1.50`, `1E+6111`,
  `Infinity`, `-Infinity`, `NaN` or `-0`.

  The trailing zeros and the exponent are part of the value: `1.50` and `1.5` are
  different bytes, and this function never rounds one into the other.
  """
  @spec decimal128(String.t()) :: t()
  def decimal128(text) when is_binary(text) do
    {negative, unsigned} = split_sign(String.trim(text))
    sign = if negative, do: @decimal128_sign, else: 0

    case unsigned do
      "NaN" ->
        decimal128_bits(0, sign ||| @decimal128_nan)

      "Infinity" ->
        decimal128_bits(0, sign ||| @decimal128_infinity)

      finite ->
        {low, high} = decimal128_finite(finite, sign)
        decimal128_bits(low, high)
    end
  end

  def decimal128(other) do
    raise ArgumentError,
          "A BSON decimal128 needs its canonical decimal text, found #{inspect(other)}. Fix: " <>
            "pass a binary such as \"1.50\", \"NaN\" or \"Infinity\"."
  end

  @doc """
  A decimal128 value from the two 64-bit halves the wire carries, which is how a
  reader builds one. The halves are the encoding itself, so nothing is parsed or
  rounded on the way in.
  """
  @spec decimal128_bits(non_neg_integer(), non_neg_integer()) :: t()
  def decimal128_bits(low, high)
      when is_integer(low) and low >= 0 and low <= @uint64_max and is_integer(high) and
             high >= 0 and high <= @uint64_max,
      do: %__MODULE__{type: :decimal128, payload: {low, high}}

  def decimal128_bits(low, high) do
    raise ArgumentError,
          "A BSON decimal128 is two 64-bit halves, and this one is #{inspect(low)} and " <>
            "#{inspect(high)}. Fix: pass the two values from the wire, each from 0 to " <>
            "#{@uint64_max}."
  end

  @doc "An array of values."
  @spec array([t()]) :: t()
  def array(items) when is_list(items) do
    unless Enum.all?(items, &match?(%__MODULE__{}, &1)) do
      raise ArgumentError,
            "A BSON array holds BSON values, and one of these is not one: " <>
              "#{inspect(Enum.reject(items, &match?(%__MODULE__{}, &1)))}. Fix: build each " <>
              "item with a Hoarddb.Bson.Value function."
    end

    %__MODULE__{type: :array, payload: items}
  end

  def array(other) do
    raise ArgumentError,
          "A BSON array needs a list of values, found #{inspect(other)}. Fix: pass " <>
            "Value.array([Value.int32(1)])."
  end

  @doc "An embedded document."
  @spec document(Document.t()) :: t()
  def document(%Document{} = document), do: %__MODULE__{type: :document, payload: document}

  def document(other) do
    raise ArgumentError,
          "A BSON document value needs a Hoarddb.Bson.Document, found #{inspect(other)}. Fix: " <>
            "pass Document.new([{\"x\", Value.int32(1)}])."
  end

  # The floor of the fraction is its first three digits, and the whole seconds are
  # already floored: an integer second is the base a fraction is added to.
  defp fraction_millis(""), do: 0

  defp fraction_millis(digits) do
    digits |> String.pad_trailing(3, "0") |> binary_part(0, 3) |> String.to_integer()
  end

  defp split_sign(<<"-", rest::binary>>), do: {true, rest}
  defp split_sign(<<"+", rest::binary>>), do: {false, rest}
  defp split_sign(rest), do: {false, rest}

  # A finite decimal: the coefficient's digits, the exponent they carry, and the
  # sign go into the 1-bit sign, 14-bit biased exponent and 113-bit coefficient.
  defp decimal128_finite(text, sign) do
    {mantissa, exponent_text} = split_exponent(text, text)

    {coefficient, fraction_digits, significant_digits} = parse_mantissa(mantissa, text)
    exponent = parse_exponent(exponent_text, text) - fraction_digits

    if exponent < @decimal128_min_exponent or exponent > @decimal128_max_exponent do
      raise ArgumentError,
            "\"#{text}\" is not a decimal128 value: its exponent #{exponent} is outside " <>
              "#{@decimal128_min_exponent} to #{@decimal128_max_exponent}. Fix: write a decimal " <>
              "whose exponent is in that range, such as \"1E+6111\"."
    end

    if significant_digits > @decimal128_max_digits do
      raise ArgumentError,
            "\"#{text}\" is not a decimal128 value: it needs #{significant_digits} significant " <>
              "digits and decimal128 holds #{@decimal128_max_digits}. Fix: round it before " <>
              "storing it, or keep the extra digits as a Value.string/1."
    end

    high = sign ||| (exponent + @decimal128_bias) <<< 49 ||| coefficient >>> 64
    {coefficient &&& 0xFFFF_FFFF_FFFF_FFFF, high}
  end

  defp split_exponent(text, original) do
    case String.split(text, ["e", "E"]) do
      [mantissa] ->
        {mantissa, "0"}

      [mantissa, exponent] ->
        {mantissa, exponent}

      _more_than_two ->
        raise ArgumentError,
              "\"#{original}\" is not a decimal128 value: it holds more than one exponent " <>
                "marker. Fix: write one exponent, such as \"1.5e3\"."
    end
  end

  defp parse_exponent(text, original) do
    case Integer.parse(text) do
      {exponent, ""} ->
        exponent

      _not_a_whole_number ->
        raise ArgumentError,
              "\"#{original}\" is not a decimal128 value: #{inspect(text)} after the exponent " <>
                "marker is not a whole number. Fix: write a whole exponent, such as \"1.5e3\"."
    end
  end

  defp parse_mantissa(text, original) do
    {coefficient, fraction_digits, significant_digits, _after_point, any_digit?} =
      text
      |> String.to_charlist()
      |> Enum.reduce({0, 0, 0, false, false}, fn character, digits ->
        mantissa_digit(digits, character, original)
      end)

    if not any_digit? do
      raise ArgumentError,
            "\"#{original}\" is not a decimal128 value: it holds no digits. Fix: write a " <>
              "decimal such as \"0\" or \"1.50\"."
    end

    {coefficient, fraction_digits, significant_digits}
  end

  defp mantissa_digit({coefficient, fraction, significant, false, any_digit?}, ?., _original),
    do: {coefficient, fraction, significant, true, any_digit?}

  defp mantissa_digit({_coefficient, _fraction, _significant, true, _any_digit?}, ?., original) do
    raise ArgumentError,
          "\"#{original}\" is not a decimal128 value: it holds a second decimal point. Fix: " <>
            "write one, such as \"1.50\"."
  end

  defp mantissa_digit(
         {coefficient, fraction, significant, after_point, _any_digit?},
         digit,
         original
       )
       when digit in ?0..?9 do
    digit_value = digit - ?0
    significant = if digit_value != 0 or significant > 0, do: significant + 1, else: significant

    if significant > @decimal128_max_digits do
      raise ArgumentError,
            "\"#{original}\" is not a decimal128 value: it needs more than " <>
              "#{@decimal128_max_digits} significant digits. Fix: round it before storing it, " <>
              "or keep the extra digits as a Value.string/1."
    end

    {coefficient * 10 + digit_value, if(after_point, do: fraction + 1, else: fraction),
     significant, after_point, true}
  end

  defp mantissa_digit(_digits, character, original) do
    raise ArgumentError,
          "\"#{original}\" is not a decimal128 value: #{inspect(<<character::utf8>>)} is not a " <>
            "digit. Fix: write only digits, an optional decimal point and an optional exponent."
  end
end
