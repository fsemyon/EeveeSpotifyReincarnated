extern void pt_install_entry(void);

__attribute__((constructor))
static void pt_ctor(void) {
    pt_install_entry();
}
