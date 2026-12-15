// rt_uefi_thread.S: threads for the x86_64 runtime on the pc_uefi pack, one core, preemptive.
//
// The runtime starts threads with pthread_create (carriers, the timer service, actor threads; 128 KiB
// stacks), parks them with futex (FUTEX_WAIT_PRIVATE 128, with or without a relative timeout;
// FUTEX_WAKE_PRIVATE 129), and in places spins on a word another thread will set. Until slot 8 starts the
// other cores, every thread runs on the bootstrap core. A thread leaves the core in two ways:
//
//   - it gives it up (silica_plat_yield): in futex, in poll or select with nothing ready, in usleep, when it
//     ends. Its callee-saved registers and RFLAGS go on its own stack; it resumes with `ret`.
//   - the timer takes it (silica_plat_preempt, from the timer interrupt on IST1): every register, the
//     interrupt frame and the SSE state go into its thread control block, nothing onto its stack; it
//     resumes with `iretq`. Code of the pack itself (section .text.silica_plat) is never preempted, so the
//     pack's tables need no locks on one core.
//
// Each thread has its own stack, its own thread-local block (IA32_FS_BASE is switched) and its own kernel
// stack, on which the SYSCALL dispatcher runs (rt_uefi_cpu.S).
//
// A thread control block, TCB_BYTES (1024) each:
//    0 state       0 free, 1 runnable, 2 waiting in futex, 3 ended
//    8 rsp         the stack pointer saved by silica_plat_yield
//   16 tp          the thread pointer (FS base); also the thread's pthread_t
//   24 stack, 32 stack size     its stack (0 for the bootstrap thread: efi_main's main stack)
//   40 tls, 48 tls size         its thread-local block (0 for the bootstrap thread)
//   56 futex       the word it waits on
//   64 deadline    when its wait times out, in silica_plat_now_ns nanoseconds (0: never)
//   72 woken       1 when FUTEX_WAKE woke it
//   80 start, 88 arg            its start routine and argument
//   96 kind        how it resumes: 0 `ret` (it yielded), 1 `iretq` (it was preempted)
//  104 kstack      base of its kernel stack; 112 kstack top
//  128 .. 240      rax rbx rcx rdx rsi rdi rbp r8 r9 r10 r11 r12 r13 r14 r15 of a preempted thread
//  248 .. 280      rip cs rflags rsp ss of a preempted thread
//  512 .. 1023     its SSE state (fxsave): of a preempted thread, or of one waiting in futex

    .intel_syntax noprefix

    .set MAX_THREADS, 256
    .set TCB_SHIFT, 10
    .set T_STATE, 0
    .set T_RSP, 8
    .set T_TP, 16
    .set T_STACK, 24
    .set T_STACK_SIZE, 32
    .set T_TLS, 40
    .set T_TLS_SIZE, 48
    .set T_FUTEX, 56
    .set T_DEADLINE, 64
    .set T_WOKEN, 72
    .set T_START, 80
    .set T_ARG, 88
    .set T_KIND, 96
    .set T_KSTACK, 104
    .set T_KSTACK_TOP, 112
    .set T_REGS, 128
    .set T_FRAME, 248
    .set T_FXSAVE, 512
    .set FREE, 0
    .set RUNNABLE, 1
    .set WAITING, 2
    .set ENDED, 3
    .set KIND_YIELDED, 0
    .set KIND_PREEMPTED, 1
    .set DEFAULT_STACK, 0x100000
    .set KSTACK_BYTES, 16384
    .set MSR_FS_BASE, 0xC0000100
    .set EAGAIN, 11
    .set ETIMEDOUT, 110
    .set ENOSYS, 38

    .section .text.silica_plat, "ax", @progbits

// silica_plat_tcb(rdi = index) -> rax: the TCB's address.
    .type silica_plat_tcb, @function
silica_plat_tcb:
    mov rax, rdi
    shl rax, TCB_SHIFT
    lea rcx, [rip + silica_plat_threads]
    add rax, rcx
    ret
    .size silica_plat_tcb, . - silica_plat_tcb

