"""Regression checks for preserving source detail in the IW3 bridge."""
import unittest
from iw3_tools import recipe_arguments, validate, validate_dimensions


def info(width, height):
    return {'streams': [{'codec_type': 'video', 'width': width, 'height': height},
                        {'codec_type': 'audio'}], 'format': {'duration': '8040'}}


class DimensionsTest(unittest.TestCase):
    def test_reported_king_kong_regression_is_rejected(self):
        for layout in ('full', 'half', 'anaglyph'):
            with self.subTest(layout=layout), self.assertRaisesRegex(RuntimeError, '984x408'):
                validate_dimensions(info(3840, 1634), info(984, 408), layout)

    def test_native_height_and_ipd_padding_are_accepted(self):
        for layout, width in [('full', 7908), ('half', 3954), ('anaglyph', 3954)]:
            with self.subTest(layout=layout):
                validate(info(3840, 1634), info(width, 1634), layout)

    def test_half_sbs_cannot_halve_height(self):
        with self.assertRaises(RuntimeError):
            validate_dimensions(info(1920, 1080), info(1920, 540), 'half')

    def test_full_sbs_requires_both_full_width_eyes(self):
        with self.assertRaises(RuntimeError):
            validate_dimensions(info(1920, 1080), info(1920, 1080), 'full')

    def test_even_pixel_rounding(self):
        validate_dimensions(info(1281, 721), info(1280, 720), 'half')

    def test_all_recipe_options_preserve_picture_size(self):
        for depth in ('384', '448', '512'):
            for layout in ('full', 'half', 'anaglyph'):
                args = recipe_arguments('in.mkv', 'out.mp4', depth, layout, 'cache.json')
                self.assertNotIn('--inpaint-max-width', args)
                self.assertNotIn('--max-output-height', args)
                self.assertNotIn('--max-output-width', args)
                self.assertEqual(args[args.index('--resolution') + 1], depth)
                self.assertEqual(args[args.index('--method') + 1], 'mlbw_l2_inpaint')


if __name__ == '__main__':
    unittest.main()
