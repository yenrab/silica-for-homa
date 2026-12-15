// rt_uefi_thread.S: threads for the x86_64 runtime on the pc_uefi pack, one core, cooperative.
//
// The runtime starts threads with pthread_create (carriers, the timer service, actor threads; 128 KiB
// stacks) and parks them with the futex system call: FUTEX_WAIT_PRIVATE (128), with or without a relative
// timeout, and FUTEX_WAKE_PRIVATE (129). Until slot 8 starts the other cores, every thread runs on the
// bootstrap core and a thread gives the core up only when it waits: in futex, in poll with nothing ready,
// in usleep, or when it ends. Each thread has its own stack and its own thread-local block, and the switch
// reloads IA32_FS_BASE, so thread-local variables (the runtime's current actor, the pthread keys) are the
// thread's own.
//
// A thread control block (TCB_BYTES each) holds:
//    0 state       0 free, 1 runnable, 2 waiting in futex, 3 ended
//    8 rsp         the saved stack pointer of a thread that is not running
//   16 tp          the thread pointer (FS base); also the thread's pthread_t
//   24 stack       base of its stack (0 for the bootstrap thread, whose stack the firmware gave)
//   32 stack size
//   40 tls         base of its thread-local block (0 for the bootstrap thread)
//   48 tls size
//   56 futex       the futex word it waits on
//   64 deadline    when its wait times out, in silica_plat_now_ns nanoseconds (0: never)
//   72 woken       1 when FUTEX_WAKE woke it
//   80 start       its start routine
//   88 arg         the start routine's argument

    .intel_syntax noprefix

    .set MAX_THREADS, 256
    .set TCB_BYTES, 128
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
    .set FREE, 0
    .set RUNNABLE, 1
    .set WAITING, 2
    .set ENDED, 3
    .set DEFAULT_STACK, 0x100000
    .set MSR_FS_BASE, 0xC0000100
    .set EAGAIN, 11
    .set ETIMEDOUT, 110
    .set ENOSYS, 38

    .text

// silica_plat_tcb(rdi = index) -> rax: the TCB's address.
    .type silica_plat_tcb, @function
silica_plat_tcb:
    mov rax, rdi
    shl rax, 7
    lea rcx, [rip + silica_plat_threads]
    add rax, rcx
    ret
    .size silica_plat_tcb, . - silica_plat_tcb

// silica_plat_threads_init(): the running code becomes thread 0, with the FS base efi_main set.
    .globl silica_plat_threads_init
    .type silica_plat_threads_init, @function
silica_plat_threads_init:
    lea r8, [rip + silica_plat_threads]
    mov QWORD PTR [r8 + T_STATE], RUNNABLE
    mov ecx, MSR_FS_BASE
    rdmsr
    shl rdx, 32
    or rax, rdx
    mov QWORD PTR [r8 + T_TP], rax
    mov QWORD PTR [rip + silica_plat_current], 0
    mov QWORD PTR [rip + silica_plat_thread_count], 1
    ret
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
    je 2f
    cmp rax, WAITING
    jne 3f
    cmp QWORD PTR [rbx + T_WOKEN], 0
    jne 1f
    mov rax, QWORD PTR [rbx + T_DEADLINE]
    test rax, rax
    jz 3f
    call silica_plat_now_ns
    cmp rax, QWORD PTR [rbx + T_DEADLINE]
    jb 3f
1:
    mov QWORD PTR [rbx + T_STATE], RUNNABLE
2:
    mov eax, 1
    pop rbx
    ret
3:
    xor eax, eax
    pop rbx
    ret
    .size silica_plat_ready, . - silica_plat_ready

// silica_plat_yield(): gives the core to the next thread that may run, round robin, coming back to this
// one when its turn comes again. With no thread ready the core waits; with every thread waiting and no
// deadline among them nothing can ever wake one, and the program ends (abort 71) instead of hanging.
    .globl silica_plat_yield
    .type silica_plat_yield, @function
silica_plat_yield:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rdi, QWORD PTR [rip + silica_plat_current]
    call silica_plat_tcb
    mov QWORD PTR [rax + T_RSP], rsp
    mov r12, QWORD PTR [rip + silica_plat_current]
4:
    mov r13, QWORD PTR [rip + silica_plat_thread_count]
    xor r14d, r14d                    // threads looked at
    xor r15d, r15d                    // 1 when some waiting thread has a deadline or COM1 may wake one
