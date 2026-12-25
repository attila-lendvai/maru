# Glossary

 - *VM*: Virtual Machine, i.e. a *realm* capable of evaluating program
   code to yield values for an *upper*/encompassing/supervising
   realm. It has its own set of laws that are treated as axioms when
   building upon them.

 - *host*: The Maru VM animating/hosting the bootstrap process (note
   that this is different from the GNU build-host-target
   nomenclature).

 - *genesis*: the heap of the next evolutionary stage, called genesis
   while it is being constructed as part of the bootstrap process.

 - *level-shift*: aka compilation; a semantics-preserving "level
   shift" operation turning s-expressions to machine code, letting the
   metacircular evaluator in `eval.l` escape from the "infinite
   metacircular regression" to a language grounded in hardware. An
   operation that turns abstractions in the *upper* realm into
   corresponding implementations in the *lower* or *target* realm.

 - *upper*/*lower*: the two sides of a *level-shift* operation.

 - *lower/ prefix*: marks a name that belongs to the lower realm:
   `<lower/function>`, `lower/cell-size/bits`, `lower/$put-all`,
   `memory-block->lower/function`. Types that have no upper counterpart
   keep their plain name (`<cell>`, `<header>`).

 - *implementation*: a relation between an abstract *hyper-computation*
   and a concrete *hypo-computation* through a *bridge*. The evaluator
   and the compiler backends are implementations of Maru. See
   [implementations.md](implementations.md) for the obligations and
   properties.

 - *ante-computation*/*post-computation*: the evaluation stages axis.
   An ante-computation constructs the program or state from which a
   post-computation proceeds: compile is ante, run is post.

 - *hyper-computation*/*hypo-computation*: the implementation layers
   axis. The hyper-computation is implemented; the hypo-computation
   implements it. Maru's *upper*/*lower* realms and `lower/` prefix use
   this axis.

 - *back-computation*/*front-computation*: the control planes axis. A
   back-computation controls a front-computation and provides or
   intercepts its effects, with its own state and authority. On the linux
   platform the Linux kernel is the back-computation for a Maru program;
   the metacircular platform is meant to run a Maru VM as the
   back-computation.

 - *bridge*: the common ground through which an implementation relates
   its hyper- and hypo-computations. In Maru, the genesis env and the
   emitted image.

 - *observation*: an abstract state recovered from a concrete state. In
   Maru, the fixed point, tests, profiler backtraces and REPL are
   observations; the fixed point observes concrete artifacts, not the
   language semantics.

 - *safe point*: a state that can be crossed between implementation
   layers in either direction without advancing either computation.
   Maru's image boundary is currently its only safe point.

 - *slack* (implementation): a bounded, externally effect-free concrete
   transition from a state to a neighboring state where layers can cross
   for observation or realization.

 - *straight*/*skew implementation*: a straight implementation aligns
   safe points and uses no slack; a skew implementation allows slack in
   both directions and composes layers without synchronized safe points.
   Maru's bootstrap is a skew implementation.

 - *target*: The target realm of the "level-shift" operation. It has
   two important components:
    1. one that provides the execution semantics, and
    2. one that provides services to interface with the outside world.

   Some example targets are:

    - 32 bit x86 CPU machine code + the Linux kernel (i.e. using
      kernel `syscall`s for input/output; memory management using the
      `brk` syscall; killing the unix process in which we are being
      animated)

    - C99 semantics as execution engine; and *libc* providing the
      services (the stdlib functions for IO; `malloc`/`free` based
      memory management, etc)

    - LLVM bitcode compiled to some (!) 64 bit arch + *libc* (*libc*
      itself is independent of the specific arch, it (mostly) only
      depends on the cell size of the target)

    - 32 bit C99 code; and the Linux kernel

    - 32 bit x86 CPU; and reading/writing hardware registers (for IO
      through a serial port, or accessing some storage device, etc).

 - *kernel*: the part of the codebase that runs in the target VM, and
   implements the evaluator building on the target's axioms.

 - *slave*: The Maru codebase that is being bootstrapped (i.e. being
   loaded into the host in an isolated namespace and then compiled),
   and that will spring to life once the result of the level-shift
   eventually gets executed in the target VM. Its name comes from the
   idea that -- having a dynamic compiler --, the host could start up
   the slave VM under its full supervision. (Will be renamed to
   something like *replica*, *child*, *buildee*, *intermediate*,
   because it's not running under the authority/supervision of the
   host)

 - *oop*: a tagged target value: either an Ordinary Object Pointer (a
   managed pointer to a heap object), or a tagged immediate. In case of
   *<immediate-type>*s the payload is packed/encoded right into the
   cell itself that is otherwise pointing to another address in the
   heap. Such "pointers" are marked by their least significant bits.
   We can do this because pointers to cells must be aligned, so the 3
   least significant bits of 32 bit pointers are zero, while 64 bit
   pointers have 4 such bits. It makes sense to use those bits to
   encode 8-16 types (e.g a fixed bit integer, or the *<nil>*
   marker), right into the pointer.

 - *cell*: one raw machine cell of the target; the unit of memory
   addressing and of cell indexing. Its size is the target's natural
   data size, e.g. 64 bits for `x86_64`, and equals the size of a
   pointer. Pre-existing identifiers such as `words-to-bytes` and
   `bytes-to-words` still say word.

 - *long*: a signed integer of the size of a *cell* in the target.

 - *<iN>*: an N-bit integer in a boxed payload: a fixed-width bit pattern.
   The name says only how many bits the payload holds and how they are
   stored, not how they are interpreted; the operation decides. The
   dialect's `<`, `/` and right shift are the signed ones (as their
   machine instructions are), while addition, the bitwise operations and
   equality are sign-agnostic. An operation that needs the unsigned
   reading says so in its name (e.g. `gc/unsigned-<` for addresses, and
   `%unsigned-<` for the carry and borrow of a multi-cell add). Widening
   an `<i32>` to an `<i64>` sign-extends. `<i64>` is one cell on a 64-bit
   image and two on a 32-bit one, so a 32-bit host can carry a full 64-bit
   value.

 - *arithmetic-shift*: the dialect's shift: a signed count, positive
   shifts left, negative shifts right and fills with the sign bit. The
   count is clamped at the cell width, so a shift of at least the width
   yields `0`, and a negative shift of at least the width yields the sign
   fill; the machine instructions mask the count instead, which differs
   between widths. There is no `logical-shift`: the only place that needs
   one splices the halves of a two-cell `<i64>` (`%logical-shr32`).

 - *iN-at*: reads an N-bit integer at a byte offset of a cell address
   (`i8-at`, `i32-at`, `i64-at`); the name says the width only.

 - *record*: a heap object type declared with `define-record`: allocated,
   headered, GC-visible, its slots hold oops and are typechecked.

 - *memory layout*: a map from a cell address to cell offsets, declared
   with `define-memory-layout`, for code that works with the target's raw
   memory layout (e.g. `<header>`). It has no instances, no identity and no
   typecheck; its accessors read cells with `cell-at`.

 - *oop-at*: reads the cell at a cell index of an object, interpreting
   it as an oop. It is a checked function, what interpreted code calls;
   level-shifted code reads the cell with `cell-at` instead.

 - *cell-at*: reads the cell at a cell index of a cell address, without
   interpreting it. Only compiled code can use it: it is a compiler special
   operator, not a function, so interpreted code cannot read raw memory.

 - `*foo*` is a global variable
 - `+foo+` is a constant
 - `-foo-` is a variable that comes implicitly from the lexical scope
 - `<foo>` is a type