// silica_plat_threads_init(): the running code becomes thread 0, with the FS base efi_main set and a
// kernel stack of its own.
    .globl silica_plat_threads_init
    .type silica_plat_threads_init, @function
silica_plat_threads_init:
    push rbx
    lea rbx, [rip + silica_plat_threads]
    mov QWORD PTR [rbx + T_STATE], RUNNABLE
    mov ecx, MSR_FS_BASE
    rdmsr
    shl rdx, 32
    or rax, rdx
    mov QWORD PTR [rbx + T_TP], rax
    mov edi, KSTACK_BYTES
    call silica_plat_page_alloc
    test rax, rax
    jz 1f
    mov QWORD PTR [rbx + T_KSTACK], rax
    add rax, KSTACK_BYTES
    mov QWORD PTR [rbx + T_KSTACK_TOP], rax
    mov QWORD PTR [rip + silica_plat_current], 0
    mov QWORD PTR [rip + silica_plat_current_tcb], rbx
    mov QWORD PTR [rip + silica_plat_thread_count], 1
    pop rbx
    ret
1:
    lea rdi, [rip + .Lno_kstack]
    jmp silica_plat_missing
    .size silica_plat_threads_init, . - silica_plat_threads_init

// silica_plat_ready(rdi = index) -> eax: 1 when the thread may run now. A waiting thread becomes runnable
// when it was woken or its deadline has passed.
    .type silica_plat_ready, @function
silica_plat_ready:
    push rbx
    call silica_plat_tcb
    mov rbx, rax
    mov rax, QWORD PTR [rbx + T_STATE]
    cmp rax, RUNNABLE
    je 3f
    cmp rax, WAITING
    jne 4f
    cmp QWORD PTR [rbx + T_WOKEN], 0
    jne 2f
    mov rax, QWORD PTR [rbx + T_DEADLINE]
    test rax, rax
    jz 4f
    call silica_plat_now_ns
    cmp rax, QWORD PTR [rbx + T_DEADLINE]
    jb 4f
2:
    mov QWORD PTR [rbx + T_STATE], RUNNABLE
3:
    mov eax, 1
    pop rbx
    ret
4:
    xor eax, eax
    pop rbx
    ret
    .size silica_plat_ready, . - silica_plat_ready

// silica_plat_yield(): gives the core to the next thread that may run; returns when this thread's turn
// comes again. Its RFLAGS (the interrupt flag among them) are its own again on return.
    .globl silica_plat_yield
    .type silica_plat_yield, @function
silica_plat_yield:
    pushfq
    cli
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rax, QWORD PTR [rip + silica_plat_current_tcb]
    mov QWORD PTR [rax + T_RSP], rsp
    mov QWORD PTR [rax + T_KIND], KIND_YIELDED
    jmp silica_plat_schedule
    .size silica_plat_yield, . - silica_plat_yield

// silica_plat_preempt: entered from the timer interrupt (rt_uefi_cpu.S) on IST1, every register as the
// interrupted code left it, the interrupt frame at [rsp]: rip, cs, rflags, rsp, ss. When the interrupted
// code is the pack's own, or no other thread exists, it simply returns to it; otherwise the thread's whole
// state goes into its TCB and the next thread runs.
    .globl silica_plat_preempt
    .type silica_plat_preempt, @function
silica_plat_preempt:
    push rax
    push rcx
    mov rax, QWORD PTR [rsp + 16]                     // the interrupted rip
    lea rcx, [rip + __plat_text_start]
    cmp rax, rcx
    jb 5f
    lea rcx, [rip + __plat_text_end]
    cmp rax, rcx
    jb 6f                                             // pack code: not now
