/* C header aggregate for sketerm — fed to `zig translate-c` via a
 * Build.Step.TranslateC step so the @cImport doesn't run in-process
 * during `zig build-exe`.
 *
 * Why: Zig 0.16's `@cImport` triggers a SEGV inside `zig build-exe`
 * when translating this header set, even though `zig translate-c` on
 * the same input succeeds. The out-of-process step works around the
 * crash by running translate-c in its own subprocess and caching the
 * generated Zig file. The two `#define`s below paper over Aro bugs
 * with `_Pragma` inside macro expansion and gdkversionmacros.h's
 * `#error` guard sitting before its `#pragma once`.
 */

/* Neutralise `_Pragma("GCC diagnostic push")` style expansions inside
 * glib's G_GNUC_BEGIN_IGNORE_DEPRECATIONS / G_DEFINE_AUTO_CLEANUP_*
 * macros. Aro accepts `_Pragma(...)` standalone but not inside macro
 * replacement lists. */
#define _Pragma(x)

/* `gdkversionmacros.h` `#error`s when re-included without one of these
 * guards; Aro's `#pragma once` skip happens AT the directive, but the
 * `#error` is on a line BEFORE it, and gdk.h `#undef`s this macro on its
 * way out. The build shadows the system header with a shim generated
 * from it (src/gdk_shim_gen.zig); the define is belt-and-braces. */
#define __GDK_H_INSIDE__ 1

/* On aarch64, graphene-config.h selects its NEON backend, whose
 * `#include <arm_neon.h>` crashes Aro outright (SIGBUS — observed on
 * Apple Silicon, macOS SDK). GRAPHENE_SIMD_BENCHMARK is graphene's
 * own escape hatch: it skips the baked-in GRAPHENE_HAS_* block so our
 * GRAPHENE_HAS_SCALAR pick wins. Scalar simd4f is the same 16 bytes
 * (lower alignment), and sketerm never calls graphene itself — the
 * types only ride along inside GTK/GSK declarations. x86_64 keeps the
 * SSE backend (xmmintrin translates fine). */
#ifdef __aarch64__
#define GRAPHENE_SIMD_BENCHMARK 1
#define GRAPHENE_HAS_SCALAR 1
#endif

/* Pin GLib API floor to 2.74 so the 2.76+ `g_string_free` macro
 * doesn't get defined. That macro expands into a `__builtin_constant_p`
 * ternary chain that translate-c lowers to invalid Zig (statement-
 * position `if (cond) _ = a else _ = b`). Pinning to 2.74 leaves the
 * plain `g_string_free()` function declaration in place.
 *
 * Only pin when the system GLib actually reaches 2.74 — glib's own
 * gversionmacros.h `#error`s when MIN_REQUIRED exceeds CUR_STABLE
 * (Ubuntu 22.04 ships 2.72), and on those releases the macro this
 * guards against does not exist anyway. `glibconfig.h` is the one
 * glib header includable without going through <glib.h> — it pulls
 * gmacros.h, which wants the <glib.h> sentinel, but not
 * gversionmacros.h, so the pin below still lands before any
 * availability macro is evaluated. */
#define __GLIB_H_INSIDE__ 1
#include <glibconfig.h>
#undef __GLIB_H_INSIDE__
#if GLIB_MAJOR_VERSION > 2 || (GLIB_MAJOR_VERSION == 2 && GLIB_MINOR_VERSION >= 74)
#define GLIB_VERSION_MIN_REQUIRED GLIB_VERSION_2_74
#define GLIB_VERSION_MAX_ALLOWED GLIB_VERSION_2_74
#endif

#if !(GLIB_MAJOR_VERSION > 2 || (GLIB_MAJOR_VERSION == 2 && GLIB_MINOR_VERSION >= 74))
/* GLib < 2.74 compat: both enum members arrived in 2.74 and are 0.
 * The pre-2.74 spelling stays valid on newer GLib, so this only ever
 * fills a gap; on 2.74+ the real enum members are used. */
