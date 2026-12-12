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

# Errors: each one names the fix. A key that does not match, a wrong password, a refused write,
# an update of a document that does not exist.
#
#   mix run examples/errors.exs
#
# Needs the bucket User from the README quickstart. Reads HOARDDB_ADDRESS, HOARDDB_USER,
# HOARDDB_PASSWORD and HOARDDB_FINGERPRINT (and HOARDDB_DATABASE, default app) and stops with a
# message naming any that is missing.
Code.require_file("support/example.exs", __DIR__)
alias HoarddbExample, as: Ex

s = Ex.settings()
wrong_key = "SHA256:" <> String.duplicate("0", 64)

# 1. The server shows a key other than the pinned one: refused before any password is sent.
client = Ex.connect(fingerprint: wrong_key)
{:error, error} = Hoarddb.Bucket.count(Ex.users(client))
Ex.say("wrong key (#{inspect(error.kind)}): #{Exception.message(error)}")
Hoarddb.close(client)

# 2. A wrong password.
client = Ex.connect(password: s.password <> "-wrong")
{:error, error} = Hoarddb.Bucket.count(Ex.users(client))
Ex.say("wrong password (#{inspect(error.kind)}): #{Exception.message(error)}")
Hoarddb.close(client)

client = Ex.connect()
users = Ex.users(client)
id = Ex.unique("errors")

# 3. A refused write: an id that exists, and a store verb on a field that is not a store.
Ex.ok!(Hoarddb.Bucket.insert(users, id, Name: Ex.string("Errors")), "insert")
{:error, error} = Hoarddb.Bucket.insert(users, id, Name: Ex.string("Again"))
Ex.say("insert twice (#{inspect(error.kind)}): #{Exception.message(error)}")
{:error, error} = Hoarddb.Bucket.push(users, id, "Name", Ex.item("x"))
Ex.say("push into a plain field (#{inspect(error.kind)}): #{Exception.message(error)}")

# 4. Update of a document that does not exist.
{:error, error} = Hoarddb.Bucket.update(users, "no-such-" <> id, set: [Age: Ex.int(1)])
Ex.say("update of a missing document (#{inspect(error.kind)}): #{Exception.message(error)}")

# The bang variants raise the same error instead of returning it.
try do
  Hoarddb.Bucket.update!(users, "no-such-" <> id, set: [Age: Ex.int(1)])
rescue
  error in Hoarddb.Client.Error -> Ex.say("update! raised #{inspect(error.kind)}")
end

Ex.ok!(Hoarddb.Bucket.delete(users, id), "delete")
Hoarddb.close(client)
