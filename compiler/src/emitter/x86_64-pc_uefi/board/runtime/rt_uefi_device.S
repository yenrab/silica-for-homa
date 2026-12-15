// rt_uefi_device.S: the device windows of a PC, found at start (slot 12; target sheet "Devices (raw)";
// target_platform_packs_design.md §9: "windows found at run time"), and the run-time check of map_device.
//
// silica_plat_devices_init, at start after the page tables and before the other cores:
//   - the PCIe configuration space (ECAM) from the ACPI MCFG table's first allocation (segment 0);
//   - every function on the buses it covers: vendor/device, class, and the memory BARs of a type 0 header,
//     each sized (the standard all-ones write, with memory decode off meanwhile) and turned into a window;
//     memory decode is then on for a function with a memory BAR; bus mastering is left to its driver;
//   - every window mapped strong uncacheable (silica_plat_map_uncached);
//   - the DMA area: DMA_SIZE bytes from the page allocator, mapped strong uncacheable, a window, that drivers
//     use for the rings and buffers a device reads and writes (identity mapped: its address is the bus address);
//   - the descriptor page, at DESC (a window too), that Silica code reads with peek to find its device.
//
// The descriptor page (every field a uint32, little-endian, for 32-bit peek):
//     0 magic "SDEV" (0x56454453)       4 version (2)
//     8 ECAM base, low 32 bits         12 ECAM base, high 32 bits (0 and 0: no MCFG)
//    16 first bus                       20 last bus
//    24 functions recorded (at most MAX_FN)
//    28 DMA area base, low 32 bits     32 DMA area base, high 32 bits      36 DMA area size (0: none)
//    64 + 64 * i: function i:
//         0 bus << 8 | device << 3 | function     4 vendor id | device id << 16
//         8 class register (revision | prog-if << 8 | subclass << 16 | class << 24)
//        12 header type
//        16 + 8 * b: BAR b's memory base, low then high 32 bits (0 for an I/O BAR, an unset BAR, or the upper
//                    half of a 64-bit BAR); the window is the BAR's size from that base
// A function's configuration space is the window ECAM base + (bus << 20 | device << 15 | function << 12).
//
// silica_rt_map_device_check(rdi = base, rsi = size) -> rdi = base: the emitter's call for every map_device
// (prims_device.silica). Returns when [base, base + size) lies inside one window that the running actor may
// map; otherwise reports "[silica] abort: illegal device map" (outside every window) or "[silica] abort:
// device window held by another actor" on standard error and ends the program with status 71, as the boards'
// rt_device.S does. Changes only rdi, rax and the flags.
//
// Ownership (device spec §5.1, one live mapping per window): every window but the descriptor page (shared,
// read only) has an owner, the actor (its ACB, silica_rt_tls_current_actor_get) that first mapped inside it.
// The owner may map inside it again, as often as it likes; any other actor may not while the owner lives.
// silica_plat_actor_ended(acb), called by the runtime when an actor ends (silica_rt_actor_final_release),
// gives its windows back, so a restarted device worker (a supervisor's :device child) maps them again.
// The PCIe configuration space is one window per function found (4 KiB each), so two drivers own their own
// functions; the DMA area is one window, owned by the first driver that maps it.
//
// Facts (PCI Firmware spec 3.3 §4.1.2 MCFG: allocations from offset 44, 16 bytes each { base u64, segment
// u16 @8, first bus u8 @10, last bus u8 @11 }; PCI Local Bus 3.0 §6.1, §6.2.5: vendor @0 (0xFFFF absent),
// command @4 (bit 1 memory space), class @8, header type @0x0E (bit 7 multi-function), BARs @0x10..0x24,
// bit 0 I/O, bits 2:1 type (2 = 64-bit); to check against the specs, checked against QEMU q35 at run time).

    .intel_syntax noprefix

    .set DESC, 0x7000                                 // below the start trampoline (0x8000), never allocated
    .set DESC_SIZE, 4096
    .set ROWS, 64                                     // the first function's row
    .set MAX_FN, 63                                   // 64 + 64 * 63 = 4096 bytes
    .set MAX_WINDOWS, 2 + MAX_FN * 7
    .set DMA_SIZE, 0x200000

    .section .text.silica_plat, "ax", @progbits

