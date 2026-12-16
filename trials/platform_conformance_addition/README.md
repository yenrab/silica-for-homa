# platform_conformance_addition

The gate trials of a platform pack, one or more per slot of
`compiler/design_documents/target_platform_packs_design.md` (Appendix A). A slot is done when its
trials pass on the pack's target, in its emulator first. Each trial is a `<stem>.silica` program and a
`<stem>.scout` file: the program's console output, then its exit status on a line of its own.

| Slot | Trial | Checks |
| ---: | --- | --- |
| 2 | `main_returns_zero` | `main` returns 0 and the exit status is seen |
| 3 | `print_hello` | one line on the console, then the exit status |

Running them on `x86_64-pc_uefi` (QEMU q35, OVMF, KVM):

```bash
compiler/src/emitter/x86_64-pc_uefi/board/tools/run_trial.sh trials/platform_conformance_addition/print_hello.silica
```

The suite joins `make integrate` through `trials/targets/x86_64-pc_uefi.conf` at slot 16.
