# Silica compiler findings from the SOMA work

What building SOMA (Homa in Silica) and the `x86_64-pc_uefi` target in the silica-for-homa fork turned up
about the compiler, its runtime and its tools, 2026-12-15 to 2026-12-16. SOMA:
[yenrab/SOMA](https://github.com/yenrab/SOMA). Each entry says what was seen,
where, and what was done about it. "Fixed" means fixed in the fork (on `main`, merged from `x86_64-pc_uefi-target-sheet`).

## Defects

### 1. An imported function's parameters come back in another order (type checker)

- **Seen:** the new `:device` check reads a child behaviour's first parameter, its message type, and
  requires `:recover` in it. For a behaviour defined in another module (`device_virtio_net@worker`), the
  declaration found in the checker's world had the *state* type as its first parameter. The behaviour
  is `fn worker(msg: :recover | (:send, string) | :poll, st: {...})`, and the `.iface` file lists
  `(:recover | ... ,{ready : boolean , ...})` in the right order. So the reordering happens where an
  interface is read back into a declaration.
- **Effect:** any check that reads a parameter of an imported function by position can read the wrong
  one.
- **Done:** worked around in the `:device` check, which now looks at every parameter type
  (`param_types_joined`, fork `b121893c79`). The reordering itself is not found or fixed.

### 2. `which_children` faults on hosted Linux

- **Seen:** a list fault on hosted Linux in the supervisor `which_children` path, during the early
  supervisor work.
- **Done:** not investigated further.

### 3. File I/O does not link with the installed compiler 999887

- **Seen:** programs using the file prims fail to link with the installed `silica` 999887 on the Mac.
- **Done:** avoided; SOMA uses no file I/O. On `x86_64-pc_uefi` the file prims are refused at compile
  time on purpose (the target has no file system).

### 4. `target_ended*` timer trials do not match their `.scout` on hosted Linux

- **Seen:** the `timers_addition` trials whose names start `target_ended` gave output different from
  their goldens on hosted Linux x86-64.
- **Done:** recorded only.

### 5. `timer_ref_equality_and_storage` is intermittent on two cores

- **Seen:** on the raw target, two actors' lines sometimes interleave
  (`cancel from message field 2: cancel from state: :cancelled:cancelled`). A race in the trial's own
  output, not in the timers.
- **Done:** recorded; it fails about one run in several.

## Language and runtime behaviour that cost time

### 6. A cast by name ends the sender when the name is not held

- `cast_registered`, `cast_device_registered` and `cast_dangerous_registered` raise `actor_not_found`
  when no live actor holds the name (spec §16.1.2), and there is no `whereis` to check first
  (`register`, `whereis` and `unregister` are not implemented, §20.3.1). A plain `cast` to an ended
  reference returns `false`.
- **Effect:** an actor that casts by name to a supervised child that is restarting dies with
  `(:explicit, :actor_not_found)`. SOMA's virtio-net frontend did, when its device worker was killed.
- **Done in SOMA:** the worker hands the frontend its own reference after each start, and the frontend
  casts through that. A `whereis`, or a registered cast that returns `false`, would make the by-name
  form usable across restarts.

### 7. A `:device` child is handed out as an ordinary `actor_ref`

- A supervisor's `get_child` reply gives every child as `actor_ref`, `:device` children included, and a
  device worker's `self()` is an `actor_ref`. The device spec makes `device_actor_ref` a separate type
  that ordinary `cast` must not accept (§1, §11).
- **Effect:** a plain `cast` reaches a device worker through these references, which is how SOMA's
  frontend reaches its worker. It works, but it goes around the typed boundary the spec intends.
- **Done:** recorded.

### 8. One long dispatch holds up every actor on its carrier

- Scheduling is cooperative: an actor's dispatch is not preempted, and other actors on the same carrier
  wait for it to finish.
- **Effect:** in SOMA, an application building a 100 KB request body (9 ms, see 9) stopped the Homa node
  on its carrier from answering Linux's NEED_ACK packets for 9 ms.
- **Done:** the slow code was fixed (9). This is a design property, not a defect, but it makes a slow
  function anywhere into latency everywhere on its carrier.

### 9. Linear-looking byte-string code is quadratic or worse

- `homa_bytes@zeros(n)` built a list of `n` integers through `n` nested calls, then turned it into a
  string. A frame copy grew a string 4 bytes at a time by `concat`.
- **Done in SOMA:** `zeros` doubles, and the frame copy joins a list of words once (SOMA `43c49b9`).
  Silica has no string builder or byte-buffer append in the language surface. Strings are the only byte
  container that can travel in a message (`buf` cannot, §12.1.6), so code that builds packets meets this
  everywhere.

### 10. Rules the compiler enforces that surprised

- `kill_abnormal` may be called only in an actor behaviour function itself, not in a helper the
  behaviour calls (E2091).
- `cast_device_registered` needs the registry name as a literal atom, not a function returning
  `:device_...` (E2233).
- A program that uses a `device_*` module must itself be named `device_*` (§3.1, E2230). SOMA's raw-VM
  test programs were renamed for it.
- `peek(...) impl RegisterN {}` cannot be passed as an argument; it must be bound first (E2211).
- `band` and `bor` need unsigned operands of the same type (E2003); `to_uint*`/`to_int*` take a name,
  not an expression.
- `rec`, `bytes`, `send` and `link` are reserved names.
- The FailureReporter must be registered before the first actor is spawned.

### 11. Every dispatch copies the actor's whole state

- **Measured** (hosted Linux x86-64, fork compiler, an actor whose state holds an N-byte string handling
  2,000 messages that return the same string): 2.4 µs per message with N = 0, 7.2 µs with 10 KB, 58 µs with
  100 KB. About 0.56 ns per byte of state, on every dispatch, whether or not the state changed.
- **Effect:** SOMA's Homa node keeps each message it is sending or receiving in its state, so every packet,
  credit and grant it handles costs time in proportion to the message bytes it holds: quadratic per message.
  Round trips against Linux Homa fit T(n) = 0.35 ms per KB + 0.004 ms per KB²: at 100 KB, about 40 ms of the
  76 ms minimum is this copying.
- **Done in SOMA** (`d9804b5`): the node is now a conduit. It hands each received packet's bytes to the
  application as they arrive and keeps none, as the Linux implementation does; `homa_collect` reassembles
  for an application that wants whole messages. A sender still holds its outgoing message until the peer
  is done with it (Homa resends from it), and an application that keeps a whole message pays the copy on
  its own messages.
- **Not changed, by decision:** the runtime's state copying. Keeping the parts of a returned state that
  already live in the state area, instead of copying them again, would remove the quadratic term.
- **Still open:** after the conduit change, receiving a 100 KB response costs about 470 µs per packet,
  far more than copying the node's state accounts for (about 58 µs per message at 100 KB). Where that time
  goes (the driver, the frontend, the node's decoding and grant scheduling, the application) is not
  measured yet.

### 12. Device memory can only be moved a word at a time

- `peek` and `poke` take a register name from a static description, so a driver moving a frame through a
  DMA buffer maps and accesses it one 32-bit word at a time (375 calls for 1,500 bytes). Measured in the raw
  VM: 19 µs to write and 18 µs to read a 1,500-byte frame with the DMA area write-back; 40 µs and 82 µs with it
  uncacheable, as the pack maps it today. There is no indexed register or block copy for device memory.
- **Pack side, done:** the DMA area is now write-back (fork `a848a96d88`); x86 PCI DMA is cache-coherent. A
  frame now takes 18.5 µs to write and 18.3 µs to read, word by word.

## Tooling

### 13. The trial harness repoints `binaries/silica-compiler`

- On the Linux host, a `make integrate` run changed the symlink `binaries/silica-compiler` from the
  committed `silica-999885-macos-applesilicon` to `silica-999918-linux-x86_64`, in the working tree. It
  is left uncommitted.

### 14. A 1000-entry `init` child list compiles slowly

- Seen while writing supervisor trials. Not measured further.

### 15. `lowering_cleanup/` is dead code

- `compiler/src/lowering_cleanup` is not reached from the build. Recorded only.

## Bugs in the raw pack, found by the trials and fixed

Running six suites on `x86_64-pc_uefi` through `make integrate` (supervisors, supervisor exit reports, actor
registration, actors, actor-end memory, timers: 580 trials) gave 7 failures. None was in the compiler; all were
in the pack written for this target, and all are fixed (fork `c8bc7876c3`); the six suites now pass 580/580.

- **The AVX state was never enabled.** The compiler widens and narrows `float16` with the F16C instructions
  `vcvtph2ps` and `vcvtps2ph`, which are VEX-encoded and raise #UD unless CR4.OSXSAVE and XCR0.AVX are set.
  Three float trials faulted.
- **The program could end in the middle of a write.** The runtime ends through the C library's `exit` and
  `_exit`, which bypassed the pack's lock, so a FailureReporter's report was cut mid-line, and one trial hung.
- **`atexit` was a stub.** The runtime registers `silica_rt_report_drain_at_exit` there, to wait for reports
  in flight and print the ones pending; it never ran, so a program ending on a failure lost its report.
- **The trial runner reordered output.** It read standard output and standard error as two streams. Both
  now share one QEMU console, in the order the program wrote them.

## What the fork added, for reference

All of it is on the fork's `main` since the merge of `x86_64-pc_uefi-target-sheet` (`62c3875cc7`).

| Commit | What |
|--------|------|
| `b121893c79` | `:device` supervisor child flavor: `:recover` on every start, device windows released at actor end |
| `42c12650f6` | Device spec §10: a raw x86-64 application may poke, a hosted one may not |
| `d67bba88f2` | Raw runtime: idle cores halt; `poll`, `select` and `usleep` sleep instead of spinning |
| `cbbf21befc` | Raw runtime: device interrupts (MSI-X), delivered to the owning worker as `:irq` (device spec §9) |
| `41ae7867a8` | Slot 16: `x86_64-pc_uefi` as a trial target of `make integrate`, in QEMU/KVM |
| `c8bc7876c3` | Raw pack fixes: AVX state, a whole exit, `atexit`; the trial runner's single console |
| `a848a96d88` | Raw pack: the DMA area is write-back memory, not uncacheable |
| `62c3875cc7` | Merge of `x86_64-pc_uefi-target-sheet` into `main` |
| `2650f0e2fb` | Specification §15.4.13.2: an example `:device` child spec, and where it is built |
| `85ba6154eb` and later | README: the notice that this fork carries changes for SOMA |

Not yet done for the other targets: the `:device` flavor's runtime (`:recover`, the device registry),
window release and `:irq` delivery exist only on `linux_x86_64` (`:recover` and the registry) and
`x86_64-pc_uefi` (all three). The ESP32-S3, STM32, macOS and Linux AArch64 emitters treat `:device` as
`:plain`.