// add_window(rdi = base, rsi = size, edx = 1 shared / 0 owned): one row of the window table (32 bytes: base,
// size, owner ACB or 0, shared), mapped uncacheable. Full table: ignored.
    .set W_BASE, 0
    .set W_SIZE, 8
    .set W_OWNER, 16
    .set W_SHARED, 24
    .type add_window, @function
add_window:
    mov rax, QWORD PTR [rip + window_count]
    cmp rax, MAX_WINDOWS
    jae 1f
    lea rcx, [rip + windows]
    shl rax, 5
    mov QWORD PTR [rcx + rax + W_BASE], rdi
    mov QWORD PTR [rcx + rax + W_SIZE], rsi
    mov QWORD PTR [rcx + rax + W_OWNER], 0
    mov QWORD PTR [rcx + rax + W_SHARED], rdx
    inc QWORD PTR [rip + window_count]
    jmp silica_plat_map_uncached
1:
    ret
    .size add_window, . - add_window

// silica_plat_devices_init: see above.
    .globl silica_plat_devices_init
    .type silica_plat_devices_init, @function
silica_plat_devices_init:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    // the descriptor page: cleared, marked, a window
    mov edi, DESC
    xor eax, eax
    mov ecx, DESC_SIZE / 8
    rep stosq
    mov DWORD PTR [DESC], 0x56454453
    mov DWORD PTR [DESC + 4], 2
    mov edi, DESC
    mov esi, DESC_SIZE
    mov edx, 1                                        // shared: every driver reads it
    call add_window
    // the DMA area
    mov edi, DMA_SIZE
    call silica_plat_page_alloc
    test rax, rax
    jz 1f
    mov DWORD PTR [DESC + 28], eax
    mov rcx, rax
    shr rcx, 32
    mov DWORD PTR [DESC + 32], ecx
    mov DWORD PTR [DESC + 36], DMA_SIZE
    mov rdi, rax
    xor esi, esi
    mov ecx, DMA_SIZE / 8
    push rdi
    mov rdi, rax
    xor eax, eax
    rep stosq
    pop rdi
    mov esi, DMA_SIZE
    xor edx, edx
    call add_window
1:
    // the ECAM
    mov edi, 0x4746434D                              // "MCFG"
    call silica_plat_acpi_table
    test rax, rax
    jz 90f
    cmp DWORD PTR [rax + 4], 44 + 16                  // at least one allocation
    jb 90f
    mov rbp, QWORD PTR [rax + 44]                     // the ECAM base
    movzx r12d, BYTE PTR [rax + 44 + 10]              // the first bus
    movzx r13d, BYTE PTR [rax + 44 + 11]              // the last bus
    mov DWORD PTR [DESC + 8], ebp
    mov rcx, rbp
    shr rcx, 32
    mov DWORD PTR [DESC + 12], ecx
    mov DWORD PTR [DESC + 16], r12d
    mov DWORD PTR [DESC + 20], r13d
    mov rdi, r12
    shl rdi, 20
    add rdi, rbp
    lea rsi, [r13 + 1]
    sub rsi, r12
    shl rsi, 20
    call silica_plat_map_uncached                     // the windows are per function (record_function)
    // every bus, device and function: r12 the bus, r14 device << 3 | function
    mov rax, r12
    shl rax, 20
    add rbp, rax                                      // rbp: the first bus's configuration space
    sub r13, r12                                      // r13: the buses after the first
    xor r12d, r12d                                    // r12: the bus, counted from the first
10:
    xor r14d, r14d
11:
    mov rbx, r12
    shl rbx, 20
    mov rax, r14
    shl rax, 12
    add rbx, rax
    add rbx, rbp                                      // rbx: this function's configuration space
    cmp WORD PTR [rbx], 0xFFFF
    je 15f
    call record_function
    // function 0 of a single-function device: skip functions 1..7
    test r14d, 7
    jnz 16f
    test BYTE PTR [rbx + 0x0E], 0x80
    jnz 16f
    add r14d, 8
    jmp 17f
