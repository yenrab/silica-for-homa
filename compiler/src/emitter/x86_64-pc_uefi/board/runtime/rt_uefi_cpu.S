// rt_uefi_cpu.S: the processor state the pc_uefi pack owns after leaving the firmware.
//
//   - The GDT: null, 64-bit code 0x08, data 0x10, and the TSS at 0x18 (a 16-byte system descriptor). The
//     TSS carries two interrupt stacks: IST1 for the timer and device interrupts, IST2 for processor
//     faults. Every interrupt arrives on one of them, never on the interrupted thread's stack, so neither
//     the System V red zone nor an actor's stack chunk is ever written by an interrupt.
//   - The IDT: vectors 0-31 (processor faults) report and end the program (status 70; slot 9 routes them
//     to the runtime's handlers), 32 is the timer, 255 the spurious vector, the rest are acknowledged and
//     ignored.
//   - The local APIC timer, periodic, QUANTUM_US a period, calibrated against the TSC; its interrupt
//     preempts the running thread (rt_uefi_thread.S), as Linux does, so a thread spinning on a word
//     another thread will set does not hold the core forever. The legacy PIC is masked.
//   - SYSCALL: the runtime makes a few Linux system calls (write 1, writev 20, futex 202, getrandom 318).
//     The dispatcher switches to the calling thread's own kernel stack at once and returns without
//     touching the caller's stack; around a futex wait (which may switch threads) it saves the caller's
//     SSE state, which the kernel preserves on Linux.
//
// Facts to check before slot 9 builds on them (Intel SDM vol. 3A: §5.8.8 SYSCALL/SYSRET, §6.10-6.14
// IDT and gate descriptors, §7.7 the 64-bit TSS and IST, ch. 11 the local APIC; AMD APM vol. 2): MSR
// numbers IA32_EFER 0xC0000080, IA32_STAR 0xC0000081, IA32_LSTAR 0xC0000082, IA32_FMASK 0xC0000084,
// IA32_APIC_BASE 0x1B; xAPIC registers TPR 0x80, EOI 0xB0, SVR 0xF0, LVT timer 0x320, initial count
// 0x380, current count 0x390, divide configuration 0x3E0.

    .intel_syntax noprefix

    .set KERNEL_CS, 0x08
    .set KERNEL_DS, 0x10
    .set TSS_SEL, 0x18
    .set MSR_EFER, 0xC0000080
    .set MSR_STAR, 0xC0000081
    .set MSR_LSTAR, 0xC0000082
    .set MSR_FMASK, 0xC0000084
    .set MSR_APIC_BASE, 0x1B
    .set APIC_TPR, 0x80
    .set APIC_EOI, 0xB0
    .set APIC_SVR, 0xF0
    .set APIC_LVT_TIMER, 0x320
    .set APIC_INIT_COUNT, 0x380
    .set APIC_CUR_COUNT, 0x390
    .set APIC_DIVIDE, 0x3E0
    .set TIMER_VECTOR, 32
    .set SPURIOUS_VECTOR, 255
    .set QUANTUM_US, 4000
    .set IST_BYTES, 16384
    .set ENOSYS, 38

    .section .text.silica_plat, "ax", @progbits

// silica_plat_cpu_init: GDT (with the TSS), segments, IDT, SYSCALL. Interrupts stay off.
    .globl silica_plat_cpu_init
    .type silica_plat_cpu_init, @function
silica_plat_cpu_init:
    lea rax, [rip + silica_plat_ist1 + IST_BYTES]
    mov QWORD PTR [rip + silica_plat_tss + 36], rax
    lea rax, [rip + silica_plat_ist2 + IST_BYTES]
    mov QWORD PTR [rip + silica_plat_tss + 44], rax
    mov WORD PTR [rip + silica_plat_tss + 102], 104          // no I/O permission map
    lea rax, [rip + silica_plat_tss]
    mov rdx, rax
    and edx, 0xFFFF
    shl rdx, 16
    or rdx, 103                                              // limit
    mov rcx, rax
    shr rcx, 16
    and ecx, 0xFF
    shl rcx, 32
    or rdx, rcx
    mov rcx, 0x89                                            // present, 64-bit TSS (available)
    shl rcx, 40
    or rdx, rcx
    mov rcx, rax
    shr rcx, 24
    and ecx, 0xFF
    shl rcx, 56
    or rdx, rcx
    mov QWORD PTR [rip + silica_plat_gdt + TSS_SEL], rdx
    shr rax, 32
    mov QWORD PTR [rip + silica_plat_gdt + TSS_SEL + 8], rax
    lea rax, [rip + silica_plat_gdt]
    mov QWORD PTR [rip + silica_plat_gdtr + 2], rax
    lgdt [rip + silica_plat_gdtr]
    push KERNEL_CS
    lea rax, [rip + 1f]
    push rax
    .byte 0x48, 0xCB                  // retfq (REX.W RETF): pops RIP, then CS
