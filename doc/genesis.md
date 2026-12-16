# The Genesis

## What it is

The genesis is the initial heap of the next stage, built on the host
while the compiler is compiling the next evolutionary stage, and gets
emitted as an ELF segment. It holds the objects (`oop`s, i.e. full
objects) that must exist before the emitted program starts; e.g:

 - literals in the source code (e.g. strings, quoted symbols)
 - type objects, including stream types for stdout & co.
 - environments with bindings (i.e. `*globals*`)
 - etc

## Realms

In the terms of [implementations.md](implementations.md), the genesis env
is the bridge between the host and target implementations: target-realm
code runs on the host to construct target state, and the genesis block is
the concrete state handed over to the target.

Multiple realms meet at the genesis:

- *host*: the process animating the compiler compiling the next
  evolutionary stage.

- *genesis env*: an environment with a shim where the object-layout
  related parts of the target code is loaded and animated by the
  host. It runs the target's `gc.l`, `types.l`, `constructors.l`,
  `arrays.l`, `env-lower.l`, etc.

- *genesis block*: a host `<memory-block>` addressed by byte
  offsets. This is where the above can instantiate objects into.

Host view/wrappers of genesis data:

- `<genesis-oop>`: a handle carrying the byte offset of the payload
  and the target type object.

- `<target-cell>`: a raw target machine word read from the genesis
  block, carried in a host object. (This cannot be a host `<long>`
  because 1) we support 32 -> 64 cross compile, and 2) it needs the
  full width even when not cross compiling.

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

### Construction

- `(genesis/string str) -> <genesis-oop>`: allocate a target string
  object in the genesis. A full header, a boxed size and an opaque data
  body, with one reserved NUL byte (to accommodate C interop).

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

The flag `(feature with-upper-realm)` switches what the compiler emits. When off it can emit raw code that runs without any assumption about a heap or an upper realm in general; i.e. something on the semantic level of C.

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