5:
    cmp QWORD PTR [rip + silica_plat_thread_count], 1
    jbe 6f
    pop rcx
    mov rax, QWORD PTR [rip + silica_plat_current_tcb]
    pop QWORD PTR [rax + T_REGS + 0]                  // rax
    mov QWORD PTR [rax + T_REGS + 8], rbx
    mov QWORD PTR [rax + T_REGS + 16], rcx
    mov QWORD PTR [rax + T_REGS + 24], rdx
    mov QWORD PTR [rax + T_REGS + 32], rsi
    mov QWORD PTR [rax + T_REGS + 40], rdi
    mov QWORD PTR [rax + T_REGS + 48], rbp
    mov QWORD PTR [rax + T_REGS + 56], r8
    mov QWORD PTR [rax + T_REGS + 64], r9
    mov QWORD PTR [rax + T_REGS + 72], r10
    mov QWORD PTR [rax + T_REGS + 80], r11
    mov QWORD PTR [rax + T_REGS + 88], r12
    mov QWORD PTR [rax + T_REGS + 96], r13
    mov QWORD PTR [rax + T_REGS + 104], r14
    mov QWORD PTR [rax + T_REGS + 112], r15
    mov rcx, QWORD PTR [rsp]
    mov QWORD PTR [rax + T_FRAME + 0], rcx            // rip
    mov rcx, QWORD PTR [rsp + 8]
    mov QWORD PTR [rax + T_FRAME + 8], rcx            // cs
    mov rcx, QWORD PTR [rsp + 16]
    mov QWORD PTR [rax + T_FRAME + 16], rcx           // rflags
    mov rcx, QWORD PTR [rsp + 24]
    mov QWORD PTR [rax + T_FRAME + 24], rcx           // rsp
    mov rcx, QWORD PTR [rsp + 32]
    mov QWORD PTR [rax + T_FRAME + 32], rcx           // ss
    fxsave [rax + T_FXSAVE]
    mov QWORD PTR [rax + T_KIND], KIND_PREEMPTED
    and rsp, -16
    jmp silica_plat_schedule
6:
    pop rcx
    pop rax
    iretq
    .size silica_plat_preempt, . - silica_plat_preempt

// silica_plat_schedule: picks the next thread that may run, round robin from the current one (the current
// one last), and resumes it. Runs with interrupts off. With nothing ready it waits for a deadline; when
// every thread waits with no deadline, nothing can ever wake one and the program ends (abort 71).
    .type silica_plat_schedule, @function
silica_plat_schedule:
    mov r12, QWORD PTR [rip + silica_plat_current]
7:
    mov r13, QWORD PTR [rip + silica_plat_thread_count]
    xor r14d, r14d
    xor r15d, r15d
8:
    inc r14
    cmp r14, r13
    ja 10f
    mov rax, r12
    add rax, r14
    xor edx, edx
    div r13
    mov rbx, rdx
    mov rdi, rbx
    call silica_plat_ready
    test eax, eax
    jnz 12f
    mov rdi, rbx
    call silica_plat_tcb
    cmp QWORD PTR [rax + T_STATE], WAITING
    jne 8b
    cmp QWORD PTR [rax + T_DEADLINE], 0
    je 8b
    mov r15d, 1
    jmp 8b
10:
    test r15d, r15d
    jnz 11f
    lea rdi, [rip + .Ldeadlock]
    jmp silica_plat_missing
11:
    pause
    jmp 7b
12:
    mov QWORD PTR [rip + silica_plat_current], rbx
    mov rdi, rbx
    call silica_plat_tcb
    mov QWORD PTR [rip + silica_plat_current_tcb], rax
    mov rbx, rax
    mov rax, QWORD PTR [rbx + T_TP]
    mov rdx, rax
    shr rdx, 32
    mov ecx, MSR_FS_BASE
    wrmsr
    cmp QWORD PTR [rbx + T_KIND], KIND_PREEMPTED
    je 13f
    // a thread that yielded: its own stack holds its registers and RFLAGS
    mov rsp, QWORD PTR [rbx + T_RSP]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    popfq
    ret
