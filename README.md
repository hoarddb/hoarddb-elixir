# hoardDB driver for Elixir

An Elixir driver for [hoardDB](https://hoarddb.com/), the access-pattern-first database where every entity
keeps its own stores (a queue, a stack, a hash, a sorted tree, a heap, a blob).

**Status: in development, not yet usable as a client.** This repository holds the first half of the driver:
everything that has to be byte-exact, and nothing that opens a connection yet.

| Built and tested against hoardDB's shared test vectors | Not built yet |
| --- | --- |
| A BSON writer and reader (`Hoarddb.Bson`) | Connecting to a node over TLS |
| The wire frames and every request and reply body of ring mode (`Hoarddb.Wire`) | The login exchange on a live connection |
| Ring placement and routing (`Hoarddb.Ring`), including a pure-Elixir xxHash64 | A client API (`Hoarddb.connect`, buckets, store verbs) |
| Server trust: key fingerprints and a known-servers file (`Hoarddb.Trust`) | Retries, connection pooling, examples |
| The Argon2id-based login arithmetic (`Hoarddb.Auth`) | A Hex package |

The vectors are in `testdata/`. A change to any encoder that moves a byte fails the suite.

## Run the tests

You need Elixir 1.18 and a C compiler (the Argon2id package is a NIF).

```bash
mix deps.get
mix test
```

`sh scripts/compliance.sh` checks the licence headers and that every dependency is on the allowed list.

## Dependencies

One runtime dependency: [`argon2_elixir`](https://hex.pm/packages/argon2_elixir) 5.0.0 (Apache-2.0), for
Argon2id, because OTP has no Argon2. It is called from a single module, `Hoarddb.Auth.Argon2id`, so replacing it
touches one file.

## How this was written

From the hoardDB specification and its shared test vectors only. It does not read, copy or mirror any other
vendor's driver or BSON library.

## Licence

Apache-2.0. See `LICENSE` and `NOTICE`.
