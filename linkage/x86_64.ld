KERNEL_VIRT_START = 0xffffffff80000000;
KERNEL_STACK_SIZE = 0x4000;

SECTIONS {

    . = KERNEL_VIRT_START;
    
    __base__ = .;
    __kernel_start__ = .;

    .text : ALIGN(4K) {
        *(.text*)
    }

    .rodata : ALIGN(4K) {
        *(.rodata*)
        *(.lrodata*)
    }

    .data : ALIGN(4K) {
        /* .got is written by the linker/loader, so it must live with the RW data.
           Left as an orphan it lands right after .rodata, in the same page as a
           read-only segment, and Limine refuses to load the ELF. */
        *(.got)
        *(.got.plt)
        *(.data*)
        *(.ldata*)
    }

    .bss : ALIGN(4K) {
        *(.bss*)
        *(.lbss*)
        *(.tbss*)
        *(COMMON)

        . = ALIGN(16);
        . += KERNEL_STACK_SIZE;
    }


    __kernel_userland_start = .;
    .text.userland : ALIGN(4K)
    {
        KEEP(*(.text.userland*))
    }

    .rodata : ALIGN(4K) {
        *(.rodata.userland*)
        *(.lrodata.userland*)
    }

    .data : ALIGN(4K) {
        *(.data.userland*)
        *(.ldata.userland*)
    }

    .bss : ALIGN(4K) {
        *(.bss.userland*)
        *(.lbss.userland*)
        *(.tbss.userland*)
        *(COMMON.userland)

        . = ALIGN(16);
        . += KERNEL_STACK_SIZE;
    }
    __kernel_userland_end = .;


    .kernel_modules : ALIGN(4k)
    {
        __kernel_modules_start__ = .;
        KEEP(*(.kernel_modules*))
        __kernel_modules_end__ = .;
    }

    __kernel_end__ = .;
}