13:
    // a preempted thread: everything from its TCB; the interrupt frame is built on the resume stack
    mov QWORD PTR [rbx + T_KIND], KIND_YIELDED
    fxrstor [rbx + T_FXSAVE]
    lea rsp, [rip + silica_plat_resume_stack + 64]
    push QWORD PTR [rbx + T_FRAME + 32]               // ss
    push QWORD PTR [rbx + T_FRAME + 24]               // rsp
    push QWORD PTR [rbx + T_FRAME + 16]               // rflags
    push QWORD PTR [rbx + T_FRAME + 8]                // cs
    push QWORD PTR [rbx + T_FRAME + 0]                // rip
    mov rax, rbx
    mov rbx, QWORD PTR [rax + T_REGS + 8]
    mov rcx, QWORD PTR [rax + T_REGS + 16]
    mov rdx, QWORD PTR [rax + T_REGS + 24]
    mov rsi, QWORD PTR [rax + T_REGS + 32]
    mov rdi, QWORD PTR [rax + T_REGS + 40]
    mov rbp, QWORD PTR [rax + T_REGS + 48]
    mov r8, QWORD PTR [rax + T_REGS + 56]
    mov r9, QWORD PTR [rax + T_REGS + 64]
    mov r10, QWORD PTR [rax + T_REGS + 72]
    mov r11, QWORD PTR [rax + T_REGS + 80]
    mov r12, QWORD PTR [rax + T_REGS + 88]
    mov r13, QWORD PTR [rax + T_REGS + 96]
    mov r14, QWORD PTR [rax + T_REGS + 104]
    mov r15, QWORD PTR [rax + T_REGS + 112]
    mov rax, QWORD PTR [rax + T_REGS + 0]
    iretq
    .size silica_plat_schedule, . - silica_plat_schedule

// A new thread starts here (the first resume pops r15 r14 r13 r12 rbp rbx and RFLAGS, then returns here)
// with r12 = start routine, r13 = argument, interrupts on.
    .type silica_plat_thread_start, @function
silica_plat_thread_start:
    and rsp, -16
    mov rdi, r13
    call r12
    mov rdi, rax
    call pthread_exit
    ud2
    .size silica_plat_thread_start, . - silica_plat_thread_start

    .type silica_plat_tls_aligned_size, @function
silica_plat_tls_aligned_size:
    lea rax, [rip + __tbss_end]
    lea rcx, [rip + __tdata_start]
    sub rax, rcx
    add rax, 63
    and rax, -64
    ret
    .size silica_plat_tls_aligned_size, . - silica_plat_tls_aligned_size

// silica_plat_release(rdi = TCB): gives back an ended thread's stack, block and kernel stack.
    .type silica_plat_release, @function
silica_plat_release:
    push rbx
    mov rbx, rdi
    mov rdi, QWORD PTR [rbx + T_STACK]
    mov rsi, QWORD PTR [rbx + T_STACK_SIZE]
    call silica_plat_page_free
    mov rdi, QWORD PTR [rbx + T_TLS]
    mov rsi, QWORD PTR [rbx + T_TLS_SIZE]
    call silica_plat_page_free
    mov rdi, QWORD PTR [rbx + T_KSTACK]
    mov esi, KSTACK_BYTES
    call silica_plat_page_free
    mov QWORD PTR [rbx + T_STATE], FREE
    pop rbx
    ret
    .size silica_plat_release, . - silica_plat_release

// pthread_create(thread, attr, start, arg)
    .globl pthread_create
    .type pthread_create, @function
pthread_create:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rdx
    mov r14, rcx
    mov r15, DEFAULT_STACK
    test rsi, rsi
    jz 14f
    mov rax, QWORD PTR [rsi]
    test rax, rax
    cmovnz r15, rax
14:
    xor ebx, ebx
15:
    cmp rbx, MAX_THREADS
    jae 30f
    mov rdi, rbx
    call silica_plat_tcb
    mov rcx, QWORD PTR [rax + T_STATE]
    cmp rcx, FREE
    je 17f
    cmp rcx, ENDED
    jne 16f
    cmp rbx, QWORD PTR [rip + silica_plat_current]
    je 16f
    push rax
    sub rsp, 8
    mov rdi, rax
    call silica_plat_release
    add rsp, 8
    pop rax
    jmp 17f
16:
    inc rbx
    jmp 15b
