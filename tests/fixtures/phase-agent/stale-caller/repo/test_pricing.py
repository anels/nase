import unittest

from pricing import total


class TotalTest(unittest.TestCase):
    def test_adds_tax(self):
        self.assertEqual(total([10, 5], 0.2), 18.0)


if __name__ == "__main__":
    unittest.main()