#define G_APPLICATION_DEFAULT_FLAGS G_APPLICATION_FLAGS_NONE
#define G_CONNECT_DEFAULT 0
#endif

#include <gtk/gtk.h>
#include <adwaita.h>
/* GLib 2.80 folded the gio-unix-2.0 headers into <gio/gio.h>; before
 * that they must be pulled in by hand (the include path carries them
 * either way, so this is a no-op on new GLib). */
#include <gio/gunixsocketaddress.h>
#include <epoxy/gl.h>

#include <ft2build.h>
#include <freetype/freetype.h>
#include <freetype/ftoutln.h>
/* Variable-font axes, for font_weight on a variable family. */
#include <freetype/ftmm.h>
#include <hb.h>
#include <hb-ft.h>
#include <fribidi.h>
#include <fontconfig/fontconfig.h>

#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <sys/resource.h>
#ifdef __linux__
#include <malloc.h>      /* mallinfo2: C-heap leak assertions in tests
                          * (cairo/freetype allocate via malloc, which
                          * the Zig leak detector cannot see) */
#include <sys/prctl.h>    /* satellite dies with its owning daemon */
#include <sys/eventfd.h> /* Wakeup fast path (pipe fallback elsewhere) */
#include <sys/inotify.h> /* fsserve: live directory-view deltas */
#include <linux/fuse.h>  /* fsmount: pure-Zig /dev/fuse client */
#include <sys/uio.h>     /* fsmount: writev for big read replies */
#include <pty.h>         /* openpty/forkpty live here on glibc/musl */
/* Remote-audio playback: async libpulse on the GLib main loop
 * (audio_sink.zig). GUI-only — never in the mux graph. */
#include <pulse/pulseaudio.h>
#include <pulse/glib-mainloop.h>
/* wlr-layer-shell placement for quake mode (ui/quake.zig, the quake
 * region of ui/window.zig). build.zig's TranslateC step defines the
 * macro only when it links gtk4-layer-shell (-Dlayer-shell, on by
 * default on Linux): no macro, no gtk_layer_* decls, and window.zig's
 * comptime @hasDecl gate compiles the layer path out. Never on macOS. */
#ifdef SKETERM_LAYER_SHELL
#include <gtk4-layer-shell.h>
#endif
#else
#include <util.h>        /* macOS: openpty/forkpty */
#include <sys/random.h>  /* macOS: getentropy lives here */
/* fsserve: the kqueue directory watcher that stands in for inotify.
 * cimport_core.h hand-declares this ABI because the mux graph has to
 * stay translatable against Zig's bundled Darwin headers; the GUI set
 * only ever builds natively against the real SDK (as <util.h> above
 * already assumes), so take the header and let it define the truth. */
#include <sys/event.h>
#include <sys/sysctl.h>  /* platform.zig's process inspection: kinfo_proc */
#include <sys/proc_info.h> /* ...and the program a pid runs from */
#endif
/* Extended attributes (fsserve: user.sketerm.tags file tags).
 * Both glibc/musl and Darwin ship <sys/xattr.h>; the FUNCTIONS
 * differ (l*xattr vs an options flag), which platform.zig hides. */
#include <sys/xattr.h>
#include <termios.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <poll.h>
#include <errno.h>
#include <pwd.h>
#include <grp.h>
/* Unix-domain sockets for the sketerm-mux daemon + clients. */
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
/* flock(2): per-open-file-description locks for the durable transfer
 * ledger's per-record ownership (fcntl locks would be dropped by any
 * close in the same process). */
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/statvfs.h>
#ifndef __linux__
#include <sys/mount.h>
#endif
/* UDP transport (sketerm-mux --udp-listen / --udp-connect). */
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <ifaddrs.h>  /* publicdial: the addresses this machine has */

#include <glib-unix.h>
#include <regex.h>

#include <stb_image.h>
#include <stb_image_write.h>
#include <msf_gif.h>
