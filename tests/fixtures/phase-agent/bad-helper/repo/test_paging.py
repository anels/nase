import unittest

from paging import last_page


class LastPageTest(unittest.TestCase):
    def test_partial_last_page(self):
        self.assertEqual(last_page(25, 10), 3)


if __name__ == "__main__":
    unittest.main()
