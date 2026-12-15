// rt_uefi_cpu.S: the processor state the pc_uefi pack owns after leaving the firmware.
//
//   - silica_plat_cpu_init: the pack's GDT (null, 64-bit code at 0x08, data at 0x10), the code and data
//     segments reloaded from it, and the SYSCALL entry point.
//   - silica_plat_syscall_entry: the x86_64 runtime makes a few Linux system calls with the `syscall`
//     instruction (write 1, futex 202, getrandom 318). Running in ring 0 with no kernel, the pack points
//     IA32_LSTAR at this dispatcher. SYSCALL in ring 0 does not switch stacks, so the dispatcher steps
//     over the System V red zone (128 bytes) before it pushes anything, and returns with a jump to RCX
//     after restoring RFLAGS from R11 (SYSRET would drop to ring 3).
//
// Called by efi_main after ExitBootServices with interrupts off; the firmware's IDT is still loaded and
// names the firmware's code selector, so a processor fault before slot 9's IDT resets the machine (QEMU
// runs with -no-reboot, so the run ends instead).
//
// Facts (to check against the Intel SDM vol. 3A §5.8.8 and AMD APM vol. 2 §6.1.1, SYSCALL/SYSRET):
// IA32_EFER 0xC0000080 (SCE bit 0), IA32_STAR 0xC0000081 (SYSCALL CS in bits 47:32, SS = CS + 8),
// IA32_LSTAR 0xC0000082, IA32_FMASK 0xC0000084.

    .intel_syntax noprefix

    .set KERNEL_CS, 0x08
    .set KERNEL_DS, 0x10
    .set MSR_EFER, 0xC0000080
    .set MSR_STAR, 0xC0000081
    .set MSR_LSTAR, 0xC0000082
    .set MSR_FMASK, 0xC0000084
    .set RED_ZONE, 128
    .set EAGAIN, 11
    .set ENOSYS, 38

    .text

    .globl silica_plat_cpu_init
    .type silica_plat_cpu_init, @function
silica_plat_cpu_init:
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
    // SYSCALL: enable it, set its code segment, its entry point and the flags it clears (IF, DF, TF).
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

// The dispatcher. In: rax = number, rdi, rsi, rdx, r10, r8, r9 = arguments, rcx = return address,
// r11 = the caller's RFLAGS. Out: rax = result (negative errno on failure). Every other register is kept.
    .globl silica_plat_syscall_entry
    .type silica_plat_syscall_entry, @function
silica_plat_syscall_entry:
    lea rsp, [rsp - RED_ZONE]
    push rcx
    push r11
    push rdi
    push rsi
    push rdx
    push r8
    push r9
    push r10
    push rbx                          // 9 pushes: rsp is 16-aligned again when the caller's was
    cmp eax, 1
    je .Lsys_write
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

// write(fd, buf, count): standard output and standard error go to the console.
.Lsys_write:
    mov rax, -9                       // EBADF for any other descriptor
    cmp edi, 1
    je 2f
    cmp edi, 2
    jne .Lsys_return
2:
    mov rbx, rsi
    lea r8, [rsi + rdx]
3:
    cmp rbx, r8
    jae 4f
    movzx edi, BYTE PTR [rbx]
    push r8
    sub rsp, 8
    call silica_plat_putc
    add rsp, 8
    pop r8
    inc rbx
    jmp 3b
4:
    mov rax, QWORD PTR [rsp + 32]     // the saved rdx: the count
    jmp .Lsys_return

// futex(uaddr, op, val, timeout): handed to the thread layer (rt_uefi_thread.S), which may switch threads.
.Lsys_futex:
    call silica_plat_futex
    jmp .Lsys_return

// getrandom(buf, count, flags): bytes from RDRAND, which the target sheet's machine offers (checked: nix
// /proc/cpuinfo flag rdrand). RDRAND can fail transiently; it is retried.
.Lsys_getrandom:
    mov rbx, rsi
    lea r8, [rsi + rdx]
6:
    cmp rbx, r8
    jae 8f
7:
    rdrand rax
    jnc 7b
    mov BYTE PTR [rbx], al
    inc rbx
    jmp 6b
8:
    mov rax, QWORD PTR [rsp + 32]
    jmp .Lsys_return

.Lsys_return:
    pop rbx
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rsi
    pop rdi
    pop r11
    pop rcx
    push r11
    popfq
    lea rsp, [rsp + RED_ZONE]
    jmp rcx
    .size silica_plat_syscall_entry, . - silica_plat_syscall_entry

    .section .rodata
.Lsys_unknown:
    .asciz "SILICA pc_uefi: system call not provided: "

    .data
    .p2align 4
silica_plat_gdt:
    .quad 0                           // null
    .quad 0x00AF9A000000FFFF          // 0x08: 64-bit code, ring 0
    .quad 0x00CF92000000FFFF          // 0x10: data, ring 0
silica_plat_gdtr:
    .word 3 * 8 - 1
    .quad 0

    .section .note.GNU-stack, "", @progbits