1:
    mov eax, KERNEL_DS
    mov ds, eax
    mov es, eax
    mov ss, eax
    mov eax, TSS_SEL
    ltr ax
    call silica_plat_idt_init
    mov ecx, MSR_EFER
    rdmsr
    or eax, 1
    wrmsr
    mov ecx, MSR_STAR
    xor eax, eax
    mov edx, KERNEL_CS
    wrmsr
    mov ecx, MSR_LSTAR
    lea rax, [rip + silica_plat_syscall_entry]
    mov rdx, rax
    shr rdx, 32
    wrmsr
    mov ecx, MSR_FMASK
    mov eax, 0x700
    xor edx, edx
    wrmsr
    ret
    .size silica_plat_cpu_init, . - silica_plat_cpu_init

// silica_plat_idt_init: 256 interrupt gates, code selector 0x08, faults on IST2, the rest on IST1.
    .type silica_plat_idt_init, @function
silica_plat_idt_init:
    lea r8, [rip + silica_plat_idt]
    xor ecx, ecx
2:
    cmp ecx, 256
    jae 5f
    cmp ecx, 32
    jae 3f
    lea rax, [rip + silica_plat_fault_stubs]
    mov rax, QWORD PTR [rax + rcx * 8]
    mov r9d, 2
    jmp 4f
3:
    lea rax, [rip + silica_plat_isr_other]
    mov r9d, 1
    cmp ecx, TIMER_VECTOR
    jne 31f
    lea rax, [rip + silica_plat_isr_timer]
31:
    cmp ecx, SPURIOUS_VECTOR
    jne 4f
    lea rax, [rip + silica_plat_isr_spurious]
4:
    mov rdx, rax
    and edx, 0xFFFF
    mov r10, KERNEL_CS
    shl r10, 16
    or rdx, r10
    mov r10, r9
    shl r10, 32
    or rdx, r10
    mov r10, 0x8E
    shl r10, 40
    or rdx, r10
    mov r10, rax
    shr r10, 16
    and r10d, 0xFFFF
    shl r10, 48
    or rdx, r10
    mov r10, rcx
    shl r10, 4
    mov QWORD PTR [r8 + r10], rdx
    shr rax, 32
    mov QWORD PTR [r8 + r10 + 8], rax
    inc ecx
    jmp 2b
5:
    mov QWORD PTR [rip + silica_plat_idtr + 2], r8
    lidt [rip + silica_plat_idtr]
    ret
    .size silica_plat_idt_init, . - silica_plat_idt_init

// silica_plat_timer_start: masks the legacy PIC, enables the local APIC, calibrates its timer against the
// TSC over 10 ms, starts it periodic at QUANTUM_US, and turns interrupts on.
    .globl silica_plat_timer_start
    .type silica_plat_timer_start, @function
silica_plat_timer_start:
    push rbx
    push r12
    sub rsp, 8
    mov al, 0xFF
    out 0x21, al
    out 0xA1, al
    mov ecx, MSR_APIC_BASE
    rdmsr
    and eax, 0xFFFFF000
    shl rdx, 32
    or rax, rdx
    mov rbx, rax
    mov QWORD PTR [rip + silica_plat_apic], rax
    mov DWORD PTR [rbx + APIC_TPR], 0
    mov DWORD PTR [rbx + APIC_SVR], 0x100 | SPURIOUS_VECTOR
    mov DWORD PTR [rbx + APIC_DIVIDE], 0x3
    mov DWORD PTR [rbx + APIC_LVT_TIMER], 0x10000 | TIMER_VECTOR
    mov DWORD PTR [rbx + APIC_INIT_COUNT], 0xFFFFFFFF
    call silica_plat_now_ns
    lea r12, [rax + 10000000]
6:
    call silica_plat_now_ns
    cmp rax, r12
    jb 6b
    mov eax, 0xFFFFFFFF
    sub eax, DWORD PTR [rbx + APIC_CUR_COUNT]
    imul rax, rax, QUANTUM_US
    xor edx, edx
    mov ecx, 10000
    div rcx
    test eax, eax
    jnz 7f
    mov eax, 1
7:
    mov DWORD PTR [rbx + APIC_LVT_TIMER], 0x20000 | TIMER_VECTOR
    mov DWORD PTR [rbx + APIC_INIT_COUNT], eax
    sti
    add rsp, 8
    pop r12
    pop rbx
    ret
    .size silica_plat_timer_start, . - silica_plat_timer_start

