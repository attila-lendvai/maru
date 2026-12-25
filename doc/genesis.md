# The Genesis

## What it is

The genesis is the next stage's heap, built on the host while the
compiler runs. It holds the objects that must exist before the emitted
program starts: the global environments, the symbol table, function
objects, and the literal objects the compiler emits.

## Realms

In the terms of [implementations.md](implementations.md), the genesis env
is the bridge between the host and target implementations: target-realm
code runs on the host to construct target state, and the genesis block is
the concrete state handed over to the target.

Three realms meet at the genesis:

- *host*: the compiler process. It owns the assembler or LLVM output,
  the labels, and the target environment.
- *genesis env*: a target-realm environment interpreted on the host. It
  runs the target's `gc.l`, `types.l`, `constructors.l`, `arrays.l` and
  `env-lower.l` against the genesis block.
- *genesis block*: a host `memory-block` addressed by byte offsets. It
  stores raw target words.

Host views of genesis data:

- `<genesis-oop>`: a handle carrying the payload byte offset and the
  target type object.
- `<target-cell>`: a raw target word read from the genesis block,
  carried in a host object.
- host `<long>`: a plain byte offset, index or count.

Offsets are byte offsets. The cell index of an offset is:

```
(/ (- offset genesis/heap-start) target/cell-size/bytes)
```

## Files

| file | realm | role |
|---|---|---|
| `source/evaluator/genesis-setup.l` | host | owns the block, creates the genesis env, installs the shims, exposes the API |
| `source/evaluator/genesis.l` | genesis env | target-realm setup; loads the target files, calls `gc/initialize`, builds `*globals*` and `*symbols*`, defines `genesis/function` |
| `source/evaluator/genesis-late.l` | genesis env | late hook: binds the vm-function stubs and `*lower*` |
| `source/evaluator/genesis-elf.l` | host | ELF literal overrides: strings, boxed longs, function objects |
| `source/evaluator/genesis-llvm.l` | host | LLVM literal overrides |

## Compiler API

The public surface is listed at the top of `genesis-setup.l`.

### Bridge

- `(eval-in-genesis form)`: evaluate `form` in the genesis env.
- `(genesis-value form)`: evaluate a target constant and return it to
  the host.

### Construction

- `(genesis/string str) -> <genesis-oop>`: allocate a target string
  object in the genesis. A full header, a boxed size and an opaque data
  body, with one reserved NUL byte.
- `(genesis/symbol str) -> <genesis-oop>`: intern and allocate a target
  symbol. Interning happens before emission, so the shipped symbol table
  holds the literal.
- `(genesis/function name-offset) -> offset`: defined in `genesis.l`,
  called through `eval-in-genesis`. Builds a `<lower/function>` with a
  placeholder code pointer; the emitter writes the entry label.

### Handles

- `(genesis/object-offset oop) -> offset`: the payload byte offset.
- `(genesis/cell->host value) -> <long>`: normalize a handle or a raw
  cell carrier to a host number.
- `genesis/heap-start`, `target/cell-size/bytes`: offset arithmetic.

### Lower env

- `(genesis/create-lower-env)`: create the env and bind
  `genesis/*lower*`.
- `(genesis/define-lower name value)`: store one lower value.

Only function definitions are projected for now. `*lower*` is read from
the higher realm of the n+1 at runtime, so every binding must be a value
valid there. A pointer is stored as is; a non-pointer (long, nil, ...)
must be boxed into a `<cell>`.

### Image

- `(genesis/chain)`: every chunk header, in address order.
- `(genesis/limit)`: the free chunk after the used region.
- `(genesis/clip-tail!)`: size the trailing free chunk to the slack.
- `(genesis/cell-at offset index)`, `(genesis/load-i8 offset)`,
  `(genesis/load-i32 offset)`: raw reads.

### Reference

- `(genesis/reference oop)`: the operand that denotes a genesis object.
  `genesis-setup.l` forward-declares it; the backend fills it in. ELF
  registers an assembler label through the dense offset-to-label
  registry. LLVM emits a data alias into the heap image.

## The image contract

The genesis is a chain of chunks. A chunk header is:

```
next | size | flags | type | [canary]
```

- `next`: the offset of the next chunk; the chain is circular.
- `size`: the payload size in bytes.
- `flags`: `used` = 1, `opaque` = 2, `mark` = 4.
- `type`: the target type id.
- `canary`: only with `(feature object-canary)`.

The emitter walks the chain and:

- emits `next` as a rebased heap pointer;
- emits `size`, `flags`, `type` and the canary as raw cells;
- places a registered object label at the payload offset;
- for a non-opaque payload, rebases heap pointers and resolves code
  pointers; every other cell is emitted raw;
- for an opaque payload, emits the bytes verbatim;
- clips the trailing free chunk to `+genesis-reserve+`.

A heap pointer becomes
`heap-image-start + (offset - genesis/heap-start)`. A code pointer names
a text label and is not rebased.

The backend registers `genesis/*globals*` before the chain is emitted,
so the runtime can find the initial global environment.

## Literal emission

The base compiler and the genesis overrides split literal emission.

| value | base compiler | genesis overrides |
|---|---|---|
| `<string>` | C string in the read-only data segment | target `<string>` in the genesis |
| `<long>` | no `compile-object` method; raw literals use `compile <long>` | boxed target `<long>` in the genesis |
| `<expr>` | bare code label | `<lower/function>` in the genesis |

The image emission and the overrides live in `genesis-elf.l` and
`genesis-llvm.l`, loaded by `run-compiler.l` only when
`(feature with-upper-realm)` is true.
`compile-definition` returns `(name . lower)` for `<expr>`, and the
`compile-env` loops call `genesis/define-lower` when the upper realm is
on.

`genesis/reference` is the single backend hook: strings, symbols and
function objects all use it, so the literal path has one operand
construction per backend.

## Phase 2

The flag names the whole upper realm, not only the literal overrides.
With it off the target gets no GC, no `*globals*`, no environments and
no genesis: only machine code and data-segment literals. The raw
(no-VM) compiler test is `tests/compiler-tests.l`; the genesis
compiler tests stay disabled, and the bootstrap covers that path.