5:
    inc r14
    cmp r14, r13
    ja 7f
    mov rax, r12
    add rax, r14
    xor edx, edx
    div r13
    mov rbx, rdx                      // the candidate: (current + r14) mod count
    mov rdi, rbx
    call silica_plat_ready
    test eax, eax
    jnz 8f
    mov rdi, rbx
    call silica_plat_tcb
    cmp QWORD PTR [rax + T_STATE], WAITING
    jne 5b
    cmp QWORD PTR [rax + T_DEADLINE], 0
    je 5b
    mov r15d, 1
    jmp 5b
7:
    // nothing ready: wait for a deadline, or end the program if nothing could ever wake a thread
    test r15d, r15d
    jnz 6f
    lea rdi, [rip + .Ldeadlock]
    jmp silica_plat_missing
6:
    pause
    jmp 4b
8:
    mov QWORD PTR [rip + silica_plat_current], rbx
    mov rdi, rbx
    call silica_plat_tcb
    mov rsp, QWORD PTR [rax + T_RSP]
    mov rdx, QWORD PTR [rax + T_TP]
    mov rax, rdx
    shr rdx, 32
    mov ecx, MSR_FS_BASE
    wrmsr
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
    .size silica_plat_yield, . - silica_plat_yield

// A new thread starts here, on its own stack, with r12 = start routine and r13 = argument (placed by
// pthread_create where the first switch to it pops them).
    .type silica_plat_thread_start, @function
silica_plat_thread_start:
    and rsp, -16
    mov rdi, r13
    call r12
    mov rdi, rax
    call pthread_exit
    ud2
    .size silica_plat_thread_start, . - silica_plat_thread_start

// The thread-local block a new thread gets: the TLS template's aligned size (as in rt_uefi_start.S).
    .type silica_plat_tls_aligned_size, @function
silica_plat_tls_aligned_size:
    lea rax, [rip + __tbss_end]
    lea rcx, [rip + __tdata_start]
    sub rax, rcx
    add rax, 63
    and rax, -64
    ret
    .size silica_plat_tls_aligned_size, . - silica_plat_tls_aligned_size

// pthread_create(thread, attr, start, arg)
    .globl pthread_create
    .type pthread_create, @function
pthread_create:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                      // where the pthread_t goes
    mov r13, rdx                      // start
    mov r14, rcx                      // arg
    mov r15, DEFAULT_STACK
    test rsi, rsi
    jz 9f
    mov rax, QWORD PTR [rsi]
    test rax, rax
    cmovnz r15, rax
9:
    // a free TCB: a never-used one, or one whose thread ended (its stack and block are given back)
    xor ebx, ebx
10:
    cmp rbx, MAX_THREADS
    jae 30f
    mov rdi, rbx
    call silica_plat_tcb
    mov rcx, QWORD PTR [rax + T_STATE]
    cmp rcx, FREE
    je 12f
    cmp rcx, ENDED
    je 11f
    inc rbx
    jmp 10b
11:
    push rax
    mov rdi, QWORD PTR [rax + T_STACK]
    mov rsi, QWORD PTR [rax + T_STACK_SIZE]
    call silica_plat_page_free
    mov rax, QWORD PTR [rsp]
    mov rdi, QWORD PTR [rax + T_TLS]
    mov rsi, QWORD PTR [rax + T_TLS_SIZE]
    call silica_plat_page_free
    pop rax
    mov QWORD PTR [rax + T_STATE], FREE
12:
    push rax
    sub rsp, 8
    // the stack
    add r15, 4095
    and r15, -4096
    mov rdi, r15
    call silica_plat_page_alloc
    test rax, rax
    jz 31f
    mov rcx, QWORD PTR [rsp + 8]
    mov QWORD PTR [rcx + T_STACK], rax
    mov QWORD PTR [rcx + T_STACK_SIZE], r15
    // the thread-local block: the template's bytes, the rest already zero, the thread pointer at its end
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
    // the first switch to it pops r15 r14 r13 r12 rbp rbx and returns to silica_plat_thread_start
    mov rax, QWORD PTR [rcx + T_STACK]
    add rax, QWORD PTR [rcx + T_STACK_SIZE]
    and rax, -16
    sub rax, 64
    mov QWORD PTR [rax + 0], 0        // r15
    mov QWORD PTR [rax + 8], 0        // r14
    mov QWORD PTR [rax + 16], r14     // r13 = arg
    mov QWORD PTR [rax + 24], r13     // r12 = start
    mov QWORD PTR [rax + 32], 0       // rbp
    mov QWORD PTR [rax + 40], 0       // rbx
    lea rdx, [rip + silica_plat_thread_start]
    mov QWORD PTR [rax + 48], rdx
    mov QWORD PTR [rcx + T_RSP], rax
    mov QWORD PTR [rcx + T_START], r13
    mov QWORD PTR [rcx + T_ARG], r14
    mov QWORD PTR [rcx + T_WOKEN], 0
    mov QWORD PTR [rcx + T_DEADLINE], 0
    mov QWORD PTR [rcx + T_STATE], RUNNABLE
    mov rdx, QWORD PTR [rcx + T_TP]
    mov QWORD PTR [r12], rdx
    lea rax, [rbx + 1]
    cmp rax, QWORD PTR [rip + silica_plat_thread_count]
    jbe 13f
    mov QWORD PTR [rip + silica_plat_thread_count], rax
