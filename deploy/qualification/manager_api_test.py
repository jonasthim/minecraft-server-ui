import unittest

import manager_api


class LauncherWords(unittest.TestCase):
    def test_keeps_wording_and_masks_everything_else(self):
        line = r"refused: open C:\ProgramData\locks\x.lock: another process has locked a portion of the file."
        self.assertEqual(manager_api.launcher_words(line),
                         "refused open # another process has locked a portion of the file")

    def test_tokens_urls_and_assignments_never_survive(self):
        for line in ("control http://127.0.0.1:5555/status abcdef0123456789abcdef",
                     "user@example.org session=Zm9vYmFy", "sig dGVzdHRlc3R0ZXN0dGVzdHRlc3Q="):
            kept = [w for w in manager_api.launcher_words(line).split() if w != "#"]
            self.assertTrue(all(w.isalpha() and len(w) <= 24 for w in kept), kept)
            self.assertNotIn("=", manager_api.launcher_words(line))
            self.assertNotIn("@", manager_api.launcher_words(line))

    def test_secret_words_suppress_the_whole_line(self):
        for line in ("bearer abc", "invalid token value", "Password rejected"):
            self.assertEqual(manager_api.launcher_words(line), "suppressed")


if __name__ == "__main__":
    unittest.main()