15:
    // absent: function 0 absent means the device is
    test r14d, 7
    jnz 16f
    add r14d, 8
    jmp 17f
16:
    inc r14d
17:
    cmp r14d, 256
    jb 11b
    inc r12
    cmp r12, r13
    jbe 10b
90:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
    .size silica_plat_devices_init, . - silica_plat_devices_init

// record_function(rbx = its configuration space, r12 = bus from the first, r14 = device << 3 | function,
// the first bus at [DESC + 16]): a row in the descriptor and the windows of its memory BARs.
// Uses r15 and rax, rcx, rdx, rsi, rdi, r8-r11.
    .type record_function, @function
record_function:
    mov eax, DWORD PTR [DESC + 24]
    cmp eax, MAX_FN
    jae 9f
    inc DWORD PTR [DESC + 24]
    shl eax, 6
    lea r15, [rax + DESC + ROWS]                      // its row
    mov eax, DWORD PTR [DESC + 16]
    add eax, r12d
    shl eax, 8
    or eax, r14d
    mov DWORD PTR [r15], eax
    mov eax, DWORD PTR [rbx]
    mov DWORD PTR [r15 + 4], eax
    mov eax, DWORD PTR [rbx + 8]
    mov DWORD PTR [r15 + 8], eax
    // its configuration space: a window of its own
    mov rdi, rbx
    mov esi, 4096
    xor edx, edx
    sub rsp, 8
    call add_window
    add rsp, 8
    movzx eax, BYTE PTR [rbx + 0x0E]
    mov DWORD PTR [r15 + 12], eax
    and eax, 0x7F
    jnz 9f                                            // BARs only for a type 0 header
    // memory decode off while the BARs are sized
    movzx r11d, WORD PTR [rbx + 4]                    // the command register
    mov eax, r11d
    and eax, ~3
    mov WORD PTR [rbx + 4], ax
    xor r10d, r10d                                    // r10: a memory BAR was found
    xor r9d, r9d                                      // r9: the BAR
1:
    cmp r9d, 6
    jae 8f
    lea r8, [rbx + 0x10 + r9 * 4]
    mov eax, DWORD PTR [r8]
    test eax, 1
    jnz 7f                                            // I/O
    mov ecx, eax
    and ecx, 6
    cmp ecx, 4
    je 3f
    // 32-bit
    mov DWORD PTR [r8], 0xFFFFFFFF
    mov edx, DWORD PTR [r8]
    mov DWORD PTR [r8], eax
    and edx, ~0xF
    jz 7f
    neg edx                                           // the size
    and eax, ~0xF
    jz 7f
    mov DWORD PTR [r15 + 16 + r9 * 8], eax
    mov edi, eax
    mov esi, edx
    jmp 5f
3:
    // 64-bit: this BAR and the next
    cmp r9d, 5
    jae 8f
    mov ecx, DWORD PTR [r8 + 4]
    mov DWORD PTR [r8], 0xFFFFFFFF
    mov DWORD PTR [r8 + 4], 0xFFFFFFFF
    mov edx, DWORD PTR [r8]
    mov esi, DWORD PTR [r8 + 4]
    mov DWORD PTR [r8], eax
    mov DWORD PTR [r8 + 4], ecx
    shl rsi, 32
    and edx, ~0xF
    or rsi, rdx
    jz 4f
    neg rsi                                           // the size
    and eax, ~0xF
    shl rcx, 32
    or rax, rcx
    jz 4f
    mov DWORD PTR [r15 + 16 + r9 * 8], eax
    shr rcx, 32
    mov DWORD PTR [r15 + 20 + r9 * 8], ecx
    mov rdi, rax
    inc r9d                                           // the upper half is not a BAR of its own
    jmp 5f
4:
    inc r9d
    jmp 7f
5:
    mov r10d, 1
    push r8
    push r9
    push r10
    push r11
    sub rsp, 8
    xor edx, edx
    call add_window
    add rsp, 8
    pop r11
    pop r10
    pop r9
    pop r8
