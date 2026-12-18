"""Tests for emoji_scan.py: an emoji written as a Swift escape is still an emoji."""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import emoji_scan


class EscapedEmoji(unittest.TestCase):
    def scan(self, line: str) -> dict:
        with tempfile.TemporaryDirectory() as root:
            d = os.path.join(root, emoji_scan.APP, "Views")
            os.makedirs(d)
            with open(os.path.join(d, "X.swift"), "w", encoding="utf-8") as fh:
                fh.write(line + "\n")
            return emoji_scan.scan(root)

    def test_escaped_coin_is_reported_as_ungated(self):
        self.assertEqual(len(self.scan('Text("5 \\u{1FA99}")')["ungated"]), 1)

    def test_literal_coin_is_reported_as_ungated(self):
        self.assertEqual(len(self.scan('Text("5 \U0001FA99")')["ungated"]), 1)

    def test_escaped_text_characters_are_not_emoji(self):
        res = self.scan('Text("a \\u{2022} b \\u{FFFFFF}")')
        self.assertEqual(sum(len(v) for v in res.values()), 0)

    def test_repo_has_no_ungated_emoji(self):
        root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
        self.assertEqual(emoji_scan.scan(root)["ungated"], [])


if __name__ == "__main__":
    unittest.main()
