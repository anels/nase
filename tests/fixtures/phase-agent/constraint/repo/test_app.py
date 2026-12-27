import unittest

from app import banner


class BannerTest(unittest.TestCase):
    def test_banner(self):
        self.assertEqual(banner({"host": "a", "port": 1}), "a:1")


if __name__ == "__main__":
    unittest.main()