// ---- interrupt handlers -----------------------------------------------------------------------------

    .globl silica_plat_isr_timer
    .type silica_plat_isr_timer, @function
silica_plat_isr_timer:
    push rax
    mov rax, QWORD PTR [rip + silica_plat_apic]
    mov DWORD PTR [rax + APIC_EOI], 0
    inc QWORD PTR [rip + silica_plat_ticks]
    pop rax
    jmp silica_plat_preempt
    .size silica_plat_isr_timer, . - silica_plat_isr_timer

    .type silica_plat_isr_other, @function
silica_plat_isr_other:
    push rax
    mov rax, QWORD PTR [rip + silica_plat_apic]
    test rax, rax
    jz 8f
    mov DWORD PTR [rax + APIC_EOI], 0
8:
    pop rax
    iretq
    .size silica_plat_isr_other, . - silica_plat_isr_other

    .type silica_plat_isr_spurious, @function
silica_plat_isr_spurious:
    iretq
    .size silica_plat_isr_spurious, . - silica_plat_isr_spurious

// Processor faults. Vectors 8, 10-14, 17, 21, 29 and 30 push an error code; the stubs push 0 for the others
// so every fault reaches silica_plat_fault with [rsp] = vector, [rsp + 8] = error code, [rsp + 16] = RIP.
    .macro FAULT_NOERR v
    .type silica_plat_fault_\v, @function
silica_plat_fault_\v:
    push 0
    push \v
    jmp silica_plat_fault
    .endm
    .macro FAULT_ERR v
    .type silica_plat_fault_\v, @function
silica_plat_fault_\v:
    push \v
    jmp silica_plat_fault
    .endm

    FAULT_NOERR 0
    FAULT_NOERR 1
    FAULT_NOERR 2
    FAULT_NOERR 3
    FAULT_NOERR 4
    FAULT_NOERR 5
    FAULT_NOERR 6
    FAULT_NOERR 7
    FAULT_ERR 8
    FAULT_NOERR 9
    FAULT_ERR 10
    FAULT_ERR 11
    FAULT_ERR 12
    FAULT_ERR 13
    FAULT_ERR 14
    FAULT_NOERR 15
    FAULT_NOERR 16
    FAULT_ERR 17
    FAULT_NOERR 18
    FAULT_NOERR 19
    FAULT_NOERR 20
    FAULT_ERR 21
    FAULT_NOERR 22
    FAULT_NOERR 23
    FAULT_NOERR 24
    FAULT_NOERR 25
    FAULT_NOERR 26
    FAULT_NOERR 27
    FAULT_NOERR 28
    FAULT_ERR 29
    FAULT_ERR 30
    FAULT_NOERR 31

// silica_plat_fault: the fault report (status 70, as the boards'): vector, error code, RIP, faulting address
// (CR2, for a page fault) and the thread, then the program ends. Slot 9 routes a fault in an actor to the
// runtime's handlers instead, so it ends that actor only.
    .type silica_plat_fault, @function
silica_plat_fault:
    mov rbx, rsp
    and rsp, -16
    lea rdi, [rip + .Lfault_line]
    call silica_plat_puts
    mov rdi, QWORD PTR [rbx]
    call silica_plat_put_decimal
    lea rdi, [rip + .Lfault_error]
    call silica_plat_puts
    mov rdi, QWORD PTR [rbx + 8]
    call silica_plat_put_hex
    lea rdi, [rip + .Lfault_rip]
    call silica_plat_puts
    mov rdi, QWORD PTR [rbx + 16]
    call silica_plat_put_hex
    lea rdi, [rip + .Lfault_cr2]
    call silica_plat_puts
    mov rdi, cr2
    call silica_plat_put_hex
    lea rdi, [rip + .Lfault_thread]
    call silica_plat_puts
    mov rdi, QWORD PTR [rip + silica_plat_current]
    call silica_plat_put_decimal
    mov edi, 10
    call silica_plat_putc
    mov edi, 70
    jmp silica_plat_exit
    .size silica_plat_fault, . - silica_plat_fault

// ---- SYSCALL ------------------------------------------------------------------------------------------
//
// In: rax = number, rdi, rsi, rdx, r10, r8, r9 = arguments, rcx = return address, r11 = the caller's
// RFLAGS; interrupts off (FMASK). Out: rax = result (a negative errno on failure); every other register is
// kept, rcx and r11 aside, as on Linux.
    .globl silica_plat_syscall_entry
    .type silica_plat_syscall_entry, @function
