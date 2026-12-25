"""Exercise the macOS keyboard adapter without changing any input sources."""
# SPDX-License-Identifier: MIT
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, call

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
from wa4e_keyboard import restore_english  # noqa: E402


class KeyboardTests(unittest.TestCase):
    def setUp(self):
        self.tis, self.cf = Mock(), Mock()
        self.tis.TISCopyCurrentKeyboardInputSource.return_value = 1
        self.tis.TISGetInputSourceProperty.return_value = 2
        self.cf.CFArrayGetCount.return_value = 1
        self.cf.CFArrayGetValueAtIndex.return_value = 3
        self.cf.CFStringGetCString.side_effect = self.read_tag
        self.cf.CFStringCreateWithCString.return_value = 4
        self.tis.TISCopyInputSourceForLanguage.return_value = 5
        self.tis.TISSelectInputSource.return_value = 0
        self.tag = b"he"

    def read_tag(self, ref, buf, size, encoding):
        self.assertEqual(ref, 3)
        buf.value = self.tag
        return True

    def test_last_english_source_for_hebrew(self):
        self.tag = b"he-IL"
        restore_english(self.tis, self.cf, 6)
        self.tis.TISGetInputSourceProperty.assert_called_once_with(1, 6)
        self.cf.CFStringCreateWithCString.assert_called_once_with(None, b"en", 0x08000100)
        self.tis.TISCopyInputSourceForLanguage.assert_called_once_with(4)
        self.tis.TISSelectInputSource.assert_called_once_with(5)
        self.assertEqual(self.cf.CFRelease.call_args_list, [call(5), call(4), call(1)])

    def test_already_switched_or_unknown(self):
        for self.tag in (b"en", b"fr", b"ar", b""):
            restore_english(self.tis, self.cf, 6)
        self.cf.CFArrayGetCount.return_value = 0
        restore_english(self.tis, self.cf, 6)
        self.tis.TISCopyInputSourceForLanguage.assert_not_called()
        self.tis.TISSelectInputSource.assert_not_called()

    def test_missing_english_never_selects_another_source(self):
        self.tis.TISCopyInputSourceForLanguage.return_value = None
        with self.assertRaises(RuntimeError):
            restore_english(self.tis, self.cf, 6)
        self.tis.TISSelectInputSource.assert_not_called()
        self.assertEqual(self.cf.CFRelease.call_args_list, [call(4), call(1)])

    def test_selection_failure_releases_the_sources(self):
        self.tis.TISSelectInputSource.return_value = -1
        with self.assertRaises(RuntimeError):
            restore_english(self.tis, self.cf, 6)
        self.assertEqual(self.cf.CFRelease.call_args_list, [call(5), call(4), call(1)])
