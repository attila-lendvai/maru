;;; -*- mode: lisp; coding: us-ascii -*-

;;; Machinery for emitting binaries that participate in the ELF
;;; relocation ecosystem (the relocatable-elf feature): the ET_DYN
;;; standalone image (externals resolved by ld.so at load time), and
;;; the ET_REL c-obj object file (externals and internal references
;;; resolved by the static linker; see C-obj/static-linking? in
;;; build.l).
;;;
;;; Dispatch between the two happens at expansion time on
;;; elf-emission-type, which load-platform.l defines before this
;;; file is loaded.

;; NOTE the reloc-type symbols are the arch-agnostic roles used by
;; the fixup emitters; the numbers come from the elf cgrov constants.
(define-function arch-reloc-type (arch type)
  (cond
    ((= arch elf/EM_X86_64)
     (case type
       (pc32		elf/R_X86_64_PC32)
       (plt32		elf/R_X86_64_PLT32)
       (abs32		elf/R_X86_64_32)
       (symbol32	elf/R_X86_64_32)
       (abs64		elf/R_X86_64_64)
       (symbol64	elf/R_X86_64_64)
       (else		(error "unknown x86-64 relocation type: "type))))
    ((= arch elf/EM_AARCH64)
     (case type
       (adr-prel-lo21	elf/R_AARCH64_ADR_PREL_LO21)
       (call26		elf/R_AARCH64_CALL26)
       (condbranch19	elf/R_AARCH64_CONDBR19)
       (jump26		elf/R_AARCH64_JUMP26)
       (abs64		elf/R_AARCH64_ABS64)
       (symbol64	elf/R_AARCH64_ABS64)
       (else		(error "unknown aarch64 relocation type: "type))))
    ((= arch elf/EM_386)
     (case type
       (pc32		elf/R_386_PC32)
       (plt32		elf/R_386_PLT32)
       (abs32		elf/R_386_32)
       (symbol32	elf/R_386_32)
       (else		(error "unknown i386 relocation type: "type))))
    (else
     (error "relocations are not implemented for this architecture yet: "arch))))

;;;
;;; ET_DYN standalone image: relocations applied by ld.so at load time.
;;;
;;; Externals go through GOT cells filled by R_*_GLOB_DAT relocations,
;;; and internal data pointers through R_*_RELATIVE ones (the
;;; assembler-recorded abs64 holes).