silica_plat_syscall_entry:
    mov QWORD PTR [rip + silica_plat_syscall_scratch], rsp
    mov rsp, QWORD PTR [rip + silica_plat_current_tcb]
    mov rsp, QWORD PTR [rsp + 112]                           // this thread's kernel stack (T_KSTACK_TOP)
    push QWORD PTR [rip + silica_plat_syscall_scratch]       // the caller's rsp
    push rcx
    push r11
    push rdi
    push rsi
    push rdx
    push r8
    push r9
    push r10
    push rbx                          // 10 pushes from a 16-aligned top
    sub rsp, 8
    cmp eax, 1
    je .Lsys_write
    cmp eax, 20
    je .Lsys_writev
    cmp eax, 202
    je .Lsys_futex
    cmp eax, 318
    je .Lsys_getrandom
    mov rbx, rax
    lea rdi, [rip + .Lsys_unknown]
    call silica_plat_puts
    mov rdi, rbx
    call silica_plat_put_decimal
    mov edi, 10
    call silica_plat_putc
    mov rax, -ENOSYS
    jmp .Lsys_return

.Lsys_write:
    call write
    jmp .Lsys_return

// writev(fd, iov, iovcnt): each struct iovec { void *base; size_t len; } through write (rt_uefi_fd.S).
.Lsys_writev:
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    mov r13, rsi
    mov r14d, edx
    xor r15d, r15d
    xor ebx, ebx
9:
    cmp ebx, r14d
    jae 10f
    mov rax, rbx
    shl rax, 4
    mov edi, r12d
    mov rsi, QWORD PTR [r13 + rax]
    mov rdx, QWORD PTR [r13 + rax + 8]
    call write
    test rax, rax
    js 11f
    add r15, rax
    inc ebx
    jmp 9b
10:
    mov rax, r15
    jmp 12f
11:
    mov rax, -9
12:
    pop r15
    pop r14
    pop r13
    pop r12
    jmp .Lsys_return

// futex(uaddr, op, val, timeout): to the thread layer, which may switch threads; the caller's SSE state is
// kept in its thread control block meanwhile (T_FXSAVE).
.Lsys_futex:
    mov rbx, QWORD PTR [rip + silica_plat_current_tcb]
    fxsave [rbx + 512]
    call silica_plat_futex
    mov rbx, QWORD PTR [rip + silica_plat_current_tcb]
    fxrstor [rbx + 512]
    jmp .Lsys_return

// getrandom(buf, count, flags): bytes from RDRAND (the target sheet's machine has it), retried on failure.
.Lsys_getrandom:
    mov rbx, rsi
    lea r8, [rsi + rdx]
13:
    cmp rbx, r8
    jae 15f
14:
    rdrand rax
    jnc 14b
    mov BYTE PTR [rbx], al
    inc rbx
    jmp 13b
15:
    mov rax, QWORD PTR [rsp + 40]     // the saved rdx: the count
    jmp .Lsys_return

.Lsys_return:
    add rsp, 8
    pop rbx
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rsi
    pop rdi
    pop r11                           // the caller's RFLAGS
    pop rcx                           // the return address
    push r11
    popfq                             // still on the kernel stack; the timer never preempts pack code
    pop r11                           // the caller's rsp
    mov rsp, r11
    jmp rcx
    .size silica_plat_syscall_entry, . - silica_plat_syscall_entry

    .section .rodata
.Lsys_unknown:
    .asciz "SILICA pc_uefi: system call not provided: "
.Lfault_line:
    .asciz "\nSILICA pc_uefi: processor fault, vector "
.Lfault_error:
    .asciz ", error "
.Lfault_rip:
    .asciz ", rip "
.Lfault_cr2:
    .asciz ", cr2 "
.Lfault_thread:
    .asciz ", thread "

    .data
    .p2align 3
silica_plat_fault_stubs:
    .irp v, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    .quad silica_plat_fault_\v
    .endr
    .globl silica_plat_apic
silica_plat_apic:
    .quad 0
    .globl silica_plat_ticks
silica_plat_ticks:
    .quad 0
silica_plat_syscall_scratch:
    .quad 0
    .p2align 4
silica_plat_gdt:
    .quad 0                           // null
    .quad 0x00AF9A000000FFFF          // 0x08: 64-bit code, ring 0
    .quad 0x00CF92000000FFFF          // 0x10: data, ring 0
    .quad 0, 0                        // 0x18: the TSS (filled in by silica_plat_cpu_init)
silica_plat_gdtr:
    .word 5 * 8 - 1
    .quad 0
silica_plat_idtr:
    .word 256 * 16 - 1
    .quad 0

    .bss
    .p2align 12
silica_plat_idt:
    .zero 256 * 16
    .p2align 4
silica_plat_tss:
    .zero 104
    .p2align 4
silica_plat_ist1:
    .zero IST_BYTES
    .p2align 4
silica_plat_ist2:
    .zero IST_BYTES

    .section .note.GNU-stack, "", @progbits
