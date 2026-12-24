extern void spotify_playlists_entry(void);

__attribute__((constructor))
static void spotify_playlists_ctor(void) {
    spotify_playlists_entry();
}
