# Changelog

## 0.1.1

- A tree keeps its own copy of the file, so the bytes given to `parse` can be freed right after.
- `FontDb` maps font files instead of reading them whole: finding the system's fonts is many times faster.

## 0.1.0

First version: parsing, drawing, text, filters and writing, ported from resvg 0.51.
It matches 1,858 of resvg's 1,870 test pictures. Not optimised yet: that comes next.