13:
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

// pthread_exit(value): the thread ends; its stack and block are given back when its TCB is reused.
    .globl pthread_exit
    .type pthread_exit, @function
pthread_exit:
    mov rdi, QWORD PTR [rip + silica_plat_current]
    call silica_plat_tcb
    mov QWORD PTR [rax + T_STATE], ENDED
    call silica_plat_yield
    ud2
    .size pthread_exit, . - pthread_exit

// silica_plat_futex(rdi = uaddr, esi = op, edx = val, r10 = timeout) -> rax: the futex system call
// (rt_uefi_cpu.S hands it on). FUTEX_WAIT (op 0) parks the thread while the word still holds val, until
// FUTEX_WAKE or the relative timeout; FUTEX_WAKE (op 1) wakes up to val threads parked on the word.
// FUTEX_PRIVATE_FLAG (128) is ignored: there is one address space.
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
    jz 14f
    cmp eax, 1
    je 17f
    mov rax, -ENOSYS
    jmp 20f
14:
    mov rax, -EAGAIN
    cmp DWORD PTR [rbx], r12d
    jne 20f
    xor r13d, r13d                    // the deadline (0: none)
    test r10, r10
    jz 15f
    imul r13, QWORD PTR [r10], 1000000000
    add r13, QWORD PTR [r10 + 8]
    call silica_plat_now_ns
    add r13, rax
15:
    mov rdi, QWORD PTR [rip + silica_plat_current]
    call silica_plat_tcb
    mov QWORD PTR [rax + T_FUTEX], rbx
    mov QWORD PTR [rax + T_DEADLINE], r13
    mov QWORD PTR [rax + T_WOKEN], 0
    mov QWORD PTR [rax + T_STATE], WAITING
    call silica_plat_yield
    mov rdi, QWORD PTR [rip + silica_plat_current]
    call silica_plat_tcb
    mov QWORD PTR [rax + T_FUTEX], 0
    mov rcx, QWORD PTR [rax + T_WOKEN]
    xor eax, eax
    test rcx, rcx
    jnz 20f
    mov rax, -ETIMEDOUT
    jmp 20f
17:
    xor r13d, r13d                    // threads woken
    xor ecx, ecx
18:
    cmp r13d, r12d
    jae 19f
    cmp rcx, QWORD PTR [rip + silica_plat_thread_count]
    jae 19f
    push rcx
    mov rdi, rcx
    call silica_plat_tcb
    pop rcx
    inc rcx
    cmp QWORD PTR [rax + T_STATE], WAITING
    jne 18b
    cmp QWORD PTR [rax + T_FUTEX], rbx
    jne 18b
    cmp QWORD PTR [rax + T_WOKEN], 0
    jne 18b
    mov QWORD PTR [rax + T_WOKEN], 1
    inc r13d
    jmp 18b
19:
    mov eax, r13d
20:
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

// One core until slot 8: every affinity is that core's.
    .globl pthread_setaffinity_np
    .type pthread_setaffinity_np, @function
pthread_setaffinity_np:
    xor eax, eax
    ret
    .size pthread_setaffinity_np, . - pthread_setaffinity_np

    .section .rodata
.Ldeadlock:
    .asciz "every thread waits in futex with no timeout: nothing can wake one"

    .data
    .p2align 3
    .globl silica_plat_current
silica_plat_current:
    .quad 0
silica_plat_thread_count:
    .quad 0

    .bss
    .p2align 6
silica_plat_threads:
    .zero MAX_THREADS * TCB_BYTES

    .section .note.GNU-stack, "", @progbits