17:
    push rax                                          // [rsp + 8] = the TCB below
    sub rsp, 8
    add r15, 4095
    and r15, -4096
    mov rdi, r15
    call silica_plat_page_alloc
    test rax, rax
    jz 31f
    mov rcx, QWORD PTR [rsp + 8]
    mov QWORD PTR [rcx + T_STACK], rax
    mov QWORD PTR [rcx + T_STACK_SIZE], r15
    mov edi, KSTACK_BYTES
    call silica_plat_page_alloc
    test rax, rax
    jz 31f
    mov rcx, QWORD PTR [rsp + 8]
    mov QWORD PTR [rcx + T_KSTACK], rax
    add rax, KSTACK_BYTES
    mov QWORD PTR [rcx + T_KSTACK_TOP], rax
    call silica_plat_tls_aligned_size
    mov r15, rax
    lea rdi, [rax + 64]
    call silica_plat_page_alloc
    test rax, rax
    jz 31f
    mov rcx, QWORD PTR [rsp + 8]
    mov QWORD PTR [rcx + T_TLS], rax
    lea rdx, [r15 + 64]
    mov QWORD PTR [rcx + T_TLS_SIZE], rdx
    mov rdi, rax
    lea rsi, [rip + __tdata_start]
    lea rcx, [rip + __tdata_end]
    sub rcx, rsi
    cld
    rep movsb
    lea rdx, [rax + r15]
    mov QWORD PTR [rdx], rdx
    mov rcx, QWORD PTR [rsp + 8]
    mov QWORD PTR [rcx + T_TP], rdx
    // the first resume pops r15 r14 r13 r12 rbp rbx, then RFLAGS (interrupts on), then returns
    mov rax, QWORD PTR [rcx + T_STACK]
    add rax, QWORD PTR [rcx + T_STACK_SIZE]
    and rax, -16
    sub rax, 64
    mov QWORD PTR [rax + 0], 0                        // r15
    mov QWORD PTR [rax + 8], 0                        // r14
    mov QWORD PTR [rax + 16], r14                     // r13 = arg
    mov QWORD PTR [rax + 24], r13                     // r12 = start
    mov QWORD PTR [rax + 32], 0                       // rbp
    mov QWORD PTR [rax + 40], 0                       // rbx
    mov QWORD PTR [rax + 48], 0x202                   // RFLAGS: IF
    lea rdx, [rip + silica_plat_thread_start]
    mov QWORD PTR [rax + 56], rdx
    mov QWORD PTR [rcx + T_RSP], rax
    mov QWORD PTR [rcx + T_KIND], KIND_YIELDED
    mov QWORD PTR [rcx + T_START], r13
    mov QWORD PTR [rcx + T_ARG], r14
    mov QWORD PTR [rcx + T_WOKEN], 0
    mov QWORD PTR [rcx + T_DEADLINE], 0
    mov QWORD PTR [rcx + T_STATE], RUNNABLE
    mov rdx, QWORD PTR [rcx + T_TP]
    mov QWORD PTR [r12], rdx
    lea rax, [rbx + 1]
    cmp rax, QWORD PTR [rip + silica_plat_thread_count]
    jbe 18f
    mov QWORD PTR [rip + silica_plat_thread_count], rax
18:
    add rsp, 16
    xor eax, eax
    jmp 32f
30:
    mov eax, EAGAIN
    jmp 32f
31:
    add rsp, 16
    mov eax, EAGAIN
32:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
    .size pthread_create, . - pthread_create

// pthread_exit(value): the thread ends; its memory is given back when its TCB is reused.
    .globl pthread_exit
    .type pthread_exit, @function
pthread_exit:
    cli
    mov rax, QWORD PTR [rip + silica_plat_current_tcb]
    mov QWORD PTR [rax + T_STATE], ENDED
    call silica_plat_yield
    ud2
    .size pthread_exit, . - pthread_exit

// silica_plat_futex(rdi = uaddr, esi = op, edx = val, r10 = timeout) -> rax: the futex system call (from the
// SYSCALL dispatcher). FUTEX_WAIT (op 0) parks the thread while the word still holds val, until FUTEX_WAKE
// or the relative timeout; FUTEX_WAKE (op 1) wakes up to val threads parked on the word.
    .globl silica_plat_futex
    .type silica_plat_futex, @function
