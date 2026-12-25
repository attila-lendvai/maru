# Implementations and reflection

Maru's build is a tower of implementations: the evaluator implements the
language, the compiler backends implement the evaluator in target code,
and each bootstrap stage implements the next. The vocabulary below, from
Francois-Rene Rideau's *Creators, Turtles and Puppeteers*
(arXiv:2612.24412) and the *Towers of Implementations* formalization
(github.com/fare/towers), keeps these layers and their obligations
distinct.

## Three axes

| axis | question | sides |
| --- | --- | --- |
| evaluation stages | what prepares the computation? | ante / post |
| implementation layers | what implements it? | hyper / hypo |
| control planes | who controls it? | back / front |

- **Ante / post**: an ante-computation constructs the program or state
  from which a post-computation proceeds. Compilation is ante; running
  the result is post. The relation is semantic precedence, not wall-clock
  time: macros, compilers and genesis construction are ante even when
  invoked during a run.
- **Hyper / hypo**: the hyper-computation is the abstract computation
  being implemented; the hypo-computation is the concrete one doing the
  implementing. In a tower, each layer is the hypo-computation of the
  one above and the hyper-computation of the one below.
- **Back / front**: a back-computation controls a front-computation and
  provides or intercepts its effects. It has its own state, capabilities
  and lifecycle; a front-computation holds handles rather than ambient
  authority.

Maru's *upper*/*lower* terms and the `lower/` prefix use the hyper/hypo
axis. A level shift (`compile`) realizes an upper definition in the
lower realm.

## Obligations of an implementation

An implementation relates a hyper-computation to a hypo-computation
through a shared *bridge*. It is judged by which transitions preserve
which observations:

| question | property |
| --- | --- |
| what does it mean? | **interpretability**: every concrete step from a realization point to an observation point has an abstract interpretation |
| how do I start or resume it? | **realizability**: an abstract step of interest can be realized concretely, possibly after bounded slack |
| how do I get results? | **observability**: a concrete state can be lifted back to an abstract state, possibly after bounded slack |
| will it get anything done? | **liveness**: enough concrete progress eventually realizes abstract progress |

- **Slack** is the forward transition from the state to realize or
  observe to the state where the layers cross. It must be simple: no
  externally visible effects, and a small bound. A **safe point** is a
  state that can be crossed in both directions without advancing either
  computation.
- A **straight** implementation aligns safe points and uses no slack. A
  **skew** implementation allows slack and asynchronous observation; it
  composes layers without coordinated safe points, at the cost of a
  weaker API.
- Realizability and observability are duals under exchanging abstract and
  concrete. *Meaning always goes up*: every concrete transition needs an
  abstract interpretation. *Time always moves forward*: recovery only
  goes through future concrete states.
- Observability alone does not compose. The upper layer can observe a
  point that the lower layer reaches, but composition also needs the
  lower layer to realize the upper transition that recovers from it
  (**completeness** alongside observability).
- **Full abstraction** requires that two hyper-computations are
  indistinguishable in every admissible context if and only if their
  implementations are. A **faithful** implementation also preserves the
  limits and secrets of the abstractions it implements, including across
  a migration that changes the implementation of a running computation.

## How Maru maps to this

| term | Maru |
| --- | --- |
| ante / post | expand, encode, compile / eval, run |
| hyper / hypo | upper and lower realms: Maru source and VM / machine code, LLVM IR, platform |
| back / front | holding environment (Linux kernel; outer Maru VM for the metacircular platform) / running Maru program; build driver / compiler runs it controls |
| bridge | target-realm code and data executed in the host; the genesis heap; the emitted image |
| observation | fixed-point artifact comparison, tests, profiler backtraces, REPL |
| safe point | currently only the image boundary; no runtime observation points |

The bootstrap host, slave and target are implementation layers, not just
namespaces. The genesis env is the bridge: target code runs on the host
and produces target state. The emitted image is where the target
computation receives its initial state and resumes. This is a skew
implementation: the host and target share no intermediate safe points,
only the image boundary.

Back/front is orthogonal to the other axes. The compiler and genesis env
are ante-computations, not back-computations of the target program.

The eval1/eval2 fixed point is a determinism check on the concrete
artifact. It shows the compiler reproduces itself, not that the artifact
faithfully implements the language. The semantic contract is what the
tests and documentation declare observable. Keep the two kinds of
evidence distinct.

## Guiding rules

1. Name the axis. Keep `upper`/`lower` in code; use hyper/hypo in prose
   when the implementation relation matters. Do not use "meta" for all
   three axes.
2. Give each layer an explicit contract. State what is observable
   (results, effects, errors, resource behavior) and what is internal
   (memory layout, tagging, allocation strategy). Choose the equivalence
   deliberately: too coarse optimizes meaning away, too fine forbids
   optimization.
3. Keep bridges faithful. A value crossing between realms must have one
   defined meaning; no silent fallback to host semantics when the target
   side cannot interpret it. A realm that inherits state from another by
   accident leaks through the abstraction. Fail loudly instead.
4. Complete the lowering before relying on observability. A backend must
   implement every abstract transition it claims to support, including
   errors; declare the rest unsupported. Composition needs both
   observability and completeness.
5. Meaning goes up, time moves forward. Resolve cross-layer
   discrepancies at the hyper level, never by making the upper
   computation depend on lower accidents.
6. Ante and post share one mechanism. Compile-time and runtime
   compilation should use the same compiler path with a different
   destination, so the bootstrap is not a separate implementation. Back
   services (platforms, profilers, debuggers) own their state and
   capabilities; the front computation gets explicit handles.

## Current gaps

- `doc/agent/compiler-interpreter-gap.txt`: interpreted tagged values and
  compiled untagged cells observe differently. This is a failure of a
  faithful implementation; the emulation shims are temporary slack.
- `doc/agent/genesis-env-slot-access.txt`: the genesis env inherits
  slave meta-level definitions and mixed type ids. The bridge must load
  its dependencies explicitly from the shared VM level.
- Unknown genesis object bases fall back to host access instead of
  failing; that is a concrete transition without an abstract
  interpretation.
- `doc/agent/profiling.md`: profiler and debug info are observability of
  the compiled layer, not an add-on.
- `doc/agent/compile-on-the-fly.txt`: runtime compilation and image dump
  are migrations. They need defined safe points, bounded slack, and the
  same implementation path as the bootstrap compiler.
