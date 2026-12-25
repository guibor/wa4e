"""Return a Hebrew macOS input source to the most recent English one."""
# SPDX-License-Identifier: MIT
from contextlib import ExitStack
import ctypes as c
import sys


def restore_english(tis, cf, languages):
    """Use the active source at execution time, even for a delayed receipt."""
    pointer = c.c_void_p
    index = c.c_long
    utf8 = 0x08000100  # kCFStringEncodingUTF8

    def bind(function, result, *args):
        function.restype = result
        function.argtypes = args
        return function

    current = bind(tis.TISCopyCurrentKeyboardInputSource, pointer)
    get = bind(tis.TISGetInputSourceProperty, pointer, pointer, pointer)
    count = bind(cf.CFArrayGetCount, index, pointer)
    at = bind(cf.CFArrayGetValueAtIndex, pointer, pointer, index)
    read = bind(cf.CFStringGetCString, c.c_bool, pointer, c.c_char_p, index, c.c_uint32)
    create = bind(cf.CFStringCreateWithCString, pointer, pointer, c.c_char_p, c.c_uint32)
    for_language = bind(tis.TISCopyInputSourceForLanguage, pointer, pointer)
    select = bind(tis.TISSelectInputSource, c.c_int32, pointer)
    release = bind(cf.CFRelease, None, pointer)

    with ExitStack() as refs:
        def owned(ref):
            if not ref:
                raise RuntimeError("Keyboard input source unavailable")
            refs.callback(release, ref)
            return ref

        # Only the primary language identifies the selected keyboard.
        tags = get(owned(current()), languages)
        if not tags or not count(tags):
            return
        tag = c.create_string_buffer(64)
        if not read(at(tags, 0), tag, len(tag), utf8):
            return
        if tag.value.lower().replace(b"_", b"-").split(b"-")[0] != b"he":
            return

        # Ask macOS for the user's last English source (ABC, U.S., British,
        # etc.). A generic ASCII source might instead select another language.
        english = owned(create(None, b"en", utf8))
        target = owned(for_language(english))
        if select(target) != 0:
            raise RuntimeError("Could not select English keyboard")


if __name__ == "__main__" and sys.platform == "darwin":
    carbon = c.CDLL("/System/Library/Frameworks/Carbon.framework/Carbon")
    core = c.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    restore_english(carbon, core, c.c_void_p.in_dll(carbon, "kTISPropertyInputSourceLanguages"))