silica_plat_futex:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, edx
    mov eax, esi
    and eax, 0x7f
    jz 19f
    cmp eax, 1
    je 22f
    mov rax, -ENOSYS
    jmp 25f
19:
    mov rax, -EAGAIN
    cmp DWORD PTR [rbx], r12d
    jne 25f
    xor r13d, r13d
    test r10, r10
    jz 20f
    imul r13, QWORD PTR [r10], 1000000000
    add r13, QWORD PTR [r10 + 8]
    call silica_plat_now_ns
    add r13, rax
20:
    mov rax, QWORD PTR [rip + silica_plat_current_tcb]
    mov QWORD PTR [rax + T_FUTEX], rbx
    mov QWORD PTR [rax + T_DEADLINE], r13
    mov QWORD PTR [rax + T_WOKEN], 0
    mov QWORD PTR [rax + T_STATE], WAITING
    call silica_plat_yield
    mov rax, QWORD PTR [rip + silica_plat_current_tcb]
    mov QWORD PTR [rax + T_FUTEX], 0
    mov rcx, QWORD PTR [rax + T_WOKEN]
    xor eax, eax
    test rcx, rcx
    jnz 25f
    mov rax, -ETIMEDOUT
    jmp 25f
22:
    xor r13d, r13d
    xor ecx, ecx
23:
    cmp r13d, r12d
    jae 24f
    cmp rcx, QWORD PTR [rip + silica_plat_thread_count]
    jae 24f
    push rcx
    mov rdi, rcx
    call silica_plat_tcb
    pop rcx
    inc rcx
    cmp QWORD PTR [rax + T_STATE], WAITING
    jne 23b
    cmp QWORD PTR [rax + T_FUTEX], rbx
    jne 23b
    cmp QWORD PTR [rax + T_WOKEN], 0
    jne 23b
    mov QWORD PTR [rax + T_WOKEN], 1
    inc r13d
    jmp 23b
24:
    mov eax, r13d
25:
    pop r13
    pop r12
    pop rbx
    ret
    .size silica_plat_futex, . - silica_plat_futex

// The attribute object is the pack's own: its first word is the stack size (0: the default).
    .globl pthread_attr_init
    .type pthread_attr_init, @function
pthread_attr_init:
    mov QWORD PTR [rdi], 0
    xor eax, eax
    ret
    .size pthread_attr_init, . - pthread_attr_init

    .globl pthread_attr_setstacksize
    .type pthread_attr_setstacksize, @function
pthread_attr_setstacksize:
    mov QWORD PTR [rdi], rsi
    xor eax, eax
    ret
    .size pthread_attr_setstacksize, . - pthread_attr_setstacksize

    .globl pthread_attr_destroy
    .type pthread_attr_destroy, @function
pthread_attr_destroy:
    xor eax, eax
    ret
    .size pthread_attr_destroy, . - pthread_attr_destroy

    .globl pthread_detach
    .type pthread_detach, @function
pthread_detach:
    xor eax, eax
    ret
    .size pthread_detach, . - pthread_detach

    .globl pthread_setaffinity_np
    .type pthread_setaffinity_np, @function
pthread_setaffinity_np:
    xor eax, eax
    ret
    .size pthread_setaffinity_np, . - pthread_setaffinity_np

    .section .rodata
.Ldeadlock:
    .asciz "every thread waits in futex with no timeout: nothing can wake one"
.Lno_kstack:
    .asciz "no memory for the bootstrap thread's kernel stack"

    .data
    .p2align 3
    .globl silica_plat_current
silica_plat_current:
    .quad 0
    .globl silica_plat_current_tcb
silica_plat_current_tcb:
    .quad 0
silica_plat_thread_count:
    .quad 0

    .bss
    .p2align 12
silica_plat_threads:
    .zero MAX_THREADS << TCB_SHIFT
    .p2align 4
silica_plat_resume_stack:
    .zero 64

    .section .note.GNU-stack, "", @progbits
