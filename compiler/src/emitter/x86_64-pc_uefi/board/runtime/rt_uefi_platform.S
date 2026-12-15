// rt_uefi_platform.S: the OS services the x86_64 runtime expects, provided by the pc_uefi pack.
//
// The runtime of the x86_64 layer (copied from linux_x86_64, decision D-Q6) calls glibc functions and
// makes Linux system calls. Rather than change that runtime, the pack supplies those services itself,
// one slot at a time (target sheet; design Appendix A). This file holds the console, the exit path and,
// for every service not yet written, a stub that names itself on the console and ends the program with
// abort status 71. A program that reaches a stub says which service the next slot must supply.
//
// Console: COM1, a 16550 UART at I/O port 0x3F8 (target sheet, "Console"; port I/O stays inside the pack,
// decision D-Q7). Exit in the emulator: QEMU's isa-debug-exit device at I/O port 0xF4; writing n makes QEMU
// exit with status (n << 1) | 1.

    .intel_syntax noprefix

    .set COM1_DATA, 0x3F8
    .set COM1_LSR, 0x3FD
    .set LSR_THR_EMPTY, 0x20
    .set DEBUG_EXIT_PORT, 0xF4

    .text

// silica_plat_putc(dil): one byte to COM1, waiting until the transmitter can take it.
    .globl silica_plat_putc
    .type silica_plat_putc, @function
silica_plat_putc:
    mov r11d, edi
    mov edx, COM1_LSR
1:
    in al, dx
    test al, LSR_THR_EMPTY
    jz 1b
    mov edx, COM1_DATA
    mov eax, r11d
    out dx, al
    ret
    .size silica_plat_putc, . - silica_plat_putc

// silica_plat_puts(rdi): a NUL-terminated string to COM1.
    .globl silica_plat_puts
    .type silica_plat_puts, @function
silica_plat_puts:
    push rbx
    mov rbx, rdi
2:
    movzx edi, BYTE PTR [rbx]
    test edi, edi
    jz 3f
    call silica_plat_putc
    inc rbx
    jmp 2b
3:
    pop rbx
    ret
    .size silica_plat_puts, . - silica_plat_puts

// silica_plat_put_decimal(rdi): an unsigned 64-bit number in decimal to COM1.
    .globl silica_plat_put_decimal
    .type silica_plat_put_decimal, @function
silica_plat_put_decimal:
    push rbx
    sub rsp, 32
    mov rax, rdi
    lea rbx, [rsp + 31]
    mov BYTE PTR [rbx], 0
    mov ecx, 10
4:
    xor edx, edx
    div rcx
    add dl, 48
    dec rbx
    mov BYTE PTR [rbx], dl
    test rax, rax
    jnz 4b
    mov rdi, rbx
    call silica_plat_puts
    add rsp, 32
    pop rbx
    ret
    .size silica_plat_put_decimal, . - silica_plat_put_decimal

// silica_plat_exit(edi): ends the program with status edi. Writes the raw targets' exit marker
// (\x02SILICA:EXIT:<n>\x03) to the console, then asks QEMU to exit; on a machine without the debug-exit
// device the write is ignored and the core halts.
    .globl silica_plat_exit
    .type silica_plat_exit, @function
silica_plat_exit:
    and rsp, -16
    mov ebx, edi
    lea rdi, [rip + .Lexit_marker]
    call silica_plat_puts
    mov edi, ebx
    call silica_plat_put_decimal
    mov edi, 3
    call silica_plat_putc
    mov edi, 10
    call silica_plat_putc
    mov edx, DEBUG_EXIT_PORT
    mov eax, ebx
    out dx, eax
5:
    cli
    hlt
    jmp 5b
    .size silica_plat_exit, . - silica_plat_exit

// silica_plat_missing(rdi): a service the pack does not provide yet was called; rdi names it.
    .globl silica_plat_missing
    .type silica_plat_missing, @function
silica_plat_missing:
    and rsp, -16
    push rdi
    sub rsp, 8
    lea rdi, [rip + .Lmissing_line]
    call silica_plat_puts
    add rsp, 8
    pop rdi
    call silica_plat_puts
    mov edi, 10
    call silica_plat_putc
    mov edi, 71
    jmp silica_plat_exit
    .size silica_plat_missing, . - silica_plat_missing

// One stub per service the runtime needs and the pack does not provide yet.
    .macro MISSING name
    .globl \name
    .type \name, @function
\name:
    lea rdi, [rip + .Lname_\name]
    jmp silica_plat_missing
    .size \name, . - \name
    .section .rodata
.Lname_\name:
    .asciz "\name"
    .text
    .endm

    // C library
    MISSING atexit
    MISSING calloc
    MISSING free
    MISSING malloc
    MISSING malloc_usable_size
    MISSING memcpy
    MISSING memset
    MISSING getenv
    MISSING snprintf
    MISSING exit
    MISSING _exit
    MISSING time
    MISSING usleep
    MISSING sysconf
    MISSING sysinfo
    MISSING dladdr
    // files and descriptors
    MISSING open
    MISSING close
    MISSING read
    MISSING write
    MISSING pipe2
    MISSING poll
    MISSING select
    // memory
    MISSING mmap
    MISSING munmap
    MISSING mprotect
    MISSING madvise
    // clock
    MISSING clock_gettime
    // threads (cores, slot 8)
    MISSING pthread_attr_destroy
    MISSING pthread_attr_init
    MISSING pthread_attr_setstacksize
    MISSING pthread_create
    MISSING pthread_detach
    MISSING pthread_exit
    MISSING pthread_getspecific
    MISSING pthread_key_create
    MISSING pthread_self
    MISSING pthread_setaffinity_np
    MISSING pthread_setspecific
    // signals (faults through the IDT, slot 9)
    MISSING sigaction
    MISSING sigaltstack
    MISSING siglongjmp
    MISSING __sigsetjmp

    .section .rodata
.Lexit_marker:
    .asciz "\002SILICA:EXIT:"
.Lmissing_line:
    .asciz "\nSILICA pc_uefi: not provided yet: "

    .section .note.GNU-stack, "", @progbits
