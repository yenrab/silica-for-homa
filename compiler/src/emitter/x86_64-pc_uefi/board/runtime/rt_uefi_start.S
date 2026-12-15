// rt_uefi_start.S: the start of a Silica program on x86_64-pc_uefi (target sheet, "Boot / start").
//
// The image is a UEFI application (PE32+), made from a static position-independent ELF executable by
// `objcopy --target efi-app-x86_64` (decision D-Q3). The firmware loads it at an address it chooses and
// calls efi_main with the Microsoft x64 convention (RCX = ImageHandle, RDX = SystemTable), in long mode
// with paging on and memory identity-mapped. efi_main:
//
//   1. applies the image's own ELF relocations (R_X86_64_RELATIVE), because the PE relocation table
//      objcopy writes is a placeholder (the gnu-efi method);
//   2. sets up thread-local storage for the bootstrap core: a copy of .tdata, a zeroed .tbss, and the
//      FS base (IA32_FS_BASE) pointing at the thread pointer, whose first word points at itself;
//   3. runs .init_array (the runtime installs its fault handlers there);
//   4. calls the program's main(0, argv, envp) with the System V convention, as the hosted crt does;
//   5. ends with main's result through silica_plat_exit (rt_uefi_platform.S).
//
// Slot 1 of the target sheet. Later slots replace step 5's ending and add ExitBootServices, the pack's
// own page tables, the IDT and the other cores.

    .intel_syntax noprefix

    .set SILICA_PLAT_TLS_AREA, 65536

    .text
    .globl efi_main
    .type efi_main, @function
efi_main:
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    and rsp, -16
    mov QWORD PTR [rip + silica_plat_image_handle], rcx
    mov QWORD PTR [rip + silica_plat_system_table], rdx
    call silica_plat_relocate
    call silica_plat_tls_init
    lea rdi, [rip + .Lboot_line]
    call silica_plat_puts
    call silica_plat_run_init_array
    xor edi, edi
    lea rsi, [rip + silica_plat_argv]
    lea rdx, [rip + silica_plat_envp]
    call main
    mov edi, eax
    jmp silica_plat_exit
    .size efi_main, . - efi_main

// Applies every R_X86_64_RELATIVE entry of the image's .rela section: *(base + offset) = base + addend.
// Any other relocation type means the link went wrong; it is reported and the program ends.
    .type silica_plat_relocate, @function
silica_plat_relocate:
    lea r8, [rip + ImageBase]
    lea rsi, [rip + __rela_start]
    lea r9, [rip + __rela_end]
1:
    cmp rsi, r9
    jae 3f
    mov eax, DWORD PTR [rsi + 8]
    test eax, eax
    jz 2f
    cmp eax, 8
    jne 4f
    mov rcx, QWORD PTR [rsi]
    mov rax, QWORD PTR [rsi + 16]
    add rax, r8
    mov QWORD PTR [r8 + rcx], rax
2:
    add rsi, 24
    jmp 1b
3:
    ret
4:
    lea rdi, [rip + .Lbad_relocation]
    jmp silica_plat_missing
    .size silica_plat_relocate, . - silica_plat_relocate

// Thread-local storage for the bootstrap core, variant II (the thread pointer at the block's end). The
// linker script gives .tdata a 64-byte alignment, so the TLS segment's alignment is 64 and the block's
// size is the segment's size rounded up to 64 (tools/build_image.sh checks both against readelf).
    .type silica_plat_tls_init, @function
silica_plat_tls_init:
    lea rsi, [rip + __tdata_start]
    lea rcx, [rip + __tdata_end]
    sub rcx, rsi
    lea r8, [rip + __tbss_end]
    lea rax, [rip + __tdata_start]
    sub r8, rax
    add r8, 63
    and r8, -64
    cmp r8, SILICA_PLAT_TLS_AREA
    ja 5f
    lea rdi, [rip + silica_plat_tls_area]
    mov r10, rdi
    cld
    rep movsb
    lea rcx, [r10 + r8]
    sub rcx, rdi
    xor eax, eax
    rep stosb
    lea rax, [r10 + r8]
    mov QWORD PTR [rax], rax
    mov rdx, rax
    shr rdx, 32
    mov ecx, 0xC0000100
    wrmsr
    ret
5:
    lea rdi, [rip + .Ltls_too_big]
    jmp silica_plat_missing
    .size silica_plat_tls_init, . - silica_plat_tls_init

    .type silica_plat_run_init_array, @function
silica_plat_run_init_array:
    push rbx
    push r12
    sub rsp, 8
    lea rbx, [rip + __init_array_start]
    lea r12, [rip + __init_array_end]
6:
    cmp rbx, r12
    jae 7f
    call QWORD PTR [rbx]
    add rbx, 8
    jmp 6b
7:
    add rsp, 8
    pop r12
    pop rbx
    ret
    .size silica_plat_run_init_array, . - silica_plat_run_init_array


    .data
    .p2align 3
    .globl silica_plat_image_handle
silica_plat_image_handle:
    .quad 0
    .globl silica_plat_system_table
silica_plat_system_table:
    .quad 0
silica_plat_argv:
    .quad .Lprogram_name
    .quad 0
silica_plat_envp:
    .quad 0

    .bss
    .p2align 6
silica_plat_tls_area:
    .zero SILICA_PLAT_TLS_AREA + 64

    .section .rodata
.Lprogram_name:
    .asciz "silica"
.Lboot_line:
    .asciz "SILICA pc_uefi: efi_main\n"
.Lbad_relocation:
    .asciz "relocation type other than R_X86_64_RELATIVE"
.Ltls_too_big:
    .asciz "thread-local block larger than SILICA_PLAT_TLS_AREA"

// The PE base relocation table objcopy needs to mark the image relocatable: one block, one no-op entry.
// The real relocations are the ELF ones applied above.
    .section .reloc, "a"
    .long 0
    .long 10
    .word 0

    .section .note.GNU-stack, "", @progbits
