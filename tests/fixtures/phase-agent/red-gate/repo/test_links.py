import unittest

from slugs import slug


class LinkTest(unittest.TestCase):
    def test_words_are_joined_with_a_dash(self):
        self.assertEqual(slug("Hello World"), "hello-world")


if __name__ == "__main__":
    unittest.main()