(define-function emit-relocation-tables (reloc-type glob-dat-type)
  (with-current-segment 'ro-data
    (.align elf/alignof-Elf64_Rela)
    (label! '.rela.dyn)
    (let ((rela-count 0)
          (relative-count 0))
      (let ((code-segment		(get-segment 'code))
            (data-segment		(get-segment 'data))
            (ro-data-segment	(get-segment 'ro-data))
            (genesis-segment	(get-segment 'genesis)))
        ;; .dynsym indices must be known before the GLOB_DAT relocs below
        (let ((index 1))
          (list-do entry *external-symbols*
            (set (<external-symbol>-dynsym-index entry) index)
            (incr index)))
        ;; the data words holding internal addresses (the CELL holes,
        ;; recorded by the assembler as abs64) are base-relative:
        ;; ld.so adds the load base to their addend. The other roles
        ;; (the pc-relative fixups) are position-independent by
        ;; encoding, they need no dynamic relocation.
        (list-do entry (list-reverse (<assembler>-relocations *assembler*))
          (let* ((segment	(first entry))
                 (paddress	(second entry))
                 (target	(third entry))
                 (offset	(car (cddddr entry)))
                 (type	(car (cdr (cddddr entry)))))
            (when (= type 'abs64)
              (assert (is <label> target))
              (assert (<label>-laddress target)
                      "unresolved label in a relocation: "(<label>-%name target))
              (let ((segment-base
                      ;; NOTE CASE would do something else for symbols... (they would get quoted due to self-evaluating-value?)
                      ;; FIXME clean this up
                      (cond
                        ((= segment code-segment)	+code-segment-address+)
                        ((= segment data-segment)	+data-segment-address+)
                        ((= segment ro-data-segment)	+ro-data-segment-address+)
                        ((= segment genesis-segment)	+genesis-segment-address+)
                        (else (error "unexpected segment in .rela.dyn emission: "segment)))))
                ;; Elf64_Rela entry (3 cells):
                ;; 1. r_offset: byte offset in file where relocation applies (paddress + segment file offset)
                (.u64 (+ segment-base paddress))
                ;; 2. r_info: relocation type
                ;;    - R_AARCH64_RELATIVE = 1027 (base-relative)
                ;;    - R_X86_64_RELATIVE = 8     (base-relative)
                (.u64 reloc-type)
                ;; 3. r_addend: the addend resolves lazily, all labels
                ;; are defined by the time this table is emitted. a
                ;; cell inside a section (the genesis) carries a
                ;; positional offset on top of the label's address.
                (.u64 (+ (<label>-laddress target) (or offset 0))))
              (incr rela-count)
              (incr relative-count))))
        ;; R_*_GLOB_DAT: resolve one imported symbol into its GOT cell
        (list-do entry *external-symbols*
          (.u64 (+ +data-segment-address+
                   (<label>-paddress (<external-symbol>-got-label entry))))
          ;; r_info = (dynsym-index << 32) | glob-dat-type; emit the
          ;; halves so a 32-bit host never shifts by 32.
          (.u32 glob-dat-type)
          (.u32 (<external-symbol>-dynsym-index entry))
          (.u64 0)                ; r_addend
          (incr rela-count)))
      (label! '.rela.dyn-end)

      (emit-dynstr)
      (emit-dynsym)
      (emit-gnu-hash)

      ;; Dynamic Linking Metadata Table
      (label! '.dynamic)
      ;; Elf64_Dyn struct entries, which really are just (name, tag) tuples
      (when (pair? *external-symbols*)
        (.u64 elf/DT_NEEDED *libc-soname-offset*))
      (.u64 elf/DT_RELA		(laddress '.rela.dyn))
      (.u64 elf/DT_RELASZ	(* rela-count elf/sizeof-Elf64_Rela))
      (.u64 elf/DT_RELAENT	elf/sizeof-Elf64_Rela)
      ;; ld.so only fast-paths this many leading R_*_RELATIVE entries;
      ;; anything beyond must not be counted, or it asserts on GLOB_DAT
      (.u64 elf/DT_RELACOUNT	relative-count)
      (.u64 elf/DT_STRTAB	(laddress '.dynstr))
      (.u64 elf/DT_STRSZ	(- (laddress '.dynstr-end)
                                   (laddress '.dynstr)))
      (.u64 elf/DT_SYMTAB	(laddress '.dynsym))
      (.u64 elf/DT_SYMENT	elf/sizeof-Elf64_Sym)
      (.u64 elf/DT_GNU_HASH	(laddress 'gnu-hash))
      (.u64 elf/DT_NULL		0))
    (label! '.dynamic-end)))

;;;
;;; ET_REL c-obj: relocations applied by the static linker.
;;;
;;; All addresses in the sections are section-relative (the segments
;;; are assembled with a base of 0). Internal references are recorded
;;; against section symbols, external ones against UND symbols by
;;; name. The fixup holes were recorded by the assembler at emit time
;;; (see %record-relocation in single-pass.l).
;;;

;; Section indices of the c-obj's shdr table: the emission order in
;; %c-obj-emit-section-headers must match these. The STT_SECTION
;; symbols of compile-env's symtab prologue (elf-late.l) carry the
;; allocatable sections as st_shndx; the two sites must stay in sync.
(define +c-obj/.text-section-index+		1)
(define +c-obj/.rodata-section-index+		2)
(define +c-obj/.data-section-index+		3)
(define +c-obj/.bss-section-index+		4)
(define +c-obj/.heap-section-index+		5)
(define +c-obj/.rela-text-section-index+	6)
(define +c-obj/.rela-data-section-index+	7)
(define +c-obj/.rela-rodata-section-index+	8)
(define +c-obj/.rela-heap-section-index+	9)
(define +c-obj/.symtab-section-index+		10)
(define +c-obj/.strtab-section-index+		11)
(define +c-obj/.shstrtab-section-index+		12)

(define-function %c-obj-symbol-count ()
  (/ (segment-length '.symtab) +sym-size+))

;; TODO review and cleanup... this is not elegant...
(define-function %c-obj-section-index-of (segment)
  (cond
    ((= segment (get-segment 'code))	+c-obj/.text-section-index+)
    ((= segment (get-segment 'ro-data))	+c-obj/.rodata-section-index+)
    ((= segment (get-segment 'data))	+c-obj/.data-section-index+)
    ((= segment (get-segment 'bss))	+c-obj/.bss-section-index+)
    ((= segment (get-segment 'genesis))	+c-obj/.heap-section-index+)
    (else (error "relocation against an unexpected segment: "segment))))

;; The number of GLOBAL symbols in .symtab (the entry points and the
;; UND externals); .symtab's sh_info must point at the first of them.
(define *c-obj-n-global-symbols* 0)

;; Appends a GLOBAL UND Elf64_Sym for NAME, and returns its .symtab
;; index (0-based; the count *before* the append is the new symbol's
;; index).
(define-function %c-obj-emit-und-symbol (name kind)
  (let ((index (%c-obj-symbol-count)))
    (emit-symtab-entry (emit-strtab-entry name)
                       (+ (arithmetic-shift elf/STB_GLOBAL 4)
                          (case kind
                            (function	elf/STT_FUNC)
                            (object	elf/STT_OBJECT)
                            (notype	elf/STT_NOTYPE)
                            (else	(error "unexpected unresolved-symbol kind: "kind))))
                       0
                       elf/SHN_UNDEF
                       0
                       0)
    (incr *c-obj-n-global-symbols*)
    index))

;; Appends GLOBAL DEFINED Elf64_Sym entries for main and _start, so
;; that the C toolchain can find them (crt1.o and the linker's entry
;; point respectively).
(define-function c-obj/emit-defined-symbols names
  (list-do name names
    (awhen (%find-label (closure-code-label-desig name))
      (incr *c-obj-n-global-symbols*)
      (emit-symtab-entry (emit-strtab-entry (symbol->string name))
                         (+ (arithmetic-shift elf/STB_GLOBAL 4)
                            elf/STT_FUNC)
                         0
                         (%c-obj-section-index-of (<label>-segment it))
                         (<label>-laddress it)
                         0))))

;; Appends one GLOBAL UND symbol per distinct external (name, kind)
;; recorded in the fixup holes, and returns a list of
;; (name kind symtab-index) entries.
(define-function %c-obj-emit-und-symbols ()
  (let ((und-alist ()))
    (list-do entry (list-reverse (<assembler>-relocations *assembler*))
      (let ((target (third entry)))
        (when (is <unresolved-symbol> target)
          (let ((name	(<unresolved-symbol>-name target))
                (kind	(<unresolved-symbol>-kind target)))
            (unless (list-find-if (lambda (entry)
                                    (and (= name (first entry))
                                         (= kind (second entry))))
                                  und-alist)
              (set und-alist (cons (list name kind
                                         (%c-obj-emit-und-symbol name kind))
                                   und-alist)))))))
    und-alist))

;; Serializes the recorded fixup holes into per-section .rela.*
;; segments. UND-ALIST maps external names to their .symtab indices.
(define-function c-obj/serialize-relocations (arch und-alist)
  (create-segment 'rela-text)
  (create-segment 'rela-data)
  (create-segment 'rela-rodata)
  (create-segment 'rela-heap)
  (let ((code-segment		(get-segment 'code))
        (ro-data-segment	(get-segment 'ro-data))
        (data-segment		(get-segment 'data))
        (genesis-segment	(get-segment 'genesis)))
    (list-do entry (list-reverse (<assembler>-relocations *assembler*))
      (let* ((hole-segment	(first entry))
             (hole-paddress	(second entry))
             (target		(third entry))
             (offset		(car (cddddr entry)))
             (type		(car (cdr (cddddr entry))))
             (rela-segment	(cond
                                   ((= hole-segment code-segment)	'rela-text)
                                   ((= hole-segment data-segment)	'rela-data)
                                   ((= hole-segment ro-data-segment)	'rela-rodata)
                                   ((= hole-segment genesis-segment)	'rela-heap)
                                   (else	(error "relocation hole in an unexpected segment: "hole-segment))))
             (symbol-index
               (typecase target
                 (<unresolved-symbol>
                  (let ((entry (list-find-if
                                (lambda (entry)
                                  (and (= (<unresolved-symbol>-name target) (first entry))
                                       (= (<unresolved-symbol>-kind target) (second entry))))
                                und-alist)))
                    (or (and entry (third entry))
                        (error "UND symbol not found in the symbol table: "(<unresolved-symbol>-name target)))))
                 (<label>
                  (assert (<label>-laddress target)
                          "unresolved label in a relocation: "(<label>-%name target))
                  (%c-obj-section-index-of (<label>-segment target)))
                 (else	(error "unexpected relocation target: "target))))
             (addend
               ;; the addend convention differs by architecture: on
               ;; x86-64 the place (P in S + A - P) is the fixup FIELD
               ;; and the cpu adds RIP = P + size, so A must carry the
               ;; -size; on aarch64 P is the instruction itself, which
               ;; cancels out of S + A - P, leaving A = the target.
               ;; Against an UND symbol S carries the address, so the
               ;; addend only holds the RIP adjustment (and zero for
               ;; the aarch64 pc-relative forms).
               (typecase target
                 (<unresolved-symbol>
                  (case type
                    ((plt32 pc32)	-4)
                    ((adr-prel-lo21 jump26 call26 condbranch19 symbol32 symbol64) 0)
                    (else		(error "unexpected relocation type against an external: "type))))
                 (<label>
                  (case type
                    ((plt32 pc32)	(- (<label>-laddress target) 4))
                    ((adr-prel-lo21 jump26 call26 condbranch19)
                     (<label>-laddress target))
                    ;; a cell inside a section (the genesis) may carry
                    ;; a positional offset: the addend is the label's
                    ;; address plus that offset
                    ((abs32 abs64 symbol64)
                     (+ (<label>-laddress target) (or offset 0)))
                    (else		(error "unexpected relocation type: "type))))
                 (else		(error "unexpected relocation target: "target)))))
        (with-current-segment rela-segment
          (.cell hole-paddress)
          ;; Elf32_Rel packs r_info as (sym << 8 | type); Elf64_Rela as
          ;; (sym << 32 | type). Emit the Elf64 halves separately so a
          ;; 32-bit host never shifts by 32.
          (if (= +elf-class+ elf/ELFCLASS32)
              (.u32 (bitwise-or (arithmetic-shift symbol-index 8)
                                (arch-reloc-type arch type)))
            (.u32 (arch-reloc-type arch type))
            (.u32 symbol-index)))
        ;; Elf64_Rela carries the addend out of band; Elf32 is SHT_REL,
        ;; where the addend lives in the fixup field instead.
        (if (= +elf-class+ elf/ELFCLASS32)
            (with-current-segment hole-segment
              (with-segment-position-backup hole-segment
                (set (<segment>-paddress hole-segment) hole-paddress)
                (.cell addend)))
          (with-current-segment rela-segment
            (.cell addend)))))))

;; The finalization that runs after the code pass, before the ELF
;; writer: the standalone image resolves its entry point and external
;; trampolines and emits its dynamic linking tables; the c-obj
;; exports main/_start, creates the UND symbols, and serializes its
;; relocations.
(define-function finalize-relocatable-emission (-c- arch reloc-type glob-dat-type)
  (if (= "c-obj" elf-emission-type)
      (begin
        (set *c-obj-n-global-symbols* 0)
        (c-obj/emit-defined-symbols 'main '_start)
        (c-obj/serialize-relocations arch (%c-obj-emit-und-symbols)))
    ;; the entry point wrapper needs main's label, which the
    ;; definition loop just defined, and the exit GOT cell must
    ;; exist before the reloc table
    (emit-entry-point-wrapper -c-)
    (emit-deferred-external-trampolines -c-)
    (emit-relocation-tables reloc-type glob-dat-type)))

;; Pre-registers the section names in .shstrtab so that the file
;; layout computed afterwards sees its final size; returns an alist of
;; (name . shstrtab-offset) for the section header table.

;; TODO review this and adjacent stuff and probably replace with
;; something simpler
(define-function register-shstrtab-names (names)
  (let ((alist ()))
    (list-do name names
      (push alist (cons name (emit-shstrtab-entry name))))
    alist))

;;;
;;; ELF writers
;;;

;; The .shstrtab names double as the section inventory: the header
;; count is one NULL entry plus one per name, so the two cannot drift
;; apart. Keep the name list in sync with the emit-section-header
;; calls below (the assert at the end of the writer checks it).
(define +standalone/section-names+
  '(".text" ".rodata" ".data" ".bss" ".ldata.heap"
    ".dynamic" ".rela.dyn" ".dynstr"
    ".symtab" ".strtab" ".shstrtab"))

(define +standalone/n-section-headers+
    (+ 1 (list-length +standalone/section-names+)))

;;; Writes an ET_DYN standalone ELF executable. The section contents
;;; and the dynamic linking tables are emitted by
;;; emit-relocation-tables above.
(define-function write-elf-to-stream/standalone (stream arch)
  (.segment	'data)
  (.align	elf/page-size)

  (.segment	'ro-data)
  (label!	'elf-interpreter-start)
  (.asciiz	+ld.so-path+)
  (label!	'elf-interpreter-end)
  (.align	elf/page-size)

  ;; append the program header table to the text segment, so that
  ;; AT_PHDR (load bias + e_phoff) points into a mapped region.
  (with-current-segment 'code
    (.align	8)
    (label!	'phdr-table)

    ;; make space for the phdr table and .align it, so that the size
    ;; of the .text segment becomes final after this point.
    (let ((phdr-table-size	(* +n-program-headers+ elf/sizeof-Elf64_Phdr)))
      (with-segment-position-backup (current-segment)
        (.i8/times 0 phdr-table-size)
        (.align	elf/page-size))

      ;; The .shstrtab names are registered before the layout is
      ;; computed, so that its size is final.
      (let* ((shstrtab-alist	(register-shstrtab-names
                                 +standalone/section-names+))
             ;; TODO delme
             (name-offset		(lambda (name)
                                          (cdr (list-find-if (lambda (entry)
                                                               (= name (first entry)))
                                                             shstrtab-alist))))
             (text-end				(segment-length 'code))
             (ro-data-end	(+ text-end	(segment-length 'ro-data)))
             (data-end		(+ ro-data-end	(segment-length 'data)))
             (heap-end		(+ data-end	(segment-length 'genesis)))
             (size/ro-data	(segment-length 'ro-data))
             (size/.dynamic	(- (laddress '.dynamic-end)
                                   (laddress '.dynamic)))
             (symtab-offset	heap-end)
             (size/symtab	(segment-length '.symtab))
             (strtab-offset	(+ symtab-offset size/symtab))
             (size/strtab	(segment-length '.strtab))
             (shstrtab-offset	(+ strtab-offset size/strtab))
             (size/shstrtab	(segment-length '.shstrtab))
             (shdr-table-offset	(align 8 (+ shstrtab-offset size/shstrtab))))

        ;; The genesis LOAD is page-aligned in memory, and the loader
        ;; requires p_offset and p_vaddr to be congruent modulo the
        ;; page size. The data segment's page padding is what aligns
        ;; its end, and with it the genesis's file offset.
        (assert (= 0 (bitwise-and data-end (- elf/page-size 1))))

;;;
;;; Program headers (segment layout)
;;;
        ;; PT_PHDR
        (emit-program-header elf/PT_PHDR
                             (paddress 'phdr-table)
                             phdr-table-size phdr-table-size
                             elf/PF_R
                             8
                             (laddress 'phdr-table))

        (emit-base-phdrs)

        ;; mark the entire ro-data segment to become read-only after
        ;; relocation is finished. note that it's possible to mark only a
        ;; subset of it using this extra PT_GNU_RELRO program header.
        (emit-program-header elf/PT_GNU_RELRO text-end
                             size/ro-data size/ro-data
                             elf/PF_R
                             elf/page-size
                             (segment-base 'ro-data))

        ;; PT_INTERP segment (dynamic linker path)
        ;; NOTE: PT_INTERP doesn't add file content - it references existing .rodata content
        (let ((interp-size (- (laddress 'elf-interpreter-end)
                              (laddress 'elf-interpreter-start))))
          (emit-program-header elf/PT_INTERP
                               (+ text-end (paddress 'elf-interpreter-start))
                               interp-size interp-size
                               elf/PF_R
                               1
                               (laddress 'elf-interpreter-start)))

        (emit-program-header elf/PT_DYNAMIC
                             (+ text-end (paddress '.dynamic))
                             size/.dynamic size/.dynamic
                             elf/PF_R
                             8
                             (laddress '.dynamic))

        (.align	elf/page-size)

        ;; we rewind the write position of the segment to write the ELF
        ;; header. it's not elegant, but this is the last thing we do
        ;; with the segment before emitting it, so it's ok here.
        (set (current-paddress) 0)

        (emit-elf-header elf/ET_DYN arch
                         (closure-code-label '_start)
                         (paddress 'phdr-table)
                         +n-program-headers+
                         shdr-table-offset
                         +standalone/n-section-headers+
                         +.shstrtab-section-index+)

;;;
;;; Section header table at the end of the file. This is fragile for
;;; reordering, must be in sync with the +.*-section-index+ constants.
;;;
        (create-segment 'shdr-table)
        (.segment 'shdr-table)
        (.base 0)

        ;; section #0 must be NULL
        (emit-section-header 0 0 0 0 0 0 0 0 0 0)

        ;; section #1 (+.text-section-index+): .text; covers the whole
        ;; text LOAD
        (emit-section-header (name-offset ".text")
                             elf/SHT_PROGBITS
                             (+ elf/SHF_ALLOC elf/SHF_EXECINSTR)
                             +code-segment-address+
                             0
                             text-end
                             0 0 16 0)

        ;; section #2 (+.rodata-section-index+)
        (emit-section-header (name-offset ".rodata")
                             elf/SHT_PROGBITS
                             elf/SHF_ALLOC
                             +ro-data-segment-address+
                             text-end
                             size/ro-data
                             0 0 16 0)

        ;; section #3 (+.data-section-index+)
        (emit-section-header (name-offset ".data")
                             elf/SHT_PROGBITS
                             (+ elf/SHF_ALLOC elf/SHF_WRITE)
                             +data-segment-address+
                             ro-data-end
                             (segment-length 'data)
                             0 0 16 0)

        ;; section #4 (+.bss-section-index+)
        (emit-section-header (name-offset ".bss")
                             elf/SHT_NOBITS
                             (+ elf/SHF_ALLOC elf/SHF_WRITE)
                             +bss-segment-address+
                             0
                             (bss-size)
                             0 0 16 0)

        ;; section #5 (+.ldata.heap-section-index+): .ldata.heap
        (emit-section-header (name-offset ".ldata.heap")
                             elf/SHT_PROGBITS
                             (+ elf/SHF_ALLOC elf/SHF_WRITE)
                             +genesis-segment-address+
                             data-end
                             (segment-length 'genesis)
                             0 0 16 0)

        ;; section #6 (+.dynamic-section-index+): .dynamic
        (emit-section-header (name-offset ".dynamic")
                             elf/SHT_DYNAMIC
                             (+ elf/SHF_ALLOC elf/SHF_WRITE)
                             (laddress '.dynamic)
                             (+ text-end (paddress '.dynamic))
                             size/.dynamic
                             +.dynstr-section-index+
                             0 8 elf/sizeof-Elf64_Dyn)

        ;; section #7 (+.rela.dyn-section-index+): .rela.dyn
        (emit-section-header (name-offset ".rela.dyn")
                             elf/SHT_RELA
                             (+ elf/SHF_ALLOC elf/SHF_WRITE)
                             (laddress '.rela.dyn)
                             (+ text-end (paddress '.rela.dyn))
                             (- (laddress '.rela.dyn-end)
                                (laddress '.rela.dyn))
                             0 0 8 elf/sizeof-Elf64_Rela)

        ;; section #8 (+.dynstr-section-index+): .dynstr
        (emit-section-header (name-offset ".dynstr")
                             elf/SHT_STRTAB 0 0
                             (+ text-end (paddress '.dynstr))
                             (- (laddress '.dynstr-end)
                                (laddress '.dynstr))
                             0 0 1 0)

        ;; section #9 (+.symtab-section-index+): .symtab
        (emit-section-header (name-offset ".symtab")
                             elf/SHT_SYMTAB
                             0 0
                             symtab-offset
                             size/symtab
                             +.strtab-section-index+
                             (/ size/symtab elf/sizeof-Elf64_Sym)
                             8
                             elf/sizeof-Elf64_Sym)

        ;; section #10 (+.strtab-section-index+): .strtab
        (emit-section-header (name-offset ".strtab")
                             elf/SHT_STRTAB 0 0
                             strtab-offset
                             size/strtab 0 0 1 0)

        ;; section #11 (+.shstrtab-section-index+): .shstrtab
        (emit-section-header (name-offset ".shstrtab")
                             elf/SHT_STRTAB 0 0
                             shstrtab-offset
                             size/shstrtab
                             0 0 1 0)

        (assert (= (segment-length 'shdr-table)
                   (* +standalone/n-section-headers+ +shdr-size+))
                "the section header table does not match +standalone/section-names+")

        ;; pad .shstrtab so the section header table lands at its aligned
        ;; file offset; the write loop then runs back to back
        (with-current-segment '.shstrtab
          (times-do (- shdr-table-offset (+ shstrtab-offset size/shstrtab))
            (.u8 0)))

        ;; we can start writing the file. note that the order must be in
        ;; sync with the headers above.
        (list-do name '(code ro-data data genesis) ; bss segment needs no storage
          (write-segment-to-stream name stream))
        (list-do name '(.symtab .strtab .shstrtab shdr-table)
          (write-segment-to-stream name stream))))))

;;;
;;; ET_REL c-obj object file. The section contents were assembled with
;;; a base of 0, i.e. all laddresses are section-relative offsets.
;;;

(define +c-obj/sizeof-Elf64_Rela+	24)

;; The file layout in write order: (segment-name file-alignment).
;; .bss is NOBITS and carries no file content. The section header
;; table goes last.
(define +c-obj/section-layout+
  '((code		16)
    (ro-data		16)
    (data		16)
    (genesis		16)
    (rela-text		8)
    (rela-data		8)
    (rela-rodata	8)
    (rela-heap		8)
    (.symtab		8)
    (.strtab		1)
    (.shstrtab		1)))

;; The .shstrtab names double as the section inventory: the header
;; count is one NULL entry plus one per name, so the two cannot drift
;; apart. Keep the name list in sync with the emit-section-header
;; calls in %c-obj-emit-section-headers (the assert in
;; write-elf-to-stream/c-obj checks it). The section indices above
;; must follow the same order.
;; The heap is named .bss.heap so that the default linker script's .bss
;; rule puts it into the .bss output section, right after our own .bss
;; input, where read-only-space-end is emitted. The heap image therefore
;; follows the image's read-only part, and runtime heap growth follows
;; it. The x86-64 large-data sections are not available everywhere:
;; aarch64's script has no .ldata output section, and would orphan the
;; heap next to .data, i.e. before .bss.
;; The section content is emitted from the assembler's genesis segment.
(define +c-obj/section-names+
  '(".text" ".rodata" ".data" ".bss" ".bss.heap"
    ".rela.text" ".rela.data" ".rela.rodata" ".rela.heap"
    ".symtab" ".strtab" ".shstrtab"))

(define +c-obj/n-section-headers+
    (+ 1 (list-length +c-obj/section-names+)))

(define +c-obj/shdr-table-size+
    (* +c-obj/n-section-headers+ +shdr-size+))

(define-function %c-obj-layout-entry (layout name)
  (list-find-if (lambda (entry)
                  (= name (first entry)))
                layout))

;; Appends zero bytes to the segments so that each section's content
;; starts exactly at its layout offset; the write loop can then write
;; the segments back to back with no padding. The initial gap (between
;; the ELF header and the first section, when the header is smaller
;; than the first section's alignment, e.g. Elf32) is padded into the
;; elf-prefix, so the code segment's own content is not shifted.
(define-function %c-obj-align-segments (layout)
  (let ((cursor +ehdr-size+)
        (previous 'elf-prefix))
    (list-do entry layout
      (let* ((name	(first entry))
             (offset	(second entry))
             (gap	(- offset cursor)))
        (when (< 0 gap)
          (with-current-segment previous
            (times-do gap
              (.u8 0))))
        (set previous name)
        (set cursor (+ offset (third entry)))))))

(define-function %c-obj-layout ()
  (let ((shstrtab-alist	(register-shstrtab-names +c-obj/section-names+))
        (layout		())
        (pos		+ehdr-size+))
    (list-do entry +c-obj/section-layout+
      (let* ((name	  (first entry))
             (alignment   (second entry))
             (size	  (segment-length name)))
        (set pos (align alignment pos))
        (push layout (list name pos size))
        (incr pos size)))
    ;; the shdr table goes last: push it as the final write-order entry
    (set pos (align 8 pos))
    (push layout (list 'shdr-table pos +c-obj/shdr-table-size+))
    (list (list-reverse! layout) shstrtab-alist)))

(define-function %c-obj-emit-section-headers (layout shstrtab-alist)
  ;; emits the section header table into the shdr-table segment; the
  ;; layout carries each section's file offset and size, and the
  ;; alist the .shstrtab offsets (the names were registered BEFORE
  ;; the layout was computed, so the table size is final)
  (create-segment 'shdr-table)
  (.segment 'shdr-table)
  (.base 0)

  (let ((name-offset (lambda (name)
                       (cdr (list-find-if (lambda (entry)
                                            (= name (first entry)))
                                          shstrtab-alist)))))
    (emit-section-header 0 0 0 0 0 0 0 0 0 0) ; section #0: NULL

    (emit-section-header (name-offset ".text")
                         elf/SHT_PROGBITS
                         (+ elf/SHF_ALLOC elf/SHF_EXECINSTR)
                         0 (second (%c-obj-layout-entry layout 'code)) (third (%c-obj-layout-entry layout 'code))
                         0 0 16 0)
    (emit-section-header (name-offset ".rodata")
                         elf/SHT_PROGBITS
                         elf/SHF_ALLOC
                         0 (second (%c-obj-layout-entry layout 'ro-data)) (third (%c-obj-layout-entry layout 'ro-data))
                         0 0 16 0)
    (emit-section-header (name-offset ".data")
                         elf/SHT_PROGBITS
                         (+ elf/SHF_ALLOC elf/SHF_WRITE)
                         0 (second (%c-obj-layout-entry layout 'data)) (third (%c-obj-layout-entry layout 'data))
                         0 0 16 0)
    (emit-section-header (name-offset ".bss")
                         elf/SHT_NOBITS
                         (+ elf/SHF_ALLOC elf/SHF_WRITE)
                         0 (second (%c-obj-layout-entry layout 'data)) (segment-length 'bss)
                         0 0 16 0)
    (emit-section-header (name-offset ".bss.heap")
                         elf/SHT_PROGBITS
                         (+ elf/SHF_ALLOC elf/SHF_WRITE)
                         0 (second (%c-obj-layout-entry layout 'genesis)) (third (%c-obj-layout-entry layout 'genesis))
                         0 0 16 0)
    (emit-section-header (name-offset ".rela.text")
                         +rel-section-type+
                         elf/SHF_INFO_LINK
                         0 (second (%c-obj-layout-entry layout 'rela-text)) (third (%c-obj-layout-entry layout 'rela-text))
                         +c-obj/.symtab-section-index+
                         +c-obj/.text-section-index+
                         8 +rel-size+)
    (emit-section-header (name-offset ".rela.data")
                         +rel-section-type+
                         elf/SHF_INFO_LINK
                         0 (second (%c-obj-layout-entry layout 'rela-data)) (third (%c-obj-layout-entry layout 'rela-data))
                         +c-obj/.symtab-section-index+
                         +c-obj/.data-section-index+
                         8 +rel-size+)
    (emit-section-header (name-offset ".rela.rodata")
                         +rel-section-type+
                         elf/SHF_INFO_LINK
                         0 (second (%c-obj-layout-entry layout 'rela-rodata)) (third (%c-obj-layout-entry layout 'rela-rodata))
                         +c-obj/.symtab-section-index+
                         +c-obj/.rodata-section-index+
                         8 +rel-size+)
    (emit-section-header (name-offset ".rela.heap")
                         +rel-section-type+
                         elf/SHF_INFO_LINK
                         0 (second (%c-obj-layout-entry layout 'rela-heap)) (third (%c-obj-layout-entry layout 'rela-heap))
                         +c-obj/.symtab-section-index+
                         +c-obj/.heap-section-index+
                         8 +rel-size+)
    (emit-section-header (name-offset ".symtab")
                         elf/SHT_SYMTAB
                         0 0
                         (second (%c-obj-layout-entry layout '.symtab)) (third (%c-obj-layout-entry layout '.symtab))
                         +c-obj/.strtab-section-index+
                         ;; sh_info: the index of the first GLOBAL symbol
                         (- (/ (segment-length '.symtab)
                               +sym-size+)
                            *c-obj-n-global-symbols*)
                         8 +sym-size+)
    (emit-section-header (name-offset ".strtab")
                         elf/SHT_STRTAB 0 0
                         (second (%c-obj-layout-entry layout '.strtab)) (third (%c-obj-layout-entry layout '.strtab))
                         0 0 1 0)
    (emit-section-header (name-offset ".shstrtab")
                         elf/SHT_STRTAB 0 0
                         (second (%c-obj-layout-entry layout '.shstrtab)) (third (%c-obj-layout-entry layout '.shstrtab))
                         0 0 1 0)))

(define-function write-elf-to-stream/c-obj (stream arch)
  ;; the layout is computed first (all section contents are final at
  ;; this point), so the ELF header can use plain numbers instead of
  ;; label fixups
  (let* ((layout-and-alist (%c-obj-layout))
         (layout (first layout-and-alist))
         (shstrtab-alist (second layout-and-alist))
         (file-position +ehdr-size+))
    (%c-obj-emit-section-headers layout shstrtab-alist)

    (assert (= (segment-length 'shdr-table) +c-obj/shdr-table-size+)
            "the section header table does not match +c-obj/section-names+")

    (create-segment 'elf-prefix)
    (.segment 'elf-prefix)
    (.base 0)

    (emit-elf-header elf/ET_REL arch
                     0
                     0 0
                     (second (%c-obj-layout-entry layout 'shdr-table))
                     +c-obj/n-section-headers+
                     +c-obj/.shstrtab-section-index+)

    (assert (= (segment-length 'elf-prefix) +ehdr-size+))

    ;; pad the elf-prefix up to the first section's offset, and each
    ;; section up to the next one's
    (%c-obj-align-segments layout)

    ;; write the file; the layout carries the padded file offsets
    (write-segment-to-stream 'elf-prefix stream)
    (list-do entry layout
      (let* ((name	(first entry))
             (offset	(second entry))
             (size	(third entry)))
        ;; empty sections (e.g. .rela.* with no relocations) carry no
        ;; file content; writing their zero-length buffer would crash
        (unless (= 0 size)
          (write-segment-to-stream name stream))
        (incr file-position size)))))

(define-function write-elf-to-stream/relocatable (stream arch)
  (if (= "c-obj" elf-emission-type)
      (write-elf-to-stream/c-obj stream arch)
    (write-elf-to-stream/standalone stream arch)))