7:
    inc r9d
    jmp 1b
8:
    test r10d, r10d
    jz 81f
    or r11d, 2                                        // memory decode on
81:
    mov WORD PTR [rbx + 4], r11w
9:
    ret
    .size record_function, . - record_function

// silica_rt_map_device_check: see above.
    .globl silica_rt_map_device_check
    .type silica_rt_map_device_check, @function
silica_rt_map_device_check:
    push rcx
    push rdx
    push rsi
    push r8
    push r9
    push r10
    push r11
    push rbx
    mov rbx, rdi                                      // the base
    test rsi, rsi
    jz 8f                                             // an empty range maps nothing
    mov rax, rdi
    add rax, rsi                                      // the end
    jc 8f
    lea rcx, [rip + windows]
    mov rdx, QWORD PTR [rip + window_count]
    shl rdx, 5
    add rdx, rcx
1:
    cmp rcx, rdx
    jae 8f
    mov r8, QWORD PTR [rcx + W_BASE]
    cmp rbx, r8
    jb 2f
    add r8, QWORD PTR [rcx + W_SIZE]
    cmp rax, r8
    jbe 3f
2:
    add rcx, 32
    jmp 1b
3:
    // the window: shared, or owned by this actor, or free (then this actor's)
    cmp QWORD PTR [rcx + W_SHARED], 0
    jne 6f
    push rcx
    call silica_rt_tls_current_actor_get              // -> rdi
    pop rcx
    test rdi, rdi
    jz 6f                                             // no actor (the runtime itself): no owner taken
    mov rax, QWORD PTR [rcx + W_OWNER]
    cmp rax, rdi
    je 6f
    test rax, rax
    jnz 9f
    xor eax, eax
    lock cmpxchg QWORD PTR [rcx + W_OWNER], rdi
    je 6f
    cmp rax, rdi                                      // taken meanwhile: by this actor on another core?
    jne 9f
6:
    mov rdi, rbx
    pop rbx
    pop r11
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rdx
    pop rcx
    ret
8:
    and rsp, -16
    lea rdi, [rip + .Lillegal]
    call err_puts
    mov edi, 71
    jmp silica_plat_exit
9:
    and rsp, -16
    lea rdi, [rip + .Lheld]
    call err_puts
    mov edi, 71
    jmp silica_plat_exit
    .size silica_rt_map_device_check, . - silica_rt_map_device_check

// silica_plat_actor_ended(rdi = ACB): the actor's windows are free again. Changes no register but the flags.
    .globl silica_plat_actor_ended
    .type silica_plat_actor_ended, @function
silica_plat_actor_ended:
    push rax
    push rcx
    push rdx
    push r8
    xor r8d, r8d
    lea rcx, [rip + windows]
    mov rdx, QWORD PTR [rip + window_count]
    shl rdx, 5
    add rdx, rcx
1:
    cmp rcx, rdx
    jae 3f
    mov rax, rdi
    lock cmpxchg QWORD PTR [rcx + W_OWNER], r8        // owner == this ACB -> 0
    add rcx, 32
    jmp 1b
3:
    pop r8
    pop rdx
    pop rcx
    pop rax
    ret
    .size silica_plat_actor_ended, . - silica_plat_actor_ended

// err_puts(rdi): a string on standard error (COM2).
    .type err_puts, @function
err_puts:
    push rbx
    mov rbx, rdi
1:
    movzx edi, BYTE PTR [rbx]
    test edi, edi
    jz 2f
    call silica_plat_err_putc
    inc rbx
    jmp 1b
2:
    pop rbx
    ret
    .size err_puts, . - err_puts

    .section .rodata
.Lillegal:
    .asciz "[silica] abort: illegal device map\n"
.Lheld:
    .asciz "[silica] abort: device window held by another actor\n"

    .bss
    .p2align 3
window_count:
    .zero 8
windows:
    .zero 32 * MAX_WINDOWS

    .section .note.GNU-stack, "", @progbits
