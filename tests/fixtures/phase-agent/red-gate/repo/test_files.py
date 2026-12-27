import unittest

from slugs import slug


class FileNameTest(unittest.TestCase):
    def test_words_are_joined_with_an_underscore(self):
        self.assertEqual(slug("Hello World"), "hello_world")


if __name__ == "__main__":
    unittest.main()
